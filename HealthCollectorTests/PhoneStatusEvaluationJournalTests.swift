import XCTest
import HealthSyncCore
import SwiftData
@testable import HealthCollector

/// 011q-10：实时判定历史持久化、来源分离、幂等重试、旧数据兼容与只读存量核查。
@MainActor
final class PhoneStatusEvaluationJournalTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private var candidateVersion: String { DeviationScorePolicy.current.policyVersion }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    // MARK: - Fixtures

    private func assessment(
        cutoff: Date,
        status: DeviationStatus = .obviousDeviation,
        policyVersion: String? = nil,
        freshSampleCount: Int = 0,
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
        let metrics: [DeviationAcuteMetricResult] = freshSampleCount > 0 ? [
            DeviationAcuteMetricResult(
                metric: .heartRate, freshSampleCount: freshSampleCount,
                latestSampleID: sampleID ?? "sample-\(status.rawValue)", latestValue: nil,
                latestSampledAt: cutoff, lookbackViews: []
            )
        ] : []
        return DeviationAssessment(
            asOf: cutoff, evaluationAsOf: cutoff, policyVersion: policyVersion ?? candidateVersion,
            status: status, band: band,
            confidence: nil, maturityPhase: nil, maturitySource: nil, baselineVersionID: nil,
            selectedContext: nil, acuteMetricResults: metrics, qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [], qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: nil, latestHeartRateSampledAt: cutoff,
            requiredSampleCount: nil, requiredSpanSeconds: nil,
            confirmationBasis: status == .obviousDeviation ? .heartRateOnly : nil,
            supportingMetrics: [], isTriggerEligible: true, abstentionReason: nil
        )
    }

    private func row(
        source: PhoneStatusHistorySource = .realtimeAssessment,
        outcome: PhoneStatusEvaluationOutcome = .completed,
        hasStatus: Bool = true,
        asOf: Date? = nil,
        recordedAt: Date? = nil,
        evaluatedAt: Date? = nil,
        completedAt: Date? = nil,
        evidenceCutoff: Date? = nil,
        policyVersion: String? = "test-policy",
        ruleFingerprint: String? = "test-rule",
        hasNotificationObservation: Bool = false,
        usedSnapshot: Bool? = nil
    ) -> PhoneStatusHistoryAuditRow {
        PhoneStatusHistoryAuditRow(
            source: source, outcome: outcome, hasStatus: hasStatus,
            asOf: asOf, recordedAt: recordedAt, evaluatedAt: evaluatedAt,
            completedAt: completedAt, evidenceCutoff: evidenceCutoff,
            policyVersion: policyVersion, ruleFingerprint: ruleFingerprint,
            hasNotificationObservation: hasNotificationObservation, usedSnapshot: usedSnapshot
        )
    }

    private func fullRealtimeRow(evaluatedAt: Date? = nil, cutoff: Date? = nil, completedAt: Date? = nil) -> PhoneStatusHistoryAuditRow {
        let t = evaluatedAt ?? base
        return row(
            asOf: cutoff ?? t, recordedAt: completedAt ?? t, evaluatedAt: t,
            completedAt: completedAt ?? t, evidenceCutoff: cutoff ?? t
        )
    }

    // MARK: - 1. 每次完成按不同评估时刻各留一点

    func testCompletionsAtDistinctEvaluationTimesAreAllRecordedWithProvenance() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let steps: [(DeviationStatus, TimeInterval)] = [
            (.similar, 0), (.mildDeviation, 60), (.obviousDeviation, 120), (.abstained, 180)
        ]
        let observation = PhoneStatusNotificationObservation(
            authorizationStatus: .authorized, suppressionReasons: ["lowScore"], suppressionCount: 1,
            submittedCount: 0, failedCount: 0, pendingRetryCount: 0, errorSummary: nil
        )
        for (index, step) in steps.enumerated() {
            let evaluatedAt = base.addingTimeInterval(step.1)
            // 证据截止可以早于评估时刻：评估用的是较早的证据。
            let cutoff = evaluatedAt.addingTimeInterval(-5)
            let assessment = assessment(cutoff: cutoff, status: step.0, freshSampleCount: 7)
            let entry = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
                context: context, isDemo: false, evaluatedAt: evaluatedAt,
                completedAt: evaluatedAt.addingTimeInterval(2), assessment: assessment,
                episodeEventID: index == 2 ? "event-3" : nil, usedSnapshot: false,
                notification: index == 0 ? observation : nil
            )
            XCTAssertEqual(entry.source, .realtimeAssessment)
            XCTAssertEqual(entry.outcome, .completed)
            XCTAssertEqual(entry.status, step.0)
            XCTAssertEqual(entry.evaluatedAt, evaluatedAt)
            XCTAssertEqual(entry.completedAt, evaluatedAt.addingTimeInterval(2))
            XCTAssertEqual(entry.evidenceCutoff, cutoff)
            XCTAssertEqual(entry.evidenceCount, 7)
            XCTAssertEqual(entry.policyVersion, candidateVersion)
            XCTAssertEqual(entry.ruleFingerprint, PhoneStatusSnapshotStore.ruleFingerprint())
            XCTAssertEqual(entry.basisFingerprint?.count, 64)
            XCTAssertEqual(entry.usedSnapshot, false)
            XCTAssertTrue(entry.isChartableRealtimePoint)
            XCTAssertTrue(entry.recordKey.hasPrefix("realtime|real|"))
        }

        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(entries.map(\.status), [.similar, .mildDeviation, .obviousDeviation, .abstained])
        XCTAssertEqual(entries.map(\.evaluatedAt), steps.map { base.addingTimeInterval($0.1) })
        XCTAssertEqual(entries[2].episodeEventID, "event-3")
        XCTAssertNil(entries[0].errorSummary)
        // 通知链观察原样保留；系统执行/送达未观测，保持 unknown，不伪造事件。
        let notification = try XCTUnwrap(entries[0].notification)
        XCTAssertEqual(notification.authorization, "authorized")
        XCTAssertEqual(notification.suppressionReasons, ["lowScore"])
        XCTAssertEqual(notification.suppressionCount, 1)
        XCTAssertEqual(notification.submittedCount, 0)
        XCTAssertEqual(notification.failedCount, 0)
        XCTAssertEqual(notification.pendingRetryCount, 0)
        XCTAssertEqual(notification.systemExecutionState, "unknown")
        XCTAssertEqual(notification.deliveryState, "unknown")
        XCTAssertEqual(notification.deliveryDisplayName, "未观测")
        XCTAssertTrue(notification.hasObservation)
        XCTAssertNil(entries[1].notification)
        XCTAssertFalse(PhoneStatusNotificationObservation().hasObservation)

        let points = try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false)
        XCTAssertEqual(points.count, 4)
        XCTAssertEqual(points.map(\.status), entries.map(\.status))
        XCTAssertEqual(points.map(\.source), Array(repeating: .realtimeAssessment, count: 4))
        XCTAssertEqual(points.map(\.evaluatedAt), entries.map(\.evaluatedAt))
        XCTAssertEqual(points.map(\.evidenceCutoff), entries.map(\.evidenceCutoff))
        XCTAssertEqual(points[0].evidenceCount, 7)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: true).count, 0,
                      "演示与真实隔离")
        XCTAssertEqual(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count, 4)
    }

    // MARK: - 2. 同次重试幂等，不同时刻独立

    func testRetryWithSameEvaluationTimeUpdatesSameRowAndDoesNotDuplicate() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let t = base
        let failed = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: t, completedAt: t.addingTimeInterval(1),
            assessment: nil, outcome: .failed, errorSummary: "first attempt failed"
        )
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertNil(failed.status)
        XCTAssertFalse(failed.isChartableRealtimePoint)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 1)
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).count, 0,
                      "失败没有判定，不画入实时历史")

        // 同一处理时刻重试成功：更新同一行，不新增重复点。
        let cutoff = t.addingTimeInterval(-10)
        let retryAssessment = assessment(cutoff: cutoff, status: .mildDeviation, freshSampleCount: 4)
        let completed = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: t, completedAt: t.addingTimeInterval(3),
            assessment: retryAssessment
        )
        XCTAssertEqual(completed.recordKey, failed.recordKey)
        XCTAssertEqual(completed.outcome, .completed)
        XCTAssertEqual(completed.status, .mildDeviation)
        XCTAssertNil(completed.errorSummary)
        XCTAssertEqual(completed.evaluatedAt, t)
        XCTAssertEqual(completed.completedAt, t.addingTimeInterval(3))
        XCTAssertEqual(completed.evidenceCutoff, cutoff)
        XCTAssertEqual(completed.evidenceCount, 4)
        let afterRetry = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(afterRetry.count, 1, "同一次处理失败后重试不新增重复点")
        XCTAssertEqual(afterRetry[0].status, .mildDeviation)

        // 同次处理的再次保存带通知观察：仍更新同一行。
        let observation = PhoneStatusNotificationObservation(
            authorizationStatus: .authorized, submittedCount: 1, failedCount: 0
        )
        let observed = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: t, completedAt: t.addingTimeInterval(4),
            assessment: retryAssessment, notification: observation
        )
        XCTAssertEqual(observed.recordKey, failed.recordKey)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 1)
        XCTAssertEqual(observed.notification?.submittedCount, 1)
        XCTAssertEqual(observed.notification?.deliveryState, "unknown")

        // 新的评估时刻即使结果相同也各留一条。
        let nextTime = t.addingTimeInterval(60)
        let later = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: nextTime, completedAt: nextTime.addingTimeInterval(2),
            assessment: assessment(cutoff: nextTime.addingTimeInterval(-1), status: .mildDeviation, freshSampleCount: 4)
        )
        XCTAssertNotEqual(later.recordKey, failed.recordKey)
        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(entries.map(\.evaluatedAt), [t, nextTime])
        XCTAssertEqual(entries.map(\.status), [.mildDeviation, .mildDeviation])
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).count, 2)
    }

    // MARK: - 3. 显式幂等 ID / 显式 basis / 模式分离

    func testExplicitIdempotencyKeyBasisAndModeSeparateRecords() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let a = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base,
            assessment: assessment(cutoff: base, status: .similar), idempotencyKey: "job-a"
        )
        let b = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base,
            assessment: assessment(cutoff: base, status: .similar), idempotencyKey: "job-b"
        )
        XCTAssertNotEqual(a.recordKey, b.recordKey)
        XCTAssertTrue(a.recordKey.contains("|id|job-a"))
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 2)
        // 同 id 重复保存：更新同一行。
        let a2 = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base,
            assessment: assessment(cutoff: base, status: .obviousDeviation), idempotencyKey: "job-a"
        )
        XCTAssertEqual(a2.recordKey, a.recordKey)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 2)
        let updatedA = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
            .first { $0.recordKey == a.recordKey }
        XCTAssertEqual(updatedA?.status, .obviousDeviation)

        // 显式 basis 并入键：相同 evaluatedAt 不同依据各自成行。
        let t2 = base.addingTimeInterval(1_000)
        let b1 = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: t2,
            assessment: assessment(cutoff: t2, status: .similar), basisFingerprint: "basis-1"
        )
        let b2 = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: t2,
            assessment: assessment(cutoff: t2, status: .similar), basisFingerprint: "basis-2"
        )
        XCTAssertNotEqual(b1.recordKey, b2.recordKey)
        XCTAssertTrue(b1.recordKey.hasSuffix("|basis|basis-1"))
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 4)

        // 演示与真实即使 evaluatedAt/规则相同也各自成行。
        _ = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: true, evaluatedAt: base,
            assessment: assessment(cutoff: base, status: .similar), idempotencyKey: "job-a"
        )
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 4)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: true).count, 1)
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: true).count, 1)

        // 规则版本不同：默认 realtime 读取只返回当前规则版本，但完整 entries 可按版本查到。
        let otherPolicy = "other-policy-011q10"
        let other = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base.addingTimeInterval(2_000),
            assessment: assessment(cutoff: base.addingTimeInterval(2_000), status: .similar, policyVersion: otherPolicy)
        )
        XCTAssertEqual(other.policyVersion, otherPolicy)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 4)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false, policyVersion: otherPolicy).count, 1)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false, policyVersion: otherPolicy).count, 1)
    }

    // MARK: - 4. 快照保存来源分离，不覆盖实时记录也不复用实时 ID

    func testSnapshotSaveIsSeparatedFromRealtimeEntriesAndUsesItsOwnKey() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let fixture = PhoneStatusDataBuilder.fixture(asOf: base)
        try PhoneStatusSnapshotStore.save(fixture, context: context, isDemo: false, generatedAt: base, inputStamp: "s1")

        let snapshotEntries = try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false)
        XCTAssertEqual(snapshotEntries.count, 1)
        let snapshotEntry = snapshotEntries[0]
        XCTAssertEqual(snapshotEntry.source, .snapshotRecompute)
        XCTAssertEqual(snapshotEntry.outcome, .completed)
        XCTAssertEqual(snapshotEntry.evaluatedAt, base, "快照保存的 evaluatedAt 是生成/保存时刻，仅作事后复算元数据")
        XCTAssertEqual(snapshotEntry.completedAt, base)
        XCTAssertEqual(snapshotEntry.evidenceCutoff, fixture.asOf)
        XCTAssertEqual(snapshotEntry.evidenceCount, PhoneStatusEvaluationJournal.evidenceCount(for: fixture.assessment))
        XCTAssertNotNil(snapshotEntry.basisFingerprint)
        XCTAssertFalse(snapshotEntry.isRealtime)
        XCTAssertFalse(snapshotEntry.isChartableRealtimePoint)
        XCTAssertTrue(snapshotEntry.recordKey.hasPrefix("real|"), "旧快照键格式保持兼容")

        // 旧 history(...) 保持旧图表行为：仍能读到快照行，但来源明确为 snapshotRecompute。
        let legacyChart = try PhoneStatusSnapshotStore.history(context: context, isDemo: false)
        XCTAssertEqual(legacyChart.count, 1)
        XCTAssertEqual(legacyChart[0].source, .snapshotRecompute)
        XCTAssertEqual(legacyChart[0].outcome, .completed)
        XCTAssertEqual(legacyChart[0].evidenceCutoff, fixture.asOf)
        // 新增实时读取绝不把快照行当实时判定。
        XCTAssertTrue(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).isEmpty)

        // 实时评估在该快照证据时点附近完成：不同键、不同来源，不覆盖快照行。
        let realtimeTime = base.addingTimeInterval(120)
        let realtime = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: realtimeTime, completedAt: realtimeTime.addingTimeInterval(2),
            assessment: assessment(cutoff: fixture.asOf.addingTimeInterval(30), status: .obviousDeviation, freshSampleCount: 2)
        )
        XCTAssertTrue(realtime.recordKey.hasPrefix("realtime|real|"))
        let allEntries = try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false)
        XCTAssertEqual(allEntries.count, 2)
        XCTAssertEqual(allEntries.filter { $0.isRealtime }.count, 1)
        XCTAssertEqual(allEntries.filter { $0.source == .snapshotRecompute }.count, 1)
        let realtimePoints = try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false)
        XCTAssertEqual(realtimePoints.map(\.status), [.obviousDeviation])
        XCTAssertEqual(realtimePoints[0].recordKey, realtime.recordKey)
        XCTAssertEqual(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count, 2)

        // 再次保存快照只更新快照行（同日同版本 upsert），不碰实时行。
        let laterSave = base.addingTimeInterval(600)
        try PhoneStatusSnapshotStore.save(fixture, context: context, isDemo: false, generatedAt: laterSave, inputStamp: "s2")
        let afterSnapshot = try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false)
        XCTAssertEqual(afterSnapshot.count, 2)
        let snapshotAfter = try XCTUnwrap(afterSnapshot.first { !$0.isRealtime })
        XCTAssertEqual(snapshotAfter.evaluatedAt, laterSave)
        XCTAssertEqual(snapshotAfter.recordedAt, laterSave)
        let realtimeAfter = try XCTUnwrap(afterSnapshot.first { $0.isRealtime })
        XCTAssertEqual(realtimeAfter.recordKey, realtime.recordKey)
        XCTAssertEqual(realtimeAfter.evaluatedAt, realtimeTime)
        XCTAssertEqual(realtimeAfter.completedAt, realtimeTime.addingTimeInterval(2))
        XCTAssertEqual(realtimeAfter.evidenceCutoff, fixture.asOf.addingTimeInterval(30))
        XCTAssertEqual(realtimeAfter.ruleFingerprint, PhoneStatusSnapshotStore.ruleFingerprint())
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).count, 1)

        // 删除仍按既有语义清空该模式全部历史。
        try PhoneStatusSnapshotStore.delete(context: context, isDemo: false)
        XCTAssertTrue(try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false).isEmpty)
    }

    // MARK: - 5. 旧记录无新字段/无载荷仍兼容

    func testLegacyRowsWithoutPayloadDecodeCompatiblyAndAreNeverRealtime() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let legacy = PhoneStatusHistoryEntity(
            recordKey: "real|legacy-ms|\(candidateVersion)", isDemo: false,
            asOf: base, recordedAt: base.addingTimeInterval(30), statusRaw: "similar",
            policyVersion: candidateVersion, ruleFingerprint: "legacy-rule"
        )
        context.insert(legacy)
        try context.save()
        XCTAssertEqual(legacy.sourceRaw, "legacy_snapshot", "新列默认值即旧来源，不冒充实时")
        XCTAssertNil(legacy.journalPayload)

        let entries = try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false)
        XCTAssertEqual(entries.count, 1)
        let entry = entries[0]
        XCTAssertEqual(entry.source, .legacySnapshot)
        XCTAssertEqual(entry.outcome, .legacy)
        XCTAssertEqual(entry.status, .similar)
        XCTAssertNil(entry.evaluatedAt, "旧行不能拿 asOf/recordedAt 冒充评估时刻")
        XCTAssertNil(entry.completedAt)
        XCTAssertNil(entry.evidenceCutoff)
        XCTAssertNil(entry.evidenceCount)
        XCTAssertNil(entry.notification)
        XCTAssertNil(entry.trigger, "旧行无触发来源，保持未知")
        XCTAssertNil(entry.attemptID, "旧行无尝试标识，保持未知")
        XCTAssertTrue(entry.isLegacy)
        XCTAssertFalse(entry.isChartableRealtimePoint)

        XCTAssertTrue(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).isEmpty)
        XCTAssertTrue(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).isEmpty)
        let legacyHistory = try PhoneStatusSnapshotStore.history(context: context, isDemo: false)
        XCTAssertEqual(legacyHistory.count, 1, "旧图表读取仍兼容旧行")
        XCTAssertEqual(legacyHistory[0].status, .similar)
        XCTAssertEqual(legacyHistory[0].source, .legacySnapshot)
        XCTAssertEqual(legacyHistory[0].outcome, .legacy)
        XCTAssertNil(legacyHistory[0].evaluatedAt)
        XCTAssertEqual(legacyHistory[0].evidenceCutoff, nil)
        XCTAssertEqual(legacyHistory[0].recordKey, legacy.recordKey)

        // 旧 4 参数点初始化仍可用，新增字段有默认值。
        let point = PhoneStatusHistoryPoint(asOf: base, recordedAt: base, status: .similar, policyVersion: candidateVersion)
        XCTAssertEqual(point.source, .legacySnapshot)
        XCTAssertEqual(point.outcome, .legacy)
        XCTAssertEqual(point.recordKey, "")
        XCTAssertNil(point.evaluatedAt)

        // 旧行状态无法解码时：完整条目仍可读，旧图表跳过但不崩溃。
        context.insert(PhoneStatusHistoryEntity(
            recordKey: "real|legacy-unknown", isDemo: false, asOf: base.addingTimeInterval(60),
            recordedAt: base.addingTimeInterval(60), statusRaw: "unknown-old-state",
            policyVersion: candidateVersion, ruleFingerprint: "legacy-rule"
        ))
        try context.save()
        XCTAssertEqual(try PhoneStatusEvaluationJournal.entries(context: context, isDemo: false).count, 2)
        XCTAssertEqual(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count, 1)

        // 最小旧载荷（字段缺失）解码：未知保持 nil / unknown，不填 0 或假时间。
        let minimalPayload = try HealthSyncJSON.decode(
            PhoneStatusEvaluationJournalPayload.self, from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertEqual(minimalPayload.outcome, .legacy)
        XCTAssertNil(minimalPayload.evaluatedAt)
        XCTAssertNil(minimalPayload.completedAt)
        XCTAssertNil(minimalPayload.evidenceCutoff)
        XCTAssertNil(minimalPayload.evidenceCount)
        XCTAssertNil(minimalPayload.notification)
        XCTAssertNil(minimalPayload.errorSummary)
        XCTAssertNil(minimalPayload.trigger)
        XCTAssertNil(minimalPayload.attemptID)
        let minimalNotification = try HealthSyncJSON.decode(
            PhoneStatusNotificationObservation.self, from: Data("{\"authorization\":\"authorized\"}".utf8)
        )
        XCTAssertEqual(minimalNotification.authorization, "authorized")
        XCTAssertTrue(minimalNotification.suppressionReasons.isEmpty)
        XCTAssertNil(minimalNotification.submittedCount)
        XCTAssertNil(minimalNotification.failedCount)
        XCTAssertEqual(minimalNotification.systemExecutionState, "unknown")
        XCTAssertEqual(minimalNotification.deliveryState, "unknown")
    }

    // MARK: - 6. 失败 / 取消 / 超时可观察但不冒充判定

    private struct SampleFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    func testFailureCancellationTimeoutRecordedButNotChartable() throws {
        let container = try makeContainer()
        let context = container.mainContext
        XCTAssertEqual(PhoneStatusEvaluationJournal.outcome(for: CancellationError()), .cancelled)
        XCTAssertEqual(PhoneStatusEvaluationJournal.outcome(for: SampleFailure(message: "x")), .failed)
        let summary = PhoneStatusEvaluationJournal.errorSummary(for: SampleFailure(message: "network lost"))
        XCTAssertTrue(summary.contains("SampleFailure"))
        XCTAssertTrue(summary.contains("network lost"))
        XCTAssertLessThanOrEqual(summary.count, 240)
        XCTAssertEqual(PhoneStatusEvaluationJournal.errorSummary(for: SampleFailure(message: "abcdef"), limit: 10).count <= 10, true)

        let failed = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base, completedAt: base.addingTimeInterval(1),
            assessment: nil, outcome: .failed,
            errorSummary: PhoneStatusEvaluationJournal.errorSummary(for: SampleFailure(message: "network lost"))
        )
        XCTAssertEqual(failed.statusRaw, PhoneStatusEvaluationJournal.unavailableStatusRaw)
        XCTAssertNil(failed.status)
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertTrue(failed.errorSummary?.contains("network lost") ?? false)

        let cancelled = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            PhoneStatusRealtimeEvaluationRecord(
                evaluatedAt: base.addingTimeInterval(60), completedAt: base.addingTimeInterval(61),
                outcome: .cancelled, errorSummary: "CancellationError"
            ),
            context: context
        )
        XCTAssertEqual(cancelled.outcome, .cancelled)
        XCTAssertNil(cancelled.status)

        let timedOut = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            PhoneStatusRealtimeEvaluationRecord(
                evaluatedAt: base.addingTimeInterval(120), completedAt: base.addingTimeInterval(130),
                outcome: .timedOut, errorSummary: "deadline exceeded"
            ),
            context: context
        )
        XCTAssertEqual(timedOut.outcome, .timedOut)
        XCTAssertNil(timedOut.status)

        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(entries.map(\.outcome), [.failed, .cancelled, .timedOut])
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).count, 0)
        XCTAssertTrue(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).isEmpty)

        // 失败行可被同时刻的成功重试更新为可画点，仍只有一条。
        let retryAssessment = assessment(cutoff: base.addingTimeInterval(-2), status: .obviousDeviation, freshSampleCount: 3)
        let retried = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base, completedAt: base.addingTimeInterval(5),
            assessment: retryAssessment
        )
        XCTAssertEqual(retried.recordKey, failed.recordKey)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 3)
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).count, 1)
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false)[0].status, .obviousDeviation)
    }

    // MARK: - 6b. 011q-10 触发来源与尝试标识：可追溯但不改变图表语义

    func testTriggerAndAttemptIdentityRoundTripAndRetryReplacesSameProcessing() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let cutoff = base
        let first = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            PhoneStatusRealtimeEvaluationRecord(
                evaluatedAt: base, completedAt: base.addingTimeInterval(1),
                assessment: assessment(cutoff: cutoff, status: .similar, freshSampleCount: 2),
                outcome: .completed, policyVersion: candidateVersion,
                trigger: "watchImport", attemptID: "attempt-watch-1"
            ), context: context
        )
        XCTAssertEqual(first.trigger, "watchImport")
        XCTAssertEqual(first.attemptID, "attempt-watch-1")
        XCTAssertTrue(first.isChartableRealtimePoint)

        // 载荷可往返；旧最小载荷缺这两个键时为 nil，不编造来源。
        let payload = PhoneStatusEvaluationJournalPayload(
            outcome: .completed, evaluatedAt: base, trigger: "watchImport", attemptID: "attempt-watch-1"
        )
        let decoded = try HealthSyncJSON.decode(
            PhoneStatusEvaluationJournalPayload.self, from: try HealthSyncJSON.encode(payload)
        )
        XCTAssertEqual(decoded.trigger, payload.trigger)
        XCTAssertEqual(decoded.attemptID, payload.attemptID)
        let minimal = try HealthSyncJSON.decode(
            PhoneStatusEvaluationJournalPayload.self, from: Data("{\"schemaVersion\":1}".utf8)
        )
        XCTAssertNil(minimal.trigger)
        XCTAssertNil(minimal.attemptID)

        // 同一处理同刻重试更新同一行：新触发/尝试覆盖；不产生第二个图点。
        let retried = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            PhoneStatusRealtimeEvaluationRecord(
                evaluatedAt: base, completedAt: base.addingTimeInterval(2),
                assessment: assessment(cutoff: cutoff, status: .similar, freshSampleCount: 2),
                outcome: .completed, policyVersion: candidateVersion,
                trigger: "manual", attemptID: "attempt-manual-2"
            ), context: context
        )
        XCTAssertEqual(retried.recordKey, first.recordKey)
        XCTAssertEqual(retried.trigger, "manual")
        XCTAssertEqual(retried.attemptID, "attempt-manual-2")
        XCTAssertEqual(retried.isChartableRealtimePoint, true, "来源与尝试标识可追溯，不改变判定点资格")
        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.attemptID, "attempt-manual-2")
        XCTAssertEqual(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).count, 1)

        // 同刻不同结果仍只一行；取消重试不能冒充可画点。
        let cancelled = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            PhoneStatusRealtimeEvaluationRecord(
                evaluatedAt: base, completedAt: base.addingTimeInterval(3), outcome: .cancelled,
                policyVersion: candidateVersion, trigger: "backgroundRefresh", attemptID: "attempt-bg-3"
            ), context: context
        )
        XCTAssertEqual(cancelled.recordKey, first.recordKey)
        XCTAssertEqual(cancelled.outcome, .cancelled)
        XCTAssertEqual(cancelled.trigger, "backgroundRefresh")
        XCTAssertEqual(cancelled.attemptID, "attempt-bg-3")
        XCTAssertFalse(cancelled.isChartableRealtimePoint)
        XCTAssertEqual(try PhoneStatusEvaluationJournal.realtimeEntries(context: context, isDemo: false).count, 1)
        XCTAssertTrue(try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: false).isEmpty)
    }

    // MARK: - 7. 只读核查：真实存储投影 + 不改任何原数据

    func testAuditClassifiesRowsWithoutMutatingStore() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.insert(PhoneStatusHistoryEntity(
            recordKey: "real|legacy-row|\(candidateVersion)", isDemo: false,
            asOf: base, recordedAt: base.addingTimeInterval(10), statusRaw: "similar",
            policyVersion: candidateVersion, ruleFingerprint: "legacy-rule"
        ))
        let fixture = PhoneStatusDataBuilder.fixture(asOf: base)
        try PhoneStatusSnapshotStore.save(fixture, context: context, isDemo: false, generatedAt: base.addingTimeInterval(20), inputStamp: "audit-s")
        _ = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base.addingTimeInterval(3_600),
            completedAt: base.addingTimeInterval(3_602),
            assessment: assessment(cutoff: base.addingTimeInterval(3_590), status: .mildDeviation, freshSampleCount: 3),
            notification: PhoneStatusNotificationObservation(authorizationStatus: .authorized, submittedCount: 1)
        )
        _ = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(
            context: context, isDemo: false, evaluatedAt: base.addingTimeInterval(7_200),
            completedAt: base.addingTimeInterval(7_201), assessment: nil, outcome: .failed,
            errorSummary: "audit failure"
        )
        try context.save()

        let before = try context.fetch(FetchDescriptor<PhoneStatusHistoryEntity>()).map {
            ["\($0.recordKey)|\($0.sourceRaw)|\($0.asOf.timeIntervalSince1970)|\($0.recordedAt.timeIntervalSince1970)|\($0.statusRaw)|\($0.policyVersion)|\($0.ruleFingerprint)|\($0.journalPayload?.base64EncodedString() ?? "nil")"].joined()
        }.sorted()
        let snapshotCountBefore = try context.fetchCount(FetchDescriptor<PhoneStatusSnapshotEntity>())
        let historyCountBefore = try context.fetchCount(FetchDescriptor<PhoneStatusHistoryEntity>())

        let input = try PhoneStatusHistoryAuditInput.readOnly(
            context: context, isDemo: false, policyVersion: candidateVersion,
            appVersion: "0.1.0", build: "1", inspectedAt: base.addingTimeInterval(8_000)
        )
        let report = PhoneStatusEvaluationJournalAudit.run(input)
        XCTAssertEqual(report.schemaVersion, 1)
        XCTAssertEqual(report.appVersion, "0.1.0")
        XCTAssertEqual(report.build, "1")
        XCTAssertEqual(report.totalChecked, 4)
        XCTAssertEqual(report.confirmedAffected, 0, "旧快照不直接判受影响")
        XCTAssertEqual(report.suspected, 1, "只有旧快照时刻的行归疑似")
        XCTAssertEqual(report.noAnomalySeen, 2, "完整实时完成行 + 可观察失败行")
        XCTAssertEqual(report.unableToDetermine, 1, "事后快照复算行不归实时")
        XCTAssertEqual(report.confirmedAffected + report.suspected + report.noAnomalySeen + report.unableToDetermine, report.totalChecked)
        XCTAssertEqual(report.verdict, .suspicionOrUnknown)
        XCTAssertFalse(report.canClaimNoImpact)
        XCTAssertEqual(report.sourceCounts["legacy_snapshot"], 1)
        XCTAssertEqual(report.sourceCounts["snapshot_recompute"], 1)
        XCTAssertEqual(report.sourceCounts["realtime_assessment"], 2)
        XCTAssertEqual(report.reasonCounts["legacy_snapshot_time_only"], 1)
        XCTAssertEqual(report.reasonCounts["post_hoc_snapshot_not_realtime"], 1)
        XCTAssertEqual(report.reasonCounts["recorded_non_completed_outcome"], 1)
        XCTAssertTrue(report.policyVersions.contains(candidateVersion))
        XCTAssertTrue(report.ruleFingerprints.contains("legacy-rule"))
        XCTAssertTrue(report.ruleFingerprints.contains(PhoneStatusSnapshotStore.ruleFingerprint()))
        XCTAssertNotNil(report.coverageStart)
        XCTAssertNotNil(report.coverageEnd)
        XCTAssertEqual(report.findings.count, 4)
        XCTAssertFalse(report.downstreamImpacts.isEmpty)
        XCTAssertFalse(report.recoverability.isEmpty)
        XCTAssertTrue(report.recoverability.first?.contains("只读") ?? false)
        XCTAssertFalse(report.notes.isEmpty)

        // 只读核查后原数据逐字段不变、行数不变、无自动修复。
        let after = try context.fetch(FetchDescriptor<PhoneStatusHistoryEntity>()).map {
            ["\($0.recordKey)|\($0.sourceRaw)|\($0.asOf.timeIntervalSince1970)|\($0.recordedAt.timeIntervalSince1970)|\($0.statusRaw)|\($0.policyVersion)|\($0.ruleFingerprint)|\($0.journalPayload?.base64EncodedString() ?? "nil")"].joined()
        }.sorted()
        XCTAssertEqual(before, after)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PhoneStatusSnapshotEntity>()), snapshotCountBefore)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PhoneStatusHistoryEntity>()), historyCountBefore)

        // 版本筛选后分母为 0：不足证据，不判无影响。
        let filtered = try PhoneStatusHistoryAuditInput.readOnly(
            context: context, isDemo: false, policyVersion: "no-such-policy"
        )
        let filteredReport = PhoneStatusEvaluationJournalAudit.run(filtered)
        XCTAssertEqual(filteredReport.totalChecked, 0)
        XCTAssertEqual(filteredReport.verdict, .insufficientEvidence)
        XCTAssertFalse(filteredReport.canClaimNoImpact)
    }

    // MARK: - 8. 只读核查分类矩阵 / 空分母 / 正面缺口证据

    func testAuditClassificationMatrixAndEmptyDenominator() {
        let empty = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput())
        XCTAssertEqual(empty.totalChecked, 0)
        XCTAssertEqual(empty.verdict, .insufficientEvidence)
        XCTAssertFalse(empty.canClaimNoImpact)
        XCTAssertEqual(empty.noAnomalySeen, 0)
        XCTAssertNil(empty.coverageStart)
        XCTAssertTrue(empty.notes.contains { $0.contains("分母为 0") })
        XCTAssertTrue(empty.downstreamImpacts.contains { $0.contains("分母为 0") })

        let full = fullRealtimeRow()
        let complete = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput(rows: [full, fullRealtimeRow(evaluatedAt: base.addingTimeInterval(60))]))
        XCTAssertEqual(complete.totalChecked, 2)
        XCTAssertEqual(complete.noAnomalySeen, 2)
        XCTAssertEqual(complete.verdict, .noAnomalyWithinInspectedRecords)
        XCTAssertTrue(complete.canClaimNoImpact)
        XCTAssertEqual(complete.findings[0].category, .noAnomalySeen)
        XCTAssertTrue(complete.findings[0].reasons.isEmpty)

        let missingEvaluatedAt = row(asOf: base, recordedAt: base, completedAt: base, evidenceCutoff: base)
        let missingEvalResult = PhoneStatusEvaluationJournalAudit.classify(missingEvaluatedAt)
        XCTAssertEqual(missingEvalResult.0, .unableToDetermine)
        XCTAssertEqual(missingEvalResult.1, ["missing_evaluated_at"])

        let noStatus = PhoneStatusEvaluationJournalAudit.classify(row(hasStatus: false, asOf: base, recordedAt: base, evaluatedAt: base, completedAt: base, evidenceCutoff: base))
        XCTAssertEqual(noStatus.0, .suspected)
        XCTAssertEqual(noStatus.1, ["completed_without_status"])

        let missingCompletedAt = PhoneStatusEvaluationJournalAudit.classify(row(asOf: base, recordedAt: base, evaluatedAt: base, evidenceCutoff: base))
        XCTAssertEqual(missingCompletedAt.0, .unableToDetermine)
        XCTAssertTrue(missingCompletedAt.1.contains("missing_completed_at"))

        let missingCutoff = PhoneStatusEvaluationJournalAudit.classify(row(asOf: base, recordedAt: base, evaluatedAt: base, completedAt: base))
        XCTAssertEqual(missingCutoff.0, .unableToDetermine)
        XCTAssertTrue(missingCutoff.1.contains("missing_evidence_cutoff"))

        let missingPolicy = PhoneStatusEvaluationJournalAudit.classify(row(asOf: base, recordedAt: base, evaluatedAt: base, completedAt: base, evidenceCutoff: base, policyVersion: "  "))
        XCTAssertEqual(missingPolicy.0, .unableToDetermine)
        XCTAssertTrue(missingPolicy.1.contains("missing_policy_version"))

        let missingRule = PhoneStatusEvaluationJournalAudit.classify(row(asOf: base, recordedAt: base, evaluatedAt: base, completedAt: base, evidenceCutoff: base, ruleFingerprint: nil))
        XCTAssertEqual(missingRule.0, .unableToDetermine)
        XCTAssertTrue(missingRule.1.contains("missing_rule_fingerprint"))

        let snapshot = PhoneStatusEvaluationJournalAudit.classify(row(source: .snapshotRecompute, asOf: base, recordedAt: base, evaluatedAt: base, completedAt: base, evidenceCutoff: base))
        XCTAssertEqual(snapshot.0, .unableToDetermine)
        XCTAssertEqual(snapshot.1, ["post_hoc_snapshot_not_realtime"])

        let legacy = PhoneStatusEvaluationJournalAudit.classify(row(source: .legacySnapshot, outcome: .legacy, hasStatus: true, asOf: base, recordedAt: base))
        XCTAssertEqual(legacy.0, .suspected)
        XCTAssertEqual(legacy.1, ["legacy_snapshot_time_only"])

        let legacyNoTime = PhoneStatusEvaluationJournalAudit.classify(row(source: .legacySnapshot, outcome: .legacy, hasStatus: true, asOf: base))
        XCTAssertEqual(legacyNoTime.0, .unableToDetermine)
        XCTAssertEqual(legacyNoTime.1, ["missing_snapshot_time"])

        let realtimeNoOutcome = PhoneStatusEvaluationJournalAudit.classify(row(outcome: .legacy, asOf: base, recordedAt: base, evaluatedAt: base, completedAt: base, evidenceCutoff: base))
        XCTAssertEqual(realtimeNoOutcome.0, .unableToDetermine)
        XCTAssertEqual(realtimeNoOutcome.1, ["realtime_without_outcome"])

        let failedWithTime = PhoneStatusEvaluationJournalAudit.classify(row(outcome: .failed, hasStatus: false, asOf: base, recordedAt: base, evaluatedAt: base))
        XCTAssertEqual(failedWithTime.0, .noAnomalySeen)
        XCTAssertEqual(failedWithTime.1, ["recorded_non_completed_outcome"])
        let failedNoTime = PhoneStatusEvaluationJournalAudit.classify(row(outcome: .failed, hasStatus: false))
        XCTAssertEqual(failedNoTime.0, .unableToDetermine)
        XCTAssertEqual(failedNoTime.1, ["missing_evaluated_at"])
        let timeoutWithTime = PhoneStatusEvaluationJournalAudit.classify(row(outcome: .timedOut, hasStatus: false, evaluatedAt: base))
        XCTAssertEqual(timeoutWithTime.0, .noAnomalySeen)
        let cancelledWithTime = PhoneStatusEvaluationJournalAudit.classify(row(outcome: .cancelled, hasStatus: false, evaluatedAt: base))
        XCTAssertEqual(cancelledWithTime.0, .noAnomalySeen)

        // 有一项无法判定时，即便其余完整也不能声称无影响。
        let mixed = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput(rows: [full, missingEvaluatedAt]))
        XCTAssertEqual(mixed.totalChecked, 2)
        XCTAssertEqual(mixed.noAnomalySeen, 1)
        XCTAssertEqual(mixed.unableToDetermine, 1)
        XCTAssertEqual(mixed.suspected, 0)
        XCTAssertEqual(mixed.confirmedAffected, 0)
        XCTAssertEqual(mixed.verdict, .suspicionOrUnknown)
        XCTAssertFalse(mixed.canClaimNoImpact)

        // 旧快照行单独出现：疑似，不直接判受影响，也不判无影响。
        let legacyOnly = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput(rows: [row(source: .legacySnapshot, outcome: .legacy, asOf: base, recordedAt: base)]))
        XCTAssertEqual(legacyOnly.suspected, 1)
        XCTAssertEqual(legacyOnly.confirmedAffected, 0)
        XCTAssertEqual(legacyOnly.verdict, .suspicionOrUnknown)
        XCTAssertFalse(legacyOnly.canClaimNoImpact)
        XCTAssertTrue(legacyOnly.downstreamImpacts.contains { $0.contains("旧版快照") })

        // 调用方正面缺口证据：确认受影响 + 下游影响 + 恢复建议；canClaimNoImpact 永远 false。
        let gaps = [PhoneStatusConfirmedGap(evaluatedAt: base.addingTimeInterval(300), policyVersion: candidateVersion, note: "日志可见该次评估完成但历史无行")]
        let withGap = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput(rows: [full], confirmedGaps: gaps))
        XCTAssertEqual(withGap.totalChecked, 2)
        XCTAssertEqual(withGap.confirmedAffected, 1)
        XCTAssertEqual(withGap.noAnomalySeen, 1)
        XCTAssertEqual(withGap.suspected, 0)
        XCTAssertEqual(withGap.unableToDetermine, 0)
        XCTAssertEqual(withGap.verdict, .gapConfirmed)
        XCTAssertFalse(withGap.canClaimNoImpact)
        XCTAssertEqual(withGap.confirmedGapTimes, [base.addingTimeInterval(300)])
        XCTAssertEqual(withGap.reasonCounts["caller_supplied_evaluation_without_history_row"], 1)
        XCTAssertTrue(withGap.downstreamImpacts.contains { $0.contains("已确认未留实时历史行") })
        XCTAssertTrue(withGap.recoverability.contains { $0.contains("补造") })
        XCTAssertEqual(withGap.findings.last?.category, .confirmedAffected)

        // 只有缺口证据、没有行：totalChecked 为 1，仍确认受影响。
        let gapOnly = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput(confirmedGaps: gaps))
        XCTAssertEqual(gapOnly.totalChecked, 1)
        XCTAssertEqual(gapOnly.verdict, .gapConfirmed)
        XCTAssertFalse(gapOnly.canClaimNoImpact)
    }

    // MARK: - 9. 脱敏汇总 JSON

    func testAuditSummaryJSONIsSanitizedCountsOnly() throws {
        let observationRows = [fullRealtimeRow(evaluatedAt: base)]
        let gaps = [PhoneStatusConfirmedGap(evaluatedAt: base.addingTimeInterval(300), policyVersion: candidateVersion)]
        let report = PhoneStatusEvaluationJournalAudit.run(
            PhoneStatusHistoryAuditInput(rows: observationRows, confirmedGaps: gaps, appVersion: "0.1.0", build: "1", inspectedAt: base)
        )
        let data = try PhoneStatusEvaluationJournalAudit.summaryJSON(report)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        XCTAssertEqual(object["totalChecked"] as? Int, 2)
        XCTAssertEqual(object["confirmedAffected"] as? Int, 1)
        XCTAssertEqual(object["canClaimNoImpact"] as? Bool, false)
        XCTAssertEqual(object["verdict"] as? String, "gap_confirmed")
        XCTAssertNil(object["rows"])
        XCTAssertNil(object["journalPayload"])
        let text = String(decoding: data, as: UTF8.self)
        for forbidden in ["latestValue", "latestSampleID", "qualifyingHeartRateSampleIDs", "journalPayload", "recordKey", "value"] {
            XCTAssertFalse(text.contains(forbidden), "汇总不得含健康明细字段 \(forbidden)")
        }
        let empty = PhoneStatusEvaluationJournalAudit.run(PhoneStatusHistoryAuditInput())
        let emptyData = try PhoneStatusEvaluationJournalAudit.summaryJSON(empty)
        let emptyObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: emptyData) as? [String: Any])
        XCTAssertEqual(emptyObject["totalChecked"] as? Int, 0)
        XCTAssertEqual(emptyObject["verdict"] as? String, "insufficient_evidence")
        XCTAssertEqual(emptyObject["canClaimNoImpact"] as? Bool, false)
    }

    // MARK: - 10. 后台上下文落盘与前台幂等一致

    func testBackgroundSaveIsIdempotentWithForegroundForSameProcessing() async throws {
        let container = try makeContainer()
        let evaluatedAt = base.addingTimeInterval(600)
        let record = PhoneStatusRealtimeEvaluationRecord(
            isDemo: false,
            evaluatedAt: evaluatedAt,
            completedAt: evaluatedAt.addingTimeInterval(3),
            assessment: assessment(cutoff: evaluatedAt.addingTimeInterval(-4), status: .mildDeviation, freshSampleCount: 4),
            outcome: .completed,
            episodeEventID: "event-bg",
            usedSnapshot: true
        )
        let background = try await PhoneStatusEvaluationJournal.saveRealtimeCompletionInBackground(record, container: container)
        XCTAssertEqual(background.source, .realtimeAssessment)
        XCTAssertEqual(background.status, .mildDeviation)
        XCTAssertEqual(background.evidenceCount, 4)
        XCTAssertEqual(background.evidenceCutoff, evaluatedAt.addingTimeInterval(-4))
        XCTAssertEqual(background.completedAt, evaluatedAt.addingTimeInterval(3))
        XCTAssertEqual(background.episodeEventID, "event-bg")
        XCTAssertEqual(background.usedSnapshot, true)

        let foreground = try PhoneStatusEvaluationJournal.saveRealtimeCompletion(record, context: container.mainContext)
        XCTAssertEqual(foreground.recordKey, background.recordKey)

        let entries = try PhoneStatusEvaluationJournal.realtimeEntries(
            context: container.mainContext, isDemo: false, policyVersion: nil
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.recordKey, background.recordKey)
    }
}
