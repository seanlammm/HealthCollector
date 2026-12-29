import Foundation

// 011g 手机状态首页的纯契约：曲线分段、周期统计与共享时间轴。
// 这里不产生心理压力分数，也不把缺测补零或沿用过期旧值。

public enum PhoneCurveRange: String, CaseIterable, Codable, Identifiable, Sendable {
    // 011r-2（DEF-011-003）：手机日内图只保留「6 小时」「全天」两档。
    // 旧的 1 小时/3 小时持久化值或任何非法值一律回落到 6 小时，不能进入无对应 UI 的窗口。
    case sixHours
    case allDay

    public static let fallback: PhoneCurveRange = .sixHours

    public var id: String { rawValue }

    /// 持久化值或旧选择解析：仅接受当前 UI 存在的两档，其余回 6 小时。
    public static func resolved(rawValue: String?) -> PhoneCurveRange {
        guard let rawValue, let value = PhoneCurveRange(rawValue: rawValue) else { return fallback }
        return value
    }

    public static func resolved(_ value: PhoneCurveRange?) -> PhoneCurveRange {
        value ?? fallback
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = PhoneCurveRange.resolved(rawValue: raw)
    }

    public var displayName: String {
        switch self {
        case .sixHours: return "6 小时"
        case .allDay: return "全天"
        }
    }

    public var fixedDurationSeconds: TimeInterval? {
        switch self {
        case .sixHours: return 21_600
        case .allDay: return nil
        }
    }

    /// 全天默认从当天零点；有已确认起床锚点时从起床至今。未来锚点不能参与。
    public func interval(asOf: Date, calendar: Calendar = .current, wakeAnchor: Date? = nil) -> DateInterval {
        if let fixedDurationSeconds {
            return DateInterval(start: asOf.addingTimeInterval(-fixedDurationSeconds), end: asOf)
        }
        let dayStart = calendar.startOfDay(for: asOf)
        if let wakeAnchor, wakeAnchor >= dayStart, wakeAnchor <= asOf {
            return DateInterval(start: wakeAnchor, end: asOf)
        }
        return DateInterval(start: dayStart, end: asOf)
    }
}

public struct PhonePersonalRange: Codable, Equatable, Sendable {
    public let lower: Double
    public let upper: Double
    public let median: Double?

    public init(lower: Double, upper: Double, median: Double? = nil) {
        self.lower = min(lower, upper)
        self.upper = max(lower, upper)
        self.median = median
    }

    /// 候选 P10–P90 仅作为已有基线分布的可视范围，不改变 011d 的分类边界。
    public init?(distribution: BaselineDistribution) {
        guard distribution.p10.isFinite, distribution.p90.isFinite else { return nil }
        self.init(lower: distribution.p10, upper: distribution.p90, median: distribution.median)
    }
}

/// 当前评估选中的同情境个人基线及其实际统计情境覆盖时段。
/// 这里只表达显示范围，不是医学标准或包住全部正常值的界限。
public struct PhoneCurvePersonalBand: Equatable, Sendable {
    public let range: PhonePersonalRange
    public let context: BaselineContextKey
    public let intervals: [DateInterval]

    public init(range: PhonePersonalRange, context: BaselineContextKey, intervals: [DateInterval]) {
        self.range = range
        self.context = context
        self.intervals = intervals
    }
}

public struct PhoneCurvePoint: Equatable, Sendable, Identifiable {
    public let id: String
    public let sampledAt: Date
    public let value: Double

    public init(id: String, sampledAt: Date, value: Double) {
        self.id = id
        self.sampledAt = sampledAt
        self.value = value
    }
}

public struct PhoneMetricCurve: Equatable, Sendable {
    public let metric: BaselineMetric
    public let range: PhoneCurveRange
    public let windowStart: Date
    public let windowEnd: Date
    public let points: [PhoneCurvePoint]
    /// 每个连续段可以单独画折线；不同段之间不连线。
    public let segments: [[PhoneCurvePoint]]
    public let personalBand: PhoneCurvePersonalBand?
    public let maximumPointGapSeconds: TimeInterval

    public var hasGap: Bool { segments.count > 1 }
    public var latestPoint: PhoneCurvePoint? { points.last }
    public var personalRange: PhonePersonalRange? { personalBand?.range }
}

/// 011r-2（DEF-011-003）：按所选窗口只索引一次观测；窗口内与共享时间线回看区分别裁剪，
/// 曲线与共享时间线都从同一个索引取点，切换窗口后不会读取或借用邻窗的观测。
public struct PhoneCurveWindowIndex: Sendable {
    public let range: PhoneCurveRange
    public let window: DateInterval
    /// 共享时间线回看区起点（含）；等于 window.start 表示不回看。
    public let lookbackStart: Date
    private let byMetric: [BaselineMetric: [BaselineObservation]]

    public init(
        observations: [BaselineObservation],
        range: PhoneCurveRange,
        asOf: Date,
        calendar: Calendar = .current,
        wakeAnchor: Date? = nil,
        lookbackSeconds: TimeInterval = 0
    ) {
        self.init(
            observations: observations, range: range,
            window: range.interval(asOf: asOf, calendar: calendar, wakeAnchor: wakeAnchor),
            lookbackSeconds: lookbackSeconds
        )
    }

