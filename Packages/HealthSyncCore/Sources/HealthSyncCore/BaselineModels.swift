import Foundation

/// 011c 的个人基线指标。前四项是 15 分钟即时证据；其余是日级背景。
/// 日级指标的时间字段仍代表其发生或分档的日期，不改变 011a 的即时新鲜度规则。
public enum BaselineMetric: String, Codable, CaseIterable, Hashable, Sendable {
    case heartRate
    case hrvSDNN
    case hrvRMSSD
    case respiratoryRate
    case restingHeartRate
    case sleepWristTemperature
    case oxygenSaturation
    case sleepDuration
    case sleepContinuity

    public enum Category: String, Codable, Hashable, Sendable {
        case acute
        case dailyBackground
    }

    public var category: Category {
        switch self {
        case .heartRate, .hrvSDNN, .hrvRMSSD, .respiratoryRate: return .acute
        case .restingHeartRate, .sleepWristTemperature, .oxygenSaturation, .sleepDuration, .sleepContinuity:
            return .dailyBackground
        }
    }

    public var isAcute: Bool { category == .acute }

    public var displayName: String {
        switch self {
        case .heartRate: return "心率"
        case .hrvSDNN: return "心率变异性 SDNN"
        case .hrvRMSSD: return "心率变异性 RMSSD"
        case .respiratoryRate: return "呼吸频率"
        case .restingHeartRate: return "静息心率"
        case .sleepWristTemperature: return "睡眠腕温"
        case .oxygenSaturation: return "血氧饱和度"
        case .sleepDuration: return "睡眠时长"
        case .sleepContinuity: return "睡眠连续性"
        }
    }

    /// 此处是基线引擎要求的规范单位；上游必须在进入基线前完成单位换算。
    public var canonicalUnit: String {
        switch self {
        case .heartRate, .hrvSDNN, .hrvRMSSD, .respiratoryRate, .restingHeartRate:
            return self.isAcute && (self == .hrvSDNN || self == .hrvRMSSD) ? "ms" : "count/min"
        case .sleepWristTemperature: return "degC"
        case .oxygenSaturation: return "%"
        case .sleepDuration: return "min"
        case .sleepContinuity: return "fraction"
        }
    }

    /// 对 011a 的四个即时指标提供无损映射；日级指标不属于 DataQualityMetric。
    public var dataQualityMetric: DataQualityMetric? {
        switch self {
        case .heartRate: return .heartRate
        case .hrvSDNN: return .hrvSDNN
        case .hrvRMSSD: return .hrvRMSSD
        case .respiratoryRate: return .respiratoryRate
        default: return nil
        }
    }

    public init?(dataQualityMetric: DataQualityMetric) {
        switch dataQualityMetric {
        case .heartRate: self = .heartRate
        case .hrvSDNN: self = .hrvSDNN
        case .hrvRMSSD: self = .hrvRMSSD
        case .respiratoryRate: self = .respiratoryRate
        }
    }

    /// 与 HealthKit 原始类型标识一致；睡眠分析是类别样本、连续性为派生值，故没有单一 quantity 标识。
    public var typeIdentifier: String? {
        switch self {
        case .heartRate: return "HKQuantityTypeIdentifierHeartRate"
        case .hrvSDNN: return "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"
        case .hrvRMSSD: return "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"
        case .respiratoryRate: return "HKQuantityTypeIdentifierRespiratoryRate"
        case .restingHeartRate: return "HKQuantityTypeIdentifierRestingHeartRate"
        case .sleepWristTemperature: return "HKQuantityTypeIdentifierAppleSleepingWristTemperature"
        case .oxygenSaturation: return "HKQuantityTypeIdentifierOxygenSaturation"
        case .sleepDuration, .sleepContinuity: return nil
        }
    }

