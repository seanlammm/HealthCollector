import Foundation

/// 011r-1：六条动态基线 + 综合评分的规则参数（全部是候选阈值，不是医学标准）。
/// 任何数字改动都必须更换 policyVersion，并进入回放结果版本。
public struct DeviationScorePolicy: Codable, Equatable, Hashable, Sendable {
    /// 011r-4 方案五：HRV 动态权重按实际采样龄从 70% 平滑降至 30%；缺失此字段的旧政策保持原固定权重/指数衰减。
    /// 011r-5：正式将 011r-2 的双基线与短期变化规则接入同一评分引擎。
    /// 缺省 nil 保持旧政策（7/30/90 三周期、无短期变化），旧 JSON 可继续解码。
    public struct ShortTermRule: Codable, Equatable, Hashable, Sendable {
        public var heartRateWindowMinutes: Int
        public var minimumHeartRateCells: Int
        public var hrvWindowMinutes: Int
        public var minimumHRVSamples: Int
        public var maximumBonusPoints: Double

        public init(heartRateWindowMinutes: Int = 30, minimumHeartRateCells: Int = 3, hrvWindowMinutes: Int = 240, minimumHRVSamples: Int = 1, maximumBonusPoints: Double = 10) {
            self.heartRateWindowMinutes = heartRateWindowMinutes
            self.minimumHeartRateCells = minimumHeartRateCells
            self.hrvWindowMinutes = hrvWindowMinutes
            self.minimumHRVSamples = minimumHRVSamples
            self.maximumBonusPoints = maximumBonusPoints
        }
    }

    public struct HRVWeightCurve: Codable, Equatable, Hashable, Sendable {
        public var maximumWeight: Double
        public var minimumWeight: Double
        public var startAgeHours: Double
        public var endAgeHours: Double

        public init(maximumWeight: Double = 0.70, minimumWeight: Double = 0.30, startAgeHours: Double = 2, endAgeHours: Double = 6) {
            self.maximumWeight = maximumWeight
            self.minimumWeight = minimumWeight
            self.startAgeHours = startAgeHours
            self.endAgeHours = endAgeHours
        }

        /// u=clamp((t-start)/(end-start),0,1)，wHRV=max−(max−min)×u²×(3−2u)。
        public func weight(ageSeconds: TimeInterval) -> Double {
            let span = max(endAgeHours - startAgeHours, 0.000_001) * 3600
            let u = min(1, max(0, (ageSeconds - startAgeHours * 3600) / span))
            return maximumWeight - (maximumWeight - minimumWeight) * u * u * (3 - 2 * u)
        }
    }

    public var policyVersion: String
    /// 本地自然日内 5 分钟格；每个非空格投一票。
    public var cellMinutes: Int
    public var minimumCoverage: Double
    public var maximumRelativeDispersion: Double
    public var freshnessSeconds: TimeInterval
    public var decayHalfLifeHours: Double
    public var mildThreshold: Double
    public var obviousThreshold: Double
    public var recentWeight: Double
    public var primaryWeight: Double
    public var longTermWeight: Double
    public var heartRateWeight: Double
    public var hrvWeight: Double
    /// 自动结束：连续这么久低于 mildThreshold 且有新采样支持。
    public var recoverySeconds: TimeInterval
    /// 恢复证据允许的最大相邻新采样间隔；更久没有新采样说明证据中断，不能拼接。
    public var recoveryMaximumGapSeconds: TimeInterval
    /// 仅 011r-4 起的新政策写入；旧快照/旧自定义政策为 nil，沿用 HR 40%/HRV 60%×2^(−t/2)。
    public var hrvWeightCurve: HRVWeightCurve?
    /// 011r-5 起写入；nil = 旧三周期政策，不计算短期变化。
    public var shortTermRule: ShortTermRule?
    /// 011r-5 的正式基准只有 [.recent, .primary]；nil = 旧政策仍保留三条。
    public var scoringLookbacks: [BaselineLookback]?