    public init(
        observations: [BaselineObservation],
        range: PhoneCurveRange,
        window: DateInterval,
        lookbackSeconds: TimeInterval = 0
    ) {
        self.range = range
        self.window = window
        let lookbackStart = window.start.addingTimeInterval(-max(0, lookbackSeconds))
        self.lookbackStart = lookbackStart
        let inWindow = observations.filter { observation in
            guard observation.quality == .accepted, observation.value.isFinite else { return false }
            guard observation.metric.normalizedUnit(observation.unit) == observation.metric.canonicalUnit else { return false }
            guard observation.sampledAt >= lookbackStart, observation.sampledAt <= window.end else { return false }
            guard observation.sampleEndedAt >= observation.sampledAt, observation.sampleEndedAt <= window.end else { return false }
            return true
        }.sorted { lhs, rhs in
            if lhs.sampledAt != rhs.sampledAt { return lhs.sampledAt < rhs.sampledAt }
            return lhs.id < rhs.id
        }
        var grouped: [BaselineMetric: [BaselineObservation]] = [:]
        for observation in inWindow {
            grouped[observation.metric, default: []].append(observation)
        }
        self.byMetric = grouped
    }

    /// 所选窗口内的观测（含两端边界）；不含回看区。
    public func observations(for metric: BaselineMetric) -> [BaselineObservation] {
        (byMetric[metric] ?? []).filter { $0.sampledAt >= window.start && $0.sampledAt <= window.end }
    }

    /// 共享时间线所需的回看区加窗口内观测（含边界）。
    public func lookbackObservations(for metric: BaselineMetric) -> [BaselineObservation] {
        byMetric[metric] ?? []
    }

    /// 全部指标的回看区加窗口内观测，按采样时间与 id 排序。
    public func lookbackObservations() -> [BaselineObservation] {
        byMetric.values.flatMap { $0 }.sorted { lhs, rhs in
            if lhs.sampledAt != rhs.sampledAt { return lhs.sampledAt < rhs.sampledAt }
            return lhs.id < rhs.id
        }
    }
}

public enum PhoneMetricCurveBuilder {
    public static let defaultMaximumPointGapSeconds: TimeInterval = 900

    /// 只使用已接受、规范单位、值有限且截至 asOf 已可见的观测；相邻点间隔超过阈值必断线。
    public static func build(
        metric: BaselineMetric,
        observations: [BaselineObservation],
        range: PhoneCurveRange,
        asOf: Date,
        calendar: Calendar = .current,
        wakeAnchor: Date? = nil,
        personalBand: PhoneCurvePersonalBand? = nil,
        maximumPointGapSeconds: TimeInterval = defaultMaximumPointGapSeconds
    ) -> PhoneMetricCurve {
        let window = range.interval(asOf: asOf, calendar: calendar, wakeAnchor: wakeAnchor)
        return build(
            metric: metric, observations: observations, range: range, window: window,
            personalBand: personalBand, maximumPointGapSeconds: maximumPointGapSeconds
        )
    }

    /// 只读所选窗口索引内属于该指标的观测；切窗后不读取邻窗，空窗也不会借邻点。
    public static func build(
        metric: BaselineMetric,
        windowIndex: PhoneCurveWindowIndex,
        personalBand: PhoneCurvePersonalBand? = nil,
        maximumPointGapSeconds: TimeInterval = defaultMaximumPointGapSeconds
    ) -> PhoneMetricCurve {
        build(
            metric: metric, observations: windowIndex.observations(for: metric),
            range: windowIndex.range, window: windowIndex.window,
            personalBand: personalBand, maximumPointGapSeconds: maximumPointGapSeconds
        )
    }

    public static func build(
        metric: BaselineMetric,
        observations: [BaselineObservation],
        range: PhoneCurveRange,
        window: DateInterval,
        personalBand: PhoneCurvePersonalBand? = nil,
        maximumPointGapSeconds: TimeInterval = defaultMaximumPointGapSeconds
    ) -> PhoneMetricCurve {
        let gap = max(0, maximumPointGapSeconds)
        let filtered = observations.filter { observation in
            guard observation.metric == metric else { return false }
            guard observation.quality == .accepted, observation.value.isFinite else { return false }
            guard observation.sampledAt >= window.start, observation.sampledAt <= window.end else { return false }
            guard observation.sampleEndedAt >= observation.sampledAt, observation.sampleEndedAt <= window.end else { return false }
            guard observation.arrivalAt <= window.end else { return false }
            return metric.normalizedUnit(observation.unit) == metric.canonicalUnit
        }
        let ordered = filtered.sorted { lhs, rhs in
            if lhs.sampledAt != rhs.sampledAt { return lhs.sampledAt < rhs.sampledAt }
            return lhs.id < rhs.id
        }
        var points: [PhoneCurvePoint] = []
        var segments: [[PhoneCurvePoint]] = []
        for observation in ordered {
            let point = PhoneCurvePoint(id: observation.id, sampledAt: observation.sampledAt, value: observation.value)
            if let previous = points.last, observation.sampledAt.timeIntervalSince(previous.sampledAt) > gap {
                segments.append([point])
            } else if segments.isEmpty {
                segments.append([point])
            } else {
                segments[segments.count - 1].append(point)
            }
            points.append(point)
        }
        return PhoneMetricCurve(
            metric: metric,
            range: range,
            windowStart: window.start,
            windowEnd: window.end,
            points: points,
            segments: segments,
            personalBand: personalBand,
            maximumPointGapSeconds: gap
        )
    }
}