    /// 只接受规范单位及常见同义写法，不做数值换算，避免默默假定血氧 0–1 / 0–100 或温度单位。
    public func normalizedUnit(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let unit = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch self {
        case .heartRate, .hrvRMSSD, .hrvSDNN, .respiratoryRate, .restingHeartRate:
            if self == .hrvSDNN || self == .hrvRMSSD {
                return ["ms", "millisecond", "milliseconds"].contains(unit) ? "ms" : nil
            }
            return ["count/min", "count/minute", "counts/min", "bpm", "beats/min"].contains(unit) ? "count/min" : nil
        case .sleepWristTemperature:
            return ["degc", "°c", "℃", "celsius", "c"].contains(unit) ? "degC" : nil
        case .oxygenSaturation:
            return ["%", "percent"].contains(unit) ? "%" : nil
        case .sleepDuration:
            return ["min", "minute", "minutes"].contains(unit) ? "min" : nil
        case .sleepContinuity:
            return ["fraction", "ratio"].contains(unit) ? "fraction" : nil
        }
    }

    /// stable-key 顺序，用于版本列表的确定性排序。
    public var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

public enum BaselineActivityLevel: String, Codable, CaseIterable, Hashable, Sendable {
    case low
    case typical
    case high
    case unknown

    public var displayName: String {
        switch self {
        case .low: return "低活动"
        case .typical: return "日常活动"
        case .high: return "高活动"
        case .unknown: return "活动未知"
        }
    }
}

/// 活动情境必须带证据引用；低/高活动没有证据时自动按未知处理，而不是推断为静坐。
public struct BaselineActivityContext: Codable, Equatable, Hashable, Sendable {
    public let level: BaselineActivityLevel
    public let evidenceSampleIDs: [String]

    public init(level: BaselineActivityLevel = .unknown, evidenceSampleIDs: [String] = []) {
        self.level = level
        self.evidenceSampleIDs = evidenceSampleIDs
    }

    public static let unknown = BaselineActivityContext()

    public var effectiveLevel: BaselineActivityLevel {
        switch level {
        case .low, .high:
            let hasEvidence = evidenceSampleIDs.contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return hasEvidence ? level : .unknown
        case .typical, .unknown:
            return level
        }
    }
}

/// 已确认起床锚点。confirmedAt 是确认这件事的时间；在评估时点之前尚未确认的锚点不能参与回放。
public struct BaselineWakeAnchor: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let wakeAt: Date
    public let confirmedAt: Date

    public init(id: String, wakeAt: Date, confirmedAt: Date) {
        self.id = id
        self.wakeAt = wakeAt
        self.confirmedAt = confirmedAt
    }
}

public enum BaselineObservationQuality: String, Codable, Hashable, Sendable {
    case accepted
    case rejected
}

/// 送入基线计算的单条观测。质量标志用于保留上游判断；引擎会拒绝 rejected、非法值、
/// 错误单位及倒置时间范围，不把缺测补零，也不在 asOf 之后偷看样本。
public struct BaselineObservation: Codable, Equatable, Sendable {
    public let id: String
    public let metric: BaselineMetric
    public let value: Double
    public let unit: String
    public let sampledAt: Date
    public let sampleEndedAt: Date
    public let arrivalAt: Date
    public let source: DataQualitySource
    public let activity: BaselineActivityContext
    public let quality: BaselineObservationQuality
    public let qualityIssues: [DataQualityIssue]

    public init(
        id: String,
        metric: BaselineMetric,
        value: Double,
        unit: String? = nil,
        sampledAt: Date,
        sampleEndedAt: Date? = nil,
        arrivalAt: Date? = nil,
        source: DataQualitySource = DataQualitySource(),
        activity: BaselineActivityContext = .unknown,
        quality: BaselineObservationQuality = .accepted,
        qualityIssues: [DataQualityIssue] = []
    ) {
        self.id = id
        self.metric = metric
        self.value = value
        self.unit = unit ?? metric.canonicalUnit
        self.sampledAt = sampledAt
        self.sampleEndedAt = sampleEndedAt ?? sampledAt
        self.arrivalAt = arrivalAt ?? sampledAt
        self.source = source
        self.activity = activity
        self.quality = quality
        self.qualityIssues = qualityIssues
    }
}