    public init(
        policyVersion: String = "011r1-composite-score-v1",
        cellMinutes: Int = 5,
        minimumCoverage: Double = 0.5,
        maximumRelativeDispersion: Double = 0.5,
        freshnessSeconds: TimeInterval = 4 * 60 * 60,
        decayHalfLifeHours: Double = 2,
        mildThreshold: Double = 60,
        obviousThreshold: Double = 80,
        recentWeight: Double = 0.5,
        primaryWeight: Double = 0.3,
        longTermWeight: Double = 0.2,
        heartRateWeight: Double = 0.4,
        hrvWeight: Double = 0.6,
        recoverySeconds: TimeInterval = 15 * 60,
        recoveryMaximumGapSeconds: TimeInterval = 300,
        hrvWeightCurve: HRVWeightCurve? = nil,
        shortTermRule: ShortTermRule? = nil,
        scoringLookbacks: [BaselineLookback]? = nil
    ) {
        self.policyVersion = policyVersion
        self.cellMinutes = cellMinutes
        self.minimumCoverage = minimumCoverage
        self.maximumRelativeDispersion = maximumRelativeDispersion
        self.freshnessSeconds = freshnessSeconds
        self.decayHalfLifeHours = decayHalfLifeHours
        self.mildThreshold = mildThreshold
        self.obviousThreshold = obviousThreshold
        self.recentWeight = recentWeight
        self.primaryWeight = primaryWeight
        self.longTermWeight = longTermWeight
        self.heartRateWeight = heartRateWeight
        self.hrvWeight = hrvWeight
        self.recoverySeconds = recoverySeconds
        self.recoveryMaximumGapSeconds = recoveryMaximumGapSeconds
        self.hrvWeightCurve = hrvWeightCurve
        self.shortTermRule = shortTermRule
        self.scoringLookbacks = scoringLookbacks
    }

    public static let candidateV1 = DeviationScorePolicy()
    /// 011r-4 的冻结规则身份，仅用于旧快照、对照与相应回归；不是当前默认。
    public static let smoothHRVWeightV1 = DeviationScorePolicy(
        policyVersion: "011r4-smooth-hrv-weight-v1",
        hrvWeightCurve: HRVWeightCurve()
    )
    /// 011r-5：正式采用双基线（7 天 60% + 30 天 40%）与各自独立短期变化，
    /// 保留 011r-4 的 HRV 实际采样龄平滑权重及双指标同时可评分要求。
    public static let current = DeviationScorePolicy(
        policyVersion: "011r5-dual-baseline-short-term-v1",
        recentWeight: 0.60,
        primaryWeight: 0.40,
        longTermWeight: 0,
        hrvWeightCurve: HRVWeightCurve(),
        shortTermRule: ShortTermRule(),
        scoringLookbacks: [.recent, .primary]
    )
    /// 011r-1 六条动态基线的旧规则身份，只继续用于旧回放/历史。
    public static let sixWindowBaselinePolicyVersion = "011r1-six-window-baseline-v1"
    public static let dualBaselineShortTermPolicyVersion = "011r5-dual-baseline-short-term-v1"

    public func lookbackWeight(_ lookback: BaselineLookback) -> Double {
        switch lookback {
        case .recent: return recentWeight
        case .primary: return primaryWeight
        case .longTerm: return longTermWeight
        }
    }

    public func metricWeight(_ metric: BaselineMetric) -> Double {
        switch metric {
        case .heartRate: return heartRateWeight
        case .hrvSDNN: return hrvWeight
        default: return 0
        }
    }

    /// 新方案的动态 HRV 权重；t 为判定时刻减 HRV 实际采样时刻，不取到达/刷新时刻。
    public func smoothHRVWeight(atAgeSeconds ageSeconds: TimeInterval) -> Double? {
        hrvWeightCurve?.weight(ageSeconds: ageSeconds)
    }

    public var usesSmoothHRVWeight: Bool { hrvWeightCurve != nil }
    public var usesShortTermChangeScoring: Bool { shortTermRule != nil }
    public var effectiveScoringLookbacks: [BaselineLookback] {
        scoringLookbacks ?? [.recent, .primary, .longTerm]
    }
}

/// 011r-1 只给心率与 SDNN 计权；RMSSD 与其它指标不进入本轮综合评分。
public enum DeviationScoreMetric {
    public static let judgmentMetrics: [BaselineMetric] = [.heartRate, .hrvSDNN]
}