/// 将选中的同情境基线裁到实际曲线窗口：分时段基线按自然日重复，起床后基线仅在一次已确认起床后有效。
public enum PhoneCurvePersonalBandBuilder {
    public static func build(
        context: BaselineContextKey,
        range: PhonePersonalRange,
        window: DateInterval,
        calendar: Calendar = .current,
        wakeAnchorDate: Date? = nil,
        policy: BaselinePolicy = .candidateV1
    ) -> PhoneCurvePersonalBand? {
        guard window.end > window.start else { return nil }
        var intervals: [DateInterval] = []
        switch context.time {
        case .timeOfDay(let band):
            var day = calendar.startOfDay(for: window.start)
            while day < window.end {
                if let start = calendar.date(byAdding: .minute, value: band.startMinute, to: day),
                   let end = calendar.date(byAdding: .minute, value: band.endMinute, to: day) {
                    let clippedStart = max(start, window.start)
                    let clippedEnd = min(end, window.end)
                    if clippedEnd > clippedStart {
                        intervals.append(DateInterval(start: clippedStart, end: clippedEnd))
                    }
                }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else { break }
                day = next
            }
        case .sinceWake(let band):
            guard let wakeAnchorDate else { return nil }
            let alignedEnd = min(window.end, wakeAnchorDate.addingTimeInterval(policy.morningAlignmentWindowSeconds))
            let start = max(wakeAnchorDate.addingTimeInterval(TimeInterval(band.startMinute) * 60), window.start)
            let end = min(wakeAnchorDate.addingTimeInterval(TimeInterval(band.endMinute) * 60), alignedEnd)
            if end > start { intervals.append(DateInterval(start: start, end: end)) }
        case .allDay:
            intervals.append(window)
        }
        guard !intervals.isEmpty else { return nil }
        return PhoneCurvePersonalBand(range: range, context: context, intervals: intervals)
    }
}

public enum PhoneStatusPeriod: String, CaseIterable, Codable, Identifiable, Sendable {
    case today
    case sevenDays
    case thirtyDays
    case ninetyDays

    public var id: String { rawValue }
    public var dayCount: Int {
        switch self {
        case .today: return 1
        case .sevenDays: return 7
        case .thirtyDays: return 30
        case .ninetyDays: return 90
        }
    }
    public var displayName: String {
        switch self {
        case .today: return "今天"
        case .sevenDays: return "7 天"
        case .thirtyDays: return "30 天"
        case .ninetyDays: return "90 天"
        }
    }

    public func interval(asOf: Date, calendar: Calendar = .current) -> DateInterval {
        let dayStart = calendar.startOfDay(for: asOf)
        let start = calendar.date(byAdding: .day, value: -(dayCount - 1), to: dayStart) ?? dayStart
        return DateInterval(start: min(start, asOf), end: asOf)
    }
}

public struct PhoneStatusObservationInterval: Codable, Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let status: DeviationStatus

    public init(start: Date, end: Date, status: DeviationStatus) {
        self.start = start
        self.end = end
        self.status = status
    }
}

public struct PhoneStatusPromptCompletion: Codable, Equatable, Sendable {
    public let id: String
    public let dueAt: Date
    public let completedAt: Date?

    public init(id: String, dueAt: Date, completedAt: Date? = nil) {
        self.id = id
        self.dueAt = dueAt
        self.completedAt = completedAt
    }
}

public struct PhoneStatusBaselineChange: Codable, Equatable, Sendable {
    public let at: Date
    public let metric: BaselineMetric
    public let summary: String

    public init(at: Date, metric: BaselineMetric, summary: String) {
        self.at = at
        self.metric = metric
        self.summary = summary
    }
}

public struct PhoneStatusPeriodStatistics: Equatable, Sendable {
    public let period: PhoneStatusPeriod
    public let windowStart: Date
    public let windowEnd: Date
    public let validMonitoredSeconds: TimeInterval
    /// 证据不足/弃权的时间单列，不属于三档有效监测时间。
    public let abstainedSeconds: TimeInterval
    public let missingSeconds: TimeInterval
    public let coverageFraction: Double
    public let statusSeconds: [DeviationStatus: TimeInterval]
    public let statusFractions: [DeviationStatus: Double]
    public let deviationEpisodeCount: Int
    /// 011r-3：事件跨度（事件起止并集，旧字段名保留）。不是有效偏离时长。
    public let deviationDurationSeconds: TimeInterval
    /// 011r-3：三档有效监测中“明显偏离”的实际秒数；与事件跨度分开统计。
    public let deviationEffectiveDurationSeconds: TimeInterval
    /// 011r-3：证据中断区间并集秒数；单列，不计入有效监测或有效偏离。
    public let deviationInterruptionDurationSeconds: TimeInterval
    public let ratingCounts: [SubjectiveRatingLevel: Int]
    public let physicalFatigueCounts: [SubjectiveRatingLevel: Int]
    public let mentalFatigueCounts: [SubjectiveRatingLevel: Int]
    public let confirmedFactorCounts: [SubjectiveFactorKind: Int]
    public let baselineChangeCount: Int
    /// 仅可评分提醒数：窗口内已用「正在睡觉」回答的提醒不在此分母中。
    public let promptCount: Int
    public let completedPromptCount: Int
    public let completionFraction: Double?
    /// 窗口内（按原提醒时间）回答「我正在睡觉」的条数；单列，不进入五档评分计数。
    public let sleepAnswerCount: Int
    /// 011h-1：明确没有完成重建的时长，单列；不计入缺测或三档占比分母。
    public let uncomputedSeconds: TimeInterval
    /// 011h-1：全天三指标可用样本与变化（无样本时计数 0、值 nil）。
    public let metricSummaries: [PhoneStatusDayMetricSummary]
    /// 011h-1：当日明显偏离事件，跨日延续单列。
    public let deviationEvents: [PhoneStatusDayDeviationEvent]