public struct BaselineMinuteBand: Codable, Equatable, Hashable, Sendable {
    public let startMinute: Int
    public let endMinute: Int

    public init(startMinute: Int, endMinute: Int) {
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    public var clockLabel: String {
        func label(_ minute: Int) -> String {
            String(format: "%02d:%02d", minute / 60, minute % 60)
        }
        return "\(label(startMinute))–\(label(endMinute))"
    }
}

public enum BaselineTimeContext: Codable, Equatable, Hashable, Sendable {
    case timeOfDay(BaselineMinuteBand)
    case sinceWake(BaselineMinuteBand)
    /// 011r：7 天全天独立基线，截至昨日完整自然日；不是同时段基线的辅助或融合项。
    case allDay

    public var displayName: String {
        switch self {
        case .timeOfDay(let band): return band.clockLabel
        case .sinceWake(let band): return "起床后 \(band.startMinute)–\(band.endMinute) 分钟"
        case .allDay: return "全天"
        }
    }
}

/// 011r：经确认、可解释的排除时段。只从 7 天全天排除运动和睡眠；
/// 已确认生病从三项均排除。30/90 天同时段不按活动过滤；绝不删除观测。
public enum BaselineExclusionKind: String, Codable, CaseIterable, Hashable, Sendable {
    case confirmedExercise
    case confirmedSleep
    case confirmedIllness

    public var displayName: String {
        switch self {
        case .confirmedExercise: return "已确认运动"
        case .confirmedSleep: return "已确认睡眠"
        case .confirmedIllness: return "已确认生病"
        }
    }
}

public struct BaselineExcludedInterval: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: BaselineExclusionKind
    public let start: Date
    public let end: Date
    /// 只有确认时间不晚于评估时点才生效，避免回放使用未来确认。
    public let confirmedAt: Date

    public init(id: String, kind: BaselineExclusionKind, start: Date, end: Date, confirmedAt: Date) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.confirmedAt = confirmedAt
    }

    public func contains(_ date: Date) -> Bool {
        date >= start && date <= end
    }
}

/// 一个基线组的完整情境：时间对齐方式 + 活动分层。activity == nil 表示同一时间下的
/// 全活动回退组；有效活动不能是 unknown（在构造时归一为 nil）。
public struct BaselineContextKey: Codable, Equatable, Hashable, Sendable {
    public let time: BaselineTimeContext
    public let activity: BaselineActivityLevel?

    public init(time: BaselineTimeContext, activity: BaselineActivityLevel? = nil) {
        self.time = time
        self.activity = (activity == nil || activity == .unknown) ? nil : activity
    }

    public var isAggregateActivity: Bool { activity == nil }

    public var displayName: String {
        "\(time.displayName) · \(activity?.displayName ?? "全部活动")"
    }
}

public enum BaselineLookback: Int, Codable, CaseIterable, Hashable, Sendable {
    case recent = 7
    case primary = 30
    case longTerm = 90

    public var displayName: String {
        switch self {
        case .recent: return "7 天全天"
        case .primary: return "30 天同时段"
        case .longTerm: return "90 天长期"
        }
    }
}

public struct BaselineMaturityRequirement: Codable, Equatable, Sendable {
    public let minimumEffectiveDays: Int
    public let minimumCoverage: Double
    public let minimumSampleCount: Int
    public let maximumRelativeDispersion: Double

    public init(
        minimumEffectiveDays: Int,
        minimumCoverage: Double,
        minimumSampleCount: Int,
        maximumRelativeDispersion: Double
    ) {
        self.minimumEffectiveDays = minimumEffectiveDays
        self.minimumCoverage = minimumCoverage
        self.minimumSampleCount = minimumSampleCount
        self.maximumRelativeDispersion = maximumRelativeDispersion
    }
}

