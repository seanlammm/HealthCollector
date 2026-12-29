import Foundation

/// 011o 诊断对账：把原始有效样本按统一去重、窗口、参考基线和已确认排除逐项归因。
/// 只输出去标识的计数与原因，不把原始观测放进报告。
public enum BaselineReconciliationReference: String, Codable, CaseIterable, Hashable, Sendable {
    case primarySameTime
    case recentAllDayAuxiliary
    case longTermSameTime

    public var displayName: String {
        switch self {
        case .primarySameTime: return "30 天同时段"
        case .recentAllDayAuxiliary: return "7 天全天"
        case .longTermSameTime: return "90 天长期"
        }
    }

    var lookback: BaselineLookback {
        switch self {
        case .primarySameTime: return .primary
        case .recentAllDayAuxiliary: return .recent
        case .longTermSameTime: return .longTerm
        }
    }

}

public enum BaselineReconciliationExclusionReason: String, Codable, CaseIterable, Hashable, Sendable {
    case duplicate
    case confirmedIllness
    case outsideLookbackWindow
    case confirmedExercise
    case confirmedSleep
    case outsideSameTimeReference
    case noBaselineVersion
    case unmatchedByBaselineRules

    public var displayName: String {
        switch self {
        case .duplicate: return "重复样本（统一去重）"
        case .confirmedIllness: return "已确认生病"
        case .outsideLookbackWindow: return "参考窗口外"
        case .confirmedExercise: return "已确认运动"
        case .confirmedSleep: return "已确认睡眠"
        case .outsideSameTimeReference: return "不在同时段参考范围"
        case .noBaselineVersion: return "没有可用基线版本"
        case .unmatchedByBaselineRules: return "基线规则未纳入"
        }
    }
}

public struct BaselineReconciliationReasonCount: Codable, Equatable, Sendable {
    public let reason: BaselineReconciliationExclusionReason
    public let count: Int

    public init(reason: BaselineReconciliationExclusionReason, count: Int) {
        self.reason = reason
        self.count = count
    }
}

public struct BaselineReconciliationRow: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let reference: BaselineReconciliationReference
    public let baselineVersionID: String?
    public let context: BaselineContextKey?
    public let windowStart: Date
    public let windowEnd: Date
    public let rawValidCount: Int
    public let includedCount: Int
    public let excludedCount: Int
    public let exclusionReasons: [BaselineReconciliationReasonCount]
    /// 011v：实际参与 ÷ 原始有效；分母为 0 时不定义（nil），不能写成 0%。
    /// 基线成熟度覆盖：有效天 ÷ 观测跨度天；没有可用基线版本时为 nil。
    public let coverage: Double?
    public let effectiveDayCount: Int?
    public let observedDaySpan: Int?

    public init(
        metric: BaselineMetric,
        reference: BaselineReconciliationReference,
        baselineVersionID: String?,
        context: BaselineContextKey?,
        windowStart: Date,
        windowEnd: Date,
        rawValidCount: Int,
        includedCount: Int,
        excludedCount: Int,
        exclusionReasons: [BaselineReconciliationReasonCount],
        coverage: Double? = nil,
        effectiveDayCount: Int? = nil,
        observedDaySpan: Int? = nil
    ) {
        self.metric = metric
        self.reference = reference
        self.baselineVersionID = baselineVersionID
        self.context = context
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.rawValidCount = rawValidCount
        self.includedCount = includedCount
        self.excludedCount = excludedCount
        self.exclusionReasons = exclusionReasons
        self.coverage = coverage
        self.effectiveDayCount = effectiveDayCount
        self.observedDaySpan = observedDaySpan
    }

    public var reconciles: Bool {
        rawValidCount == includedCount + excludedCount
            && excludedCount == exclusionReasons.reduce(0) { $0 + $1.count }
    }

    public var sampleUtilization: Double? {
        guard rawValidCount > 0 else { return nil }
        return Double(includedCount) / Double(rawValidCount)
    }

    public var referenceDisplayName: String { reference.displayName }
}

public enum BaselineReconciliationEngine {
    public static let metrics: [BaselineMetric] = [.heartRate, .hrvSDNN, .hrvRMSSD]