    public var newObviousEpisodeCount: Int { deviationEvents.filter { !$0.isCarriedIn }.count }
    public var carriedInObviousEpisodeCount: Int { deviationEvents.filter { $0.isCarriedIn }.count }
    public var newObviousEpisodeSpanSeconds: TimeInterval {
        PhoneStatusDayReconstruction(
            windowStart: windowStart, windowEnd: windowEnd, intervals: [], uncomputedSeconds: 0,
            isComplete: true, evaluatedSegmentCount: 0, metricSummaries: [],
            deviationEvents: deviationEvents.filter { !$0.isCarriedIn }, episodes: []
        ).newEpisodeSpanSeconds
    }
    public var carriedInObviousEpisodeSpanSeconds: TimeInterval {
        PhoneStatusDayReconstruction(
            windowStart: windowStart, windowEnd: windowEnd, intervals: [], uncomputedSeconds: 0,
            isComplete: true, evaluatedSegmentCount: 0, metricSummaries: [],
            deviationEvents: deviationEvents.filter { $0.isCarriedIn }, episodes: []
        ).carriedInEpisodeSpanSeconds
    }

    public var ratingCount: Int { ratingCounts.values.reduce(0, +) }

    public func seconds(for status: DeviationStatus) -> TimeInterval { statusSeconds[status] ?? 0 }
    /// 有效监测为 0 时三档占比不判定（nil），不能当作 0%。
    public func fraction(for status: DeviationStatus) -> Double? { statusFractions[status] }
}

public enum PhoneStatusStatisticsBuilder {
    public static let monitoringStatuses: [DeviationStatus] = [.similar, .mildDeviation, .obviousDeviation]

    /// 三档占比的分母是窗口内有效监测秒数；覆盖率的分母为全天窗口。缺测单列，不参与三档比例的分子或分母。
    /// 状态区间重叠时以开始时间更晚者为准，开始时间相同则后输入者为准，保证不重复计时。
    public static func build(
        period: PhoneStatusPeriod,
        asOf: Date,
        calendar: Calendar = .current,
        intervals: [PhoneStatusObservationInterval],
        ratings: [SubjectiveRatingRecord] = [],
        prompts: [PhoneStatusPromptCompletion] = [],
        episodes: [DeviationEpisode] = [],
        baselineChanges: [PhoneStatusBaselineChange] = [],
        sleepAnswers: [SubjectiveSleepAnswer] = [],
        uncomputedSeconds: TimeInterval = 0,
        metricSummaries: [PhoneStatusDayMetricSummary] = [],
        deviationEvents: [PhoneStatusDayDeviationEvent] = [],
        explicitWindow: DateInterval? = nil,
        deviceRoundLedger: DeviceNotificationRoundLedger? = nil
    ) -> PhoneStatusPeriodStatistics {
        let window = explicitWindow ?? period.interval(asOf: asOf, calendar: calendar)
        let windowSeconds = max(0, window.end.timeIntervalSince(window.start))
        struct ClippedInterval {
            let start: Date
            let end: Date
            let status: DeviationStatus
            let order: Int
        }
        var clipped: [ClippedInterval] = []
        for (index, interval) in intervals.enumerated() {
            let start = max(interval.start, window.start)
            let end = min(interval.end, window.end)
            if end > start { clipped.append(ClippedInterval(start: start, end: end, status: interval.status, order: index)) }
        }
        var boundaries = Set<Date>()
        for interval in clipped { boundaries.insert(interval.start); boundaries.insert(interval.end) }
        let orderedBoundaries = boundaries.sorted()
        var durations: [DeviationStatus: TimeInterval] = [:]
        if orderedBoundaries.count >= 2 {
            for index in 0..<(orderedBoundaries.count - 1) {
                let lower = orderedBoundaries[index]
                let upper = orderedBoundaries[index + 1]
                guard upper > lower else { continue }
                var winner: ClippedInterval?
                for candidate in clipped where candidate.start <= lower && candidate.end >= upper {
                    if let current = winner {
                        if candidate.start > current.start || (candidate.start == current.start && candidate.order > current.order) {
                            winner = candidate
                        }
                    } else {
                        winner = candidate
                    }
                }
                if let winner { durations[winner.status, default: 0] += upper.timeIntervalSince(lower) }
            }
        }
        let valid = monitoringStatuses.reduce(0.0) { $0 + (durations[$1] ?? 0) }
        let abstained = durations[.abstained] ?? 0
        var statusSeconds: [DeviationStatus: TimeInterval] = [:]
        var statusFractions: [DeviationStatus: Double] = [:]
        for status in monitoringStatuses {
            let seconds = durations[status] ?? 0
            statusSeconds[status] = seconds
            if valid > 0 { statusFractions[status] = seconds / valid }
        }
        let explicitUncomputed = max(0, uncomputedSeconds)
        let missing = max(0, windowSeconds - valid - abstained - explicitUncomputed)
        let coverage = windowSeconds > 0 ? valid / windowSeconds : 0

        let episodeCount = episodes.filter { episode in
            episode.startedAt >= window.start && episode.startedAt <= window.end
        }.count
        var ranges: [(Date, Date)] = []
        for episode in episodes {
            let start = max(episode.startedAt, window.start)
            let end = min(episode.closedAt ?? asOf, window.end)
            if end > start { ranges.append((start, end)) }
        }
        let deviationDuration = unionDuration(ranges)
        let deviationEffectiveDuration = statusSeconds[.obviousDeviation] ?? 0
        // 011r-3：中断区间跨日时按窗口裁剪；仍在标记中的中断只计到查看时刻。
        var interruptionRanges: [(Date, Date)] = []
        for episode in episodes {
            for interruption in episode.evidenceInterruptions ?? [] {
                let start = max(interruption.startedAt, window.start)
                let end = min(interruption.endedAt ?? asOf, window.end)
                if end > start { interruptionRanges.append((start, end)) }
            }
        }
        let deviationInterruptionDuration = unionDuration(interruptionRanges)

        // DEF-011-001：同一提醒轮次在双端各留原始记录，但统计只计入解析后的有效值。
        let countedRatings = deviceRoundLedger?.ratingSelection(from: ratings).countedRatings ?? ratings
        let activeRatings = countedRatings.filter { record in
            record.state == .active
                && record.latestOccurredAt >= window.start
                && record.latestOccurredAt <= window.end
        }
        var ratingCounts: [SubjectiveRatingLevel: Int] = [:]
        var physical: [SubjectiveRatingLevel: Int] = [:]
        var mental: [SubjectiveRatingLevel: Int] = [:]
        var factors: [SubjectiveFactorKind: Int] = [:]
        for record in activeRatings {
            ratingCounts[record.psychologicalStress, default: 0] += 1
            if let value = record.physicalFatigue { physical[value, default: 0] += 1 }
            if let value = record.mentalFatigue { mental[value, default: 0] += 1 }
            var seen = Set<SubjectiveFactorKind>()
            for factor in record.factors where factor.kind != .unknown && factor.kind != .noObviousFactor {
                if seen.insert(factor.kind).inserted { factors[factor.kind, default: 0] += 1 }
            }
        }

        let windowPrompts = prompts.filter { $0.dueAt >= window.start && $0.dueAt <= window.end }
        let windowSleepAnswers = sleepAnswers.filter {
            let time = $0.originalReminderAt ?? $0.answeredAt
            return time >= window.start && time <= window.end && $0.answeredAt <= asOf
        }
        let sleepPromptIDs = Set(windowSleepAnswers.map(\.promptID))
        let scorablePrompts = windowPrompts.filter { !sleepPromptIDs.contains($0.id) }
        let completed = scorablePrompts.filter { prompt in
            guard let at = prompt.completedAt else { return false }
            return at <= asOf
        }.count
        let completion: Double? = scorablePrompts.isEmpty ? nil : Double(completed) / Double(scorablePrompts.count)
        let changeCount = baselineChanges.filter { $0.at >= window.start && $0.at <= window.end }.count

        return PhoneStatusPeriodStatistics(
            period: period,
            windowStart: window.start,
            windowEnd: window.end,
            validMonitoredSeconds: valid,
            abstainedSeconds: abstained,
            missingSeconds: missing,
            coverageFraction: coverage,
            statusSeconds: statusSeconds,
            statusFractions: statusFractions,
            deviationEpisodeCount: episodeCount,
            deviationDurationSeconds: deviationDuration,
            deviationEffectiveDurationSeconds: deviationEffectiveDuration,
            deviationInterruptionDurationSeconds: deviationInterruptionDuration,
            ratingCounts: ratingCounts,
            physicalFatigueCounts: physical,
            mentalFatigueCounts: mental,
            confirmedFactorCounts: factors,
            baselineChangeCount: changeCount,
            promptCount: scorablePrompts.count,
            completedPromptCount: completed,
            completionFraction: completion,
            sleepAnswerCount: windowSleepAnswers.count,
            uncomputedSeconds: explicitUncomputed,
            metricSummaries: metricSummaries,
            deviationEvents: deviationEvents
        )
    }