/// 一条基线的逐级扩窗候选：钟点左右各取 bandMinutes，最低有效日与最低中位格数。
public struct DeviationScoreWindowCandidate: Codable, Equatable, Hashable, Sendable {
    public let bandMinutes: Int
    public let minimumEffectiveDays: Int
    public let minimumCellCount: Int

    public init(bandMinutes: Int, minimumEffectiveDays: Int, minimumCellCount: Int) {
        self.bandMinutes = bandMinutes
        self.minimumEffectiveDays = minimumEffectiveDays
        self.minimumCellCount = minimumCellCount
    }
}

public enum DeviationScoreWindowTable {
    /// 六条基线各自的 60→90→120 / 120→150→180 分钟等三档候选。
    public static func candidates(
        metric: BaselineMetric,
        lookback: BaselineLookback
    ) -> [DeviationScoreWindowCandidate] {
        switch (metric, lookback) {
        case (.heartRate, .recent):
            return [
                DeviationScoreWindowCandidate(bandMinutes: 60, minimumEffectiveDays: 5, minimumCellCount: 40),
                DeviationScoreWindowCandidate(bandMinutes: 90, minimumEffectiveDays: 5, minimumCellCount: 40),
                DeviationScoreWindowCandidate(bandMinutes: 120, minimumEffectiveDays: 5, minimumCellCount: 40),
            ]
        case (.heartRate, .primary):
            return [
                DeviationScoreWindowCandidate(bandMinutes: 60, minimumEffectiveDays: 7, minimumCellCount: 40),
                DeviationScoreWindowCandidate(bandMinutes: 90, minimumEffectiveDays: 7, minimumCellCount: 40),
                DeviationScoreWindowCandidate(bandMinutes: 120, minimumEffectiveDays: 7, minimumCellCount: 40),
            ]
        case (.heartRate, .longTerm):
            return [
                DeviationScoreWindowCandidate(bandMinutes: 60, minimumEffectiveDays: 7, minimumCellCount: 60),
                DeviationScoreWindowCandidate(bandMinutes: 90, minimumEffectiveDays: 7, minimumCellCount: 60),
                DeviationScoreWindowCandidate(bandMinutes: 120, minimumEffectiveDays: 7, minimumCellCount: 60),
            ]
        case (.hrvSDNN, .recent):
            return [
                DeviationScoreWindowCandidate(bandMinutes: 120, minimumEffectiveDays: 4, minimumCellCount: 7),
                DeviationScoreWindowCandidate(bandMinutes: 150, minimumEffectiveDays: 4, minimumCellCount: 7),
                DeviationScoreWindowCandidate(bandMinutes: 180, minimumEffectiveDays: 4, minimumCellCount: 7),
            ]
        case (.hrvSDNN, .primary):
            return [
                DeviationScoreWindowCandidate(bandMinutes: 90, minimumEffectiveDays: 7, minimumCellCount: 20),
                DeviationScoreWindowCandidate(bandMinutes: 120, minimumEffectiveDays: 7, minimumCellCount: 20),
                DeviationScoreWindowCandidate(bandMinutes: 150, minimumEffectiveDays: 7, minimumCellCount: 20),
            ]
        case (.hrvSDNN, .longTerm):
            return [
                DeviationScoreWindowCandidate(bandMinutes: 60, minimumEffectiveDays: 7, minimumCellCount: 20),
                DeviationScoreWindowCandidate(bandMinutes: 90, minimumEffectiveDays: 7, minimumCellCount: 20),
                DeviationScoreWindowCandidate(bandMinutes: 120, minimumEffectiveDays: 7, minimumCellCount: 20),
            ]
        default:
            return []
        }
    }
}

public enum DeviationScoreBand: String, Codable, Hashable, Sendable, Comparable {
    case similar
    case mild
    case obvious

    public var displayName: String {
        switch self {
        case .similar: return "与平时相近"
        case .mild: return "轻微偏离"
        case .obvious: return "明显偏离"
        }
    }

    public var status: DeviationStatus {
        switch self {
        case .similar: return .similar
        case .mild: return .mildDeviation
        case .obvious: return .obviousDeviation
        }
    }

    public static func < (lhs: DeviationScoreBand, rhs: DeviationScoreBand) -> Bool {
        lhs.order < rhs.order
    }
}

extension DeviationScoreBand {
    public var order: Int {
        switch self {
        case .similar: return 0
        case .mild: return 1
        case .obvious: return 2
        }
    }
}

