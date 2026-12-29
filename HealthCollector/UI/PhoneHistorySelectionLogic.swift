import Foundation
import HealthSyncCore

/// 011q-3：历史状态趋势图的选点只读已记录判定，使用独立于指标滑块的时点。
/// 本类型不吸附到邻近记录，也不补写缺口或由指标反推状态。
enum PhoneHistorySelectionLogic {
    /// 与既有图卡一致：同规则版本、判定时点在范围内（含边界），按判定时点再按记录时间升序。
    static func visiblePoints(
        history: [PhoneStatusHistoryPoint],
        policyVersion: String,
        window: DateInterval
    ) -> [PhoneStatusHistoryPoint] {
        history.filter { point in
            point.policyVersion == policyVersion && point.asOf >= window.start && point.asOf <= window.end
        }.sorted {
            if $0.asOf != $1.asOf { return $0.asOf < $1.asOf }
            return $0.recordedAt < $1.recordedAt
        }
    }

    /// 011q-10：可追溯评估列表与上方图表使用同一时间窗（含边界）和规则版本。
    /// 实时行按证据截止的横轴时间 `asOf`（与历史点相同）；失败/取消没有判定时仍按已保存的行横轴时间保留。
    /// 旧快照没有评估时刻，只按原 `asOf` 归入所查看的范围，绝不把 `asOf` 当成评估时刻。
    static func visibleJournalEntries(
        _ entries: [PhoneStatusEvaluationJournalEntry],
        policyVersion: String,
        window: DateInterval
    ) -> [PhoneStatusEvaluationJournalEntry] {
        entries.filter { entry in
            entry.policyVersion == policyVersion && entry.asOf >= window.start && entry.asOf <= window.end
        }.sorted(by: PhoneStatusEvaluationJournal.ordered)
    }

    /// 011q-3 复审：默认“最新判定”不是一次性的。用户还没亲手选点时，新快照或范围变化
    /// 要取新窗口内最新记录；只有亲手选过且仍在窗内（含缺口）才保留。越界重置后
    /// 重新回到自动默认，下一次新快照继续跟随。
    static func reconcile(
        current: Date?,
        isManual: Bool,
        points: [PhoneStatusHistoryPoint],
        window: DateInterval
    ) -> PhoneHistorySelectionResult {
        guard let latest = points.last?.asOf else {
            return PhoneHistorySelectionResult(selectedAt: nil, isManual: false)
        }
        if isManual, let current, current >= window.start, current <= window.end {
            return PhoneHistorySelectionResult(selectedAt: current, isManual: true)
        }
        return PhoneHistorySelectionResult(selectedAt: latest, isManual: false)
    }

    static func clamped(_ date: Date, to window: DateInterval) -> Date {
        min(max(date, window.start), window.end)
    }

    /// 011q-19：下卡固定查看 asOf 所在的本地自然日。今天仍可滑动到当前时刻，历史日可看完整日；
    /// 不使用上卡 6 小时/唤醒锚点，也不按当前时刻把整天的横轴压缩。
    static func dayContext(
        asOf: Date, now: Date, calendar: Calendar, isFixture: Bool = false
    ) -> PhoneHistoryDayContext {
        let start = calendar.startOfDay(for: asOf)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        // 固定样例把 asOf 当作自己的“现在”；否则真实挂钟越过样例时刻后，会把默认选点推到无数据的未来。
        let effectiveNow = isFixture ? asOf : now
        let isToday = calendar.isDate(asOf, inSameDayAs: effectiveNow)
        let normalisedNow = min(max(effectiveNow, start), end)
        // 快照的 asOf 是当时可用的“当前”；在测试固定时钟等 asOf 晚于真实 now 时仍可选中 asOf，
        // 但不允许未来超过当前。今天最大为现在，历史日最大为日末。
        let selectableEnd = isToday ? min(end, max(asOf, normalisedNow)) : end
        return PhoneHistoryDayContext(window: DateInterval(start: start, end: end), selectableEnd: selectableEnd, isToday: isToday)
    }

    /// ±1 小时始终是完整两小时横轴；超出所选自然日或当前时刻的部分由图上留白。
    static func zoomWindow(centeredAt selectedAt: Date) -> DateInterval {
        DateInterval(start: selectedAt.addingTimeInterval(-3_600), end: selectedAt.addingTimeInterval(3_600))
    }

