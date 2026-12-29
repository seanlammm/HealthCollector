import XCTest
@testable import HealthSyncCore
import Foundation

/// 011r-1：当日重建测试按“六项动态基线 + 综合分”的规则重做夹具。
/// 历史由 5 天 × 每天 8 个 5 分钟格组成，值交替 50/70 → M=60，MAD=10，1.4826×MAD=14.826。
final class PhoneStatusDayReconstructionTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    /// z = 2 → 分数 80 → 明显偏离。
    private let highValue = 60 + 2 * 1.4826 * 10
    private let typicalValue = 60.0

    private func date(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0
    ) -> Date {
        calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    private func observation(
        _ id: String,
        metric: BaselineMetric = .heartRate,
        value: Double,
        at when: Date,
        arrivalAt: Date? = nil,
        sampleEndedAt: Date? = nil
    ) -> BaselineObservation {
        BaselineObservation(
            id: id, metric: metric, value: value, sampledAt: when,
            sampleEndedAt: sampleEndedAt, arrivalAt: arrivalAt
        )
    }

    /// 这组 011r-1/011r-3 重建测试只提供心率，固定使用旧 candidateV1；双指标方案五另有独立测试。
    private func legacyBuild(
        observations: [BaselineObservation], asOf: Date, calendar: Calendar,
        maxEvaluatedSegments: Int = PhoneStatusDayReconstructionBuilder.defaultMaxEvaluatedSegments
    ) -> PhoneStatusDayReconstruction {
        PhoneStatusDayReconstructionBuilder.build(
            observations: observations, asOf: asOf, calendar: calendar,
            scorePolicy: .candidateV1, maxEvaluatedSegments: maxEvaluatedSegments
        )
    }

    /// 每天在给定钟点（本地分钟）起生成 8 个 5 分钟格，覆盖最近 5 个完整历史日。
    private func scoreHistory(_ asOf: Date, startMinutes: [Int], days: Int = 5) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        let start = calendar.startOfDay(for: asOf)
        for day in 1...days {
            let dayStart = calendar.date(byAdding: .day, value: -day, to: start)!
            for (setIndex, minute) in startMinutes.enumerated() {
                for cell in 0..<8 {
                    let at = calendar.date(byAdding: .minute, value: minute + cell * 5, to: dayStart)!
                    let value = cell.isMultiple(of: 2) ? 50.0 : 70.0
                    result.append(observation(
                        "history-hr-\(day)-\(setIndex)-\(cell)", value: value, at: at
                    ))
                }
            }
        }
        return result
    }

    private func status(at when: Date, in reconstruction: PhoneStatusDayReconstruction) -> DeviationStatus? {
        reconstruction.intervals.first { $0.start <= when && when < $0.end }?.status
    }

    private func statistics(
        _ reconstruction: PhoneStatusDayReconstruction, asOf: Date
    ) -> PhoneStatusPeriodStatistics {
        PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: asOf, calendar: calendar,
            intervals: reconstruction.intervals, episodes: reconstruction.episodes,
            uncomputedSeconds: reconstruction.uncomputedSeconds,
            metricSummaries: reconstruction.metricSummaries,
            deviationEvents: reconstruction.deviationEvents
        )
    }

    func testRebuildsWholeLocalDayAndNewObviousEpisode() {
        let asOf = date(2026, 12, 16, 10, 30)
        let early = date(2026, 12, 16, 9, 0)
        let late = date(2026, 12, 16, 10, 29)
        // 早段样本在 09:00 钟点附近；晚段样本在 10:29 钟点附近，各自有 5 天 × 8 格基线。
        let observations = scoreHistory(asOf, startMinutes: [8 * 60 + 30, 9 * 60 + 30]) + [
            observation("morning-hr", value: typicalValue, at: early),
            observation("late-hr", value: highValue, at: late)
        ]
        let rebuilt = legacyBuild(
            observations: observations, asOf: asOf, calendar: calendar
        )

        XCTAssertEqual(rebuilt.windowStart, date(2026, 12, 16, 0, 0))
        XCTAssertEqual(rebuilt.windowEnd, asOf)
        XCTAssertTrue(rebuilt.isComplete)
        XCTAssertEqual(rebuilt.uncomputedSeconds, 0, accuracy: 0.5)
        XCTAssertGreaterThan(rebuilt.evaluatedSegmentCount, 0)
        XCTAssertEqual(status(at: date(2026, 12, 16, 9, 0), in: rebuilt), .similar)
        XCTAssertEqual(status(at: date(2026, 12, 16, 10, 29, 30), in: rebuilt), .obviousDeviation)

        XCTAssertEqual(rebuilt.newObviousEpisodeCount, 1)
        XCTAssertEqual(rebuilt.carriedInEpisodeCount, 0)
        // 事件开始时间取首次达 80 分的判定时点（分段中点 10:29:30），不是采样时刻。
        XCTAssertEqual(rebuilt.newEpisodeSpanSeconds, 30, accuracy: 1)
        let event = rebuilt.deviationEvents.first
        XCTAssertEqual(event?.triggerMetrics, [.heartRate])
        XCTAssertEqual(event?.direction, .higher)
        XCTAssertFalse(event?.isCarriedIn ?? true)
        XCTAssertTrue(event?.isOngoing ?? false)
        XCTAssertEqual(event?.clippedStart, date(2026, 12, 16, 10, 29, 30))
        XCTAssertEqual(event?.clippedEnd, asOf)

        let hr = rebuilt.metricSummaries.first { $0.metric == .heartRate }
        XCTAssertEqual(hr?.sampleCount, 2)
        XCTAssertEqual(hr?.firstValue, typicalValue)
        XCTAssertEqual(hr?.latestValue, highValue)
        XCTAssertEqual(hr?.change, highValue - typicalValue)
        XCTAssertEqual(hr?.unit, "count/min")
        let sdnn = rebuilt.metricSummaries.first { $0.metric == .hrvSDNN }
        let rmssd = rebuilt.metricSummaries.first { $0.metric == .hrvRMSSD }
        XCTAssertEqual(sdnn?.sampleCount, 0)
        XCTAssertEqual(rmssd?.sampleCount, 0, "每日回顾仍保留 RMSSD 摘要；它不参与 011r-1 评分或触发")
        XCTAssertEqual(rmssd?.unit, BaselineMetric.hrvRMSSD.canonicalUnit)
        XCTAssertNil(sdnn?.change)

        let stats = statistics(rebuilt, asOf: asOf)
        let valid = rebuilt.intervals.reduce(0.0) { total, interval in
            PhoneStatusStatisticsBuilder.monitoringStatuses.contains(interval.status)
                ? total + interval.end.timeIntervalSince(interval.start) : total
        }
        XCTAssertEqual(stats.validMonitoredSeconds, valid, accuracy: 1)
        // 状态按 60 秒分段记录（10:29–10:30 整段）；事件跨度从首次判定时点 10:29:30 起算 30 秒。
        XCTAssertEqual(stats.statusSeconds[.obviousDeviation] ?? 0, 60, accuracy: 1)
        XCTAssertEqual(stats.newObviousEpisodeCount, 1)
        XCTAssertEqual(stats.newObviousEpisodeSpanSeconds, 30, accuracy: 1)
        XCTAssertEqual(
            stats.validMonitoredSeconds + stats.abstainedSeconds + stats.missingSeconds + stats.uncomputedSeconds,
            asOf.timeIntervalSince(rebuilt.windowStart), accuracy: 1
        )
        XCTAssertEqual(stats.coverageFraction, valid / asOf.timeIntervalSince(rebuilt.windowStart), accuracy: 0.0001)
    }

    func testChangingEarlySamplesChangesWholeDayButKeepsLate15WindowFixed() throws {
        let asOf = date(2026, 12, 16, 14, 39)
        let earlyAt = date(2026, 12, 16, 8, 0)
        let lateAt = date(2026, 12, 16, 14, 30)
        let lateSample = observation("fixed-late", value: highValue, at: lateAt)
        let earlyTypical = observation("early-a", value: typicalValue, at: earlyAt)
        let earlyHigh = observation("early-b", value: highValue, at: earlyAt)
        // 早段 08:00 与晚段 14:30 两种钟点各有 5 天 × 8 格基线。
        let history = scoreHistory(asOf, startMinutes: [7 * 60 + 30, 14 * 60])

        let a = legacyBuild(
            observations: history + [earlyTypical, lateSample], asOf: asOf, calendar: calendar
        )
        let b = legacyBuild(
            observations: history + [earlyHigh, lateSample], asOf: asOf, calendar: calendar
        )

        XCTAssertEqual(a.windowEnd.timeIntervalSince(a.windowStart), 879 * 60, accuracy: 0.5)
        XCTAssertEqual(b.windowEnd.timeIntervalSince(b.windowStart), 879 * 60, accuracy: 0.5)
        XCTAssertEqual(status(at: date(2026, 12, 16, 9, 0), in: a), .similar)
        XCTAssertEqual(status(at: date(2026, 12, 16, 9, 0), in: b), .obviousDeviation)
        XCTAssertEqual(status(at: date(2026, 12, 16, 14, 35), in: a), .obviousDeviation)
        XCTAssertEqual(status(at: date(2026, 12, 16, 14, 35), in: b), .obviousDeviation)
        // 011r-3：变体 b 的早段明显偏离证据 12:00 过期，缺口满 60 分钟后
        // 于 13:00 以证据中断关闭；14:30 新样本是另一个事件，不能接续旧案。
        XCTAssertEqual(a.newObviousEpisodeCount, 1)
        XCTAssertEqual(b.newObviousEpisodeCount, 2)
        XCTAssertEqual(b.deviationEvents.first?.endReason, .evidenceInterrupted)
        XCTAssertEqual(try XCTUnwrap(b.deviationEvents.first?.endedAt), date(2026, 12, 16, 13, 0))
        let interruption = try XCTUnwrap(b.deviationEvents.first?.evidenceInterruptions?.first)
        XCTAssertEqual(b.deviationEvents.first?.evidenceInterruptions?.count, 1)
        XCTAssertEqual(interruption.startedAt, date(2026, 12, 16, 12, 0))
        XCTAssertEqual(interruption.markedAt, date(2026, 12, 16, 12, 30))
        XCTAssertEqual(interruption.endedAt, date(2026, 12, 16, 13, 0))
        XCTAssertEqual(b.deviationEvents.last?.evidenceStartedAt, date(2026, 12, 16, 14, 30, 30))
        XCTAssertEqual(b.deviationEvents.last?.endReason, nil)
        XCTAssertTrue(b.deviationEvents.allSatisfy { $0.source == .historyReconstruction })
        XCTAssertEqual(a.metricSummaries.first { $0.metric == .heartRate }?.latestValue, highValue)
        XCTAssertEqual(b.metricSummaries.first { $0.metric == .heartRate }?.latestValue, highValue)
        XCTAssertEqual(a.metricSummaries.first { $0.metric == .heartRate }?.firstValue, typicalValue)
        XCTAssertEqual(b.metricSummaries.first { $0.metric == .heartRate }?.firstValue, highValue)

        let stats = statistics(a, asOf: asOf)
        XCTAssertEqual(stats.windowStart, a.windowStart)
        XCTAssertEqual(stats.windowEnd, asOf)
        XCTAssertEqual(stats.coverageFraction, stats.validMonitoredSeconds / (879 * 60), accuracy: 0.0001)
    }

    func testCrossMidnightSampleStartsEpisodeAtFirstDetectionTime() {
        let asOf = date(2026, 12, 16, 10, 30)
        // 钟点窗口跨午夜：00:00 样本的 ±60 分钟带为 [23:00, 01:00)，须能命中昨天的 23:00–23:35 历史格。
        // 首次判定在 00:00:30，事件起点取判定时点而不是采样时刻。
        let observations = scoreHistory(asOf, startMinutes: [23 * 60]) + [
            observation("midnight-hr", value: highValue, at: date(2026, 12, 16, 0, 0))
        ]
        let rebuilt = legacyBuild(
            observations: observations, asOf: asOf, calendar: calendar
        )

        XCTAssertEqual(rebuilt.newObviousEpisodeCount, 1)
        XCTAssertEqual(rebuilt.carriedInEpisodeCount, 0)
        let event = rebuilt.deviationEvents.first
        XCTAssertEqual(event?.isCarriedIn, false)
        XCTAssertEqual(event?.evidenceStartedAt, date(2026, 12, 16, 0, 0, 30))
        XCTAssertEqual(event?.clippedStart, date(2026, 12, 16, 0, 0, 30))
        XCTAssertGreaterThan(event?.spanSeconds ?? 0, 0)
        XCTAssertLessThanOrEqual(event?.clippedEnd ?? asOf, asOf)
        XCTAssertEqual(status(at: date(2026, 12, 16, 0, 30), in: rebuilt), .obviousDeviation)
        XCTAssertNil(status(at: date(2026, 12, 16, 10, 0), in: rebuilt), "过期后不能继续有效；末 15 分钟仅为证据不足")
        XCTAssertEqual(status(at: date(2026, 12, 16, 10, 20), in: rebuilt), .abstained)
    }

    func testLateArrivalIsOnlyVisibleAfterArrivalTime() {
        let asOf = date(2026, 12, 16, 10, 30)
        let earlyAt = date(2026, 12, 16, 8, 0)
        let sampledAt = date(2026, 12, 16, 10, 20)
        let arrivedAt = date(2026, 12, 16, 10, 25)
        let arrived = observation(
            "late-arrival", value: highValue, at: sampledAt, arrivalAt: arrivedAt
        )
        let observations = scoreHistory(asOf, startMinutes: [7 * 60 + 30, 9 * 60 + 50]) + [
            observation("morning", value: typicalValue, at: earlyAt), arrived
        ]
        let rebuilt = legacyBuild(
            observations: observations, asOf: asOf, calendar: calendar
        )
        XCTAssertEqual(status(at: date(2026, 12, 16, 10, 22), in: rebuilt), .similar)
        XCTAssertEqual(status(at: date(2026, 12, 16, 10, 26), in: rebuilt), .obviousDeviation)
    }

    func testUncomputedTailRemainsExplicitAndEventsStopAtEvaluatedBoundary() {
        let asOf = date(2026, 12, 16, 10, 30)
        let early = date(2026, 12, 16, 0, 10)
        // 00:10 的样本位于午夜后 00:00–00:35 历史格钟点范围内。
        let observations = scoreHistory(asOf, startMinutes: [0]) + [
            observation("high-after-midnight", value: highValue, at: early)
        ]
        let rebuilt = legacyBuild(
            observations: observations, asOf: asOf, calendar: calendar,
            maxEvaluatedSegments: 20
        )

        XCTAssertFalse(rebuilt.isComplete)
        XCTAssertGreaterThan(rebuilt.uncomputedSeconds, 0)
        XCTAssertEqual(rebuilt.evaluatedSegmentCount, 20)
        let stoppedAt = asOf.addingTimeInterval(-rebuilt.uncomputedSeconds)
        XCTAssertTrue(rebuilt.intervals.allSatisfy { $0.end <= stoppedAt })
        XCTAssertTrue(rebuilt.deviationEvents.allSatisfy { $0.clippedEnd <= stoppedAt })
        XCTAssertEqual(rebuilt.deviationEvents.first?.clippedEnd, stoppedAt)
        XCTAssertEqual(rebuilt.newObviousEpisodeCount, 1)

        let stats = statistics(rebuilt, asOf: asOf)
        XCTAssertEqual(stats.uncomputedSeconds, rebuilt.uncomputedSeconds, accuracy: 0.5)
        XCTAssertEqual(stats.missingSeconds, max(0, asOf.timeIntervalSince(rebuilt.windowStart) - stats.validMonitoredSeconds - stats.abstainedSeconds - stats.uncomputedSeconds), accuracy: 1)
        XCTAssertEqual(stats.missingSeconds, 600, accuracy: 1, "00:00–00:10 无新鲜证据已算作缺测；60 秒网格到 00:20 的评估上限后，余下 610 分钟只能记尚未计算")
        XCTAssertEqual(
            stats.validMonitoredSeconds + stats.abstainedSeconds + stats.missingSeconds + stats.uncomputedSeconds,
            asOf.timeIntervalSince(rebuilt.windowStart), accuracy: 1
        )
    }

    func testEmptyObservationsKeepRecentAbstentionAndEarlierMissing() {
        let asOf = date(2026, 12, 16, 10, 30)
        let rebuilt = legacyBuild(
            observations: [], asOf: asOf, calendar: calendar
        )
        let stats = statistics(rebuilt, asOf: asOf)
        XCTAssertEqual(stats.validMonitoredSeconds, 0)
        XCTAssertEqual(stats.abstainedSeconds, 900, accuracy: 1)
        XCTAssertEqual(stats.missingSeconds, asOf.timeIntervalSince(rebuilt.windowStart) - 900, accuracy: 1)
        XCTAssertEqual(rebuilt.uncomputedSeconds, 0)
        XCTAssertTrue(rebuilt.isComplete)
        XCTAssertTrue(rebuilt.deviationEvents.isEmpty, "未取得历史权限/没有任何历史读数时不能构造历史来源事件")
        XCTAssertTrue(rebuilt.episodes.isEmpty)
    }
}


final class ScheduledSelfRatingReviewPromptsTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        value.locale = Locale(identifier: "en_US_POSIX")
        return value
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func preparedState() -> ScheduledSelfRatingState {
        var state = ScheduledSelfRatingState()
        _ = ScheduledSelfRatingScheduleEngine.reconcile(
            state: &state, now: date(2026, 12, 20, 4, 0), ratingCompletionTimes: [],
            calendar: calendar, selectDuePrompt: false
        )
        return state
    }

    private func rating(at createdAt: Date, promptID: String?) -> SubjectiveRatingRecord {
        SubjectiveRatingRecord(
            createdAt: createdAt, occurredAt: createdAt, psychologicalStress: .moderate,
            context: .scheduledPrompt, scheduledPromptEventID: promptID
        )
    }

    private func promptID(for decision: ScheduledSelfRatingDecision) -> String {
        ScheduledSelfRatingNotificationContract.promptEventID(forPlanID: decision.plan.id)
    }

    func testExplicitPromptLinkCountsOnlyActiveRatingAndWithdrawalClearsCompletion() {
        let state = preparedState()
        let decision = state.decisions.first { $0.scheduledAt != nil }!
        let promptID = promptID(for: decision)
        let createdAt = decision.scheduledAt!.addingTimeInterval(60)
        let active = rating(at: createdAt, promptID: promptID)
        let scheduledCount = state.decisions.filter { $0.scheduledAt != nil }.count
        let asOf = date(2026, 12, 20, 15, 0)

        let prompts = ScheduledSelfRatingReviewPrompts.make(
            schedule: state, ratings: [active], asOf: asOf, calendar: calendar
        )
        XCTAssertEqual(prompts.count, scheduledCount)
        XCTAssertEqual(prompts.first { $0.id == promptID }?.completedAt, createdAt)
        XCTAssertNil(prompts.first { $0.id != promptID }?.completedAt)

        let tooEarly = ScheduledSelfRatingReviewPrompts.make(
            schedule: state, ratings: [active], asOf: createdAt.addingTimeInterval(-1), calendar: calendar
        )
        XCTAssertNil(tooEarly.first { $0.id == promptID }?.completedAt, "未到记录创建时间的查看截止点不能计入完成")

        var withdrawn = active
        XCTAssertTrue(withdrawn.withdraw(at: createdAt.addingTimeInterval(10)))
        let afterWithdraw = ScheduledSelfRatingReviewPrompts.make(
            schedule: state, ratings: [withdrawn], asOf: asOf, calendar: calendar
        )
        XCTAssertNil(afterWithdraw.first { $0.id == promptID }?.completedAt)
    }

    func testResolvedSkipOrSleepIsNotCompletionWithoutActiveRating() {
        var state = preparedState()
        let decision = state.decisions.first { $0.scheduledAt != nil }!
        state.resolvedPlanIDs.append(decision.plan.id)
        let prompts = ScheduledSelfRatingReviewPrompts.make(
            schedule: state, ratings: [], asOf: date(2026, 12, 20, 15, 0), calendar: calendar
        )
        XCTAssertNil(prompts.first { $0.id == promptID(for: decision) }?.completedAt)
    }

    func testLegacyScheduledRatingWithoutLinkFallsBackToResolvedPlanWindow() {
        var state = preparedState()
        let decision = state.decisions.first { $0.scheduledAt != nil }!
        let promptID = promptID(for: decision)
        let createdAt = decision.scheduledAt!.addingTimeInterval(60)
        let legacy = rating(at: createdAt, promptID: nil)
        state.resolvedPlanIDs.append(decision.plan.id)

        let linked = ScheduledSelfRatingReviewPrompts.make(
            schedule: state, ratings: [legacy], asOf: date(2026, 12, 20, 15, 0), calendar: calendar
        )
        XCTAssertEqual(linked.first { $0.id == promptID }?.completedAt, createdAt)

        state.resolvedPlanIDs.removeAll()
        let unresolved = ScheduledSelfRatingReviewPrompts.make(
            schedule: state, ratings: [legacy], asOf: date(2026, 12, 20, 15, 0), calendar: calendar
        )
        XCTAssertNil(unresolved.first { $0.id == promptID }?.completedAt, "只有 resolved 记录不能当作有评分")
    }
}