/// 方向单独保存，不参与分数加减：同向/异向都不会让两个指标的偏离相互抵消。
public enum DeviationScoreDirection: String, Codable, Hashable, Sendable {
    case higher
    case lower
    case centered
    case mixed

    public var displayName: String {
        switch self {
        case .higher: return "偏高"
        case .lower: return "偏低"
        case .centered: return "居中"
        case .mixed: return "方向不一致"
        }
    }

    public var baselineDirection: BaselineDirection? {
        switch self {
        case .higher: return .higher
        case .lower: return .lower
        case .centered: return .within
        case .mixed: return nil
        }
    }
}

public enum DeviationScoreUnavailableReason: String, Codable, Hashable, Sendable {
    case staleReading
    case missingReading
    case insufficientBaseline

    public var displayName: String {
        switch self {
        case .staleReading: return "读数过期"
        case .missingReading: return "缺测"
        case .insufficientBaseline: return "基线不足"
        }
    }
}

public enum DeviationScoreFailure: String, Codable, Hashable, Sendable {
    case noValidCells
    case insufficientEffectiveDays
    case insufficientCellCount
    case insufficientCoverage
    case zeroMedian
    case zeroMAD
    case nonFinite
    case excessiveDispersion

    public var displayName: String {
        switch self {
        case .noValidCells: return "无有效格"
        case .insufficientEffectiveDays: return "有效日不足"
        case .insufficientCellCount: return "有效格数不足"
        case .insufficientCoverage: return "覆盖率不足"
        case .zeroMedian: return "中位数 M 为 0"
        case .zeroMAD: return "MAD 为 0"
        case .nonFinite: return "数值非有限"
        case .excessiveDispersion: return "相对离散度超过 0.5"
        }
    }
}

/// 一次候选窗口的完整重算结果：窗口元数据、门槛判定与（可用时的）M/MAD/Z/分数。
public struct DeviationScoreWindow: Codable, Equatable, Hashable, Sendable {
    public let lookback: BaselineLookback
    public let candidateIndex: Int
    public let bandMinutes: Int
    public let anchorSampledAt: Date
    public let anchorLocalMinute: Int
    public let windowStart: Date
    public let windowEnd: Date
    public let effectiveDayCount: Int
    /// 覆盖度分母：从窗口最早有效日到昨日（D）的自然日数。
    public let coverageDaySpan: Int
    public let coverage: Double
    public let cellCount: Int
    public let median: Double?
    public let mad: Double?
    public let relativeDispersion: Double?
    public let latestValue: Double
    public let zScore: Double?
    public let score: Double?
    public let direction: DeviationScoreDirection?
    public let failures: [DeviationScoreFailure]

    public init(
        lookback: BaselineLookback,
        candidateIndex: Int,
        bandMinutes: Int,
        anchorSampledAt: Date,
        anchorLocalMinute: Int,
        windowStart: Date,
        windowEnd: Date,
        effectiveDayCount: Int,
        coverageDaySpan: Int,
        coverage: Double,
        cellCount: Int,
        median: Double?,
        mad: Double?,
        relativeDispersion: Double?,
        latestValue: Double,
        zScore: Double?,
        score: Double?,
        direction: DeviationScoreDirection?,
        failures: [DeviationScoreFailure]
    ) {
        self.lookback = lookback
        self.candidateIndex = candidateIndex
        self.bandMinutes = bandMinutes
        self.anchorSampledAt = anchorSampledAt
        self.anchorLocalMinute = anchorLocalMinute
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.effectiveDayCount = effectiveDayCount
        self.coverageDaySpan = coverageDaySpan
        self.coverage = coverage
        self.cellCount = cellCount
        self.median = median
        self.mad = mad
        self.relativeDispersion = relativeDispersion
        self.latestValue = latestValue
        self.zScore = zScore
        self.score = score
        self.direction = direction
        self.failures = failures
    }

    public var isUsable: Bool { score != nil }

    public var resultID: String {
        let canonical = (try? HealthSyncJSON.encode(self)) ?? Data()
        return "deviation-window-v1-" + String(HealthSyncJSON.sha256Hex(canonical).prefix(24))
    }

    public var band: DeviationScoreBand? {
        guard let score else { return nil }
        return DeviationScoreBand.band(forScore: score)
    }
}