    /// 011q-19：历史日最右端是所选自然日的 24:00，而不是次日 00:00 的日期文案。
    /// 只改边界文案；日期仍由传入 timezone 的 calendar 决定，窗口来自 dayContext 的本地自然日。
    static func daySelectionText(for selectedAt: Date, in window: DateInterval, calendar: Calendar) -> String {
        let selected = clamped(selectedAt, to: window)
        if selected == window.end {
            return "\(calendar.component(.month, from: window.start))月\(calendar.component(.day, from: window.start))日 24:00"
        }
        return PhoneStatusFormat.dateTime(selected, calendar: calendar)
    }

    /// 011q-19：固定全天总览的选点。今天默认当前时刻（不超过现在），历史日默认最后一个有效判定
    /// （跳过证据不足）；空日固定居中（今天再限制到今天最大时刻）。用户手动选点仍在可选范围内即保留，
    /// 包括缺测与没有记录的时点；不吸附，不改判定，不因滚动重建而跳走。
    static func reconcile(
        current: Date?, isManual: Bool, points: [PhoneStatusTimelinePoint], context: PhoneHistoryDayContext
    ) -> PhoneHistorySelectionResult {
        let start = context.window.start
        let end = context.selectableEnd
        let valid = PhoneStatusHistoryTrend.validPoints(in: points)
            .filter { $0.asOf >= start && $0.asOf <= end }
        if isManual, let current, current >= start, current <= end {
            return PhoneHistorySelectionResult(selectedAt: current, isManual: true)
        }
        if valid.isEmpty {
            let midpoint = context.window.start.addingTimeInterval(context.window.duration / 2)
            return PhoneHistorySelectionResult(selectedAt: min(max(midpoint, start), end), isManual: false)
        }
        if context.isToday {
            return PhoneHistorySelectionResult(selectedAt: end, isManual: false)
        }
        return PhoneHistorySelectionResult(selectedAt: valid.last?.asOf ?? end, isManual: false)
    }

    /// 总览与放大图共享同一批已记录点；放大只取完整两小时窗口内的点，不生成新点。
    static func points(
        in window: DateInterval, from points: [PhoneStatusTimelinePoint]
    ) -> [PhoneStatusTimelinePoint] {
        points.filter { $0.asOf >= window.start && $0.asOf <= window.end }
    }

    /// 与既有 ±1 秒匹配口径一致：不把邻近记录当成所选时点。
    static func matchingPoint(at selectedAt: Date, in points: [PhoneStatusHistoryPoint]) -> PhoneStatusHistoryPoint? {
        lastMatch(at: selectedAt, in: points, date: \.asOf)
    }

    /// 011q-16：合并后的历史趋势图共用同一自动/手动选点规则；缺口中的手动选点保留。
    static func reconcile(
        current: Date?, isManual: Bool, points: [PhoneStatusTimelinePoint], window: DateInterval
    ) -> PhoneHistorySelectionResult {
        guard let latest = points.last?.asOf else {
            return PhoneHistorySelectionResult(selectedAt: nil, isManual: false)
        }
        if isManual, let current, current >= window.start, current <= window.end {
            return PhoneHistorySelectionResult(selectedAt: current, isManual: true)
        }
        return PhoneHistorySelectionResult(selectedAt: latest, isManual: false)
    }

    /// 实时与补算共用 ±1 秒点选；选中只突出该有效点，不成对或连接邻近点。
    static func matchingPoint(at selectedAt: Date, in points: [PhoneStatusTimelinePoint]) -> PhoneStatusTimelinePoint? {
        lastMatch(at: selectedAt, in: points, date: \.asOf)
    }

    /// 011q-20：趋势点始终按 asOf 升序（`visiblePoints` 与 `merge` 均排序）。
    /// 选点只读一列相邻记录：二分到 ±1 秒窗口的左界，仍在窗口内取最后一个，
    /// 保持原 `last { abs(...) < 1 }` 的“同刻取后一项”口径，避免拖动时逐点全表扫描。
    private static func lastMatch<Point>(
        at selectedAt: Date, in points: [Point], date: KeyPath<Point, Date>
    ) -> Point? {
        guard !points.isEmpty else { return nil }
        let lowerBound = selectedAt.addingTimeInterval(-1)
        var low = 0, high = points.count
        while low < high {
            let middle = (low + high) / 2
            if points[middle][keyPath: date] <= lowerBound {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let upperBound = selectedAt.addingTimeInterval(1)
        var match: Point?
        var index = low
        while index < points.count, points[index][keyPath: date] < upperBound {
            match = points[index]
            index += 1
        }
        return match
    }
}

struct PhoneHistorySelectionResult: Equatable {
    let selectedAt: Date?
    let isManual: Bool
}


/// 011q-19：下卡的全天范围、今天最大可选时刻与是否今天。
struct PhoneHistoryDayContext: Equatable {
    let window: DateInterval
    let selectableEnd: Date
    let isToday: Bool
}