/// 011c 候选政策；011r 调整日界与三项独立基线后更新版本号，阈值本身未改。
/// 所有阈值都是待回放验证的候选，不是医学标准，也尚未冻结。
public struct BaselinePolicy: Codable, Equatable, Sendable {
    public var policyVersion: String
    public var timeOfDayBandMinutes: Int
    public var sinceWakeBandMinutes: Int
    public var morningAlignmentWindowMinutes: Int
    public var maturityHistoryDays: Int
    public var cautiousRequirement: BaselineMaturityRequirement
    public var gradedRequirement: BaselineMaturityRequirement
    public var stableRequirement: BaselineMaturityRequirement

    public init(
        policyVersion: String = "011r-complete-day-three-baseline-v1",
        timeOfDayBandMinutes: Int = 180,
        sinceWakeBandMinutes: Int = 60,
        morningAlignmentWindowMinutes: Int = 240,
        maturityHistoryDays: Int = 90,
        cautiousRequirement: BaselineMaturityRequirement = BaselineMaturityRequirement(
            minimumEffectiveDays: 7, minimumCoverage: 0.5, minimumSampleCount: 20,
            maximumRelativeDispersion: 0.5
        ),
        gradedRequirement: BaselineMaturityRequirement = BaselineMaturityRequirement(
            minimumEffectiveDays: 14, minimumCoverage: 0.6, minimumSampleCount: 40,
            maximumRelativeDispersion: 0.45
        ),
        stableRequirement: BaselineMaturityRequirement = BaselineMaturityRequirement(
            minimumEffectiveDays: 30, minimumCoverage: 0.7, minimumSampleCount: 80,
            maximumRelativeDispersion: 0.4
        )
    ) {
        self.policyVersion = policyVersion
        self.timeOfDayBandMinutes = timeOfDayBandMinutes
        self.sinceWakeBandMinutes = sinceWakeBandMinutes
        self.morningAlignmentWindowMinutes = morningAlignmentWindowMinutes
        self.maturityHistoryDays = maturityHistoryDays
        self.cautiousRequirement = cautiousRequirement
        self.gradedRequirement = gradedRequirement
        self.stableRequirement = stableRequirement
    }

    public static let candidateV1 = BaselinePolicy()

    public var morningAlignmentWindowSeconds: TimeInterval {
        TimeInterval(morningAlignmentWindowMinutes) * 60
    }

    public func timeOfDayBand(minuteOfDay: Int) -> BaselineMinuteBand {
        let width = max(1, timeOfDayBandMinutes)
        let clamped = min(max(minuteOfDay, 0), 1439)
        let start = (clamped / width) * width
        return BaselineMinuteBand(startMinute: start, endMinute: min(1440, start + width))
    }

    public func sinceWakeBand(minutesSinceWake: Int) -> BaselineMinuteBand {
        let width = max(1, sinceWakeBandMinutes)
        let clamped = max(0, minutesSinceWake)
        let start = (clamped / width) * width
        return BaselineMinuteBand(startMinute: start, endMinute: start + width)
    }
}

public enum BaselineMaturityPhase: String, Codable, CaseIterable, Hashable, Sendable {
    case accumulating
    case cautious
    case graded
    case stable

    public var displayName: String {
        switch self {
        case .accumulating: return "积累中"
        case .cautious: return "谨慎"
        case .graded: return "分级"
        case .stable: return "稳定"
        }
    }

    public var rank: Int {
        switch self {
        case .accumulating: return 0
        case .cautious: return 1
        case .graded: return 2
        case .stable: return 3
        }
    }

    public var next: BaselineMaturityPhase? {
        switch self {
        case .accumulating: return .cautious
        case .cautious: return .graded
        case .graded: return .stable
        case .stable: return nil
        }
    }
}

public enum BaselineMaturityGate: String, Codable, Hashable, Sendable {
    case effectiveDays
    case coverage
    case sampleCount
    case stability
}

public struct BaselineMaturityAssessment: Codable, Equatable, Sendable {
    public let phase: BaselineMaturityPhase
    public let effectiveDayCount: Int
    public let observedDaySpan: Int
    public let coverage: Double
    public let sampleCount: Int
    public let relativeDispersion: Double?
    public let unmetGatesForNextPhase: [BaselineMaturityGate]

    public var isAccumulating: Bool { phase == .accumulating }
}