    private static func unionDuration(_ ranges: [(Date, Date)]) -> TimeInterval {
        let sorted = ranges.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        guard var currentStart = sorted.first?.0, var currentEnd = sorted.first?.1 else { return 0 }
        var total: TimeInterval = 0
        for (start, end) in sorted.dropFirst() {
            if start <= currentEnd {
                currentEnd = max(currentEnd, end)
            } else {
                total += currentEnd.timeIntervalSince(currentStart)
                currentStart = start
                currentEnd = end
            }
        }
        total += currentEnd.timeIntervalSince(currentStart)
        return total
    }
}

public struct PhoneTimelineSpan: Equatable, Sendable, Identifiable {
    public let id: String
    public let start: Date
    public let end: Date
    public let label: String
    public let detail: String
    /// 011h-2：可选的事件元数据（原始起止、触发指标、结束原因），用于在共同时间线点选查看。
    /// 活动条与旧调用保持 nil；它是描述信息，不参与评分。
    public let dayDeviationEvent: PhoneStatusDayDeviationEvent?

    public init(id: String, start: Date, end: Date, label: String, detail: String, dayDeviationEvent: PhoneStatusDayDeviationEvent? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.label = label
        self.detail = detail
        self.dayDeviationEvent = dayDeviationEvent
    }

    /// 011h-2：瞬时事件（起止同为一点）仍保留为可点标记，但明确不是持续时长。
    public var isInstant: Bool { dayDeviationEvent?.endedAt != nil && end <= start }
}

/// 011h-2：共同时间线中的覆盖缺口带。缺测、证据不足与未计算互斥；它们不是评分状态。
public struct PhoneTimelineCoverageBand: Equatable, Sendable, Identifiable {
    public enum Kind: String, Equatable, Sendable {
        case missing, insufficientEvidence, uncomputed

        public var displayName: String {
            switch self {
            case .missing: return "缺测"
            case .insufficientEvidence: return "证据不足"
            case .uncomputed: return "未计算"
            }
        }
    }

    public let id: String
    public let start: Date
    public let end: Date
    public let kind: Kind

    public init(id: String, start: Date, end: Date, kind: Kind) {
        self.id = id; self.start = start; self.end = end; self.kind = kind
    }
}

