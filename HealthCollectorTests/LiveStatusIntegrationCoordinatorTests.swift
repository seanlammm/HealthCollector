import XCTest
import SwiftData
import UserNotifications
@testable import HealthCollector
import HealthSyncCore


@MainActor
private final class MotionNotificationCenterStub: LiveStatusNotificationCentering {
    enum AddFailure: Error { case injected }

    var status: UNAuthorizationStatus = .authorized
    var pending: [String: UNNotificationRequest] = [:]
    var removedIdentifiers: [String] = []
    /// 每次 add 尝试的系统标识（含失败尝试），用于断言未授权/失败时未记入已提交。
    var addAttemptIdentifiers: [String] = []
    /// 标识带此前缀时 add 抛错，模拟系统通知提交失败。
    var failingPrefix: String?
    /// 在 add 记录尝试之后、写入 pending 之前等待；用于挂起 refresh 检查 busy 重入。
    var beforeAdd: (() async -> Void)?

    func notificationAuthorizationStatus() async -> UNAuthorizationStatus { status }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { true }

    func add(_ request: UNNotificationRequest) async throws {
        addAttemptIdentifiers.append(request.identifier)
        if let beforeAdd { await beforeAdd() }
        if let failingPrefix, request.identifier.hasPrefix(failingPrefix) {
            throw AddFailure.injected
        }
        pending[request.identifier] = request
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for identifier in identifiers {
            pending.removeValue(forKey: identifier)
            removedIdentifiers.append(identifier)
        }
    }
}

/// 测试用异步闸门：让一次 add 挂起，直到测试显式放行。
@MainActor
private final class IntegrationTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters { waiter.resume() }
    }
}