public enum BaselineMaturitySource: String, Codable, Hashable, Sendable {
    case automatic
    case developerManual
}

/// 开发手动切换与自动分期分开存放；不覆盖 maturity 里的计算结论。
public struct BaselineManualMaturityOverride: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let context: BaselineContextKey
    public let phase: BaselineMaturityPhase
    public let markedAt: Date
    public let note: String

    public init(
        metric: BaselineMetric,
        context: BaselineContextKey,
        phase: BaselineMaturityPhase,
        markedAt: Date,
        note: String = ""
    ) {
        self.metric = metric
        self.context = context
        self.phase = phase
        self.markedAt = markedAt
        self.note = note
    }
}

public enum BaselineDirection: String, Codable, Hashable, Sendable {
    case lower
    case higher
    case within

    public var displayName: String {
        switch self {
        case .lower: return "偏低"
        case .higher: return "偏高"
        case .within: return "范围内"
        }
    }
}

/// 内部数值候选带；对外文案只来自其三个 displayName：与平时相近 / 轻微偏离 / 明显偏离。
public enum BaselineBand: String, Codable, Hashable, Sendable {
    case similar
    case mildLower
    case mildHigher
    case obviousLower
    case obviousHigher

    public var displayName: String {
        switch self {
        case .similar: return "与平时相近"
        case .mildLower, .mildHigher: return "轻微偏离"
        case .obviousLower, .obviousHigher: return "明显偏离"
        }
    }

    public var direction: BaselineDirection {
        switch self {
        case .similar: return .within
        case .mildLower, .obviousLower: return .lower
        case .mildHigher, .obviousHigher: return .higher
        }
    }
}

public struct BaselineDistribution: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let median: Double
    public let mad: Double
    public let p05: Double
    public let p10: Double
    public let p90: Double
    public let p95: Double
    public let minValue: Double
    public let maxValue: Double
    public let relativeDispersion: Double?

    /// 线性插值分位数（Hyndman–Fan type 7）：index = p * (n - 1)。
    /// 这是可复现的候选口径，不是医学阈值。
    public init?(values: [Double]) {
        guard !values.isEmpty, values.allSatisfy({ $0.isFinite }) else { return nil }
        let sorted = values.sorted()
        let n = sorted.count
        func quantile(_ p: Double) -> Double {
            if n == 1 { return sorted[0] }
            let position = p * Double(n - 1)
            let lower = Int(floor(position))
            let upper = Int(ceil(position))
            let fraction = position - Double(lower)
            return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
        }
        let median = quantile(0.5)
        let deviations = sorted.map { abs($0 - median) }.sorted()
        func deviationQuantile(_ p: Double) -> Double {
            if n == 1 { return deviations[0] }
            let position = p * Double(n - 1)
            let lower = Int(floor(position))
            let upper = Int(ceil(position))
            let fraction = position - Double(lower)
            return deviations[lower] + (deviations[upper] - deviations[lower]) * fraction
        }
        let mad = deviationQuantile(0.5)
        self.sampleCount = n
        self.median = median
        self.mad = mad
        self.p05 = quantile(0.05)
        self.p10 = quantile(0.10)
        self.p90 = quantile(0.90)
        self.p95 = quantile(0.95)
        self.minValue = sorted[0]
        self.maxValue = sorted[n - 1]
        self.relativeDispersion = abs(median) > 0 ? 1.4826 * mad / abs(median) : nil
    }

    /// P10–P90 相近；其外侧至 P5/P95 轻微；更外侧明显。边界值包含在较温和的一档。
    public func classify(_ value: Double) -> BaselineBand? {
        guard value.isFinite else { return nil }
        // 线性插值会把 9.55 这类十进制边界变成 9.549999999999999；
        // 以极小相对容差保证边界值落在较温和的一档，而不是误判为明显偏离。
        func strictlyBelow(_ boundary: Double) -> Bool {
            value < boundary - Self.boundaryTolerance(boundary)
        }
        func strictlyAbove(_ boundary: Double) -> Bool {
            value > boundary + Self.boundaryTolerance(boundary)
        }
        if strictlyBelow(p05) { return .obviousLower }
        if strictlyBelow(p10) { return .mildLower }
        if strictlyAbove(p95) { return .obviousHigher }
        if strictlyAbove(p90) { return .mildHigher }
        return .similar
    }

    /// 011t：判定过程的代入式也用这个容差，保证展示与核心分档是同一个边缘口径。
    public static func boundaryTolerance(_ boundary: Double) -> Double {
        max(1e-12, abs(boundary) * 1e-12)
    }
}

