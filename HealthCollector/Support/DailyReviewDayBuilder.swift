import Foundation
import HealthSyncCore

/// T-011-11（DEF-011-003）：按本地自然日重建历史一天的每日回顾快照。
/// 统计窗口为 [当天 00:00, 次日 00:00)；传入 Builder 的记录先做半开区间过滤，
/// 避免恰好落在午夜边界的记录被相邻两天重复计入。
enum DailyReviewDayBuilder {
    static func build(
        dayStart: Date,
        data: PhoneStatusScreenData,
        reviewPrompts: [PhoneStatusPromptCompletion],
        feedback: DailyReviewFeedback?,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> DailyReviewSnapshot? {
        let calendar = data.calendar
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart),
              dayEnd > dayStart else { return nil }
        let inDay: (Date) -> Bool = { $0 >= dayStart && $0 < dayEnd }
        let dayRatings = data.ratings.filter { inDay($0.latestOccurredAt) }
        let dayPrompts = reviewPrompts.filter { inDay($0.dueAt) }
        let daySleepAnswers = data.resolvedSleepAnswers.filter {
            inDay($0.originalReminderAt ?? $0.answeredAt)
        }
        let dayChanges = data.baselineChanges.filter { inDay($0.at) }
        // 重建只读取该自然日之前与当天尚未到次日的样本；次日 00:00 的样本归次日。
        let observationsForReconstruction = data.observations.filter { $0.sampledAt < dayEnd }
        let reconstruction = PhoneStatusDayReconstructionBuilder.build(
            observations: observationsForReconstruction,
            asOf: dayEnd,
            calendar: calendar,
            wakeAnchors: [],
            confirmedExclusions: data.confirmedExclusions,
            dayStart: dayStart,
            shouldCancel: shouldCancel
        )
        if shouldCancel() { return nil }
        let statistics = PhoneStatusStatisticsBuilder.build(
            period: .today,
            asOf: dayEnd,
            calendar: calendar,
            intervals: reconstruction.intervals,
            ratings: dayRatings,
            prompts: dayPrompts,
            episodes: reconstruction.episodes,
            baselineChanges: dayChanges,
            sleepAnswers: daySleepAnswers,
            uncomputedSeconds: reconstruction.uncomputedSeconds,
            metricSummaries: reconstruction.metricSummaries,
            deviationEvents: reconstruction.deviationEvents,
            explicitWindow: DateInterval(start: dayStart, end: dayEnd),
            deviceRoundLedger: data.deviceRoundLedger
        )
        return DailyReviewBuilder.build(
            statistics: statistics,
            timeline: nil,
            ratings: dayRatings,
            prompts: dayPrompts,
            sleepAnswers: daySleepAnswers,
            feedback: feedback,
            isFixture: data.isFixture,
            generatedAt: data.asOf,
            timeZoneIdentifier: calendar.timeZone.identifier,
            calendar: calendar,
            deviceRoundLedger: data.deviceRoundLedger
        )
    }

    /// 导出历史一天时按需读取该自然日的明细，重建与所选日期完全一致的窗口时间线。
    /// 返回 nil 表示日期无法推进或被取消；只供导出/展开使用，首屏不调用。
    static func timelineEvents(
        dayStart: Date,
        data: PhoneStatusScreenData,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> [DailyReviewTimelineEvent]? {
        let calendar = data.calendar
        guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart), dayEnd > dayStart else { return nil }
        let window = DateInterval(start: dayStart, end: dayEnd)
        let index = PhoneCurveWindowIndex(
            observations: data.observations,
            range: .allDay,
            window: window,
            lookbackSeconds: DeviationPolicy.acuteFreshnessWindowSeconds
        )
        let metricPoints = index.lookbackObservations().map {
            PhoneTimelineMetricPoint(
                id: $0.id, metric: $0.metric, at: $0.sampledAt, value: $0.value, arrivedAt: $0.arrivalAt
            )
        }
        let inDay: (Date) -> Bool = { $0 >= dayStart && $0 < dayEnd }
        let dayRatings = data.ratings.filter { inDay($0.latestOccurredAt) }
        let reconstruction = PhoneStatusDayReconstructionBuilder.build(
            observations: data.observations.filter { $0.sampledAt < dayEnd },
            asOf: dayEnd,
            calendar: calendar,
            wakeAnchors: [],
            confirmedExclusions: data.confirmedExclusions,
            dayStart: dayStart,
            shouldCancel: shouldCancel
        )
        if shouldCancel() { return nil }
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window,
            episodes: reconstruction.episodes,
            ratings: dayRatings,
            activities: data.activitySpans,
            metricPoints: metricPoints,
            freshnessWindowSeconds: DeviationPolicy.acuteFreshnessWindowSeconds,
            coverageIntervals: reconstruction.intervals,
            uncomputedSeconds: reconstruction.uncomputedSeconds,
            dayDeviationEvents: reconstruction.deviationEvents,
            coverageDomainStart: dayStart
        )
        return DailyReviewBuilder.timelineEvents(timeline: timeline, windowStart: dayStart, windowEnd: dayEnd)
    }

}