public struct PhoneTimelineRatingMarker: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let at: Date
    public let psychologicalStress: SubjectiveRatingLevel
    public let physicalFatigue: SubjectiveRatingLevel?
    public let mentalFatigue: SubjectiveRatingLevel?
    public let factorNames: [String]

    public init(
        id: UUID,
        at: Date,
        psychologicalStress: SubjectiveRatingLevel,
        physicalFatigue: SubjectiveRatingLevel? = nil,
        mentalFatigue: SubjectiveRatingLevel? = nil,
        factorNames: [String] = []
    ) {
        self.id = id
        self.at = at
        self.psychologicalStress = psychologicalStress
        self.physicalFatigue = physicalFatigue
        self.mentalFatigue = mentalFatigue
        self.factorNames = factorNames
    }
}

public struct PhoneTimelineMetricPoint: Equatable, Sendable, Identifiable {
    public let id: String
    public let metric: BaselineMetric
    public let at: Date
    public let value: Double
    /// 实际到达时间；评估时不能只看采样时间而提前泄露迟到的样本。
    public let arrivedAt: Date

    public init(id: String, metric: BaselineMetric, at: Date, value: Double, arrivedAt: Date? = nil) {
        self.id = id
        self.metric = metric
        self.at = at
        self.value = value
        self.arrivedAt = arrivedAt ?? at
    }
}

public struct PhoneTimelineActivitySpan: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let start: Date
    public let end: Date
    public let level: BaselineActivityLevel
    public let detail: String

    public init(id: String, start: Date, end: Date, level: BaselineActivityLevel, detail: String) {
        self.id = id
        self.start = start
        self.end = end
        self.level = level
        self.detail = detail
    }
}

public struct PhoneTimelineMetricReading: Equatable, Sendable {
    public let metric: BaselineMetric
    public let at: Date
    public let value: Double
    public let ageSeconds: TimeInterval
    public let isFresh: Bool
    public let freshnessWindowSeconds: TimeInterval
    public let freshSampleCount: Int
    public let requiredFreshSampleCount: Int

    public init(
        metric: BaselineMetric,
        at: Date,
        value: Double,
        ageSeconds: TimeInterval,
        isFresh: Bool,
        freshnessWindowSeconds: TimeInterval = DeviationPolicy.acuteFreshnessWindowSeconds,
        freshSampleCount: Int = 1,
        requiredFreshSampleCount: Int = 1
    ) {
        self.metric = metric
        self.at = at
        self.value = value
        self.ageSeconds = ageSeconds
        self.isFresh = isFresh
        self.freshnessWindowSeconds = freshnessWindowSeconds
        self.freshSampleCount = freshSampleCount
        self.requiredFreshSampleCount = requiredFreshSampleCount
    }

    /// 011q：统一 4 小时含边界，单条即可；过期时明确说明不参与判定。
    public var freshnessIssue: String? {
        if ageSeconds > freshnessWindowSeconds { return "已过期，不参与判定" }
        return nil
    }
}

public struct PhoneSharedTimelineSelection: Equatable, Sendable {
    public let at: Date
    public let deviation: PhoneTimelineSpan?
    public let activity: PhoneTimelineSpan?
    public let latestRating: PhoneTimelineRatingMarker?
    public let metricReadings: [PhoneTimelineMetricReading]

    public func reading(for metric: BaselineMetric) -> PhoneTimelineMetricReading? {
        metricReadings.first { $0.metric == metric }
    }
}

public struct PhoneSharedTimeline: Equatable, Sendable {
    /// 011o：在线只看心率与 HRV（SDNN、RMSSD 分开），呼吸频率不显示为判定指标。
    public static let visibleMetrics: [BaselineMetric] = [.heartRate, .hrvSDNN, .hrvRMSSD]

    public let windowStart: Date
    public let windowEnd: Date
    public let deviationSpans: [PhoneTimelineSpan]
    public let activitySpans: [PhoneTimelineSpan]
    public let ratingMarkers: [PhoneTimelineRatingMarker]
    public let metricPoints: [PhoneTimelineMetricPoint]
    public let freshnessWindowSeconds: TimeInterval
    /// 用于按 T 检索的候选点：含可视范围开始前、仍在 4 小时有效期内的样本。
    /// 短视窗也不能漏掉窗外仍在有效期内的最近合格采样；图表只画 metricPoints。
    public let lookbackMetricPoints: [PhoneTimelineMetricPoint]
    /// 011h-2：同窗缺测、证据不足、尚未计算的区间，供两行图绘制与点选辨识。
    public let coverageBands: [PhoneTimelineCoverageBand]
    /// 011r-2（DEF-011-020）：覆盖分类只从这一时刻起生效。更早的时点（例如跨午夜短窗里的前一日晚间）
    /// 未纳入当日重建，不是缺测；`coverageBands` 不会为它们生成类别。
    public let coverageDomainStart: Date

    public init(
        windowStart: Date,
        windowEnd: Date,
        deviationSpans: [PhoneTimelineSpan],
        activitySpans: [PhoneTimelineSpan],
        ratingMarkers: [PhoneTimelineRatingMarker],
        metricPoints: [PhoneTimelineMetricPoint],
        freshnessWindowSeconds: TimeInterval = DeviationPolicy.acuteFreshnessWindowSeconds,
        lookbackMetricPoints: [PhoneTimelineMetricPoint] = [],
        coverageBands: [PhoneTimelineCoverageBand] = [],
        coverageDomainStart: Date? = nil
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.deviationSpans = deviationSpans
        self.activitySpans = activitySpans
        self.ratingMarkers = ratingMarkers
        self.metricPoints = metricPoints
        self.freshnessWindowSeconds = freshnessWindowSeconds
        self.lookbackMetricPoints = lookbackMetricPoints
        self.coverageBands = coverageBands
        let upper = max(windowStart, windowEnd)
        self.coverageDomainStart = min(max(coverageDomainStart ?? windowStart, windowStart), upper)
    }