public struct BaselineEvidenceSample: Codable, Equatable, Sendable {
    public let id: String
    public let value: Double
    public let unit: String
    public let sampledAt: Date
    public let sampleEndedAt: Date
    public let arrivalAt: Date
    public let source: DataQualitySource
    public let activityLevel: BaselineActivityLevel
    public let activityEvidenceSampleIDs: [String]
    public let qualityIssues: [DataQualityIssue]
}

public struct BaselineSourceSummary: Codable, Equatable, Sendable {
    public let identityKey: String
    public let displayName: String
    public let sampleCount: Int
    public let earliestSampledAt: Date
    public let latestSampledAt: Date
}

public struct BaselineVersion: Codable, Equatable, Sendable {
    public internal(set) var id: String
    public let metric: BaselineMetric
    public let context: BaselineContextKey
    public let lookback: BaselineLookback
    public let evaluatedAt: Date
    public let dataAvailableThrough: Date
    public let windowStart: Date
    public let windowEnd: Date
    public let maturityWindowStart: Date
    public let distribution: BaselineDistribution
    public let maturity: BaselineMaturityAssessment
    public let developerMaturityOverride: BaselineManualMaturityOverride?
    public let qualityIssueCounts: [String: Int]
    public let sourceSummaries: [BaselineSourceSummary]
    public let evidence: [BaselineEvidenceSample]
    public let evidenceFingerprint: String
    public let policy: BaselinePolicy

    public var sampleCount: Int { distribution.sampleCount }
    public var includedSampleIDs: [String] { evidence.map(\.id) }
    /// 011r：7 天全天是三项独立基线之一，不再称“辅助”。旧属性名仅为诊断快照兼容保留。
    public var isSevenDayAllDay: Bool {
        lookback == .recent && context.time == .allDay && context.activity == nil
    }
    public var isRecentAllDayAuxiliary: Bool { isSevenDayAllDay }
    public var isPrimarySameTime: Bool {
        lookback == .primary && context.time != .allDay
    }
    public var referenceDisplayName: String {
        if isSevenDayAllDay { return "7 天全天" }
        if isPrimarySameTime { return "30 天同时段" }
        if lookback == .longTerm && context.time != .allDay { return "90 天长期" }
        return "\(lookback.displayName) · \(context.displayName)"
    }
    public var effectiveMaturityPhase: BaselineMaturityPhase {
        developerMaturityOverride?.phase ?? maturity.phase
    }
    public var maturitySource: BaselineMaturitySource {
        developerMaturityOverride == nil ? .automatic : .developerManual
    }

    public func classify(_ value: Double) -> BaselineBand? { distribution.classify(value) }
}

public struct BaselineExclusionSummary: Codable, Equatable, Sendable {
    public let totalInputCount: Int
    public let acceptedCount: Int
    /// 011o：同一去重口径下被合并的重复样本身份数（不删除原始证据）。
    public let duplicateCount: Int
    /// 011o：已确认生病时段单列排除出日常基线的样本数。
    public let confirmedIllnessExcludedCount: Int
    public let futureNotAvailableCount: Int
    public let qualityRejectedCount: Int
    public let invalidValueCount: Int
    public let unitMismatchCount: Int
    public let invalidTimeRangeCount: Int
    public let acceptedQualityIssueCounts: [String: Int]
}

