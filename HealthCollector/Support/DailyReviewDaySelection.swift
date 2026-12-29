import Foundation
import HealthSyncCore

/// T-011-11（DEF-011-003）：每日回顾的本地自然日可选范围。
/// 只从状态页已经持有的快照数据派生，不额外查询数据库，也不触发全量重算。
struct DailyReviewDayAvailability: Equatable, Sendable {
    let calendar: Calendar
    /// 今天（以快照的 asOf 所在本地自然日为准）的 00:00。
    let todayStart: Date
    /// 最早有记录的自然日 00:00；没有任何记录时为 nil。
    let earliestRecordDayStart: Date?
    /// 至少有一条已保存记录的自然日（本地 00:00）集合。
    let recordDays: Set<Date>

    init(data: PhoneStatusScreenData) {
        let calendar = data.calendar
        self.calendar = calendar
        let today = calendar.startOfDay(for: data.asOf)
        self.todayStart = today
        var days = Set<Date>()
        func record(_ date: Date?) {
            guard let date else { return }
            let day = calendar.startOfDay(for: date)
            if day <= today { days.insert(day) }
        }
        for observation in data.observations { record(observation.sampledAt) }
        for rating in data.ratings where rating.state == .active { record(rating.latestOccurredAt) }
        for span in data.activitySpans { record(span.start) }
        for episode in data.episodes { record(episode.startedAt) }
        for prompt in data.prompts {
            record(prompt.dueAt)
            record(prompt.completedAt)
        }
        for change in data.baselineChanges { record(change.at) }
        for answer in data.resolvedSleepAnswers { record(answer.originalReminderAt ?? answer.answeredAt) }
        record(data.pendingPrompt?.dueAt)
        self.recordDays = days
        self.earliestRecordDayStart = days.min()
    }

    /// 没有任何记录时只有今天可选。
    var lowestSelectableDay: Date { earliestRecordDayStart ?? todayStart }
    var selectableRange: ClosedRange<Date> { lowestSelectableDay...todayStart }

    func isSelectable(_ day: Date) -> Bool {
        let normalized = calendar.startOfDay(for: day)
        return normalized >= lowestSelectableDay && normalized <= todayStart
    }

    func hasRecords(on day: Date) -> Bool {
        recordDays.contains(calendar.startOfDay(for: day))
    }

    /// 把任意候选日期夹到可选范围（默认今天）。
    func clampedSelection(_ day: Date?) -> Date {
        guard let day else { return todayStart }
        let normalized = calendar.startOfDay(for: day)
        return min(max(normalized, lowestSelectableDay), todayStart)
    }

    /// 前一天；已在最早可选日或更早时返回 nil（越界禁用）。
    func previousDay(from day: Date) -> Date? {
        let normalized = calendar.startOfDay(for: day)
        guard normalized > lowestSelectableDay,
              let previous = calendar.date(byAdding: .day, value: -1, to: normalized),
              previous >= lowestSelectableDay else { return nil }
        return previous
    }

    /// 后一天；已在今天时返回 nil（越界禁用）。
    func nextDay(from day: Date) -> Date? {
        let normalized = calendar.startOfDay(for: day)
        guard normalized < todayStart,
              let next = calendar.date(byAdding: .day, value: 1, to: normalized),
              next <= todayStart else { return nil }
        return next
    }
}
