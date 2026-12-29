import XCTest
import HealthSyncCore
@testable import HealthCollector

/// 011q-10：实时评估历史的来源/失败/取消/通知链展示只投影真实持久化字段，不补造时刻、不把未观测当 0。
final class PhoneStatusHistoryPresentationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    private func makeEntry(
        _ key: String,
        source: PhoneStatusHistorySource,
        outcome: PhoneStatusEvaluationOutcome,
        status: DeviationStatus? = nil,
        evaluatedAt: Date? = nil,
        completedAt: Date? = nil,
        cutoff: Date? = nil,
        count: Int? = nil,
        usedSnapshot: Bool? = nil,
        notification: PhoneStatusNotificationObservation? = nil,
        error: String? = nil,
        policyVersion: String = "policy-test"
    ) -> PhoneStatusEvaluationJournalEntry {
        PhoneStatusEvaluationJournalEntry(
            recordKey: key,
            isDemo: false,
            source: source,
            asOf: cutoff ?? base,
            recordedAt: completedAt ?? base,
            status: status,
            statusRaw: status?.rawValue ?? PhoneStatusEvaluationJournal.unavailableStatusRaw,
            policyVersion: policyVersion,
            ruleFingerprint: "fingerprint-test",
            outcome: outcome,
            evaluatedAt: evaluatedAt,
            completedAt: completedAt,
            evidenceCutoff: cutoff,
            evidenceCount: count,
            episodeEventID: nil,
            basisFingerprint: nil,
            usedSnapshot: usedSnapshot,
            notification: notification,
            errorSummary: error,
            trigger: nil,
            attemptID: nil
        )
    }

    func testOverviewSeparatesOnlyCompletedRealtimeFromLegacySnapshotAndFailures() {
        let real = makeEntry("real", source: .realtimeAssessment, outcome: .completed,
                         status: .similar, evaluatedAt: base + 40, completedAt: base + 41,
                         cutoff: base + 20, count: 4)
        let failed = makeEntry("failed", source: .realtimeAssessment, outcome: .failed,
                           evaluatedAt: base + 30, completedAt: base + 31, error: "超时")
        let cancelled = makeEntry("cancel", source: .realtimeAssessment, outcome: .cancelled,
                              evaluatedAt: base + 50, completedAt: base + 51)
        let timedOut = makeEntry("timeout", source: .realtimeAssessment, outcome: .timedOut,
                             evaluatedAt: base + 60, completedAt: base + 61)
        let legacy = makeEntry("legacy", source: .legacySnapshot, outcome: .legacy,
                           status: .similar, completedAt: base + 11, cutoff: base + 10)
        let snapshot = makeEntry("snapshot", source: .snapshotRecompute, outcome: .completed,
                             status: .similar, evaluatedAt: base + 25, completedAt: base + 26,
                             cutoff: base + 22, count: 2)

        let overview = PhoneStatusHistoryJournalOverview.make(entries: [real, failed, cancelled, timedOut, legacy, snapshot], recentLimit: 3)
        XCTAssertEqual(overview.chartableRealtime, 1)
        XCTAssertEqual(overview.realtimeCompleted, 1)
        XCTAssertEqual(overview.realtimeFailed, 1)
        XCTAssertEqual(overview.realtimeCancelled, 1)
        XCTAssertEqual(overview.realtimeTimedOut, 1)
        XCTAssertEqual(overview.legacySnapshot, 1)
        XCTAssertEqual(overview.snapshotRecompute, 1)
        XCTAssertEqual(overview.recent.map { $0.recordKey }, ["timeout", "cancel", "real"])
        XCTAssertTrue(overview.summaryText.contains("可画入图表 1 条"))
        XCTAssertTrue(overview.summaryText.contains("旧版快照 1 条"))
        XCTAssertTrue(overview.summaryText.contains("事后快照复算 1 条"))
        XCTAssertEqual(PhoneStatusHistoryJournalOverview.make(entries: [failed, cancelled]).chartableRealtime, 0)
        XCTAssertFalse(failed.isChartableRealtimePoint)
        XCTAssertFalse(snapshot.isChartableRealtimePoint)
        XCTAssertFalse(legacy.isChartableRealtimePoint)
        XCTAssertTrue(real.isChartableRealtimePoint)
    }

    func testLegacyAndSnapshotNeverUseTheirTimesAsRealtimeEvaluation() {
        let legacy = makeEntry("legacy", source: .legacySnapshot, outcome: .legacy,
                           status: nil, completedAt: base + 12, cutoff: base)
        let legacyText = PhoneStatusHistoryJournalText.timing(legacy, calendar: calendar)
        XCTAssertTrue(legacyText.contains("评估时刻未记录"))
        XCTAssertTrue(legacyText.contains("不拿快照时间代替"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.headline(legacy).contains("旧版快照"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.headline(legacy).contains("旧记录（未观测）"))

        let snapshot = makeEntry("snapshot", source: .snapshotRecompute, outcome: .completed,
                             status: .mildDeviation, evaluatedAt: base + 30, completedAt: base + 31,
                             cutoff: base + 20, count: 7)
        let snapshotText = PhoneStatusHistoryJournalText.timing(snapshot, calendar: calendar)
        XCTAssertTrue(snapshotText.contains("事后快照复算（非实时）"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.headline(snapshot).contains("事后快照复算"))

        let real = makeEntry("real", source: .realtimeAssessment, outcome: .failed,
                         evaluatedAt: base + 30, completedAt: nil, cutoff: nil)
        let realText = PhoneStatusHistoryJournalText.timing(real, calendar: calendar)
        XCTAssertTrue(realText.contains("评估"))
        XCTAssertTrue(realText.contains("完成 未记录"))
        XCTAssertTrue(realText.contains("证据截止 未记录"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.headline(real).contains("实时判定"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.headline(real).contains("失败"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.headline(real).contains("无判定"))
    }

    func testNullNotificationAndEvidenceCountsRenderUnobservedRatherThanZeroOrDelivered() {
        let observation = PhoneStatusNotificationObservation(
            authorization: "authorized", suppressionReasons: [],
            suppressionCount: nil, submittedCount: 2, failedCount: 1,
            pendingRetryCount: nil, errorSummary: "错误占位"
        )
        let real = makeEntry("real", source: .realtimeAssessment, outcome: .completed,
                         status: .abstained, evaluatedAt: base, completedAt: base,
                         cutoff: base, count: nil, usedSnapshot: nil,
                         notification: observation, error: "通知提交失败")
        let evidence = PhoneStatusHistoryJournalText.evidence(real)
        XCTAssertTrue(evidence.contains("未观测"))
        XCTAssertFalse(evidence.contains("样本计数 0"))
        XCTAssertTrue(evidence.contains("未记录"))
        let notification = PhoneStatusHistoryJournalText.notification(real) ?? ""
        XCTAssertTrue(notification.contains("已授权"))
        XCTAssertTrue(notification.contains("抑制 未观测 条"))
        XCTAssertTrue(notification.contains("提交成功 2"))
        XCTAssertTrue(notification.contains("提交失败 1"))
        XCTAssertTrue(notification.contains("待重试 未观测"))
        XCTAssertTrue(notification.contains("系统执行未观测"))
        XCTAssertTrue(notification.contains("送达未知"))
        XCTAssertFalse(notification.contains("已送达"))
        XCTAssertEqual(PhoneStatusHistoryJournalText.error(real), "失败/取消摘要：通知提交失败")

        let noObservation = makeEntry("none", source: .realtimeAssessment, outcome: .timedOut,
                                  evaluatedAt: base, notification: nil)
        let unknown = PhoneStatusHistoryJournalText.notification(noObservation) ?? ""
        XCTAssertTrue(unknown.contains("通知链未记录（未观测）"))
        XCTAssertTrue(unknown.contains("系统执行与送达未知"))
        XCTAssertNil(PhoneStatusHistoryJournalText.notification(
            makeEntry("old", source: .legacySnapshot, outcome: .legacy)
        ))
    }

    func testEmptyChartTextDistinguishesNoJournalFromNonRealtimeJournal() {
        let empty = PhoneStatusHistoryJournalOverview.make(entries: [])
        XCTAssertTrue(PhoneStatusHistoryJournalText.chartEmptyText(overview: empty).contains("没有已记录的状态"))
        XCTAssertTrue(empty.summaryText.contains("不能证明曾实时评估"))

        let oldOnly = PhoneStatusHistoryJournalOverview.make(entries: [
            makeEntry("legacy", source: .legacySnapshot, outcome: .legacy, status: .similar, cutoff: base),
            makeEntry("snap", source: .snapshotRecompute, outcome: .completed, status: .similar,
                  evaluatedAt: base, cutoff: base)
        ])
        let text = PhoneStatusHistoryJournalText.chartEmptyText(overview: oldOnly)
        XCTAssertTrue(text.contains("没有已完成的实时判定点"))
        XCTAssertTrue(text.contains("不补造趋势"))
        XCTAssertEqual(oldOnly.chartableRealtime, 0)
        XCTAssertEqual(oldOnly.recent.count, 2)
    }

    func testJournalOverviewUsesSameInclusiveWindowAndPolicyAsChart() {
        let start = base.addingTimeInterval(100)
        let end = base.addingTimeInterval(300)
        let window = DateInterval(start: start, end: end)
        let atStart = makeEntry("realtime-start", source: .realtimeAssessment, outcome: .completed,
                                status: .similar, evaluatedAt: base + 80, completedAt: base + 101,
                                cutoff: start, count: 2)
        let failedAtEnd = makeEntry("failed-end", source: .realtimeAssessment, outcome: .failed,
                                    evaluatedAt: base + 280, completedAt: base + 301,
                                    cutoff: end, error: "失败摘要")
        let legacyInside = makeEntry("legacy-inside", source: .legacySnapshot, outcome: .legacy,
                                     status: .similar, cutoff: base + 200)
        let snapshotInside = makeEntry("snapshot-inside", source: .snapshotRecompute, outcome: .completed,
                                       status: .similar, evaluatedAt: base + 180, completedAt: base + 190,
                                       cutoff: base + 170, count: 3)
        let before = makeEntry("before", source: .realtimeAssessment, outcome: .completed,
                               status: .mildDeviation, evaluatedAt: start - 1, cutoff: start - 1)
        let after = makeEntry("after", source: .realtimeAssessment, outcome: .completed,
                              status: .obviousDeviation, evaluatedAt: end + 1, cutoff: end + 1)
        let otherRule = makeEntry("other-rule", source: .realtimeAssessment, outcome: .completed,
                                  status: .obviousDeviation, evaluatedAt: base + 150, cutoff: base + 150,
                                  policyVersion: "other-policy")
        let all = [atStart, failedAtEnd, legacyInside, snapshotInside, before, after, otherRule]

        let visible = PhoneHistorySelectionLogic.visibleJournalEntries(all, policyVersion: "policy-test", window: window)
        XCTAssertEqual(Set(visible.map { $0.recordKey }), ["realtime-start", "failed-end", "legacy-inside", "snapshot-inside"])
        let overview = PhoneStatusHistoryJournalOverview.make(entries: visible)
        XCTAssertEqual(overview.chartableRealtime, 1, "窗口边界内实时完成点才能计入图表摘要")
        XCTAssertEqual(overview.realtimeCompleted, 1)
        XCTAssertEqual(overview.realtimeFailed, 1)
        XCTAssertEqual(overview.legacySnapshot, 1)
        XCTAssertEqual(overview.snapshotRecompute, 1)
        XCTAssertEqual(Set(overview.recent.map { $0.recordKey }), Set(visible.map { $0.recordKey }))
        XCTAssertFalse(overview.summaryText.contains("其他规则"))
        let narrow = PhoneHistorySelectionLogic.visibleJournalEntries(all, policyVersion: "policy-test", window: DateInterval(start: base + 500, end: base + 600))
        XCTAssertTrue(narrow.isEmpty)
        let narrowOverview = PhoneStatusHistoryJournalOverview.make(entries: narrow)
        XCTAssertTrue(narrowOverview.recent.isEmpty)
        XCTAssertTrue(narrowOverview.summaryText.contains("尚无评估历史记录"))
        XCTAssertTrue(PhoneStatusHistoryJournalText.chartEmptyText(overview: narrowOverview).contains("所选范围内没有已记录的状态"))
    }

    /// 011q-16：唯一一份点选详情须按来源显示记录时间或计算时间，不以邻近点冒充。
    func testSelectedPointDetailShowsRecordOrComputeTimeBySource() {
        let asOf = base + 600
        let real = PhoneStatusTimelinePoint(
            asOf: asOf, statusRaw: DeviationStatus.mildDeviation.rawValue, source: .realtime,
            realtimeRecordKey: "realtime-test", recordedAt: base + 900, realtimeComputedAt: base + 1_200
        )
        let realText = PhoneStatusHistoryJournalText.selectedPointDetail(real, calendar: calendar)
        XCTAssertEqual(realText, "所选时点已记录：轻微偏离 · 时间 \(PhoneStatusFormat.dateTime(asOf, calendar: calendar)) · 来源 实时 · 记录时间 \(PhoneStatusFormat.dateTime(base + 900, calendar: calendar))")
        XCTAssertTrue(realText.contains("来源 实时"))
        XCTAssertFalse(realText.contains("计算时间"))
        XCTAssertFalse(realText.contains("补算"))

        let computedAt = base + 1_800
        let backfill = PhoneStatusBackfillPoint(
            targetAt: asOf, computedAt: computedAt, statusRaw: DeviationStatus.obviousDeviation.rawValue,
            abstentionReasonRaw: nil, score: 90, bandRaw: nil, policyVersion: "policy-test",
            ruleFingerprint: "rule", inputFingerprint: "input", evidenceCount: 4, latestEvidenceAt: base + 500
        )
        let backfillPoint = PhoneStatusTimelinePoint(
            asOf: asOf, statusRaw: backfill.statusRaw, source: .backfill,
            backfill: backfill, recordedAt: base + 2_400
        )
        let backfillText = PhoneStatusHistoryJournalText.selectedPointDetail(backfillPoint, calendar: calendar)
        XCTAssertEqual(backfillText, "所选时点已记录：明显偏离 · 时间 \(PhoneStatusFormat.dateTime(asOf, calendar: calendar)) · 来源 补算（只读） · 计算时间 \(PhoneStatusFormat.dateTime(computedAt, calendar: calendar))")
        XCTAssertTrue(backfillText.contains("来源 补算（只读）"))
        XCTAssertFalse(backfillText.contains("记录时间"))
        XCTAssertFalse(backfillText.contains(PhoneStatusFormat.dateTime(base + 2_400, calendar: calendar)))

        let unknown = PhoneStatusTimelinePoint(
            asOf: asOf, statusRaw: "legacy-unknown", source: .realtime, recordedAt: base + 900
        )
        let abstainedText = PhoneStatusHistoryJournalText.selectedPointDetail(unknown, calendar: calendar)
        XCTAssertTrue(abstainedText.contains("所选时点已记录：证据不足"))
        XCTAssertFalse(abstainedText.contains("legacy-unknown"))

        let noRecordedTime = PhoneStatusTimelinePoint(asOf: asOf, statusRaw: DeviationStatus.similar.rawValue, source: .realtime)
        let fallbackText = PhoneStatusHistoryJournalText.selectedPointDetail(noRecordedTime, calendar: calendar)
        XCTAssertTrue(fallbackText.contains("来源 实时"))
        XCTAssertTrue(fallbackText.contains("记录时间 \(PhoneStatusFormat.dateTime(asOf, calendar: calendar))"))
        XCTAssertFalse(fallbackText.contains("计算时间"))
    }
}