public struct BaselineEvaluation: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let asOf: Date
    public let timeZoneIdentifier: String
    public let timeZoneOffsetSeconds: Int
    public let policy: BaselinePolicy
    public let exclusions: BaselineExclusionSummary
    public let versions: [BaselineVersion]

    public func version(
        metric: BaselineMetric,
        context: BaselineContextKey,
        lookback: BaselineLookback = .primary
    ) -> BaselineVersion? {
        versions.first {
            $0.metric == metric && $0.context == context && $0.lookback == lookback
        }
    }

    public func versions(metric: BaselineMetric) -> [BaselineVersion] {
        versions.filter { $0.metric == metric }
    }

    public func version(id: String) -> BaselineVersion? {
        versions.first { $0.id == id }
    }

    /// 011r 的 7 天全天独立基线；成熟度不足时也返回版本，由调用方显式展示“仍积累”。
    public func sevenDayAllDayVersion(for metric: BaselineMetric) -> BaselineVersion? {
        versions.filter { $0.metric == metric && $0.isSevenDayAllDay }
            .sorted { left, right in
                if left.effectiveMaturityPhase.rank != right.effectiveMaturityPhase.rank {
                    return left.effectiveMaturityPhase.rank > right.effectiveMaturityPhase.rank
                }
                return left.id < right.id
            }
            .first
    }

    /// 011o 兼容别名；011r 起新代码使用 sevenDayAllDayVersion(for:)。
    public func auxiliaryAllDayVersion(for metric: BaselineMetric) -> BaselineVersion? {
        sevenDayAllDayVersion(for: metric)
    }
}

public enum BaselineConfidence: String, Codable, Hashable, Sendable {
    case standard
    case reduced
}

public enum BaselineFallbackReason: String, Codable, Hashable, Sendable {
    case unknownActivity
    case activityContextInsufficient
    case wakeAlignmentInsufficient
}

public enum BaselineAbstentionReason: String, Codable, Hashable, Sendable {
    case evaluationIsInFuture
    case insufficientBaseline
    case insufficientSDNNSamples

    public var displayName: String {
        switch self {
        case .evaluationIsInFuture: return "评估时点在未来"
        case .insufficientBaseline: return "个人基线不足"
        case .insufficientSDNNSamples: return "SDNN 4 小时内不足两次测量"
        }
    }
}

public struct BaselineResolution: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let requestedAt: Date
    public let requestedTimeContext: BaselineTimeContext
    public let requestedActivityLevel: BaselineActivityLevel
    public let attemptedContexts: [BaselineContextKey]
    public let selectedVersion: BaselineVersion?
    public let confidence: BaselineConfidence
    public let fallbackReasons: [BaselineFallbackReason]
    public let abstentionReason: BaselineAbstentionReason?

    public var selectedContext: BaselineContextKey? { selectedVersion?.context }
    public var isAbstained: Bool { selectedVersion == nil }
    public var usedFallback: Bool { !fallbackReasons.isEmpty }
}

/// 历次版本账本只追加、按内容 ID 去重；不删除旧版本。真正的持久化由上层负责。
public struct BaselineVersionLedger: Codable, Equatable, Sendable {
    public private(set) var versions: [BaselineVersion]

    public init(versions: [BaselineVersion] = []) {
        var seen = Set<String>()
        self.versions = versions.filter { seen.insert($0.id).inserted }
    }

    @discardableResult
    public mutating func record(_ evaluation: BaselineEvaluation) -> Int {
        var seen = Set(versions.map(\.id))
        var inserted = 0
        for version in evaluation.versions where seen.insert(version.id).inserted {
            versions.append(version)
            inserted += 1
        }
        return inserted
    }

    public func latest(
        metric: BaselineMetric,
        context: BaselineContextKey,
        lookback: BaselineLookback
    ) -> BaselineVersion? {
        versions.last {
            $0.metric == metric && $0.context == context && $0.lookback == lookback
        }
    }

    public func history(
        metric: BaselineMetric,
        context: BaselineContextKey,
        lookback: BaselineLookback
    ) -> [BaselineVersion] {
        versions.filter {
            $0.metric == metric && $0.context == context && $0.lookback == lookback
        }
    }
}
