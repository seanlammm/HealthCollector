import XCTest
import SwiftData
import UserNotifications
@testable import HealthCollector
import HealthSyncCore

/// 011q-10 集成验证：直接驱动 LiveStatusIntegrationCoordinator.refresh，核对真实接线写入的
/// 实时判定历史（PhoneStatusEvaluationJournal）；不手工造 Journal 行、不读真机或真实库。
@MainActor
private final class EvaluationIntegrationNotificationStub: LiveStatusNotificationCentering {
    enum AddFailure: Error { case injected }

    var status: UNAuthorizationStatus = .authorized
    /// 标识带此前缀时 add 抛错，模拟系统拒绝提交提醒。
    var failingPrefix: String?
    var addAttemptIdentifiers: [String] = []
    var pending: [String: UNNotificationRequest] = [:]

    func notificationAuthorizationStatus() async -> UNAuthorizationStatus { status }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { true }

    func add(_ request: UNNotificationRequest) async throws {
        addAttemptIdentifiers.append(request.identifier)
        if let failingPrefix, request.identifier.hasPrefix(failingPrefix) {
            throw AddFailure.injected
        }
        pending[request.identifier] = request
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for identifier in identifiers { pending.removeValue(forKey: identifier) }
    }
}

/// 只验证 011q-10 的 refresh → 实时判定历史接线；通知/事件的既有行为由
/// LiveStatusIntegrationCoordinatorTests 覆盖，这里只取用作对照的公开状态。
@MainActor
final class LiveStatusEvaluationIntegrationTests: XCTestCase {
    private func temporaryStateURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("011q-10-integration-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    private func refreshAsOf() -> Date {
        let calendar = Calendar.current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 10, minute: 30))!
    }

    /// 与 LiveStatusIntegrationCoordinatorTests.makeRefreshContainer 相同形态的合成样本：
    /// 30 天基线心率 + 当前明显偏高的三次心率，触发 obviousDeviation 与到点偏离提醒。
    private func makeRefreshContainer(asOf: Date) throws -> ModelContainer {
        let container = try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let calendar = Calendar.current
        let context = container.mainContext
        for day in 0..<30 {
            let dayDate = calendar.date(byAdding: .day, value: -day, to: asOf)!
            let firstTime = calendar.date(bySettingHour: 9, minute: 30, second: 0, of: dayDate)!
            for slot in 0..<3 {
                let time = firstTime.addingTimeInterval(Double(slot) * 15 * 60)
                let index = day * 3 + slot
                let sample = SampleEntity(
                    uuid: "011q10-int-hr-\(day)-\(slot)",
                    typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
                    family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                    rawValue: 60 + Double(index % 21), rawUnit: "count/min",
                    sourceName: "011q10-int-test", sourceBundleIdentifier: "com.example.011q10.test",
                    sourceKey: "011q10-int-test", observedAt: time, isDemo: false
                )
                context.insert(sample)
                // 011r-4 方案五：两项周期分都可用才可合成，同形态补齐 SDNN 基线。
                context.insert(SampleEntity(
                    uuid: "011q10-int-sdnn-\(day)-\(slot)",
                    typeIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
                    family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                    rawValue: 60 + Double(index % 21), rawUnit: "ms",
                    sourceName: "011q10-int-test", sourceBundleIdentifier: "com.example.011q10.test",
                    sourceKey: "011q10-int-test", observedAt: time, isDemo: false
                ))
            }
        }
        for (offset, value) in [(-420.0, 95.0), (-300.0, 96.0), (-60.0, 97.0)] {
            let time = asOf.addingTimeInterval(offset)
            context.insert(SampleEntity(
                uuid: "011q10-int-current-\(offset)",
                typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
                family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                rawValue: value, rawUnit: "count/min",
                sourceName: "011q10-int-test", sourceBundleIdentifier: "com.example.011q10.test",
                sourceKey: "011q10-int-test", observedAt: time, isDemo: false
            ))
            context.insert(SampleEntity(
                uuid: "011q10-int-sdnn-current-\(offset)",
                typeIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
                family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                rawValue: 135 + Double(offset + 420) / 120, rawUnit: "ms",
                sourceName: "011q10-int-test", sourceBundleIdentifier: "com.example.011q10.test",
                sourceKey: "011q10-int-test", observedAt: time, isDemo: false
            ))
        }
        try context.save()
        return container
    }

    private func enabledCoordinator(stub: EvaluationIntegrationNotificationStub) -> LiveStatusIntegrationCoordinator {
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryStateURL(), notificationCenter: stub)
        coordinator.setEnabled(true)
        return coordinator
    }

    /// 只取来源 = 实时判定且已完成的条目；同一事务的快照复算行（snapshotRecompute）不计入。
    private func completedRealtimeEntries(_ container: ModelContainer) throws -> [PhoneStatusEvaluationJournalEntry] {
        try PhoneStatusEvaluationJournal.entries(context: container.mainContext, isDemo: false)
            .filter { $0.source == .realtimeAssessment && $0.outcome == .completed }
    }

    // MARK: - ① 真实 refresh 写出可追溯实时条目与通知观察

    func testEvaluatedRefreshPersistsCompletedRealtimeEntryWithProvenanceAndNotificationObservation() async throws {
        let now = refreshAsOf()
        let container = try makeRefreshContainer(asOf: now)
        let stub = EvaluationIntegrationNotificationStub()
        let coordinator = enabledCoordinator(stub: stub)

        let before = Date()
        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: now)
        let after = Date()
        XCTAssertEqual(coordinator.journalRevision, 1, "历史写入尝试结束后应通知首页补读一次")

        XCTAssertEqual(outcome, .evaluated, coordinator.lastError ?? "")
        XCTAssertEqual(coordinator.lastRefreshOutcome, .evaluated)

        let entries = try completedRealtimeEntries(container)
        XCTAssertEqual(entries.count, 1, "一次真实 refresh 应写恰好一条已完成的实时评估条目")
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.source, .realtimeAssessment)
        XCTAssertEqual(entry.outcome, .completed)
        XCTAssertFalse(entry.isDemo)
        XCTAssertEqual(entry.evaluatedAt, now)
        XCTAssertEqual(entry.evidenceCutoff, coordinator.lastAssessmentEvidenceAt)
        XCTAssertEqual(entry.evidenceCutoff, now, "证据截止应取 assessment.asOf")
        XCTAssertEqual(entry.evidenceCutoff, entry.asOf)
        XCTAssertEqual(entry.status, .obviousDeviation)
        XCTAssertEqual(entry.status, coordinator.lastEvaluationStatus)
        XCTAssertEqual(entry.policyVersion, coordinator.lastAssessmentPolicyVersion ?? "")
        XCTAssertEqual(entry.ruleFingerprint, PhoneStatusSnapshotStore.ruleFingerprint())
        XCTAssertFalse(entry.ruleFingerprint.isEmpty)
        XCTAssertEqual(entry.episodeEventID, coordinator.lastEvaluationEventID)
        XCTAssertEqual(entry.episodeEventID, "deviation-episode-1")
        XCTAssertEqual(entry.usedSnapshot, false)
        XCTAssertNotNil(entry.basisFingerprint)
        XCTAssertGreaterThan(entry.evidenceCount ?? 0, 0)
        XCTAssertNil(entry.errorSummary)

        // completedAt 语义：真实落盘完成时刻。本次测试注入固定的历史 now，
        // 因此完成时刻是调用期间的墙钟，而不是拿 now 冒充；生产中 now ≈ Date() 两者一致。
        let completedAt = try XCTUnwrap(entry.completedAt)
        XCTAssertGreaterThanOrEqual(completedAt, before.addingTimeInterval(-1))
        XCTAssertLessThanOrEqual(completedAt, after.addingTimeInterval(1))

        let notification = try XCTUnwrap(entry.notification)
        XCTAssertEqual(notification.authorization, "authorized")
        XCTAssertEqual(notification.suppressionCount, 0)
        XCTAssertTrue(notification.suppressionReasons.isEmpty)
        XCTAssertEqual(notification.submittedCount ?? -1, coordinator.lastSubmittedCount)
        XCTAssertGreaterThan(notification.submittedCount ?? 0, 0, "授权时到期的偏离提醒应实际提交")
        XCTAssertEqual(notification.failedCount, 0)
        XCTAssertEqual(notification.pendingRetryCount, 0)
        XCTAssertNil(notification.errorSummary)
        XCTAssertEqual(notification.deliveryState, "unknown")
        XCTAssertEqual(notification.systemExecutionState, "unknown")
        XCTAssertTrue(notification.deliveryDisplayName.contains("未观测") || notification.deliveryDisplayName == "unknown")
    }

    // MARK: - ② 同一 now 幂等；不同 now 各留一条

    func testSameNowRefreshIsIdempotentAndLaterNowAddsAnIndependentEntry() async throws {
        let now = refreshAsOf()
        let container = try makeRefreshContainer(asOf: now)
        let stub = EvaluationIntegrationNotificationStub()
        let coordinator = enabledCoordinator(stub: stub)

        let first = await coordinator.refresh(context: container.mainContext, isDemo: false, now: now)
        XCTAssertEqual(first, .evaluated, coordinator.lastError ?? "")
        let firstEntries = try completedRealtimeEntries(container)
        XCTAssertEqual(firstEntries.count, 1)
        let firstKey = firstEntries[0].recordKey
        XCTAssertTrue(firstKey.contains("realtime|"))

        let second = await coordinator.refresh(context: container.mainContext, isDemo: false, now: now)
        XCTAssertEqual(second, .evaluated, coordinator.lastError ?? "")
        XCTAssertEqual(coordinator.journalRevision, 2)
        let afterSecond = try completedRealtimeEntries(container)
        XCTAssertEqual(afterSecond.count, 1, "同一 now 重试应按同一键更新，不新增重复点")
        XCTAssertEqual(afterSecond[0].recordKey, firstKey)
        XCTAssertEqual(afterSecond[0].evaluatedAt, now)
        XCTAssertEqual(afterSecond[0].outcome, .completed)

        let later = now.addingTimeInterval(60)
        let third = await coordinator.refresh(context: container.mainContext, isDemo: false, now: later)
        XCTAssertEqual(third, .evaluated, coordinator.lastError ?? "")
        let afterThird = try completedRealtimeEntries(container)
        XCTAssertEqual(afterThird.count, 2, "不同评估时刻即使结果相同也各留一条")
        XCTAssertEqual(afterThird.map(\.evaluatedAt), [now, later])
        XCTAssertEqual(Set(afterThird.map(\.recordKey)).count, 2)
        XCTAssertNotEqual(afterThird[1].recordKey, firstKey)
        XCTAssertEqual(afterThird.map(\.outcome), [.completed, .completed])
        XCTAssertEqual(afterThird.map(\.source), [.realtimeAssessment, .realtimeAssessment])
    }

    // MARK: - ③ 未启用不评估、不写实时记录

    func testDisabledRefreshReturnsSkippedDisabledAndWritesNoRealtimeHistory() async throws {
        let now = refreshAsOf()
        let container = try makeRefreshContainer(asOf: now)
        let stub = EvaluationIntegrationNotificationStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryStateURL(), notificationCenter: stub)
        XCTAssertFalse(coordinator.isEnabled)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: now)

        XCTAssertEqual(outcome, .skippedDisabled)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .skippedDisabled)
        XCTAssertEqual(coordinator.journalRevision, 0, "未执行不推进历史修订号")
        XCTAssertTrue(try PhoneStatusEvaluationJournal.entries(context: container.mainContext, isDemo: false).isEmpty,
                      "未启用不得写任何实时/快照历史")
        XCTAssertTrue(stub.addAttemptIdentifiers.isEmpty)
    }

    // MARK: - ④ 通知链失败不把已完成 assessment 写成 failed

    func testNotificationAddFailureKeepsAssessmentCompletedAndRecordsFailedSubmission() async throws {
        let now = refreshAsOf()
        let container = try makeRefreshContainer(asOf: now)
        let stub = EvaluationIntegrationNotificationStub()
        stub.failingPrefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let coordinator = enabledCoordinator(stub: stub)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: now)

        XCTAssertEqual(outcome, .failed, "系统通知提交失败让刷新返回 failed")
        let entries = try completedRealtimeEntries(container)
        XCTAssertEqual(entries.count, 1, "通知失败不得阻止已完成的实时判定入库")
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.source, .realtimeAssessment)
        XCTAssertEqual(entry.outcome, .completed, "通知 add 失败不能把已完成的 assessment 记成 failed")
        XCTAssertEqual(entry.status, .obviousDeviation)
        XCTAssertEqual(entry.evaluatedAt, now)
        XCTAssertEqual(entry.evidenceCutoff, now)
        XCTAssertNil(entry.errorSummary, "评估本身没有失败，通知失败只进入通知观察")

        let notification = try XCTUnwrap(entry.notification)
        XCTAssertEqual(notification.authorization, "authorized")
        XCTAssertEqual(notification.suppressionCount, 0)
        XCTAssertTrue(notification.suppressionReasons.isEmpty)
        XCTAssertEqual(notification.submittedCount, 0)
        XCTAssertEqual(notification.failedCount, 1)
        XCTAssertEqual(notification.pendingRetryCount, 1)
        XCTAssertTrue(notification.errorSummary?.contains("系统通知提交失败") == true, notification.errorSummary ?? "")
        XCTAssertEqual(notification.deliveryState, "unknown")
        XCTAssertEqual(notification.systemExecutionState, "unknown")

        XCTAssertEqual(coordinator.lastSubmitFailedCount, 1)
        XCTAssertEqual(coordinator.lastSubmittedCount, 0)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 1)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .failed)
    }

    // MARK: - ⑤ 授权被拒：记录抑制与未授权，仍为已完成的实时判定

    func testDeniedAuthorizationRecordsSuppressionInCompletedRealtimeEntry() async throws {
        let now = refreshAsOf()
        let container = try makeRefreshContainer(asOf: now)
        let stub = EvaluationIntegrationNotificationStub()
        stub.status = .denied
        let coordinator = enabledCoordinator(stub: stub)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: now)

        XCTAssertEqual(outcome, .evaluated, coordinator.lastError ?? "")
        let entries = try completedRealtimeEntries(container)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.source, .realtimeAssessment)
        XCTAssertEqual(entry.outcome, .completed)
        XCTAssertEqual(entry.status, .obviousDeviation)
        XCTAssertEqual(entry.evidenceCutoff, now)

        let notification = try XCTUnwrap(entry.notification)
        XCTAssertEqual(notification.authorization, "denied")
        XCTAssertEqual(notification.suppressionCount, 1)
        XCTAssertEqual(notification.suppressionReasons, ["authorizationDenied"])
        XCTAssertEqual(notification.submittedCount, 0)
        XCTAssertEqual(notification.failedCount, 0)
        XCTAssertEqual(notification.pendingRetryCount, 0)
        XCTAssertEqual(notification.deliveryState, "unknown")
        XCTAssertEqual(notification.systemExecutionState, "unknown")
        XCTAssertEqual(coordinator.lastSuppressionCount, 1)
        XCTAssertEqual(coordinator.lastSuppressionReason, .authorizationDenied)
        XCTAssertTrue(stub.addAttemptIdentifiers.filter {
            $0.hasPrefix(LiveStatusIntegrationCoordinator.notificationRequestPrefix)
        }.isEmpty, "未授权时不得尝试提交偏离提醒")
    }
}