@MainActor
final class LiveStatusIntegrationCoordinatorTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("011j-live-integration-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    private func seedState(_ state: StatusIntegrationState, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try HealthSyncJSON.encode(state).write(to: url)
    }

    private func assessment(
        at time: Date,
        status: DeviationStatus = .obviousDeviation,
        eligible: Bool = true,
        qualifyingStart: Date? = nil,
        sampleID: String? = nil
    ) -> DeviationAssessment {
        let band: BaselineBand? = {
            switch status {
            case .obviousDeviation: return .obviousHigher
            case .mildDeviation: return .mildHigher
            case .similar: return .similar
            case .abstained: return nil
            }
        }()
        return DeviationAssessment(
            asOf: time, evaluationAsOf: time, policyVersion: "test-policy", status: status, band: band,
            confidence: nil, maturityPhase: nil, maturitySource: nil, baselineVersionID: nil,
            selectedContext: nil, acuteMetricResults: [], qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [], qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: qualifyingStart, latestHeartRateSampledAt: time,
            requiredSampleCount: nil, requiredSpanSeconds: nil,
            confirmationBasis: status == .obviousDeviation ? .heartRateOnly : nil,
            supportingMetrics: [], isTriggerEligible: eligible, abstentionReason: nil,
            jointDecision: sampleID.map {
                DeviationJointDecision(
                    participatingMetrics: [.heartRate], decisionSampleIDs: [$0],
                    decisionBaselineVersionIDs: ["baseline-1"],
                    latestEvidenceSampledAt: time, conflictingMetrics: []
                )
            }
        )
    }

    private func refreshAsOf() -> Date {
        let calendar = Calendar.current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 10, minute: 30))!
    }

    /// 与 testRefreshFromStoredHeartRateSamplesCreatesEpisodeAndPendingPrompt 相同的历史+当前心率样本，
    /// 让真实 refresh 走出一个 obviousDeviation 事件并生成到期偏离提醒 intent。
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
                    uuid: "011j-obs-hr-\(day)-\(slot)",
                    typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
                    family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                    rawValue: 60 + Double(index % 21), rawUnit: "count/min",
                    sourceName: "011j-obs-test", sourceBundleIdentifier: "com.example.011j.test",
                    sourceKey: "011j-obs-test", observedAt: time, isDemo: false
                )
                context.insert(sample)
                // 011r-4 方案五：两项周期分都可用才可合成，同形态补齐 SDNN 基线。
                context.insert(SampleEntity(
                    uuid: "011j-obs-sdnn-\(day)-\(slot)",
                    typeIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
                    family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                    rawValue: 60 + Double(index % 21), rawUnit: "ms",
                    sourceName: "011j-obs-test", sourceBundleIdentifier: "com.example.011j.test",
                    sourceKey: "011j-obs-test", observedAt: time, isDemo: false
                ))
            }
        }
        for (offset, value) in [(-420.0, 95.0), (-300.0, 96.0), (-60.0, 97.0)] {
            let time = asOf.addingTimeInterval(offset)
            context.insert(SampleEntity(
                uuid: "011j-obs-current-\(offset)",
                typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
                family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                rawValue: value, rawUnit: "count/min",
                sourceName: "011j-obs-test", sourceBundleIdentifier: "com.example.011j.test",
                sourceKey: "011j-obs-test", observedAt: time, isDemo: false
            ))
            context.insert(SampleEntity(
                uuid: "011j-obs-sdnn-current-\(offset)",
                typeIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
                family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
                rawValue: 135 + Double(offset + 420) / 120, rawUnit: "ms",
                sourceName: "011j-obs-test", sourceBundleIdentifier: "com.example.011j.test",
                sourceKey: "011j-obs-test", observedAt: time, isDemo: false
            ))
        }
        try context.save()
        return container
    }

    func testStatePersistsAcrossReinitAndDoesNotOverwriteFutureVersion() throws {
        let url = temporaryURL()
        let first = LiveStatusIntegrationCoordinator(fileURL: url)
        XCTAssertFalse(first.isEnabled)
        first.setEnabled(true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url)
        XCTAssertTrue(reopened.isEnabled)
        XCTAssertEqual(reopened.state, first.state)

        let futureURL = temporaryURL()
        try FileManager.default.createDirectory(at: futureURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let future = StatusIntegrationState(schemaVersion: 99, enabled: true)
        try HealthSyncJSON.encode(future).write(to: futureURL, options: .atomic)
        let before = try Data(contentsOf: futureURL)
        let futureReader = LiveStatusIntegrationCoordinator(fileURL: futureURL)
        XCTAssertEqual(futureReader.state.schemaVersion, StatusIntegrationState.currentSchemaVersion)
        XCTAssertFalse(futureReader.isEnabled)
        XCTAssertTrue(futureReader.lastError?.contains("高于当前支持的版本") == true)
        XCTAssertEqual(try Data(contentsOf: futureURL), before, "未来版本文件必须原样保留")
    }

    func testAssessmentCreatesPendingPromptAndRatingClearsItAfterReopen() {
        let url = temporaryURL()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url)
        coordinator.setEnabled(true)
        let update = coordinator.applyAssessment(
            assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)),
            at: base
        )
        XCTAssertEqual(update.startedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(update.dueIntents.count, 1)

        let prompt = coordinator.currentPendingPrompt()
        XCTAssertEqual(prompt?.id, "deviation-episode-1")
        XCTAssertEqual(prompt?.ratingContext, .deviationPrompt)
        XCTAssertTrue(prompt?.message.contains("感觉") == true)

        let ratingID = UUID()
        XCTAssertTrue(coordinator.recordRating(eventID: "deviation-episode-1", ratingID: ratingID, at: base.addingTimeInterval(5)))
        XCTAssertNil(coordinator.currentPendingPrompt())

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url)
        XCTAssertEqual(reopened.state.engine.cards.first?.status, .rated)
        XCTAssertEqual(reopened.state.engine.cards.first?.ratings.map(\.ratingID), [ratingID])
        XCTAssertNil(reopened.currentPendingPrompt())
    }


    func testSleepingAtReminderResolvesDeviationCardAndPersistsAnswerWithoutRatingCompletion() {
        let url = temporaryURL()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url)
        coordinator.setEnabled(true)
        let update = coordinator.applyAssessment(
            assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)), at: base
        )
        XCTAssertEqual(update.startedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(coordinator.currentPendingPrompt()?.id, "deviation-episode-1")
        let answerID = UUID()
        XCTAssertTrue(coordinator.recordSleepingAtReminder(eventID: "deviation-episode-1", answerID: answerID, at: base.addingTimeInterval(5)))
        XCTAssertNil(coordinator.currentPendingPrompt())
        XCTAssertNil(coordinator.state.engine.lastRatingCompletionAt, "睡眠回答不是可评分完成")
        let card = coordinator.state.engine.cards.first { $0.id == "deviation-episode-1" }
        XCTAssertEqual(card?.status, .sleepingAtReminder)
        XCTAssertEqual(card?.sleepAtReminderAnswerID, answerID)
        XCTAssertTrue(card?.ratings.isEmpty == true, "不得写入五档压力评分")
        XCTAssertFalse(coordinator.recordRating(eventID: "deviation-episode-1", ratingID: UUID(), at: base.addingTimeInterval(6)))
        XCTAssertFalse(coordinator.recordSleepingAtReminder(eventID: "deviation-episode-1", answerID: UUID(), at: base.addingTimeInterval(7)))

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url)
        XCTAssertEqual(reopened.state.engine.cards.first?.status, .sleepingAtReminder)
        XCTAssertEqual(reopened.state.engine.cards.first?.sleepAtReminderAnswerID, answerID)
        XCTAssertTrue(reopened.state.engine.cards.first?.ratings.isEmpty == true)
        XCTAssertNil(reopened.state.engine.lastRatingCompletionAt)
        XCTAssertNil(reopened.currentPendingPrompt())
    }

    func testNotificationResponseUsesOwnPrefixOpensCardAndPersistsResponse() {
        let url = temporaryURL()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url)
        coordinator.setEnabled(true)
        _ = coordinator.applyAssessment(
            assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)),
            at: base
        )
        let intent = coordinator.state.engine.notifications.first
        XCTAssertNotNil(intent)
        guard let intent else { return }
        coordinator.handleNotificationResponse(
            identifier: "011j-live-\(intent.id)",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: base.addingTimeInterval(20)
        )
        XCTAssertEqual(coordinator.presentedNotificationEventID, "deviation-episode-1")
        XCTAssertEqual(coordinator.state.lastResponseIntentID, intent.id)
        XCTAssertEqual(coordinator.state.lastResponseWasDefaultAction, true)
        XCTAssertNotNil(coordinator.state.engine.cards.first?.openedAt)

        coordinator.clearPresentedNotification()
        XCTAssertNil(coordinator.presentedNotificationEventID)
        let reopened = LiveStatusIntegrationCoordinator(fileURL: url)
        XCTAssertEqual(reopened.state.lastResponseIntentID, intent.id)
        XCTAssertEqual(reopened.state.engine.notifications.first?.id, intent.id)

        // 011-0 探针前缀不是 011j，不得改动 011j 响应时间。
        let before = coordinator.state
        coordinator.handleNotificationResponse(
            identifier: "0110-probe-something",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: base.addingTimeInterval(30)
        )
        XCTAssertEqual(coordinator.state, before)
    }

    func testDisabledRefreshDoesNotTouchSamplesOrState() async throws {
        let container = try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL())
        let before = coordinator.state
        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false)
        XCTAssertEqual(outcome, .skippedDisabled)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .skippedDisabled)
        XCTAssertEqual(coordinator.state, before)
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("未启用"))
        XCTAssertNil(coordinator.pendingCard)
    }

    func testDemoRefreshReturnsSkippedDisabledAndLeavesStateUntouched() async throws {
        let container = try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL())
        coordinator.setEnabled(true)
        let before = coordinator.state
        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: true)
        XCTAssertEqual(outcome, .skippedDisabled)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .skippedDisabled)
        XCTAssertEqual(coordinator.state, before)
        XCTAssertNil(coordinator.lastAssessmentAt)
    }

    /// 用真实保存的 SampleEntity 行走完 live 读取 → 基线/偏离判定 → 持续事件 → 待评卡。
    func testRefreshFromStoredHeartRateSamplesCreatesEpisodeAndPendingPrompt() async throws {
        let calendar = Calendar.current
        let asOf = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 10, minute: 30))!
        // 011r-4 方案五要求心率与 HRV 周期分都可用；复用同时写入两项基线和当前样本的夹具。
        let container = try makeRefreshContainer(asOf: asOf)
        let context = container.mainContext

        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL())
        coordinator.setEnabled(true)
        await coordinator.refresh(context: context, isDemo: false, now: asOf)

        XCTAssertEqual(coordinator.state.lastAssessmentStatus, .obviousDeviation)
        XCTAssertEqual(coordinator.state.tracker.episodes.count, 1)
        XCTAssertEqual(coordinator.state.engine.cards.count, 1)
        XCTAssertEqual(coordinator.currentPendingPrompt()?.id, "deviation-episode-1")
        XCTAssertEqual(coordinator.currentPendingPrompt()?.ratingContext, .deviationPrompt)
    }

    /// DEF-011-008：两条独立偏离待评相邻时，入口只解析所点事件；只完成所点的那条，
    /// 另一条保持可评；已处理事件的重复回调不再打开待评。
    func testNotificationEntryTargetsClickedEventOnlyAndDoesNotReopenProcessedCard() {
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL())
        coordinator.setEnabled(true)
        _ = coordinator.applyAssessment(
            assessment(at: base, qualifyingStart: base.addingTimeInterval(-120), sampleID: "sample-1"), at: base
        )
        // 011r-1：连续 15 分钟低分并有新采样支持才会恢复；恢复后第二次独立明显偏离才另建事件。
        for step in 1...16 {
            let time = base.addingTimeInterval(Double(step) * 60)
            _ = coordinator.applyAssessment(
                assessment(at: time, status: .similar, eligible: false,
                           sampleID: step >= 6 ? "sample-2" : "sample-1"),
                at: time
            )
        }
        XCTAssertNil(coordinator.state.tracker.activeEpisodeID)
        let later = base.addingTimeInterval(1_200)
        _ = coordinator.applyAssessment(
            assessment(at: later, qualifyingStart: later.addingTimeInterval(-120), sampleID: "sample-3"), at: later
        )
        XCTAssertEqual(coordinator.state.engine.cards.map(\.id), ["deviation-episode-1", "deviation-episode-2"])
        let firstIntentID = coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" }?.id
        let secondIntentID = coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-2" }?.id
        XCTAssertNotNil(firstIntentID)
        XCTAssertNotNil(secondIntentID)
        guard let firstIntentID, let secondIntentID else { return }
        // 当前待评默认取最新卡；点第一条通知不能因此显示第二条。
        XCTAssertEqual(coordinator.currentPendingPrompt()?.id, "deviation-episode-2")
        coordinator.handleNotificationResponse(
            identifier: "011j-live-\(firstIntentID)",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: later.addingTimeInterval(5)
        )
        XCTAssertEqual(coordinator.presentedNotificationEventID, "deviation-episode-1")
        XCTAssertEqual(coordinator.pendingPromptForPresentedNotification()?.id, "deviation-episode-1")
        XCTAssertEqual(coordinator.pendingPromptForPresentedNotification()?.ratingContext, .deviationPrompt)
        // 重复默认响应仍是同一事件，不生成重复卡。
        coordinator.handleNotificationResponse(
            identifier: "011j-live-\(firstIntentID)",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: later.addingTimeInterval(6)
        )
        XCTAssertEqual(coordinator.pendingPromptForPresentedNotification()?.id, "deviation-episode-1")
        XCTAssertEqual(coordinator.state.engine.cards.filter { $0.isOpenForCardQueue }.count, 2)
        let firstRating = UUID()
        XCTAssertTrue(coordinator.recordRating(
            eventID: "deviation-episode-1", ratingID: firstRating, at: later.addingTimeInterval(7)
        ))
        XCTAssertEqual(coordinator.state.engine.cards.first { $0.id == "deviation-episode-1" }?.status, .rated)
        XCTAssertEqual(coordinator.state.engine.cards.first { $0.id == "deviation-episode-2" }?.status, .awaitingRating)
        XCTAssertNil(coordinator.pendingPromptForPresentedNotification(), "已评分的所点事件不得再次成为待评")
        // 已处理事件的重复/延迟回调不得重新展示待评。
        coordinator.handleNotificationResponse(
            identifier: "011j-live-\(firstIntentID)",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: later.addingTimeInterval(8)
        )
        XCTAssertNil(coordinator.presentedNotificationEventID)
        XCTAssertNil(coordinator.pendingPromptForPresentedNotification())
        // 另一条待评还在；点它的通知时按该事件解析，跳过只处理该条。
        coordinator.handleNotificationResponse(
            identifier: "011j-live-\(secondIntentID)",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: later.addingTimeInterval(9)
        )
        XCTAssertEqual(coordinator.pendingPromptForPresentedNotification()?.id, "deviation-episode-2")
        XCTAssertTrue(coordinator.recordSkip(eventID: "deviation-episode-2", at: later.addingTimeInterval(10)))
        XCTAssertEqual(coordinator.state.engine.cards.first { $0.id == "deviation-episode-2" }?.status, .skipped)
        XCTAssertEqual(coordinator.state.engine.cards.first { $0.id == "deviation-episode-1" }?.status, .rated)
        XCTAssertTrue(coordinator.state.engine.cards.allSatisfy { $0.ratings.count <= 1 })
        XCTAssertNil(coordinator.currentPendingPrompt())
    }


    /// 011r-1：确认运动停止该事件待发提醒、撤销已提交的请求并清掉展示入口；
    /// 原事件编号/开始时间保留，重复确认与重启后都不重新提醒或建档。
    func testConfirmMotionRetractsPendingRequestsAndPersistsIdempotently() throws {
        let url = temporaryURL()
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        coordinator.setEnabled(true)
        _ = coordinator.applyAssessment(
            assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)), at: base
        )
        let intentIDs = coordinator.state.engine.notifications
            .filter { $0.eventID == "deviation-episode-1" }.map(\.id)
        XCTAssertFalse(intentIDs.isEmpty)
        coordinator.handleNotificationResponse(
            identifier: "011j-live-\(intentIDs[0])",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: base.addingTimeInterval(5)
        )
        XCTAssertEqual(coordinator.presentedNotificationEventID, "deviation-episode-1")

        // 模拟此前已提交给系统的 intent 记录；重启加载同一状态文件时也要清掉。
        var stored = try HealthSyncJSON.decode(StatusIntegrationState.self, from: Data(contentsOf: url))
        stored.lastSystemScheduledIntentIDs = intentIDs
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try HealthSyncJSON.encode(stored).write(to: url, options: .atomic)
        let reloaded = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)

        let confirmedAt = base.addingTimeInterval(120)
        XCTAssertTrue(reloaded.confirmMotion(eventID: "deviation-episode-1", at: confirmedAt))
        XCTAssertEqual(Set(stub.removedIdentifiers), Set(intentIDs.map { "011j-live-" + $0 }))
        XCTAssertEqual(reloaded.state.engine.cards.first?.status, .motionConfirmed)
        XCTAssertEqual(reloaded.state.engine.cards.first?.motionConfirmedAt, confirmedAt)
        XCTAssertTrue(reloaded.state.engine.cards.first?.ratings.isEmpty == true)
        XCTAssertTrue(reloaded.state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertEqual(reloaded.state.tracker.episodes.count, 1)
        XCTAssertEqual(reloaded.state.tracker.episodes.first?.startedAt, base)
        XCTAssertEqual(reloaded.state.tracker.activeEpisodeID, "deviation-episode-1")
        XCTAssertNil(reloaded.currentPendingPrompt())

        let removedCount = stub.removedIdentifiers.count
        XCTAssertFalse(reloaded.confirmMotion(eventID: "deviation-episode-1", at: confirmedAt.addingTimeInterval(30)))
        XCTAssertEqual(stub.removedIdentifiers.count, removedCount)
        XCTAssertEqual(reloaded.state.engine.cards.first?.motionConfirmedAt, confirmedAt)

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        XCTAssertEqual(reopened.state, reloaded.state)
        XCTAssertFalse(reopened.confirmMotion(eventID: "deviation-episode-1", at: confirmedAt.addingTimeInterval(60)))
        XCTAssertEqual(reopened.state.tracker.episodes.count, 1)
        XCTAssertFalse(reopened.confirmMotion(eventID: "missing", at: confirmedAt))
    }

    /// 011r-1：手动结束撤下该事件提醒并持久化，重复结束不改状态；没有活动事件时返回 false。
    func testEndActiveEpisodeRetractsPendingRequestsAndPersistsManuallyEndedState() throws {
        let url = temporaryURL()
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        coordinator.setEnabled(true)
        _ = coordinator.applyAssessment(
            assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)), at: base
        )
        let intentIDs = coordinator.state.engine.notifications
            .filter { $0.eventID == "deviation-episode-1" }.map(\.id)
        XCTAssertFalse(intentIDs.isEmpty)
        var stored = try HealthSyncJSON.decode(StatusIntegrationState.self, from: Data(contentsOf: url))
        stored.lastSystemScheduledIntentIDs = intentIDs
        try HealthSyncJSON.encode(stored).write(to: url, options: .atomic)
        let reloaded = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)

        let endedAt = base.addingTimeInterval(600)
        XCTAssertTrue(reloaded.endActiveEpisode(at: endedAt))
        XCTAssertEqual(Set(stub.removedIdentifiers), Set(intentIDs.map { "011j-live-" + $0 }))
        XCTAssertNil(reloaded.state.tracker.activeEpisodeID)
        XCTAssertEqual(reloaded.state.lastEndedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(reloaded.state.lastEndReason, .manual)
        XCTAssertEqual(reloaded.state.engine.cards.first?.status, .manuallyEnded)
        XCTAssertTrue(reloaded.state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertEqual(reloaded.state.tracker.episodes.first?.closedAt, endedAt)
        XCTAssertNil(reloaded.currentPendingPrompt())
        let after = reloaded.state
        XCTAssertFalse(reloaded.endActiveEpisode(at: endedAt.addingTimeInterval(30)))
        XCTAssertEqual(reloaded.state, after)

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        XCTAssertEqual(reopened.state, after)
        XCTAssertFalse(reopened.endActiveEpisode(at: endedAt.addingTimeInterval(60)))
    }

    // MARK: - T-011-25 提醒链独立可观察

    /// 授权时：到期偏离 intent 真正被系统 add 接受后才记入已提交；评估时点与输入截止（asOf）分开记录。
    func testAuthorizedRefreshRecordsIntentOnlyAfterSystemAddSucceeds() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)

        XCTAssertEqual(outcome, .evaluated)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .evaluated)
        XCTAssertNil(coordinator.lastError)
        XCTAssertEqual(coordinator.state.engine.cards.count, 1)
        XCTAssertEqual(coordinator.state.lastAssessmentStatus, .obviousDeviation)
        let scheduledIDs = coordinator.state.lastSystemScheduledIntentIDs
        XCTAssertFalse(scheduledIDs.isEmpty, "授权时到期 intent 应已提交系统")
        // 011q-15：不再提交每日定时自评提醒；待发请求只有偏离提醒的 live 前缀标识。
        let livePendingKeys = Set(stub.pending.keys.filter { $0.hasPrefix(LiveStatusIntegrationCoordinator.notificationRequestPrefix) })
        XCTAssertEqual(livePendingKeys, Set(scheduledIDs.map { LiveStatusIntegrationCoordinator.notificationRequestPrefix + $0 }))
        XCTAssertFalse(scheduledIDs.isEmpty)
        XCTAssertEqual(coordinator.lastSubmittedCount, scheduledIDs.count)
        XCTAssertEqual(coordinator.lastSubmitFailedCount, 0)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 0)
        XCTAssertFalse(coordinator.hasPendingSubmissions)
        XCTAssertTrue(coordinator.deliveryUnknown, "系统接受请求不等于送达")
        XCTAssertEqual(coordinator.lastAssessmentAt, asOf)
        XCTAssertEqual(coordinator.lastAssessmentEvidenceAt, asOf)
        XCTAssertFalse((coordinator.lastAssessmentPolicyVersion ?? "").isEmpty)
        XCTAssertEqual(coordinator.lastEvaluationStatus, .obviousDeviation)
        XCTAssertEqual(coordinator.lastEvaluationEventID, "deviation-episode-1")
        XCTAssertNil(coordinator.lastSuppressionReason)
        XCTAssertEqual(coordinator.lastSuppressionCount, 0)
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("偏离提醒系统提交成功 \(scheduledIDs.count) 条"), coordinator.lastRefreshSummary)
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("新持续偏离事件 deviation-episode-1"))
        XCTAssertFalse(coordinator.lastRefreshSummary.contains("已抑制"))
    }

    /// 无权限：先把到期提醒记为 authorizationDenied 抑制，不生成/提交 intent；摘要包含已抑制条数。
    func testDeniedAuthorizationSuppressesDueIntentAndSummaryCountsSuppression() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        stub.status = .denied
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)

        XCTAssertEqual(outcome, .evaluated)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .evaluated)
        XCTAssertNil(coordinator.lastError)
        XCTAssertEqual(coordinator.notificationAuthorizationStatus, .denied)
        XCTAssertEqual(coordinator.state.tracker.episodes.count, 1)
        XCTAssertEqual(coordinator.state.lastAssessmentStatus, .obviousDeviation)
        let suppressions = coordinator.state.engine.suppressions.filter { $0.eventID == "deviation-episode-1" }
        XCTAssertEqual(suppressions.map(\.reason), [.authorizationDenied])
        XCTAssertTrue(coordinator.state.engine.notifications.filter { $0.eventID == "deviation-episode-1" }.isEmpty, "无权限不得留下已发送通知记录")
        XCTAssertTrue(coordinator.state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertTrue(stub.pending.isEmpty)
        XCTAssertTrue(stub.addAttemptIdentifiers.isEmpty)
        XCTAssertEqual(coordinator.lastSubmittedCount, 0)
        XCTAssertEqual(coordinator.lastSubmitFailedCount, 0)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 0)
        XCTAssertEqual(coordinator.lastSuppressionReason, .authorizationDenied)
        XCTAssertEqual(coordinator.lastSuppressionCount, 1)
        XCTAssertEqual(coordinator.lastEvaluationStatus, .obviousDeviation)
        XCTAssertEqual(coordinator.lastEvaluationEventID, "deviation-episode-1")
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("新持续偏离事件 deviation-episode-1"), coordinator.lastRefreshSummary)
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("已抑制 1 条到期提醒（通知权限未允许）"), coordinator.lastRefreshSummary)
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("未向系统提交（通知权限未允许）"), coordinator.lastRefreshSummary)
        XCTAssertFalse(coordinator.lastRefreshSummary.contains("系统提交成功"))
        XCTAssertFalse(coordinator.lastRefreshSummary.contains("没有新事件或到期通知"))
        XCTAssertTrue(coordinator.deliveryUnknown)
    }

    /// add 抛错：不得写已提交；失败与待重试可见；重试实际成功后才清除 lastError 并记入已提交。
    func testSubmitFailureIsReportedNotCountedAndRetryClearsFailure() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        stub.failingPrefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .failed)
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let liveAttempts = stub.addAttemptIdentifiers.filter { $0.hasPrefix(prefix) }
        XCTAssertEqual(liveAttempts.count, 1)
        XCTAssertTrue(coordinator.state.lastSystemScheduledIntentIDs.isEmpty, "add 失败不得记入已提交")
        XCTAssertTrue(stub.pending.keys.filter { $0.hasPrefix(prefix) }.isEmpty)
        // 011q-15：定时自评已暂停，失败后不得由另一条定时提醒留在系统里。
        XCTAssertNil(coordinator.state.scheduledSelfRating)
        XCTAssertTrue(stub.pending.keys.allSatisfy { $0.hasPrefix(prefix) })
        XCTAssertEqual(coordinator.lastSubmittedCount, 0)
        XCTAssertEqual(coordinator.lastSubmitFailedCount, 1)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 1)
        XCTAssertTrue(coordinator.hasPendingSubmissions)
        XCTAssertEqual(coordinator.lastError?.contains("系统通知提交失败"), true, coordinator.lastError ?? "")
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("偏离提醒系统提交成功 0 条，失败 1 条，待重试 1 条"), coordinator.lastRefreshSummary)
        XCTAssertFalse(coordinator.lastRefreshSummary.contains("偏离提醒系统提交成功 1 条"))
        XCTAssertTrue(coordinator.deliveryUnknown)
        let failedIdentifier = liveAttempts[0]
        let failedIntentID = String(failedIdentifier.dropFirst(prefix.count))
        XCTAssertEqual(coordinator.state.engine.notifications.filter { $0.eventID == "deviation-episode-1" }.map(\.id), [failedIntentID])

        // 系统仍失败时再次刷新：失败保留，不虚报成功。
        let stillFailing = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf.addingTimeInterval(1))
        XCTAssertEqual(stillFailing, .failed)
        XCTAssertEqual(coordinator.lastSubmittedCount, 0)
        XCTAssertEqual(coordinator.lastSubmitFailedCount, 1)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 1)
        XCTAssertEqual(coordinator.lastError?.contains("系统通知提交失败"), true, coordinator.lastError ?? "")
        XCTAssertTrue(coordinator.state.lastSystemScheduledIntentIDs.isEmpty)

        // 系统恢复后重试成功：同一 intent 只提交一次，清除失败与待重试，记入已提交。
        stub.failingPrefix = nil
        let retryOutcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf.addingTimeInterval(2))
        XCTAssertEqual(retryOutcome, .evaluated)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .evaluated)
        XCTAssertEqual(coordinator.lastSubmittedCount, 1)
        XCTAssertEqual(coordinator.lastSubmitFailedCount, 0)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 0)
        XCTAssertFalse(coordinator.hasPendingSubmissions)
        XCTAssertNil(coordinator.lastError)
        XCTAssertEqual(coordinator.state.lastSystemScheduledIntentIDs, [failedIntentID])
        XCTAssertEqual(Set(stub.pending.keys.filter { $0.hasPrefix(prefix) }), [failedIdentifier])
        XCTAssertEqual(stub.addAttemptIdentifiers.filter { $0.hasPrefix(prefix) }.count, 3)
        XCTAssertTrue(coordinator.lastRefreshSummary.contains("偏离提醒系统提交成功 1 条"), coordinator.lastRefreshSummary)
        XCTAssertFalse(coordinator.lastRefreshSummary.contains("失败"))
    }

    /// 第一次 refresh 挂起在系统 add 时再次进入：返回 skippedBusy，不改状态/摘要、不重复 add；放行后正常完成。
    func testBusyRefreshReturnsSkippedBusyWithoutChangingState() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        let gate = IntegrationTestGate()
        stub.beforeAdd = { await gate.wait() }
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)
        let context = container.mainContext

        let running = Task { @MainActor in
            await coordinator.refresh(context: context, isDemo: false, now: asOf)
        }
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let deadline = Date().addingTimeInterval(15)
        while stub.addAttemptIdentifiers.filter({ $0.hasPrefix(prefix) }).isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let attemptsWhileBusy = stub.addAttemptIdentifiers.filter { $0.hasPrefix(prefix) }
        XCTAssertEqual(attemptsWhileBusy.count, 1, "第一次 refresh 应已走到偏离提醒的系统 add")
        XCTAssertTrue(coordinator.isRefreshing)
        let stateDuringAdd = coordinator.state
        let summaryDuringAdd = coordinator.lastRefreshSummary

        let secondOutcome = await coordinator.refresh(context: context, isDemo: false, now: asOf)
        XCTAssertEqual(secondOutcome, .skippedBusy)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .skippedBusy)
        XCTAssertEqual(coordinator.state, stateDuringAdd)
        XCTAssertEqual(coordinator.lastRefreshSummary, summaryDuringAdd)
        XCTAssertEqual(stub.addAttemptIdentifiers.filter { $0.hasPrefix(prefix) }.count, 1, "忙时重入不得再调用系统 add")

        gate.open()
        let firstOutcome = await running.value
        XCTAssertEqual(firstOutcome, .evaluated)
        XCTAssertEqual(coordinator.lastRefreshOutcome, .evaluated)
        XCTAssertEqual(coordinator.state.engine.cards.count, 1)
        XCTAssertEqual(coordinator.lastSubmittedCount, 1)
        XCTAssertEqual(coordinator.lastSubmitFailedCount, 0)
        XCTAssertEqual(coordinator.lastEvaluationEventID, "deviation-episode-1")
        XCTAssertFalse(coordinator.isRefreshing)
    }

    // MARK: - 011q-10 夜间增量触发：排队合并、来源对账与取消不续跑

    func testRefreshOrQueueCoalescesBusyCallersIntoOneLatestTriggeredRerun() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        let gate = IntegrationTestGate()
        stub.beforeAdd = { await gate.wait() }
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)
        let context = container.mainContext
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix

        let first = Task { @MainActor in
            await coordinator.refreshOrQueue(context: context, isDemo: false, now: asOf, trigger: .foregroundCollection)
        }
        let deadline = Date().addingTimeInterval(15)
        while stub.addAttemptIdentifiers.filter({ $0.hasPrefix(prefix) }).isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coordinator.isRefreshing)
        let early = Task { @MainActor in
            await coordinator.refreshOrQueue(context: context, isDemo: false, now: asOf.addingTimeInterval(1), trigger: .watchImport)
        }
        try await Task.sleep(for: .milliseconds(40))
        let latest = Task { @MainActor in
            await coordinator.refreshOrQueue(context: context, isDemo: false, now: asOf.addingTimeInterval(2), trigger: .backgroundRefresh)
        }
        try await Task.sleep(for: .milliseconds(40))

        gate.open()
        let firstOutcome = await first.value
        let earlyOutcome = await early.value
        let latestOutcome = await latest.value

        XCTAssertEqual(firstOutcome, .evaluated)
        XCTAssertEqual(earlyOutcome, latestOutcome, "忙时多个调用共享同一补跑结果")
        XCTAssertEqual(latestOutcome, .evaluated)
        XCTAssertEqual(coordinator.lastAttemptTrigger, .backgroundRefresh, "补跑使用完成前最新的有效触发")
        XCTAssertEqual(coordinator.lastAttemptAt, asOf.addingTimeInterval(2))
        XCTAssertEqual(coordinator.lastAttemptOutcome, .evaluated)
        XCTAssertEqual(coordinator.lastSkippedReason, nil)
        XCTAssertEqual(stub.addAttemptIdentifiers.filter { $0.hasPrefix(prefix) }.count, 1, "补跑不再次提交同一条偏离提醒")
        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(entries.map(\.outcome), [.completed, .completed])
        XCTAssertEqual(entries.map(\.trigger), ["foregroundCollection", "backgroundRefresh"])
        XCTAssertEqual(entries.compactMap(\.attemptID).count, 2, "每次真实评估各有非空尝试标识")
        XCTAssertEqual(Set(entries.compactMap(\.attemptID)).count, 2)
        XCTAssertTrue(entries.allSatisfy { $0.isChartableRealtimePoint })
    }

    func testCancelledRefreshDoesNotDrainQueuedTriggers() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        let gate = IntegrationTestGate()
        stub.beforeAdd = { await gate.wait() }
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)
        let context = container.mainContext
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix

        let first = Task { @MainActor in
            await coordinator.refreshOrQueue(context: context, isDemo: false, now: asOf, trigger: .foregroundCollection)
        }
        let deadline = Date().addingTimeInterval(15)
        while stub.addAttemptIdentifiers.filter({ $0.hasPrefix(prefix) }).isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coordinator.isRefreshing)
        let queued = Task { @MainActor in
            await coordinator.refreshOrQueue(context: context, isDemo: false, now: asOf.addingTimeInterval(1), trigger: .backgroundRefresh)
        }
        try await Task.sleep(for: .milliseconds(40))
        first.cancel()
        gate.open()

        let firstOutcome = await first.value
        let queuedOutcome = await queued.value
        XCTAssertEqual(firstOutcome, .failed)
        XCTAssertEqual(queuedOutcome, .failed, "首轮取消后等待者不得被静默丢下或自动再跑")
        XCTAssertEqual(coordinator.lastRefreshOutcome, .failed)
        XCTAssertEqual(coordinator.lastSkippedReason, "cancelled")
        XCTAssertEqual(coordinator.lastAttemptTrigger, .foregroundCollection)
        XCTAssertEqual(coordinator.lastAttemptAt, asOf)
        XCTAssertEqual(coordinator.lastAttemptOutcome, .failed)
        XCTAssertEqual(stub.addAttemptIdentifiers.filter { $0.hasPrefix(prefix) }.count, 1)
        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(entries.count, 1, "取消后未运行排队补跑，只有取消记录")
        XCTAssertEqual(entries.first?.outcome, .cancelled)
        XCTAssertEqual(entries.first?.trigger, "foregroundCollection")
        XCTAssertNotNil(entries.first?.attemptID)
        XCTAssertFalse(entries.first?.isChartableRealtimePoint ?? true)
    }

    // MARK: - 011q-11 原提醒/催评分离与完成后的清理

    /// 17:10 首提醒生成 intent，下一次调度是 17:40 催评；17:11 作答不得把 17:40 当成原提醒。
    func testPendingPromptUsesGeneratedReminderNotNextRetryAndRatingRetractsEventRequest() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var engine = NotificationCardEngine()
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-trace", startedAt: t0, at: t0))
        let intents = engine.advance(to: t0)
        XCTAssertEqual(intents.count, 1)
        let first = intents[0]
        let scheduledRetry = try XCTUnwrap(engine.cards[0].nextNotificationAt)
        XCTAssertGreaterThan(scheduledRetry, t0)
        XCTAssertNotEqual(scheduledRetry, first.scheduledAt)
        var state = StatusIntegrationState(enabled: true)
        state.engine = engine
        state.lastSystemScheduledIntentIDs = [first.id]
        let url = temporaryURL()
        try seedState(state, at: url)
        let stub = MotionNotificationCenterStub()
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let requestID = prefix + first.id
        stub.pending[requestID] = UNNotificationRequest(identifier: requestID, content: UNMutableNotificationContent(), trigger: nil)
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)

        let beforeAnswer = try XCTUnwrap(coordinator.currentPendingPrompt())
        XCTAssertEqual(beforeAnswer.id, "evt-trace")
        XCTAssertEqual(beforeAnswer.dueAt, first.scheduledAt)
        XCTAssertEqual(beforeAnswer.dueAt, t0)
        XCTAssertNotEqual(beforeAnswer.dueAt, scheduledRetry)
        XCTAssertEqual(beforeAnswer.intentID, first.id)

        let answerAt = t0.addingTimeInterval(60)
        coordinator.handleNotificationResponse(
            identifier: requestID,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: answerAt
        )
        let presented = try XCTUnwrap(coordinator.pendingPromptForPresentedNotification())
        XCTAssertEqual(presented.dueAt, first.scheduledAt, "点开旧提醒后仍显示所点那条的原定时间")
        XCTAssertEqual(presented.intentID, first.id)
        XCTAssertEqual(coordinator.state.presentedNotificationIntentID, first.id)
        XCTAssertEqual(coordinator.state.presentedNotificationReminderAt, first.scheduledAt)

        XCTAssertTrue(coordinator.recordRating(eventID: "evt-trace", ratingID: UUID(), at: answerAt))
        XCTAssertNil(coordinator.currentPendingPrompt())
        XCTAssertTrue(coordinator.state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertTrue(stub.pending.isEmpty, "完成该事件后立即撤销它已排的系统请求")
        XCTAssertTrue(stub.removedIdentifiers.contains(requestID))
        XCTAssertNil(coordinator.state.presentedNotificationIntentID)
        XCTAssertNil(coordinator.state.presentedNotificationReminderAt)
        XCTAssertNil(coordinator.presentedNotificationEventID)
        XCTAssertEqual(coordinator.state.engine.cards[0].status, .rated)
        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        XCTAssertNil(reopened.currentPendingPrompt())
        XCTAssertTrue(reopened.state.lastSystemScheduledIntentIDs.isEmpty)
    }

    /// 后来已生成 17:40 催评，点 17:10 旧通知也必须对应旧 intent；重新打开 App 后仍保持所点关联。
    func testClickingOlderNotificationStaysBoundToClickedIntentAfterRetryGenerated() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var engine = NotificationCardEngine()
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-old-click", startedAt: t0, at: t0))
        let first = try XCTUnwrap(engine.advance(to: t0).first)
        let retryScheduledAt = try XCTUnwrap(engine.cards[0].nextNotificationAt)
        let retries = engine.advance(to: retryScheduledAt)
        let retry = try XCTUnwrap(retries.last)
        XCTAssertNotEqual(retry.id, first.id)
        XCTAssertEqual(retry.scheduledAt, retryScheduledAt)
        var state = StatusIntegrationState(enabled: true)
        state.engine = engine
        state.lastSystemScheduledIntentIDs = engine.notifications.map(\.id)
        let url = temporaryURL()
        try seedState(state, at: url)
        let stub = MotionNotificationCenterStub()
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        for id in [first.id, retry.id] {
            let requestID = prefix + id
            stub.pending[requestID] = UNNotificationRequest(identifier: requestID, content: UNMutableNotificationContent(), trigger: nil)
        }
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)

        let clickAt = retryScheduledAt.addingTimeInterval(360)
        coordinator.handleNotificationResponse(
            identifier: prefix + first.id,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: clickAt
        )
        let presented = try XCTUnwrap(coordinator.pendingPromptForPresentedNotification())
        XCTAssertEqual(presented.dueAt, t0, "不得串到后来生成的 17:40 催评")
        XCTAssertEqual(presented.intentID, first.id)
        XCTAssertEqual(presented.message, first.promptText)
        XCTAssertEqual(coordinator.state.presentedNotificationIntentID, first.id)
        XCTAssertEqual(coordinator.state.presentedNotificationReminderAt, t0)
        XCTAssertEqual(coordinator.state.lastResponseIntentID, first.id)

        // 重新加载仍保留所点的具体 intent 与原定时间（内存展示事件虽不持久，但关联字段已持久化）。
        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        XCTAssertNil(reopened.presentedNotificationEventID)
        let afterReopen = try XCTUnwrap(reopened.currentPendingPrompt())
        XCTAssertEqual(afterReopen.id, "evt-old-click")
        XCTAssertEqual(afterReopen.dueAt, t0)
        XCTAssertEqual(afterReopen.intentID, first.id)

        XCTAssertTrue(reopened.recordRating(eventID: "evt-old-click", ratingID: UUID(), at: clickAt.addingTimeInterval(10)))
        XCTAssertTrue(stub.pending.isEmpty, "该事件全部未到期系统请求（含失败后未到的 retry）一并撤销")
        XCTAssertTrue(reopened.state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertNil(reopened.state.presentedNotificationIntentID)
    }

    /// 尚未生成任何 NotificationIntent 时原提醒未知：dueAt/intentID 为 nil，不拿 nextNotificationAt 或 now 填充。
    func testPendingPromptWithoutGeneratedIntentKeepsOriginalReminderUnknown() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var engine = NotificationCardEngine()
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-no-intent", startedAt: t0, at: t0))
        XCTAssertTrue(engine.notifications.isEmpty)
        let planned = try XCTUnwrap(engine.cards[0].nextNotificationAt)
        var state = StatusIntegrationState(enabled: true)
        state.engine = engine
        let url = temporaryURL()
        try seedState(state, at: url)
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: MotionNotificationCenterStub())

        let prompt = try XCTUnwrap(coordinator.currentPendingPrompt())
        XCTAssertEqual(prompt.id, "evt-no-intent")
        XCTAssertNil(prompt.dueAt)
        XCTAssertNil(prompt.intentID)
        XCTAssertNotEqual(prompt.dueAt, planned)
        XCTAssertEqual(prompt.ratingContext, .deviationPrompt)
        XCTAssertFalse(prompt.message.isEmpty)
    }

    /// 提交失败留在 pendingFailedIntents 的 intent，在用户完成事件后必须清除，不再重试/残留错误。
    func testAcceptingRatingAfterFailedSubmissionClearsPendingFailedIntents() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        stub.failingPrefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        coordinator.setEnabled(true)
        let failed = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(coordinator.pendingSubmissionCount, 1)
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })
        let requestID = LiveStatusIntegrationCoordinator.notificationRequestPrefix + intent.id

        XCTAssertTrue(coordinator.recordRating(eventID: "deviation-episode-1", ratingID: UUID(), at: asOf.addingTimeInterval(1)))
        XCTAssertEqual(coordinator.pendingSubmissionCount, 0)
        XCTAssertFalse(coordinator.hasPendingSubmissions)
        XCTAssertNil(coordinator.lastSubmissionError)
        XCTAssertNil(coordinator.lastError)
        XCTAssertTrue(coordinator.state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertTrue(stub.removedIdentifiers.contains(requestID))
        XCTAssertNil(coordinator.currentPendingPrompt())
    }

    /// 已评分事件的迟到通知只能记打开历史；不能占用下一条新待评卡的原提醒关联。
    func testClickingLateClosedEventKeepsNextPendingCardsOriginalReminder() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var engine = NotificationCardEngine()
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-late-a", startedAt: t0, at: t0))
        let first = try XCTUnwrap(engine.advance(to: t0).first)
        XCTAssertTrue(engine.recordRating(eventID: "evt-late-a", ratingID: UUID(), at: t0.addingTimeInterval(60)))
        let bStart = t0.addingTimeInterval(1800)
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-late-b", startedAt: bStart, at: bStart))
        let bIntent = try XCTUnwrap(engine.advance(to: bStart).last)
        XCTAssertEqual(bIntent.eventID, "evt-late-b")
        XCTAssertEqual(bIntent.scheduledAt, bStart)
        let retry = try XCTUnwrap(engine.cards.first(where: { $0.id == "evt-late-b" })?.nextNotificationAt)
        XCTAssertGreaterThan(retry, bStart)

        var state = StatusIntegrationState(enabled: true)
        state.engine = engine
        state.lastSystemScheduledIntentIDs = engine.notifications.map(\.id)
        let url = temporaryURL()
        try seedState(state, at: url)
        let stub = MotionNotificationCenterStub()
        let prefix = LiveStatusIntegrationCoordinator.notificationRequestPrefix
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        let before = try XCTUnwrap(coordinator.currentPendingPrompt())
        XCTAssertEqual(before.id, "evt-late-b")
        XCTAssertEqual(before.dueAt, bStart)
        XCTAssertEqual(before.intentID, bIntent.id)

        coordinator.handleNotificationResponse(
            identifier: prefix + first.id,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: bStart.addingTimeInterval(60)
        )
        XCTAssertNil(coordinator.presentedNotificationEventID)
        XCTAssertNil(coordinator.pendingPromptForPresentedNotification())
        XCTAssertNil(coordinator.state.presentedNotificationIntentID)
        XCTAssertNil(coordinator.state.presentedNotificationReminderAt)
        XCTAssertEqual(coordinator.state.lastResponseIntentID, first.id, "仍记录用户实际点开的是旧 A 通知")
        XCTAssertEqual(coordinator.state.engine.cards.first(where: { $0.id == "evt-late-a" })?.status, .rated)
        XCTAssertEqual(coordinator.state.engine.cards.first(where: { $0.id == "evt-late-b" })?.status, .awaitingRating)

        let after = try XCTUnwrap(coordinator.currentPendingPrompt())
        XCTAssertEqual(after.id, "evt-late-b")
        XCTAssertEqual(after.dueAt, bStart, "不得把 B 的原提醒变成未知或下一次催评")
        XCTAssertEqual(after.intentID, bIntent.id)
        XCTAssertEqual(after.message, bIntent.promptText)
        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        let persisted = try XCTUnwrap(reopened.currentPendingPrompt())
        XCTAssertEqual(persisted.id, "evt-late-b")
        XCTAssertEqual(persisted.dueAt, bStart)
        XCTAssertEqual(persisted.intentID, bIntent.id)
    }

    /// 已持久化的旧坏状态（已关闭 A 的 intent 残留）不能吞掉 B 的原提醒；新一次迟到点击会清掉残留。
    func testPersistedStaleClickedIntentForClosedEventFallsBackToCurrentCardsLatestReminder() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var engine = NotificationCardEngine()
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-stale-a", startedAt: t0, at: t0))
        let aIntent = try XCTUnwrap(engine.advance(to: t0).first)
        XCTAssertTrue(engine.recordRating(eventID: "evt-stale-a", ratingID: UUID(), at: t0.addingTimeInterval(60)))
        let bStart = t0.addingTimeInterval(1800)
        XCTAssertTrue(engine.registerDeviationEvent(id: "evt-stale-b", startedAt: bStart, at: bStart))
        let bIntent = try XCTUnwrap(engine.advance(to: bStart).last)
        XCTAssertEqual(bIntent.eventID, "evt-stale-b")

        var state = StatusIntegrationState(enabled: true)
        state.engine = engine
        state.lastSystemScheduledIntentIDs = engine.notifications.map(\.id)
        state.presentedNotificationIntentID = aIntent.id
        state.presentedNotificationReminderAt = aIntent.scheduledAt
        let url = temporaryURL()
        try seedState(state, at: url)
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: MotionNotificationCenterStub())
        let before = try XCTUnwrap(coordinator.currentPendingPrompt())
        XCTAssertEqual(before.id, "evt-stale-b")
        XCTAssertEqual(before.dueAt, bIntent.scheduledAt)
        XCTAssertEqual(before.intentID, bIntent.id)

        coordinator.handleNotificationResponse(
            identifier: LiveStatusIntegrationCoordinator.notificationRequestPrefix + aIntent.id,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: bStart.addingTimeInterval(30)
        )
        XCTAssertNil(coordinator.state.presentedNotificationIntentID)
        XCTAssertNil(coordinator.state.presentedNotificationReminderAt)
        let after = try XCTUnwrap(coordinator.currentPendingPrompt())
        XCTAssertEqual(after.id, "evt-stale-b")
        XCTAssertEqual(after.dueAt, bStart)
        XCTAssertEqual(after.intentID, bIntent.id)
        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: MotionNotificationCenterStub())
        let persisted = try XCTUnwrap(reopened.currentPendingPrompt())
        XCTAssertEqual(persisted.id, "evt-stale-b")
        XCTAssertEqual(persisted.dueAt, bStart)
        XCTAssertEqual(persisted.intentID, bIntent.id)
    }

    // MARK: - DEF-011-001 双端提醒路由、回传与提交时间解析

    func testReachableWatchGetsOnlyItsRoundAndRemoteRatingEndsTheLocalPrompt() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let url = temporaryURL()
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        var sent: [DeviceNotificationSyncMessage] = []
        var persisted: [DeviceRatingSubmission] = []
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: true, watchReachable: true)
        }
        coordinator.watchMessageSender = { sent.append($0) }
        coordinator.remoteRatingPersister = { persisted.append($0) }
        coordinator.setEnabled(true)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)

        XCTAssertEqual(outcome, .evaluated)
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })
        XCTAssertEqual(coordinator.state.engine.cards.first?.status, .awaitingRating)
        XCTAssertEqual(coordinator.lastSubmittedCount, 0)
        XCTAssertEqual(coordinator.lastWatchSubmittedCount, 1)
        XCTAssertTrue(stub.addAttemptIdentifiers.isEmpty, "手机锁屏且手表可通信时不应同时发手机系统通知")
        XCTAssertTrue(stub.pending.isEmpty)
        XCTAssertEqual(sent.filter { $0.kind == .prompt }.map(\.intent?.id), [intent.id])
        XCTAssertEqual(coordinator.state.deviceRoundLedger.deliveries.map(\.device), [.watch])
        XCTAssertEqual(coordinator.state.deviceRoundLedger.deliveries.map(\.roundID), [intent.id])

        let watchRatingID = UUID()
        let submittedAt = asOf.addingTimeInterval(120)
        let rating = DeviceNotificationSyncMessage(
            sender: .watch, sentAt: submittedAt.addingTimeInterval(1), kind: .rating,
            eventID: "deviation-episode-1", roundID: intent.id, ratingID: watchRatingID,
            ratingLevel: .moderate, submittedAt: submittedAt
        )
        XCTAssertTrue(coordinator.receiveDeviceNotification(rating, at: submittedAt.addingTimeInterval(2)))
        XCTAssertEqual(coordinator.state.engine.cards.first?.status, .rated)
        XCTAssertNil(coordinator.currentPendingPrompt(), "对端完成结果结束本端待评")
        XCTAssertEqual(coordinator.state.engine.cards.first?.ratings.map(\.ratingID), [watchRatingID])
        XCTAssertEqual(coordinator.state.deviceRoundLedger.submissions.map(\.ratingID), [watchRatingID])
        XCTAssertEqual(coordinator.state.deviceRoundLedger.submissions.map(\.device), [.watch])
        XCTAssertEqual(persisted.map(\.ratingID), [watchRatingID])
        XCTAssertTrue(coordinator.state.deviceRoundLedger.isRoundClosed(intent.id))
        XCTAssertFalse(coordinator.receiveDeviceNotification(rating, at: submittedAt.addingTimeInterval(3)), "同 ratingID 重复回传不新增")
        XCTAssertEqual(coordinator.state.deviceRoundLedger.submissions.count, 1)
        XCTAssertEqual(persisted.count, 1)

        // 重启后账本、卡片终态和评分仍在，再刷新也不补发这一轮。
        let restarted = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        restarted.deviceAvailabilityProvider = coordinator.deviceAvailabilityProvider
        var restartedMessages: [DeviceNotificationSyncMessage] = []
        restarted.watchMessageSender = { restartedMessages.append($0) }
        XCTAssertEqual(restarted.state.engine.cards.first?.status, .rated)
        XCTAssertNil(restarted.currentPendingPrompt())
        _ = await restarted.refresh(context: container.mainContext, isDemo: false, now: submittedAt.addingTimeInterval(60))
        XCTAssertFalse(restartedMessages.contains { $0.kind == .prompt && $0.intent?.id == intent.id })
        XCTAssertTrue(stub.addAttemptIdentifiers.isEmpty)
    }

    func testPhoneForegroundUsesInAppCardWithoutSystemOrWatchPrompt() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        var sent: [DeviceNotificationSyncMessage] = []
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: true, watchAvailable: true, watchReachable: true)
        }
        coordinator.watchMessageSender = { sent.append($0) }
        coordinator.setEnabled(true)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)

        XCTAssertEqual(outcome, .evaluated)
        XCTAssertTrue(stub.addAttemptIdentifiers.isEmpty)
        XCTAssertEqual(coordinator.lastSubmittedCount, 0)
        XCTAssertEqual(coordinator.lastWatchSubmittedCount, 0)
        XCTAssertTrue(sent.filter { $0.kind == .prompt }.isEmpty, "应用前台以卡片呈现，不另推手表系统提醒")
        XCTAssertEqual(coordinator.state.deviceRoundLedger.deliveries.map(\.device), [.phone])
        XCTAssertNotNil(coordinator.currentPendingPrompt())
    }

    func testDisconnectedPhonesAndWatchBothSendOnceAndRemoteCompletionCancelsPhonePending() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: stub)
        var sent: [DeviceNotificationSyncMessage] = []
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: true, watchReachable: false)
        }
        coordinator.watchMessageSender = { sent.append($0) }
        coordinator.setEnabled(true)

        let outcome = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)

        XCTAssertEqual(outcome, .evaluated)
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })
        XCTAssertEqual(coordinator.lastSubmittedCount, 1)
        XCTAssertEqual(coordinator.lastWatchSubmittedCount, 1)
        XCTAssertEqual(Set(sent.filter { $0.kind == .prompt }.compactMap(\.intent?.id)), [intent.id])
        XCTAssertEqual(Set(coordinator.state.deviceRoundLedger.deliveries.map(\.device)), [.phone, .watch])
        XCTAssertEqual(stub.pending.keys.filter { $0.hasPrefix(LiveStatusIntegrationCoordinator.notificationRequestPrefix) }.count, 1)

        let rating = DeviceNotificationSyncMessage(
            sender: .watch, sentAt: asOf.addingTimeInterval(121), kind: .rating,
            eventID: "deviation-episode-1", roundID: intent.id, ratingID: UUID(),
            ratingLevel: .moderate, submittedAt: asOf.addingTimeInterval(120)
        )
        XCTAssertTrue(coordinator.receiveDeviceNotification(rating, at: asOf.addingTimeInterval(122)))
        XCTAssertNil(coordinator.currentPendingPrompt())
        XCTAssertTrue(stub.pending.keys.filter { $0.hasPrefix(LiveStatusIntegrationCoordinator.notificationRequestPrefix) }.isEmpty, "对端完成后取消本端后续提醒")
    }

    func testLateSubmittedWatchRatingWinsEvenWhenItArrivesBeforeTheEarlierPhoneRating() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: MotionNotificationCenterStub())
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: true, watchReachable: false)
        }
        coordinator.watchMessageSender = { _ in }
        coordinator.setEnabled(true)
        _ = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })

        let watchID = UUID()
        let watchAt = asOf.addingTimeInterval(100)
        let watchRating = DeviceNotificationSyncMessage(
            sender: .watch, sentAt: watchAt.addingTimeInterval(1), kind: .rating,
            eventID: "deviation-episode-1", roundID: intent.id, ratingID: watchID,
            ratingLevel: .mild, submittedAt: watchAt
        )
        XCTAssertTrue(coordinator.receiveDeviceNotification(watchRating, at: watchAt.addingTimeInterval(2)))
        XCTAssertTrue(coordinator.recordRating(
            eventID: "deviation-episode-1", ratingID: UUID(), at: watchAt.addingTimeInterval(-30),
            ratingLevel: .high, roundID: intent.id
        ))

        let resolution = coordinator.state.deviceRoundLedger.resolution(eventID: "deviation-episode-1", roundID: intent.id)
        XCTAssertEqual(resolution.submissions.count, 2, "两份原始记录都保留")
        XCTAssertEqual(resolution.submissions.first { $0.device == .watch }?.ratingLevel, .mild)
        XCTAssertEqual(resolution.submissions.first { $0.device == .phone }?.ratingLevel, .high)
        XCTAssertEqual(resolution.effectiveRatingID, watchID, "按实际提交时间，不按到达顺序")
        XCTAssertEqual(resolution.effectiveRatingLevel, .mild)
        XCTAssertTrue(resolution.conflict)
        XCTAssertEqual(resolution.outcome, .resolved)
    }

    func testSameInstantDifferentRatingsRemainPendingAndNeitherIsCounted() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: MotionNotificationCenterStub())
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: true, watchReachable: false)
        }
        coordinator.watchMessageSender = { _ in }
        coordinator.setEnabled(true)
        _ = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })

        let watchID = UUID()
        let phoneID = UUID()
        let sameInstant = asOf.addingTimeInterval(150)
        let watchRating = DeviceNotificationSyncMessage(
            sender: .watch, sentAt: sameInstant.addingTimeInterval(1), kind: .rating,
            eventID: "deviation-episode-1", roundID: intent.id, ratingID: watchID,
            ratingLevel: .moderate, submittedAt: sameInstant
        )
        XCTAssertTrue(coordinator.receiveDeviceNotification(watchRating, at: sameInstant.addingTimeInterval(2)))
        XCTAssertTrue(coordinator.recordRating(
            eventID: "deviation-episode-1", ratingID: phoneID, at: sameInstant,
            ratingLevel: .high, roundID: intent.id
        ))

        let resolution = coordinator.state.deviceRoundLedger.resolution(eventID: "deviation-episode-1", roundID: intent.id)
        XCTAssertEqual(resolution.outcome, .pendingProductDecision)
        XCTAssertTrue(resolution.conflict)
        XCTAssertNil(resolution.effectiveRatingID)
        XCTAssertEqual(Set(resolution.submissions.map(\.ratingID)), [watchID, phoneID])
        XCTAssertFalse(resolution.countsTowardStatistics)
        let watchRecord = SubjectiveRatingRecord(id: watchID, createdAt: sameInstant, occurredAt: sameInstant, psychologicalStress: .moderate, context: .deviationPrompt, source: .watch, promptEventID: "deviation-episode-1", promptIntentID: intent.id)
        let phoneRecord = SubjectiveRatingRecord(id: phoneID, createdAt: sameInstant, occurredAt: sameInstant, psychologicalStress: .high, context: .deviationPrompt, source: .phone, promptEventID: "deviation-episode-1", promptIntentID: intent.id)
        let selection = coordinator.state.deviceRoundLedger.ratingSelection(from: [watchRecord, phoneRecord])
        XCTAssertTrue(selection.countedRatings.isEmpty, "同毫秒异评分待确认，不按设备优先也不计两次")
        XCTAssertEqual(selection.pendingResolutions.map(\.roundID), [intent.id])
    }

    func testSkippedRoundBroadcastsClosureAndReconnectOrRestartDoesNotResend() async throws {
        let asOf = refreshAsOf()
        let container = try makeRefreshContainer(asOf: asOf)
        let url = temporaryURL()
        let stub = MotionNotificationCenterStub()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        var sent: [DeviceNotificationSyncMessage] = []
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: true, watchReachable: false)
        }
        coordinator.watchMessageSender = { sent.append($0) }
        coordinator.setEnabled(true)
        _ = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf)
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })
        XCTAssertEqual(coordinator.currentPendingPrompt()?.id, "deviation-episode-1")

        XCTAssertTrue(coordinator.recordSkip(eventID: "deviation-episode-1", at: asOf.addingTimeInterval(5)))
        XCTAssertTrue(coordinator.state.deviceRoundLedger.isRoundClosed(intent.id))
        XCTAssertEqual(coordinator.state.deviceRoundLedger.closures.first?.reason, .skipped)
        XCTAssertEqual(sent.last?.kind, .ledger)

        // 重连只合并已完成状态：即便手表可达，也不补发这一轮。
        sent.removeAll()
        coordinator.deviceAvailabilityProvider = {
            DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: true, watchReachable: true)
        }
        _ = await coordinator.refresh(context: container.mainContext, isDemo: false, now: asOf.addingTimeInterval(20))
        XCTAssertFalse(sent.contains { $0.kind == .prompt }, "已跳过的轮次重连后不得补发")
        XCTAssertEqual(coordinator.state.engine.cards.first?.status, .skipped)

        let restarted = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: stub)
        restarted.deviceAvailabilityProvider = coordinator.deviceAvailabilityProvider
        var restartedMessages: [DeviceNotificationSyncMessage] = []
        restarted.watchMessageSender = { restartedMessages.append($0) }
        XCTAssertTrue(restarted.state.deviceRoundLedger.isRoundClosed(intent.id))
        _ = await restarted.refresh(context: container.mainContext, isDemo: false, now: asOf.addingTimeInterval(60))
        XCTAssertFalse(restartedMessages.contains { $0.kind == .prompt && $0.intent?.id == intent.id })
        XCTAssertEqual(restarted.state.engine.cards.first?.status, .skipped)
    }
}