public struct DeviationScorePeriod: Codable, Equatable, Sendable {
    public let lookback: BaselineLookback
    public let attempts: [DeviationScoreWindow]
    public let selectedIndex: Int?
    public let weight: Double
    public let normalizedWeight: Double?
    public let score: Double?
    public let direction: DeviationScoreDirection?
    public let contribution: Double?
    public let failures: [DeviationScoreFailure]

    public var isAvailable: Bool { score != nil }
    public var selectedWindow: DeviationScoreWindow? {
        guard let selectedIndex, attempts.indices.contains(selectedIndex) else { return nil }
        return attempts[selectedIndex]
    }
    public var totalWeight: Double { weight }
    public var band: DeviationScoreBand? {
        guard let score else { return nil }
        return DeviationScoreBand.band(forScore: score)
    }
}

/// 一个指标的综合：7/30/90 天周期权重归一后的周期分，再给出权重、衰减和实际贡献。
public struct DeviationScoreMetricResult: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let freshSampleCount: Int
    public let latestSampleID: String?
    public let latestValue: Double?
    public let latestSampledAt: Date?
    public let ageSeconds: TimeInterval?
    public let decayFactor: Double?
    public let isFresh: Bool
    public let unavailableReason: DeviationScoreUnavailableReason?
    public let periods: [DeviationScorePeriod]
    public let availablePeriodWeightSum: Double
    public let completeness: Double
    public let periodScore: Double?
    public let band: DeviationScoreBand?
    public let direction: DeviationScoreDirection?
    public let baseWeight: Double
    public let effectiveWeight: Double?
    public let normalizedWeight: Double?
    public let contribution: Double?
    /// 011r-5 的正式单指标分（基础分 + 实际短期加分，封顶 100）；旧政策/旧快照为 nil。
    public var finalScore: Double? = nil
    /// 011r-5 的短期变化（含有效 0 分与未参与原因）；旧政策/旧快照为 nil。
    public var shortTerm: DeviationScoreShortTermEvaluation? = nil

    /// 新规则取正式单指标分；旧快照回退到原周期分。
    public var effectiveScore: Double? { finalScore ?? periodScore }

    public func period(_ lookback: BaselineLookback) -> DeviationScorePeriod? {
        periods.first { $0.lookback == lookback }
    }
}

/// 011r-1 综合评分结果。Score 是权威结果，旧 DeviationAssessment 字段只为 UI 与旧快照兼容。
public struct DeviationScoreAssessment: Codable, Equatable, Sendable {
    public let asOf: Date
    public let timeZoneIdentifier: String
    public let policy: DeviationScorePolicy
    public let metricResults: [DeviationScoreMetricResult]
    public let score: Double?
    public let band: DeviationScoreBand?
    public let direction: DeviationScoreDirection?
    public let availableMetrics: [BaselineMetric]
    public let totalEffectiveWeight: Double
    public let unavailableReason: DeviationScoreUnavailableReason?
    public let participantSampleIDs: [String]
    public let participantWindowIDs: [String]
    public let excludedObservationCount: Int

    public var policyVersion: String { policy.policyVersion }

    public func metricResult(for metric: BaselineMetric) -> DeviationScoreMetricResult? {
        metricResults.first { $0.metric == metric }
    }

    public var isAvailable: Bool { score != nil }

    public var resultVersion: String {
        let canonical = (try? HealthSyncJSON.encode(self)) ?? Data()
        return "deviation-score-v1-" + String(HealthSyncJSON.sha256Hex(canonical).prefix(24))
    }

    public var bandDisplayName: String {
        guard let band else { return "证据不足" }
        return band.displayName
    }

    public var directionalDisplayName: String {
        guard let band else { return "证据不足" }
        switch direction {
        case .higher?: return "\(band.displayName)（偏高）"
        case .lower?: return "\(band.displayName)（偏低）"
        case .mixed?: return "\(band.displayName)（方向不一致）"
        default: return band.displayName
        }
    }
}

public extension DeviationScoreBand {
    static func band(forScore score: Double) -> DeviationScoreBand {
        if score >= 80 - 1e-9 { return .obvious }
        if score >= 60 - 1e-9 { return .mild }
        return .similar
    }
}