    /// 只按已保存观测与评估快照对账，不读取时间线滑块，也不改变任何基线或判定。
    public static func build(
        observations: [BaselineObservation],
        evaluation: BaselineEvaluation,
        primaryContext: BaselineContextKey,
        calendar: Calendar = Calendar(identifier: .gregorian),
        confirmedExclusions: [BaselineExcludedInterval] = [],
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> [BaselineReconciliationRow] {
        var rows: [BaselineReconciliationRow] = []
        for metric in metrics {
            if shouldCancel() { return rows }
            let raw = observations.filter { $0.metric == metric }
            let accepted = raw.filter { isAccepted($0, asOf: evaluation.asOf) }
            let deduplicated = deduplicate(accepted)
            if shouldCancel() { return rows }
            let includedIdentities = includedIdentitySet(
                version: evaluation.version(metric: metric, context: primaryContext, lookback: .primary)
            )
            let sevenDayVersion = evaluation.sevenDayAllDayVersion(for: metric)
            let longTermVersion = evaluation.version(metric: metric, context: primaryContext, lookback: .longTerm)
            rows.append(row(
                metric: metric,
                reference: .primarySameTime,
                context: primaryContext,
                version: evaluation.version(metric: metric, context: primaryContext, lookback: .primary),
                accepted: accepted,
                unique: deduplicated.unique,
                includedIdentities: includedIdentities,
                evaluation: evaluation,
                calendar: calendar,
                exclusions: confirmedExclusions,
                isAuxiliary: false
            ))
            let auxContext = BaselineContextKey(time: .allDay, activity: nil)
            let auxIncluded = includedIdentitySet(version: sevenDayVersion)
            rows.append(row(
                metric: metric,
                reference: .recentAllDayAuxiliary,
                context: auxContext,
                version: sevenDayVersion,
                accepted: accepted,
                unique: deduplicated.unique,
                includedIdentities: auxIncluded,
                evaluation: evaluation,
                calendar: calendar,
                exclusions: confirmedExclusions,
                isAuxiliary: true
            ))
            // 90 天长期与 30 天同时段使用同一时间情境，但只有自己的窗口和版本。
            rows.append(row(
                metric: metric,
                reference: .longTermSameTime,
                context: primaryContext,
                version: longTermVersion,
                accepted: accepted,
                unique: deduplicated.unique,
                includedIdentities: includedIdentitySet(version: longTermVersion),
                evaluation: evaluation,
                calendar: calendar,
                exclusions: confirmedExclusions,
                isAuxiliary: false
            ))
        }
        return rows
    }

    private static func isAccepted(_ observation: BaselineObservation, asOf: Date) -> Bool {
        guard observation.sampledAt <= asOf,
              observation.sampleEndedAt <= asOf,
              observation.arrivalAt <= asOf,
              observation.quality == .accepted,
              observation.value.isFinite,
              observation.sampleEndedAt >= observation.sampledAt,
              observation.metric.normalizedUnit(observation.unit) != nil else { return false }
        return true
    }

    private static func deduplicate(_ accepted: [BaselineObservation]) -> (unique: [BaselineObservation], duplicates: [BaselineObservation]) {
        let ordered = accepted.enumerated().sorted { left, right in
            let l = left.element
            let r = right.element
            if l.sampledAt != r.sampledAt { return l.sampledAt < r.sampledAt }
            if l.arrivalAt != r.arrivalAt { return l.arrivalAt < r.arrivalAt }
            if l.id != r.id { return l.id < r.id }
            return left.offset < right.offset
        }.map(\.element)
        var seen = Set<String>()
        var unique: [BaselineObservation] = []
        var duplicates: [BaselineObservation] = []
        for observation in ordered {
            if seen.insert(identity(observation)).inserted {
                unique.append(observation)
            } else {
                duplicates.append(observation)
            }
        }
        return (unique, duplicates)
    }

    private static func identity(_ observation: BaselineObservation) -> String {
        "\(observation.id)|\(observation.metric.rawValue)|\(observation.sampledAt.timeIntervalSince1970)"
    }

    private static func includedIdentitySet(version: BaselineVersion?) -> Set<String> {
        guard let chosen = version else { return [] }
        return Set(chosen.evidence.map { "\($0.id)|\(chosen.metric.rawValue)|\($0.sampledAt.timeIntervalSince1970)" })
    }

    private static func windowStart(for lookback: BaselineLookback, asOf: Date, calendar: Calendar) -> Date {
        let startOfDay = calendar.startOfDay(for: asOf)
        let days = -lookback.rawValue
        return calendar.date(byAdding: .day, value: days, to: startOfDay)
            ?? startOfDay.addingTimeInterval(TimeInterval(days) * 86_400)
    }

    private static func activeExclusions(_ exclusions: [BaselineExcludedInterval], asOf: Date) -> [BaselineExcludedInterval] {
        exclusions.filter { $0.confirmedAt <= asOf && $0.start <= $0.end && $0.start <= asOf }
    }

    private static func matchesSameTimeContext(
        _ observation: BaselineObservation,
        context: BaselineContextKey,
        calendar: Calendar
    ) -> Bool {
        switch context.time {
        case .timeOfDay(let band):
            let components = calendar.dateComponents([.hour, .minute], from: observation.sampledAt)
            guard let hour = components.hour, let minute = components.minute else { return false }
            let value = hour * 60 + minute
            return value >= band.startMinute && value < band.endMinute
        case .sinceWake:
            // 对账调用方不传醒来锚点时，残留的“非同时段”原因即可解释；不猜醒来时间。
            return false
        case .allDay:
            return false
        }
    }

    private static func row(
        metric: BaselineMetric,
        reference: BaselineReconciliationReference,
        context: BaselineContextKey,
        version: BaselineVersion?,
        accepted: [BaselineObservation],
        unique: [BaselineObservation],
        includedIdentities: Set<String>,
        evaluation: BaselineEvaluation,
        calendar: Calendar,
        exclusions: [BaselineExcludedInterval],
        isAuxiliary: Bool
    ) -> BaselineReconciliationRow {
        let start = version?.windowStart ?? windowStart(for: reference.lookback, asOf: evaluation.asOf, calendar: calendar)
        let end = version?.windowEnd ?? calendar.startOfDay(for: evaluation.asOf)
        let active = activeExclusions(exclusions, asOf: evaluation.asOf)
        var counts: [BaselineReconciliationExclusionReason: Int] = [:]
        // 统一去重按“第一次出现的身份”保留一条；其余重复出现也必须计入排除。
        // 不能拿 Set 去对照：重复条目的身份同样在 unique 里，会被误算为纳入。
        let duplicateCount = accepted.count - unique.count
        if duplicateCount > 0 { counts[.duplicate, default: 0] += duplicateCount }
        var included = 0
        for observation in unique {
            let id = identity(observation)
            if includedIdentities.contains(id) {
                included += 1
                continue
            }
            if version == nil {
                counts[.noBaselineVersion, default: 0] += 1
                continue
            }
            if active.contains(where: { $0.kind == .confirmedIllness && $0.contains(observation.sampledAt) }) {
                counts[.confirmedIllness, default: 0] += 1
                continue
            }
            if observation.sampledAt < start || observation.sampledAt >= end {
                counts[.outsideLookbackWindow, default: 0] += 1
                continue
            }
            if isAuxiliary {
                if active.contains(where: { $0.kind == .confirmedExercise && $0.contains(observation.sampledAt) }) {
                    counts[.confirmedExercise, default: 0] += 1
                    continue
                }
                if active.contains(where: { $0.kind == .confirmedSleep && $0.contains(observation.sampledAt) }) {
                    counts[.confirmedSleep, default: 0] += 1
                    continue
                }
                counts[.unmatchedByBaselineRules, default: 0] += 1
            } else if !matchesSameTimeContext(observation, context: context, calendar: calendar) {
                counts[.outsideSameTimeReference, default: 0] += 1
            } else {
                counts[.unmatchedByBaselineRules, default: 0] += 1
            }
        }
        let excluded = accepted.count - included
        let maturity = version?.maturity
        let reasons = BaselineReconciliationExclusionReason.allCases.compactMap { reason -> BaselineReconciliationReasonCount? in
            guard let value = counts[reason], value > 0 else { return nil }
            return BaselineReconciliationReasonCount(reason: reason, count: value)
        }
        return BaselineReconciliationRow(
            metric: metric,
            reference: reference,
            baselineVersionID: version?.id,
            context: version?.context ?? context,
            windowStart: start,
            windowEnd: end,
            rawValidCount: accepted.count,
            includedCount: included,
            excludedCount: excluded,
            exclusionReasons: reasons,
            coverage: maturity?.coverage,
            effectiveDayCount: maturity?.effectiveDayCount,
            observedDaySpan: maturity?.observedDaySpan
        )
    }
}