    /// 同刻多笔自评逐条返回；不用小时精度，也不把一笔当作多笔。
    public func ratings(at date: Date) -> [PhoneTimelineRatingMarker] {
        ratingMarkers.filter { abs($0.at.timeIntervalSince(date)) < 0.5 }
    }

    /// 011r-2：此时点是否落在已重建、可分类覆盖的范围内。false 只表示未纳入重建，
    /// 不能读作缺测，也不能读作已计算状态。
    public func isCoverageClassified(at date: Date) -> Bool {
        guard coverageDomainStart < windowEnd else { return false }
        let selected = min(max(date, windowStart), windowEnd)
        return selected >= coverageDomainStart
    }

    public func coverage(at date: Date) -> PhoneTimelineCoverageBand? {
        let selected = min(max(date, windowStart), windowEnd)
        guard isCoverageClassified(at: selected) else { return nil }
        if let band = coverageBands.first(where: { $0.start <= selected && selected < $0.end }) {
            return band
        }
        // 滑块默认停在 asOf=windowEnd；未计算尾段/末尾缺测的右端必须对最后一个选中时点可见。
        if selected == windowEnd {
            return coverageBands.last(where: { $0.end == windowEnd })
        }
        return nil
    }

    public func selection(at date: Date) -> PhoneSharedTimelineSelection {
        let selected = min(max(date, windowStart), windowEnd)
        let deviation = deviationSpans
            .filter { $0.start <= selected && selected <= $0.end }
            .sorted { $0.start > $1.start }
            .first
        let activity = activitySpans
            .filter { $0.start <= selected && selected <= $0.end }
            .sorted { $0.start > $1.start }
            .first
        let rating = ratingMarkers.filter { $0.at <= selected }.max { $0.at < $1.at }
        let lookupPoints = lookbackMetricPoints.isEmpty ? metricPoints : lookbackMetricPoints
        var latestByMetric: [BaselineMetric: PhoneTimelineMetricPoint] = [:]
        var freshCounts: [BaselineMetric: Int] = [:]
        for point in lookupPoints where point.at <= selected && point.arrivedAt <= selected {
            if let current = latestByMetric[point.metric] {
                if point.at > current.at { latestByMetric[point.metric] = point }
            } else {
                latestByMetric[point.metric] = point
            }
            // 011q-2 复审：同一次线性扫描同时累计有效窗内的样本数，避免再按每个指标各扫全量候选。
            if selected.timeIntervalSince(point.at) <= freshnessWindowSeconds {
                freshCounts[point.metric, default: 0] += 1
            }
        }
        let readings = Self.visibleMetrics.compactMap { metric -> PhoneTimelineMetricReading? in
            guard let point = latestByMetric[metric] else { return nil }
            let age = max(0, selected.timeIntervalSince(point.at))
            let limit = freshnessWindowSeconds
            let minimum = 1
            let freshCount = freshCounts[metric] ?? 0
            // 含边界：T−采样时间 ≤ 4 小时有效，4h+1s 即过期。单条即可。
            let isFresh = age <= limit
            return PhoneTimelineMetricReading(
                metric: metric, at: point.at, value: point.value, ageSeconds: age, isFresh: isFresh,
                freshnessWindowSeconds: limit, freshSampleCount: freshCount,
                requiredFreshSampleCount: minimum
            )
        }
        return PhoneSharedTimelineSelection(at: selected, deviation: deviation, activity: activity, latestRating: rating, metricReadings: readings)
    }
}

public enum PhoneSharedTimelineBuilder {
    public static func build(
        window: DateInterval,
        episodes: [DeviationEpisode],
        ratings: [SubjectiveRatingRecord],
        activities: [PhoneTimelineActivitySpan],
        metricPoints: [PhoneTimelineMetricPoint],
        freshnessWindowSeconds: TimeInterval = DeviationPolicy.acuteFreshnessWindowSeconds,
        coverageIntervals: [PhoneStatusObservationInterval] = [],
        uncomputedSeconds: TimeInterval = 0,
        dayDeviationEvents: [PhoneStatusDayDeviationEvent] = [],
        coverageDomainStart requestedCoverageDomainStart: Date? = nil
    ) -> PhoneSharedTimeline {
        let dayEvents = Dictionary(dayDeviationEvents.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let coverageDomain = coverageDomainStart(
            window: window, intervals: coverageIntervals, requested: requestedCoverageDomainStart
        )
        let deviationSpans: [PhoneTimelineSpan] = episodes.compactMap { episode in
            // 011r-2（DEF-011-019）：元数据也要随当前查看窗口重新裁剪，时间条与点选摘要共用同一边界。
            let event = dayEvents[episode.id].map { original -> PhoneStatusDayDeviationEvent in
                guard original.windowStart != window.start || original.windowEnd != window.end else { return original }
                return PhoneStatusDayDeviationEvent(
                    id: original.id, evidenceStartedAt: original.evidenceStartedAt, endedAt: original.endedAt,
                    windowStart: window.start, windowEnd: window.end, direction: original.direction,
                    triggerMetrics: original.triggerMetrics, endReason: original.endReason,
                    isCarriedIn: original.isCarriedIn, source: original.source,
                    evidenceInterruptions: original.evidenceInterruptions
                )
            }
            let start = event?.clippedStart ?? max(episode.startedAt, window.start)
            let end = event?.clippedEnd ?? min(episode.closedAt ?? window.end, window.end)
            // 011r-1：首次达到阈值的判定时点即为事件开始，此刻可能恰好等于窗口末端。
            // 保留这个贴住末端的瞬时 span，当前滑块才能命中刚触发的活跃事件；更早时刻仍不会看到它。
            // 011h-2：已结束的瞬时事件同样保留为零宽标记（用菱形），不能既有过滤静默吞掉。
            guard end >= start, end <= window.end, start >= window.start else { return nil }
            return PhoneTimelineSpan(
                id: episode.id,
                start: start,
                end: end,
                label: "\(episode.band.displayName) · \(episode.direction.displayName)",
                detail: "确认依据：\(episode.confirmationBasis.displayName)",
                dayDeviationEvent: event
            )
        }.sorted { $0.start < $1.start }
        let clippedActivities: [PhoneTimelineSpan] = activities.compactMap { activity in
            let start = max(activity.start, window.start)
            let end = min(activity.end, window.end)
            guard end > start else { return nil }
            return PhoneTimelineSpan(id: activity.id, start: start, end: end, label: activity.level.displayName, detail: activity.detail)
        }.sorted { $0.start < $1.start }
        let markers: [PhoneTimelineRatingMarker] = ratings.filter { record in
            record.state == .active && record.latestOccurredAt >= window.start && record.latestOccurredAt <= window.end
        }.map { record in
            PhoneTimelineRatingMarker(
                id: record.id,
                at: record.latestOccurredAt,
                psychologicalStress: record.psychologicalStress,
                physicalFatigue: record.physicalFatigue,
                mentalFatigue: record.mentalFatigue,
                factorNames: record.factors.map { $0.displayName }
            )
        }.sorted { $0.at < $1.at }
        let limit = max(0, freshnessWindowSeconds)
        let visiblePoints = metricPoints.filter {
            $0.at >= window.start && $0.at <= window.end && $0.arrivedAt <= window.end
        }
        // 短视窗仍要能检索窗外（窗口开始前 4 小时内）的最近合格采样。
        let lookbackStart = window.start.addingTimeInterval(-limit)
        let lookbackPoints = metricPoints.filter {
            $0.at >= lookbackStart && $0.at <= window.end && $0.arrivedAt <= window.end
        }
        return PhoneSharedTimeline(
            windowStart: window.start,
            windowEnd: window.end,
            deviationSpans: deviationSpans,
            activitySpans: clippedActivities,
            ratingMarkers: markers,
            metricPoints: visiblePoints,
            freshnessWindowSeconds: limit,
            lookbackMetricPoints: lookbackPoints,
            coverageBands: coverageBands(
                window: window, intervals: coverageIntervals, uncomputedSeconds: uncomputedSeconds,
                domainStart: coverageDomain
            ),
            coverageDomainStart: coverageDomain
        )
    }

    /// 011r-2：显式传入已重建范围的起点；未传时，用最早的评估区间推断已分类范围的开头。
    /// 没有任何区间时仍视整个窗口为缺测（既有口径）；被修剪到窗口之外的结果会收敛回 window.start。
    private static func coverageDomainStart(
        window: DateInterval, intervals: [PhoneStatusObservationInterval], requested: Date?
    ) -> Date {
        if let requested { return min(max(requested, window.start), window.end) }
        guard window.end > window.start else { return window.start }
        let earliest = intervals.lazy
            .filter { $0.end > window.start && $0.start < window.end }
            .map { max($0.start, window.start) }
            .min()
        return earliest.map { min($0, window.end) } ?? window.start
    }

    private static func coverageBands(
        window: DateInterval,
        intervals: [PhoneStatusObservationInterval],
        uncomputedSeconds: TimeInterval,
        domainStart: Date
    ) -> [PhoneTimelineCoverageBand] {
        guard window.end > window.start else { return [] }
        let domain = min(max(domainStart, window.start), window.end)
        guard domain < window.end else { return [] }
        let clipped = intervals.compactMap { interval -> (Date, Date, DeviationStatus)? in
            let s = max(interval.start, domain), e = min(interval.end, window.end)
            guard e > s else { return nil }
            return (s, e, interval.status)
        }.sorted { $0.0 < $1.0 }
        let uncomputedDuration = max(0, uncomputedSeconds)
        let uncomputedStart = max(domain, window.end.addingTimeInterval(-uncomputedDuration))
        let hasUncomputed = uncomputedDuration > 0 && uncomputedStart < window.end
        var bands: [PhoneTimelineCoverageBand] = []
        for (index, item) in clipped.enumerated() where item.2 == .abstained {
            bands.append(PhoneTimelineCoverageBand(id: "abstained-\(index)-\(item.0.timeIntervalSince1970)", start: item.0, end: item.1, kind: .insufficientEvidence))
        }
        if hasUncomputed {
            bands.append(PhoneTimelineCoverageBand(id: "uncomputed-\(uncomputedStart.timeIntervalSince1970)", start: uncomputedStart, end: window.end, kind: .uncomputed))
        }
        // 覆盖区间 = 评估区间 ∪ 未计算尾段；其余（至窗口末端）才是缺测。
        var covered: [(Date, Date)] = clipped.map { ($0.0, $0.1) }
        if hasUncomputed { covered.append((uncomputedStart, window.end)) }
        covered.sort { $0.0 < $1.0 }
        // 011r-2：只对已重建范围分类；此前的时段（例如昨日夜间）保持未分类，不能标成缺测。
        var cursor = domain
        for (s, e) in covered {
            if s > cursor {
                bands.append(PhoneTimelineCoverageBand(id: "missing-\(cursor.timeIntervalSince1970)", start: cursor, end: s, kind: .missing))
            }
            cursor = max(cursor, e)
        }
        if cursor < window.end {
            bands.append(PhoneTimelineCoverageBand(id: "missing-\(cursor.timeIntervalSince1970)", start: cursor, end: window.end, kind: .missing))
        }
        return bands.sorted { $0.start < $1.start }
    }
}
