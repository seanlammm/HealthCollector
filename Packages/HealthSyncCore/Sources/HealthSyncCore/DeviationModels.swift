import Foundation

/// 011d–011r 的历史确认规则参数，只为旧配置和旧快照的解码兼容而保留。
/// 011s 起分类与触发不再使用样本数或跨度门槛，这些数值不是医学阈值。
public struct DeviationConfirmationRequirement: Codable, Equatable, Hashable, Sendable {
    public let minimumSampleCount: Int
    public let minimumSpanSeconds: TimeInterval

    public init(minimumSampleCount: Int, minimumSpanSeconds: TimeInterval) {
        self.minimumSampleCount = minimumSampleCount
        self.minimumSpanSeconds = minimumSpanSeconds
    }
}

/// 011s 起不再按成熟度档位设置确认门槛；下面两个历史字段仅为解码兼容保留。
/// 当前 `DeviationPolicy.requirement(for:confirmationBasis:)` 对所有档位都返回 nil。
public struct DeviationPhaseRule: Codable, Equatable, Hashable, Sendable {
    public let corroborated: DeviationConfirmationRequirement
    public let heartRateOnly: DeviationConfirmationRequirement

    public init(
        corroborated: DeviationConfirmationRequirement,
        heartRateOnly: DeviationConfirmationRequirement
    ) {
        self.corroborated = corroborated
        self.heartRateOnly = heartRateOnly
    }
}

/// 011d 的候选阈值全集。任何数字改动都应产生新的 policyVersion 并进入回放记录。
public struct DeviationPolicy: Codable, Equatable, Sendable {
    public var policyVersion: String
    /// 即时指标窗口；与 011a 的 900 秒新鲜度边界一致。年龄恰好 900 秒仍有效。
    public var immediateWindowSeconds: TimeInterval
    /// 011q：心率、SDNN、RMSSD 的统一急性有效期（4 小时，含边界）。
    public var acuteFreshnessSeconds: TimeInterval
    /// 两点确认之间允许的最大间隔；超过就重新起算连续证据，不能把稀疏样本凑成确认。
    public var maximumConsecutiveGapSeconds: TimeInterval
    /// 只有回退到较低可信度的基线（例如活动未知）时附加的保守门槛。
    public var reducedConfidenceSamplePenalty: Int
    public var reducedConfidenceSpanPenaltySeconds: TimeInterval
    public var cautious: DeviationPhaseRule
    public var graded: DeviationPhaseRule
    public var stable: DeviationPhaseRule

    public init(
        policyVersion: String = "011s-joint-hr-hrv-v1",
        immediateWindowSeconds: TimeInterval = 900,
        acuteFreshnessSeconds: TimeInterval = 14_400,
        maximumConsecutiveGapSeconds: TimeInterval = 300,
        reducedConfidenceSamplePenalty: Int = 1,
        reducedConfidenceSpanPenaltySeconds: TimeInterval = 300,
        cautious: DeviationPhaseRule = DeviationPhaseRule(
            corroborated: DeviationConfirmationRequirement(minimumSampleCount: 3, minimumSpanSeconds: 300),
            heartRateOnly: DeviationConfirmationRequirement(minimumSampleCount: 4, minimumSpanSeconds: 600)
        ),
        graded: DeviationPhaseRule = DeviationPhaseRule(
            corroborated: DeviationConfirmationRequirement(minimumSampleCount: 2, minimumSpanSeconds: 120),
            heartRateOnly: DeviationConfirmationRequirement(minimumSampleCount: 3, minimumSpanSeconds: 300)
        ),
        stable: DeviationPhaseRule = DeviationPhaseRule(
            corroborated: DeviationConfirmationRequirement(minimumSampleCount: 1, minimumSpanSeconds: 0),
            heartRateOnly: DeviationConfirmationRequirement(minimumSampleCount: 2, minimumSpanSeconds: 60)
        )
    ) {
        self.policyVersion = policyVersion
        self.immediateWindowSeconds = immediateWindowSeconds
        self.acuteFreshnessSeconds = acuteFreshnessSeconds
        self.maximumConsecutiveGapSeconds = maximumConsecutiveGapSeconds
        self.reducedConfidenceSamplePenalty = reducedConfidenceSamplePenalty
        self.reducedConfidenceSpanPenaltySeconds = reducedConfidenceSpanPenaltySeconds
        self.cautious = cautious
        self.graded = graded
        self.stable = stable
    }

    public static let candidateV1 = DeviationPolicy()

    /// 011q：心率、SDNN、RMSSD 统一 4 小时有效期（含边界）。
    /// `immediateWindowSeconds` 仍保留给 011j 的刷新/连续确认规则，不能当作指标新鲜度。
    public static let acuteFreshnessWindowSeconds: TimeInterval = 4 * 60 * 60
    /// 旧名称保留给仍读取该常量的兼容代码；其值与统一有效期一致。
    public static let sdnnFreshnessWindowSeconds: TimeInterval = acuteFreshnessWindowSeconds

    /// 011q：三种急性指标使用同一 4 小时含边界窗口，不再各自设门槛。
    public func freshnessWindowSeconds(for metric: BaselineMetric) -> TimeInterval {
        _ = metric
        return acuteFreshnessSeconds
    }

    /// 011q：每个指标单条即可，取消了 SDNN 至少两次的门槛。
    public func minimumFreshSampleCount(for metric: BaselineMetric) -> Int {
        _ = metric
        return 1
    }

    /// 积累期没有可触发的确认规则。返回 nil 即应弃权。
    public func phaseRule(for phase: BaselineMaturityPhase) -> DeviationPhaseRule? {
        switch phase {
        case .accumulating: return nil
        case .cautious: return cautious
        case .graded: return graded
        case .stable: return stable
        }
    }

    /// 011s：取消多点/持续确认门槛；旧参数与字段仅为解码和调用签名兼容。
    /// 所有相位与依据都返回 nil，不再用此 API 推导触发要求。
    public func requirement(
        for phase: BaselineMaturityPhase,
        confirmationBasis: DeviationConfirmationBasis
    ) -> DeviationConfirmationRequirement? {
        _ = phase
        _ = confirmationBasis
        return nil
    }
}

/// 对外只显示三档加方向；abstained 是证据不足时的单独弃权态，不是第四档偏离。
public enum DeviationStatus: String, Codable, Hashable, Sendable {
    case abstained
    case similar
    case mildDeviation
    case obviousDeviation

    public var displayName: String {
        switch self {
        case .abstained: return "证据不足"
        case .similar: return "与平时相近"
        case .mildDeviation: return "轻微偏离"
        case .obviousDeviation: return "明显偏离"
        }
    }

    public static func from(band: BaselineBand) -> DeviationStatus {
        switch band {
        case .similar: return .similar
        case .mildLower, .mildHigher: return .mildDeviation
        case .obviousLower, .obviousHigher: return .obviousDeviation
        }
    }
}

public enum DeviationConfirmationBasis: String, Codable, Hashable, Sendable {
    case heartRateOnly
    case corroborated
    case hrvOnly
    case joint

    public var displayName: String {
        switch self {
        case .heartRateOnly: return "仅心率"
        case .corroborated: return "有同向急性指标佐证"
        case .hrvOnly: return "仅 HRV"
        case .joint: return "心率与 HRV 联合"
        }
    }
}

public enum DeviationAbstentionReason: String, Codable, Hashable, Sendable {
    case evaluationIsInFuture
    case noFreshHeartRate
    case insufficientHeartRateBaseline
    case insufficientSDNNSamples
    case noFreshAcuteMetric
    case insufficientAcuteBaseline
    case conflictingAcuteMetrics
    /// 011r-1：全缺时区分读数过期 / 缺测 / 基线不足。
    case staleReading
    case missingReading
    case insufficientScoreBaseline

    public var displayName: String {
        switch self {
        case .evaluationIsInFuture: return "基线评估时点晚于判定时点，已弃权"
        case .noFreshHeartRate: return "没有 4 小时内（含边界）的合格心率样本，已弃权"
        case .insufficientHeartRateBaseline: return "个人基线不足，已弃权"
        case .insufficientSDNNSamples: return "缺少 4 小时内的合格 SDNN 样本，已弃权"
        case .noFreshAcuteMetric: return "没有 4 小时内（含边界）的合格心率或 HRV 样本，已弃权"
        case .insufficientAcuteBaseline: return "有合格样本，但心率与 HRV 都没有可用的 30 天同时段基线，已弃权"
        case .conflictingAcuteMetrics: return "合格指标的原始偏离方向相反（有偏高、有偏低），无法联合，已弃权"
        case .staleReading: return "读数过期：心率与 SDNN 的最新合格样本都超过 4 小时"
        case .missingReading: return "缺测：没有合格的心率或 SDNN 样本"
        case .insufficientScoreBaseline: return "基线不足：有新鲜读数，但可用的 7/30/90 天动态基线周期都不存在"
        }
    }
}

/// 同一急性指标在 7 / 30 / 90 天基线上的分别结果。近期与长期不同时分别展示。
public struct DeviationLookbackView: Codable, Equatable, Hashable, Sendable {
    public let lookback: BaselineLookback
    public let band: BaselineBand?
    public let maturityPhase: BaselineMaturityPhase?
    public let maturitySource: BaselineMaturitySource?
    public let baselineVersionID: String?
    public let context: BaselineContextKey?
    public let confidence: BaselineConfidence?
    public let fallbackReasons: [BaselineFallbackReason]
    public let abstentionReason: BaselineAbstentionReason?

    public init(
        lookback: BaselineLookback,
        band: BaselineBand?,
        maturityPhase: BaselineMaturityPhase?,
        maturitySource: BaselineMaturitySource?,
        baselineVersionID: String?,
        context: BaselineContextKey?,
        confidence: BaselineConfidence?,
        fallbackReasons: [BaselineFallbackReason],
        abstentionReason: BaselineAbstentionReason?
    ) {
        self.lookback = lookback
        self.band = band
        self.maturityPhase = maturityPhase
        self.maturitySource = maturitySource
        self.baselineVersionID = baselineVersionID
        self.context = context
        self.confidence = confidence
        self.fallbackReasons = fallbackReasons
        self.abstentionReason = abstentionReason
    }

    public var isAvailable: Bool { band != nil }
}

/// 一个急性指标此刻的读数以及 7/30/90 天视图。该结构是证据，不是压力分数。
public struct DeviationAcuteMetricResult: Codable, Equatable, Hashable, Sendable {
    public let metric: BaselineMetric
    public let freshSampleCount: Int
    public let latestSampleID: String?
    public let latestValue: Double?
    public let latestSampledAt: Date?
    public let lookbackViews: [DeviationLookbackView]
    /// 011o：该指标窗口内的明确新鲜度提示；nil 表示达到窗口与最少测量数要求。
    public let freshnessIssue: String?
    /// 011o 兼容字段；011r 起等于 lookbackViews 里的 7 天全天独立视图，不参与顶部三档或触发。
    public let auxiliaryView: DeviationLookbackView?

    public init(
        metric: BaselineMetric,
        freshSampleCount: Int,
        latestSampleID: String?,
        latestValue: Double?,
        latestSampledAt: Date?,
        lookbackViews: [DeviationLookbackView],
        freshnessIssue: String? = nil,
        auxiliaryView: DeviationLookbackView? = nil
    ) {
        self.metric = metric
        self.freshSampleCount = freshSampleCount
        self.latestSampleID = latestSampleID
        self.latestValue = latestValue
        self.latestSampledAt = latestSampledAt
        self.lookbackViews = lookbackViews
        self.freshnessIssue = freshnessIssue
        self.auxiliaryView = auxiliaryView
    }

    public func view(for lookback: BaselineLookback) -> DeviationLookbackView? {
        lookbackViews.first { $0.lookback == lookback }
    }

    public var primaryView: DeviationLookbackView? { view(for: .primary) }
    public var band: BaselineBand? { primaryView?.band }
}

/// 011s 联合判定：每个急性指标只取最新一条合格样本，心率与 HRV 的 30 天同时段
/// 结果并列比较；不设权重、不平均、不做多点和持续确认，也不看当前活动或呼吸频率。
public struct DeviationJointDecision: Codable, Equatable, Hashable, Sendable {
    public let participatingMetrics: [BaselineMetric]
    public let decisionSampleIDs: [String]
    public let decisionBaselineVersionIDs: [String]
    public let latestEvidenceSampledAt: Date?
    public let conflictingMetrics: [BaselineMetric]

    public init(
        participatingMetrics: [BaselineMetric],
        decisionSampleIDs: [String],
        decisionBaselineVersionIDs: [String],
        latestEvidenceSampledAt: Date?,
        conflictingMetrics: [BaselineMetric]
    ) {
        self.participatingMetrics = participatingMetrics
        self.decisionSampleIDs = decisionSampleIDs
        self.decisionBaselineVersionIDs = decisionBaselineVersionIDs
        self.latestEvidenceSampledAt = latestEvidenceSampledAt
        self.conflictingMetrics = conflictingMetrics
    }
}

/// 一个判定时点的偏离评估。011s 起整体三档来自心率与 HRV（SDNN、RMSSD 分开）
/// 的等权联合比较；不使用呼吸频率，不合成风险分数。旧字段保留用于历史快照解码。
public struct DeviationAssessment: Codable, Equatable, Sendable {
    public let asOf: Date
    public let evaluationAsOf: Date
    public let policyVersion: String
    public let status: DeviationStatus
    public let band: BaselineBand?
    public let confidence: BaselineConfidence?
    public let maturityPhase: BaselineMaturityPhase?
    public let maturitySource: BaselineMaturitySource?
    public let baselineVersionID: String?
    public let selectedContext: BaselineContextKey?
    public let acuteMetricResults: [DeviationAcuteMetricResult]
    public let qualifyingHeartRateSampleIDs: [String]
    public let qualifyingBaselineVersionIDs: [String]
    public let qualifyingSpanSeconds: TimeInterval
    public let qualifyingRunStartAt: Date?
    public let latestHeartRateSampledAt: Date?
    public let requiredSampleCount: Int?
    public let requiredSpanSeconds: TimeInterval?
    public let confirmationBasis: DeviationConfirmationBasis?
    public let supportingMetrics: [BaselineMetric]
    public let isTriggerEligible: Bool
    public let abstentionReason: DeviationAbstentionReason?
    public let hasReducedConfidence: Bool
    /// 011s 联合判定的参与指标与所用样本/版本；旧快照没有该字段时为 nil。
    public let jointDecision: DeviationJointDecision?
    /// 011t：当时用于判定的急性新鲜度窗口秒数；旧快照没有该字段时为 nil，
    /// 界面不得拿当前规则常量回填历史快照的参数。
    public let acuteFreshnessSeconds: TimeInterval?
    /// 011r-1：六条动态基线 + 综合评分的完整报告；旧快照没有该字段时为 nil。
    public let scoreReport: DeviationScoreAssessment?

    public init(
        asOf: Date,
        evaluationAsOf: Date,
        policyVersion: String,
        status: DeviationStatus,
        band: BaselineBand?,
        confidence: BaselineConfidence?,
        maturityPhase: BaselineMaturityPhase?,
        maturitySource: BaselineMaturitySource?,
        baselineVersionID: String?,
        selectedContext: BaselineContextKey?,
        acuteMetricResults: [DeviationAcuteMetricResult],
        qualifyingHeartRateSampleIDs: [String],
        qualifyingBaselineVersionIDs: [String],
        qualifyingSpanSeconds: TimeInterval,
        qualifyingRunStartAt: Date?,
        latestHeartRateSampledAt: Date?,
        requiredSampleCount: Int?,
        requiredSpanSeconds: TimeInterval?,
        confirmationBasis: DeviationConfirmationBasis?,
        supportingMetrics: [BaselineMetric],
        isTriggerEligible: Bool,
        abstentionReason: DeviationAbstentionReason?,
        hasReducedConfidence: Bool = false,
        jointDecision: DeviationJointDecision? = nil,
        acuteFreshnessSeconds: TimeInterval? = nil,
        scoreReport: DeviationScoreAssessment? = nil
    ) {
        self.asOf = asOf
        self.evaluationAsOf = evaluationAsOf
        self.policyVersion = policyVersion
        self.status = status
        self.band = band
        self.confidence = confidence
        self.maturityPhase = maturityPhase
        self.maturitySource = maturitySource
        self.baselineVersionID = baselineVersionID
        self.selectedContext = selectedContext
        self.acuteMetricResults = acuteMetricResults
        self.qualifyingHeartRateSampleIDs = qualifyingHeartRateSampleIDs
        self.qualifyingBaselineVersionIDs = qualifyingBaselineVersionIDs
        self.qualifyingSpanSeconds = qualifyingSpanSeconds
        self.qualifyingRunStartAt = qualifyingRunStartAt
        self.latestHeartRateSampledAt = latestHeartRateSampledAt
        self.requiredSampleCount = requiredSampleCount
        self.requiredSpanSeconds = requiredSpanSeconds
        self.confirmationBasis = confirmationBasis
        self.supportingMetrics = supportingMetrics
        self.isTriggerEligible = isTriggerEligible
        self.abstentionReason = abstentionReason
        self.hasReducedConfidence = hasReducedConfidence
        self.jointDecision = jointDecision
        self.acuteFreshnessSeconds = acuteFreshnessSeconds
        self.scoreReport = scoreReport
    }

    public func metricResult(for metric: BaselineMetric) -> DeviationAcuteMetricResult? {
        acuteMetricResults.first { $0.metric == metric }
    }

    public var heartRateMetricResult: DeviationAcuteMetricResult? {
        metricResult(for: .heartRate)
    }

    public var heartRateLookbackViews: [DeviationLookbackView] {
        heartRateMetricResult?.lookbackViews ?? []
    }

    /// 给界面用的三档文字加方向；证据不足单独说。
    public var directionalDisplayName: String {
        if let scoreReport { return scoreReport.directionalDisplayName }
        guard let band else { return status.displayName }
        switch band.direction {
        case .within: return band.displayName
        case .lower: return "\(band.displayName)（偏低）"
        case .higher: return "\(band.displayName)（偏高）"
        }
    }

    /// 011s：轻微偏离只展示；明显偏离单条即可触发，不再做多点或持续确认。
    public var isDisplayOnlyDeviation: Bool { status == .mildDeviation }

    /// 011s 联合判定的最新证据采样时间；旧快照回退到心率样本时间。
    public var latestEvidenceSampledAt: Date? {
        jointDecision?.latestEvidenceSampledAt ?? latestHeartRateSampledAt
    }

    /// 参与此次判定的样本；旧快照回退到旧确认样本，保证历史快照仍可读。
    public var decisionSampleIDs: [String] {
        jointDecision?.decisionSampleIDs ?? qualifyingHeartRateSampleIDs
    }

    public var decisionBaselineVersionIDs: [String] {
        jointDecision?.decisionBaselineVersionIDs ?? qualifyingBaselineVersionIDs
    }

    /// 各急性指标 7/30/90 天视图实际引用的基线版本（输入版本，去重保序）。
    public var inputBaselineVersionIDs: [String] {
        var seen = Set<String>()
        return acuteMetricResults.flatMap(\.lookbackViews).compactMap(\.baselineVersionID)
            .filter { seen.insert($0).inserted }
    }

    /// 011t：本次判定快照的结果版本。由完整 Codable 内容（判定时刻、规则版本、
    /// 参与指标/样本/基线版本、容差相关结果等）的规范 JSON SHA-256 派生；同一份不可变
    /// 结果稳定同 ID，样本、规则或结果改变即改变。它是派生标签，不参与 Codable。
    public var resultVersion: String {
        let canonical = (try? HealthSyncJSON.encode(self)) ?? Data()
        return "deviation-result-v1-" + String(HealthSyncJSON.sha256Hex(canonical).prefix(24))
    }
}

public enum DeviationEpisodeEndReason: String, Codable, Hashable, Sendable {
    case recovered
    case improvedToMild
    case evidenceGap
    case directionChanged
    /// 011r-1：用户主动结束当前事件。
    case manual
    /// 011r-1：评分规则版本发生变更，旧活动事件冻结留档；新版本必须凭新合格样本另起事件。
    case ruleChanged
    /// 011r-3：有效判断依据失效连续满 60 分钟，以失效边界 + 60 分钟的边界关闭，不计作恢复。
    case evidenceInterrupted

    public var displayName: String {
        switch self {
        case .recovered: return "已恢复"
        case .improvedToMild: return "降至轻微偏离（仅展示）"
        case .evidenceGap: return "证据断线"
        case .directionChanged: return "方向变化"
        case .manual: return "手动结束"
        case .ruleChanged: return "规则版本变更"
        case .evidenceInterrupted: return "证据中断"
        }
    }
}

/// 事件来自哪一条计算序列。实时跟踪与历史重建各自编号，禁止仅凭顺序号或时间接近拼接。
public enum DeviationEpisodeSource: String, Codable, Hashable, Sendable {
    case realtime
    case historyReconstruction = "history_reconstruction"

    public var displayName: String {
        switch self {
        case .realtime: return "实时"
        case .historyReconstruction: return "历史重建"
        }
    }
}

/// 011r-3：当前事件的证据有效期出现缺口。startedAt 是失效边界；
/// 满 30 分钟写入 markedAt（= startedAt + 30 分钟）；endedAt 是证据恢复或事件结束的边界。
/// endedAt == nil 表示缺口仍在持续，不能用评估时刻 extend 它。
public struct DeviationEvidenceInterruption: Codable, Equatable, Sendable {
    public var startedAt: Date
    public var markedAt: Date?
    public var endedAt: Date?

    public init(startedAt: Date, markedAt: Date? = nil, endedAt: Date? = nil) {
        self.startedAt = startedAt
        self.markedAt = markedAt
        self.endedAt = endedAt
    }

    public var isOngoing: Bool { endedAt == nil }

    public func durationSeconds(asOf now: Date? = nil) -> TimeInterval {
        let end = endedAt ?? now ?? startedAt
        return max(0, end.timeIntervalSince(startedAt))
    }
}

/// 一次已触发的明显偏离。011s 起单条合格样本即可触发，startedAt 是本次联合判定
/// 最新证据的采样时间；lastQualifyingAt 是最后一条仍明显的证据时间。closedAt 是回放观察到结束的时点。
public struct DeviationEpisode: Codable, Equatable, Sendable {
    public let id: String
    /// 011r-1：首次达到明显偏离（≥80 分）的判定时间；不再取最新样本的采样时间。
    public let startedAt: Date
    public let confirmedAt: Date
    public let direction: BaselineDirection
    public let band: BaselineBand
    public internal(set) var confirmationBasis: DeviationConfirmationBasis
    public internal(set) var lastQualifyingAt: Date
    public internal(set) var lastObservedAt: Date
    public internal(set) var closedAt: Date?
    public internal(set) var endReason: DeviationEpisodeEndReason?
    public internal(set) var qualifyingSampleIDs: [String]
    public internal(set) var baselineVersionIDs: [String]
    /// 011r-1：峰值（最高综合分）及峰值时的档位/判定时间；旧快照为 nil。
    public internal(set) var peakScore: Double? = nil
    public internal(set) var peakBand: BaselineBand? = nil
    public internal(set) var peakAt: Date? = nil
    /// 011r-1：用户确认「我正在运动」的时点；旧快照为 nil。
    public internal(set) var motionConfirmedAt: Date? = nil
    /// 011r-1：事件开始时使用的评分规则版本。旧状态没有该字段（nil），不能跨版本续写。
    public internal(set) var scorePolicyVersion: String? = nil
    /// 011r-1：跨规则版本时，已确认运动的旧事件不能借「规则切换」闭合并截断运动排除；
    /// 记录首次在新规则下看到该旧事件的时点，只允许按新规则合法恢复或手动结束。
    public internal(set) var ruleChangeFrozenAt: Date? = nil
    /// 011r-3：事件来源。旧持久化事件没有该字段，按实时记录保留。
    public internal(set) var source: DeviationEpisodeSource? = nil
    /// 011r-3：本事件已发生/正在发生的有效证据缺口；旧持久化事件没有该字段。
    public internal(set) var evidenceInterruptions: [DeviationEvidenceInterruption]? = nil

    public var isActive: Bool { closedAt == nil }
    public var isMotion: Bool { motionConfirmedAt != nil }
    /// 运动开始时间 = 该事件首次检测到异常的原始判定时间（首达 80 分）。
    public var motionStartAt: Date? { motionConfirmedAt == nil ? nil : startedAt }
    public var observedDurationSeconds: TimeInterval {
        max(0, lastQualifyingAt.timeIntervalSince(startedAt))
    }
    /// 事件自首次异常判定至结束（未结束时用给定时点）的时长。
    public func durationSeconds(asOf now: Date? = nil) -> TimeInterval {
        let end = closedAt ?? now ?? lastObservedAt
        return max(0, end.timeIntervalSince(startedAt))
    }
    /// 当前仍未闭合的缺口；仅活动事件会存在。
    public var currentEvidenceInterruption: DeviationEvidenceInterruption? {
        guard isActive, let last = evidenceInterruptions?.last, last.endedAt == nil else { return nil }
        return last
    }
    /// 已满 30 分钟的中断标记；证据恢复或事件结束后清除。
    public var hasMarkedEvidenceInterruption: Bool {
        currentEvidenceInterruption?.markedAt != nil
    }
}

/// 一次回放 step 的状态转换。
public struct DeviationEpisodeChange: Codable, Equatable, Sendable {
    public let startedEpisodeID: String?
    public let continuedEpisodeID: String?
    public let endedEpisodeID: String?
    public let endReason: DeviationEpisodeEndReason?

    public init(
        startedEpisodeID: String? = nil,
        continuedEpisodeID: String? = nil,
        endedEpisodeID: String? = nil,
        endReason: DeviationEpisodeEndReason? = nil
    ) {
        self.startedEpisodeID = startedEpisodeID
        self.continuedEpisodeID = continuedEpisodeID
        self.endedEpisodeID = endedEpisodeID
        self.endReason = endReason
    }

    public static let none = DeviationEpisodeChange()
    public var isEmpty: Bool {
        startedEpisodeID == nil && continuedEpisodeID == nil && endedEpisodeID == nil
    }
}

/// 011r-1 自动恢复的观察期：连续低于 60 分，且必须有新采样支持；证据中断即重置，不能拼接。
public struct DeviationRecoveryObservation: Codable, Equatable, Sendable {
    public var startedAt: Date
    public var lastEvaluatedAt: Date
    public var lastSampledAt: Date
    public var sampleIDs: [String]
    public var hasNewSample: Bool

    public init(startedAt: Date, lastEvaluatedAt: Date, lastSampledAt: Date, sampleIDs: [String], hasNewSample: Bool = false) {
        self.startedAt = startedAt
        self.lastEvaluatedAt = lastEvaluatedAt
        self.lastSampledAt = lastSampledAt
        self.sampleIDs = sampleIDs
        self.hasNewSample = hasNewSample
    }
}

/// 011r-1 连续事件跟踪：明显转轻微、方向改变、新读数都不拆事件；
/// 只有连续 15 分钟低于 60 分且有新采样支持（中途无 >5 分钟证据断档）或用户手动结束才结束。
public struct DeviationEpisodeTracker: Codable, Equatable, Sendable {
    public private(set) var episodes: [DeviationEpisode] = []
    public private(set) var activeEpisodeID: String?
    private var nextEpisodeSequence = 1
    public private(set) var recovery: DeviationRecoveryObservation?
    public private(set) var lastEndedAt: Date?
    /// 011r-1：各指标最近见过的最新样本 ID。单纯过期、刷新、重送或权重变化不能新开提醒；
    /// 无活动事件时必须见到新的新鲜样本才允许开始。可选类型保证旧状态可解码。
    public private(set) var latestSeenMetricSampleIDs: [String: String]?
    /// DEF-011-021：011s 旧状态没有 latestSeenMetricSampleIDs。升级后第一次看到的样本
    /// 只能用来补种水位，不能当作新采样触发偏离。补种完成后清空；新状态不会设置它。
    public private(set) var legacySampleWatermarkSeedPending: Bool?
    /// 011r-3：当前事件所依据的有效判断边界 = 最近一条新新鲜证据采样时 + 其新鲜度窗口。
    /// 不是评估时刻。重复读取同一旧样本、刷新或评估间隔都不能推迟它。
    public private(set) var evidenceValidUntil: Date?
    /// 011r-3：本 tracker 使用的来源与事件 ID 前缀；旧持久化状态为 nil，按实时保留。
    public private(set) var source: DeviationEpisodeSource?

    public init(source: DeviationEpisodeSource = .realtime) {
        self.source = source
    }

    public var episodeSource: DeviationEpisodeSource { source ?? .realtime }

    /// DEF-011-021：从 schemaVersion 1 的状态迁移时，为缺少样本水位的旧 tracker 登记
    /// 待补种标记；并用历史事件的结束时间补回 lastEndedAt，避免结束前的旧证据重开事件。
    /// 只应由 StatusIntegrationState 的旧版本解码迁移调用。
    mutating func prepareLegacySampleWatermarkMigration() {
        if latestSeenMetricSampleIDs == nil {
            legacySampleWatermarkSeedPending = true
        }
        if lastEndedAt == nil, let closedAt = episodes.compactMap(\.closedAt).max() {
            lastEndedAt = closedAt
        }
    }

    public var activeEpisode: DeviationEpisode? {
        guard let activeEpisodeID else { return nil }
        return episodes.first { $0.id == activeEpisodeID }
    }

    /// 记录每个指标的最新样本 ID，并回答本次是否带来了此前没见过的“新鲜”最新样本。
    /// 真实评估始终使用两条指标各自的 latestSampleID（过期的最新 ID 也记录），
    /// 所以指标从不可用恢复但没新样本时不会被误判为新数据。
    private mutating func noteLatestSamples(in assessment: DeviationAssessment) -> Bool {
        if legacySampleWatermarkSeedPending == true {
            return seedLegacySampleWatermark(from: assessment)
        }
        guard let report = assessment.scoreReport else {
            return noteLatestSamplesWithoutScoreReport(in: assessment)
        }
        var seen = latestSeenMetricSampleIDs ?? [:]
        var hasNew = false
        for result in report.metricResults {
            guard let sampleID = result.latestSampleID else { continue }
            if Self.isUsableFreshScoreEvidence(result),
               seen[result.metric.rawValue] != sampleID { hasNew = true }
            seen[result.metric.rawValue] = sampleID
        }
        latestSeenMetricSampleIDs = seen
        return hasNew
    }

    /// DEF-011-021：旧状态迁移后的第一次评估只补种当前已有的最新样本（可能来自
    /// scoreReport，也可能是 011s 的急性结果/联合判定样本），不论是否新鲜都不算新采样。
    /// 若这份评估没有任何可识别的样本 ID，保留待补种标记直到真正看见样本，避免旧证据误开。
    private mutating func seedLegacySampleWatermark(from assessment: DeviationAssessment) -> Bool {
        var seeded: [String: String] = [:]
        if let report = assessment.scoreReport {
            for result in report.metricResults {
                if let sampleID = result.latestSampleID { seeded[result.metric.rawValue] = sampleID }
            }
        }
        if seeded.isEmpty {
            for result in assessment.acuteMetricResults {
                if let sampleID = result.latestSampleID { seeded[result.metric.rawValue] = sampleID }
            }
        }
        if seeded.isEmpty, let joint = assessment.jointDecision,
           joint.participatingMetrics.count == joint.decisionSampleIDs.count {
            for (metric, sampleID) in zip(joint.participatingMetrics, joint.decisionSampleIDs) {
                seeded[metric.rawValue] = sampleID
            }
        }
        guard !seeded.isEmpty else { return false }
        latestSeenMetricSampleIDs = seeded
        legacySampleWatermarkSeedPending = nil
        return false
    }

    /// 011s 及更早的判定没有 scoreReport，只能用急性指标或联合判定的参与指标与样本。
    /// 有样本标识时同样遵守样本水位；完全没有样本标识的旧评估保留原放行行为。
    private mutating func noteLatestSamplesWithoutScoreReport(in assessment: DeviationAssessment) -> Bool {
        var seen = latestSeenMetricSampleIDs ?? [:]
        var hasNew = false
        var hasSampleIdentity = false
        if !assessment.acuteMetricResults.isEmpty {
            for result in assessment.acuteMetricResults {
                guard let sampleID = result.latestSampleID else { continue }
                hasSampleIdentity = true
                if result.freshSampleCount > 0, result.band != nil,
                   seen[result.metric.rawValue] != sampleID { hasNew = true }
                seen[result.metric.rawValue] = sampleID
            }
        } else if let joint = assessment.jointDecision,
                  joint.participatingMetrics.count == joint.decisionSampleIDs.count {
            for (metric, sampleID) in zip(joint.participatingMetrics, joint.decisionSampleIDs) {
                hasSampleIdentity = true
                if seen[metric.rawValue] != sampleID { hasNew = true }
                seen[metric.rawValue] = sampleID
            }
        }
        guard hasSampleIdentity else { return true }
        latestSeenMetricSampleIDs = seen
        return hasNew
    }

    private mutating func consumeRecovery(
        index: Int,
        assessment: DeviationAssessment,
        policy: DeviationScorePolicy,
        hasNewQualifiedSample: Bool
    ) -> DeviationEpisodeChange {
        let now = assessment.asOf
        let activeID = episodes[index].id
        let sampledAt = assessment.latestEvidenceSampledAt ?? now
        let ids = assessment.decisionSampleIDs
        episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, now)

        // 011r-3：评估间隔超过 5 分钟不再单独重置恢复观察；连续覆盖由证据有效期判定。
        // 只有时间倒退必须中止本轮观察，不得在同一次消费里拿倒退时点另起观察。
        if let observation = recovery, now < observation.lastEvaluatedAt {
            recovery = nil
            return DeviationEpisodeChange(continuedEpisodeID: activeID)
        }
        if var observation = recovery, now >= observation.lastEvaluatedAt {
            let newIDs = ids.filter { !observation.sampleIDs.contains($0) }
            if !newIDs.isEmpty {
                observation.sampleIDs.append(contentsOf: newIDs)
            }
            // 只有本轮真正新到的、仍新鲜且属于当前评分的样本才算支持。
            // 重复读取同一份样本（即使 decisionSampleIDs 换了排序）不能代替新样本。
            if hasNewQualifiedSample { observation.hasNewSample = true }
            observation.lastSampledAt = max(observation.lastSampledAt, sampledAt)
            observation.lastEvaluatedAt = now
            if now.timeIntervalSince(observation.startedAt) >= policy.recoverySeconds,
               observation.hasNewSample {
                finalizeOpenEvidenceInterruption(index: index, at: now)
                episodes[index].closedAt = now
                episodes[index].endReason = .recovered
                recovery = nil
                activeEpisodeID = nil
                evidenceValidUntil = nil
                lastEndedAt = now
                return DeviationEpisodeChange(endedEpisodeID: activeID, endReason: .recovered)
            }
            recovery = observation
            return DeviationEpisodeChange(continuedEpisodeID: activeID)
        }

        // 首次低于 60 分（或上一轮时间倒退中止后重新看到正常证据），从当前判定开始观察。
        recovery = DeviationRecoveryObservation(
            startedAt: now,
            lastEvaluatedAt: now,
            lastSampledAt: sampledAt,
            sampleIDs: ids,
            hasNewSample: false
        )
        return DeviationEpisodeChange(continuedEpisodeID: activeID)
    }

    private mutating func finalizeOpenEvidenceInterruption(index: Int, at date: Date) {
        guard var interruptions = episodes[index].evidenceInterruptions,
              let lastIndex = interruptions.indices.last,
              interruptions[lastIndex].endedAt == nil else { return }
        interruptions[lastIndex].endedAt = max(interruptions[lastIndex].startedAt, date)
        episodes[index].evidenceInterruptions = interruptions
    }

    private mutating func startEpisode(with assessment: DeviationAssessment) -> String {
        guard let band = assessment.band else { return "" }
        let prefix = episodeSource == .historyReconstruction
            ? "history-reconstruction-episode"
            : "deviation-episode"
        let id = "\(prefix)-\(nextEpisodeSequence)"
        nextEpisodeSequence += 1
        let now = assessment.asOf
        let episode = DeviationEpisode(
            id: id,
            startedAt: now,
            confirmedAt: now,
            direction: band.direction,
            band: band,
            confirmationBasis: assessment.confirmationBasis ?? .heartRateOnly,
            lastQualifyingAt: now,
            lastObservedAt: now,
            closedAt: nil,
            endReason: nil,
            qualifyingSampleIDs: assessment.decisionSampleIDs,
            baselineVersionIDs: assessment.decisionBaselineVersionIDs,
            peakScore: assessment.scoreReport?.score,
            peakBand: band,
            peakAt: now,
            motionConfirmedAt: nil,
            scorePolicyVersion: assessment.policyVersion,
            source: episodeSource,
            evidenceInterruptions: []
        )
        episodes.append(episode)
        activeEpisodeID = id
        recovery = nil
        evidenceValidUntil = freshEvidenceWindow(in: assessment)?.validUntil
        return id
    }

    private mutating func extend(index: Int, with assessment: DeviationAssessment) {
        episodes[index].lastQualifyingAt = max(episodes[index].lastQualifyingAt, assessment.asOf)
        episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, assessment.asOf)
        if let basis = assessment.confirmationBasis {
            episodes[index].confirmationBasis = basis
        }
        for id in assessment.decisionSampleIDs where !episodes[index].qualifyingSampleIDs.contains(id) {
            episodes[index].qualifyingSampleIDs.append(id)
        }
        for id in assessment.decisionBaselineVersionIDs where !episodes[index].baselineVersionIDs.contains(id) {
            episodes[index].baselineVersionIDs.append(id)
        }
        if let score = assessment.scoreReport?.score, score.isFinite {
            if episodes[index].peakScore == nil || score > (episodes[index].peakScore ?? -.infinity) {
                episodes[index].peakScore = score
                episodes[index].peakBand = assessment.band
                episodes[index].peakAt = assessment.asOf
            }
        }
    }

    /// 用户手动结束当前事件。
    @discardableResult
    public mutating func endActiveEpisode(at date: Date) -> DeviationEpisodeChange {
        guard let activeEpisodeID,
              let index = episodes.firstIndex(where: { $0.id == activeEpisodeID }) else { return .none }
        finalizeOpenEvidenceInterruption(index: index, at: date)
        episodes[index].closedAt = date
        episodes[index].endReason = .manual
        episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, date)
        self.activeEpisodeID = nil
        recovery = nil
        evidenceValidUntil = nil
        lastEndedAt = date
        return DeviationEpisodeChange(endedEpisodeID: activeEpisodeID, endReason: .manual)
    }

    /// 把指定事件确认为运动。重复确认（重复点击/重启/后台恢复）幂等：不改开始时间、不重复建档。
    @discardableResult
    public mutating func confirmMotion(episodeID: String, at date: Date) -> Bool {
        // DEF-011-018：已恢复/手动结束/规则变更或已归档终态的事件不再是活动事件，
        // 不能再写入运动确认时间，否则会新增运动排除并破坏已关闭的历史记录。
        guard activeEpisodeID == episodeID else { return false }
        guard let index = episodes.firstIndex(where: { $0.id == episodeID }) else { return false }
        guard episodes[index].closedAt == nil, episodes[index].endReason == nil else { return false }
        guard episodes[index].motionConfirmedAt == nil else { return false }
        episodes[index].motionConfirmedAt = date
        episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, date)
        return true
    }

    @discardableResult
    public mutating func confirmMotion(at date: Date) -> Bool {
        guard let activeEpisodeID else { return false }
        return confirmMotion(episodeID: activeEpisodeID, at: date)
    }
}

public extension DeviationEpisodeTracker {
    /// 011r-1：已确认运动的事件 → 从六条日常基线排除的区间。
    /// 起点是事件首次异常判定时间；终点为已有结束时间。尚未结束时用固定的远期上界，
    /// 表示覆盖当前及后续已确认的运动部分，避免每次刷新用新的 asOf 误报输入变化并全量重算。
    /// 只有确认时间不晚于 asOf 才生效：确认前的历史回放不穿越使用后来的确认。
    func motionExclusions(asOf: Date) -> [BaselineExcludedInterval] {
        var result: [BaselineExcludedInterval] = []
        for episode in episodes {
            guard let confirmedAt = episode.motionConfirmedAt, confirmedAt <= asOf else { continue }
            let end = episode.closedAt ?? Date.distantFuture
            guard end >= episode.startedAt else { continue }
            result.append(BaselineExcludedInterval(
                id: "motion-\(episode.id)",
                kind: .confirmedExercise,
                start: episode.startedAt,
                end: end,
                confirmedAt: confirmedAt
            ))
        }
        return result
    }
}
public extension DeviationEpisodeTracker {
    private struct FreshEvidenceWindow {
        let latestSampledAt: Date
        let validUntil: Date
    }

    private enum EvidenceGapResolution {
        case continueActive
        case held(DeviationEpisodeChange)
        case closed(DeviationEpisodeChange)
    }

    /// 当前评估实际提供的新鲜证据覆盖到哪里。只使用各指标明确 isFresh 的样本；
    /// 旧无评分报告快照按历史急性窗口和样本采样时间判断，不用评估时刻续期。
    private func freshEvidenceWindow(in assessment: DeviationAssessment) -> FreshEvidenceWindow? {
        let now = assessment.asOf
        guard assessment.status != .abstained else { return nil }
        if let report = assessment.scoreReport {
            let dates = report.metricResults.compactMap { result -> Date? in
                guard Self.isUsableFreshScoreEvidence(result),
                      let sampledAt = result.latestSampledAt, sampledAt <= now else { return nil }
                return sampledAt
            }
            guard let latest = dates.max() else { return nil }
            return FreshEvidenceWindow(
                latestSampledAt: latest,
                validUntil: latest.addingTimeInterval(report.policy.freshnessSeconds)
            )
        }
        let freshness = assessment.acuteFreshnessSeconds ?? DeviationScorePolicy.current.freshnessSeconds
        if !assessment.acuteMetricResults.isEmpty {
            let dates = assessment.acuteMetricResults.compactMap { result -> Date? in
                guard result.freshSampleCount > 0, result.band != nil,
                      let sampledAt = result.latestSampledAt, sampledAt <= now else { return nil }
                return sampledAt
            }
            guard let latest = dates.max() else { return nil }
            return FreshEvidenceWindow(latestSampledAt: latest, validUntil: latest.addingTimeInterval(freshness))
        }
        guard let latest = assessment.latestEvidenceSampledAt,
              latest <= now,
              now.timeIntervalSince(latest) <= freshness else { return nil }
        return FreshEvidenceWindow(latestSampledAt: latest, validUntil: latest.addingTimeInterval(freshness))
    }

    /// 新鲜的原始读数并不等于有可用判定：无基线或权重为 0 时 periodScore 缺失，
    /// 评分状态为证据不足，不能拿它续期或清除中断。
    private static func isUsableFreshScoreEvidence(_ result: DeviationScoreMetricResult) -> Bool {
        result.isFresh && result.periodScore != nil && result.effectiveWeight != nil
    }

    @discardableResult
    public mutating func consume(_ assessment: DeviationAssessment) -> DeviationEpisodeChange {
        let hasNewQualifiedSample = noteLatestSamples(in: assessment)
        let freshWindow = freshEvidenceWindow(in: assessment)
        var carriedChange: DeviationEpisodeChange?
        if let activeEpisodeID,
           let index = episodes.firstIndex(where: { $0.id == activeEpisodeID }) {
            switch resolveEvidenceGap(index: index, assessment: assessment, hasNewQualifiedSample: hasNewQualifiedSample) {
            case .held(let change):
                return change
            case .closed(let change):
                carriedChange = change
            case .continueActive:
        let policy = assessment.scoreReport?.policy ?? .current
                return consumeActive(index: index, assessment: assessment, policy: policy, hasNewQualifiedSample: hasNewQualifiedSample)
            }
        }

        let endedChange = carriedChange
        guard assessment.status == .obviousDeviation, assessment.isTriggerEligible else {
            return endedChange ?? .none
        }
        // 只有真正的新采样才能触发。仅因过期、重新归一权重或把同一份结果再送一次，
        // 即使分数跨过 80 也不能产生新提醒。仍保留下方 lastEndedAt 的时间保护。
        guard hasNewQualifiedSample else { return endedChange ?? .none }
        if let endedAt = lastEndedAt {
            guard let latest = freshWindow?.latestSampledAt ?? assessment.latestEvidenceSampledAt,
                  latest > endedAt else { return endedChange ?? .none }
        }
        let newID = startEpisode(with: assessment)
        guard !newID.isEmpty else { return endedChange ?? .none }
        return DeviationEpisodeChange(
            startedEpisodeID: newID,
            endedEpisodeID: endedChange?.endedEpisodeID,
            endReason: endedChange?.endReason
        )
    }

    /// 011r-1/011r-3 升级时旧状态没有 evidenceValidUntil。此时必须从评估中
    /// 能定位的最新旧合格证据采样时间加对应新鲜度重建边界，不能用评估时刻或
    /// 旧版只代表评估时刻的 lastQualifyingAt 续期。优先使用即使已过期的样本
    /// 时间，以正确识别升级前已经发生的缺口。若最新未合格样本遮住了更早的
    /// 合格样本、已无法取得其采样时，退回最后合格判定时刻作为已知覆盖的
    /// 保守下界，不再加新鲜度；不能拿可能更高的旧评估时刻续到未来。
    private func legacyEvidenceValidityBoundary(index: Int, in assessment: DeviationAssessment) -> Date {
        let now = assessment.asOf
        if let report = assessment.scoreReport {
            // 过期的评分结果会被评分引擎清空 periodScore/band（isFresh=false 即不再评分），
            // 但这条样本曾经真正参与过判定仍是可核实依据。迁移时只能使用旧事件已记录的
            // 合格样本（异常延伸）或恢复观察样本（正常判定）确认那条旧证据。新鲜但无基线
            // 的读数不在其中；即使同 ID 曾经合格，新鲜无效判定也不能拿来续期。
            var previouslyValidSampleIDs = Set(episodes[index].qualifyingSampleIDs)
            if let recovery { previouslyValidSampleIDs.formUnion(recovery.sampleIDs) }
            let dates = report.metricResults.compactMap { result -> Date? in
                guard let sampledAt = result.latestSampledAt, sampledAt <= now else { return nil }
                if result.isFresh {
                    guard Self.isUsableFreshScoreEvidence(result) else { return nil }
                    return sampledAt
                }
                guard let sampleID = result.latestSampleID,
                      previouslyValidSampleIDs.contains(sampleID) else { return nil }
                return sampledAt
            }
            if let latest = dates.max() {
                return latest.addingTimeInterval(report.policy.freshnessSeconds)
            }
            // 评分报告存在但定位不到旧合格采样时（例如最新但未合格的样本遮住了它），
            // latestEvidenceSampledAt 也不能用；最后合格判定时刻是已知覆盖的保守下界。
            return min(episodes[index].lastQualifyingAt, now)
        }
        let freshness = assessment.acuteFreshnessSeconds ?? DeviationScorePolicy.current.freshnessSeconds
        if !assessment.acuteMetricResults.isEmpty {
            let dates = assessment.acuteMetricResults.compactMap { result -> Date? in
                guard result.band != nil, let sampledAt = result.latestSampledAt, sampledAt <= now else { return nil }
                return sampledAt
            }
            if let latest = dates.max() { return latest.addingTimeInterval(freshness) }
        } else if let latest = assessment.latestEvidenceSampledAt, latest <= now {
            return latest.addingTimeInterval(freshness)
        }
        return min(episodes[index].lastQualifyingAt, now)
    }

    /// 先按时间顺序处理证据有效期缺口，再允许当前判定进入旧案状态机。
    /// 同一轮可以关闭旧事件后由新的明显偏离开启另一事件。
    private mutating func resolveEvidenceGap(
        index: Int,
        assessment: DeviationAssessment,
        hasNewQualifiedSample: Bool
    ) -> EvidenceGapResolution {
        let now = assessment.asOf
        let previousValidity = evidenceValidUntil ?? legacyEvidenceValidityBoundary(index: index, in: assessment)
        if evidenceValidUntil == nil { evidenceValidUntil = previousValidity }
        let freshWindow = freshEvidenceWindow(in: assessment)

        if now > previousValidity {
            let gapStart = previousValidity
            let markBoundary = gapStart.addingTimeInterval(1_800)
            let closeBoundary = gapStart.addingTimeInterval(3_600)
            var interruptions = episodes[index].evidenceInterruptions ?? []
            if interruptions.last?.endedAt != nil || interruptions.isEmpty {
                interruptions.append(DeviationEvidenceInterruption(startedAt: gapStart))
            }
            let lastIndex = interruptions.indices.last!

            // 证据在满 60 分钟之前回来：按采样时间追认缺口终点，仍属原事件，重新观察。
            // 评估时刻已到关闭边界时必须走下面的关闭分支；边界之前的迟到读数不能救活旧事件。
            if now < closeBoundary, let freshWindow,
               freshWindow.latestSampledAt > gapStart,
               freshWindow.latestSampledAt < closeBoundary,
               freshWindow.latestSampledAt <= now {
                interruptions[lastIndex].endedAt = freshWindow.latestSampledAt
                interruptions[lastIndex].markedAt = nil
                episodes[index].evidenceInterruptions = interruptions
                evidenceValidUntil = freshWindow.validUntil
                recovery = nil
                episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, now)
                return .continueActive
            }

            if now >= closeBoundary {
                if interruptions[lastIndex].markedAt == nil,
                   closeBoundary.timeIntervalSince(gapStart) >= 1_800 {
                    interruptions[lastIndex].markedAt = markBoundary
                }
                interruptions[lastIndex].endedAt = closeBoundary
                episodes[index].evidenceInterruptions = interruptions
                episodes[index].closedAt = closeBoundary
                episodes[index].endReason = .evidenceInterrupted
                episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, closeBoundary)
                let endedID = episodes[index].id
                activeEpisodeID = nil
                recovery = nil
                evidenceValidUntil = nil
                lastEndedAt = max(lastEndedAt ?? .distantPast, closeBoundary)
                return .closed(DeviationEpisodeChange(endedEpisodeID: endedID, endReason: .evidenceInterrupted))
            }

            if now >= markBoundary, interruptions[lastIndex].markedAt == nil {
                interruptions[lastIndex].markedAt = markBoundary
            }
            episodes[index].evidenceInterruptions = interruptions
            recovery = nil
            episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, now)
            return .held(DeviationEpisodeChange(continuedEpisodeID: episodes[index].id))
        }

        // 覆盖连续：只有新看到的有效样本才能把边界推进到它的采样时间 + 新鲜度。
        if hasNewQualifiedSample, let freshWindow, freshWindow.validUntil > previousValidity {
            evidenceValidUntil = freshWindow.validUntil
        }
        return .continueActive
    }

    private mutating func consumeActive(
        index: Int,
        assessment: DeviationAssessment,
        policy: DeviationScorePolicy,
        hasNewQualifiedSample: Bool
    ) -> DeviationEpisodeChange {
        let activeEpisodeID = episodes[index].id
        // 旧版本规则产生的事件是当时记录，新规则不能继续改写它的峰值、证据或恢复判断。
        // 先按旧规则冻结并清空恢复观察；当前这轮只把新规则的样本水位补种，下一份新合格样本才可新建事件。
        if episodes[index].scorePolicyVersion != assessment.policyVersion {
            // 已确认运动的旧事件仍在持续：规则切换不是结束理由，否则运动排除会被截断在切换时点。
            // 保持原事件与开放排除，仅允许新规则按 15 分钟低分 + 新样本合法恢复或用户手动结束；
            // 不把新规则的偏离证据续写入旧事件的峰值/资格样本。
            if episodes[index].motionConfirmedAt != nil {
                if episodes[index].ruleChangeFrozenAt == nil {
                    episodes[index].ruleChangeFrozenAt = assessment.asOf
                    recovery = nil
                }
                switch assessment.status {
                case .abstained:
                    // 证据不足会中断恢复计时；不能把缺测前后的低分拼接。
                    recovery = nil
                    episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, assessment.asOf)
                    return DeviationEpisodeChange(continuedEpisodeID: activeEpisodeID)
                case .mildDeviation, .obviousDeviation:
                    // 新规则证据不续写旧事件峰值；达到 60 分即中断已开始的恢复计时。
                    recovery = nil
                    return DeviationEpisodeChange(continuedEpisodeID: activeEpisodeID)
                case .similar:
                    return consumeRecovery(index: index, assessment: assessment, policy: policy, hasNewQualifiedSample: hasNewQualifiedSample)
                }
            }
            finalizeOpenEvidenceInterruption(index: index, at: assessment.asOf)
            episodes[index].closedAt = assessment.asOf
            episodes[index].endReason = .ruleChanged
            episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, assessment.asOf)
            self.activeEpisodeID = nil
            recovery = nil
            evidenceValidUntil = nil
            lastEndedAt = max(lastEndedAt ?? .distantPast, assessment.asOf)
            return DeviationEpisodeChange(endedEpisodeID: activeEpisodeID, endReason: .ruleChanged)
        }
        switch assessment.status {
        case .abstained:
            // 证据不足 ≠ 恢复：保留事件，清空恢复计时，断线前后的低分不能拼接。
            recovery = nil
            episodes[index].lastObservedAt = max(episodes[index].lastObservedAt, assessment.asOf)
            return DeviationEpisodeChange(continuedEpisodeID: activeEpisodeID)

        case .similar:
            return consumeRecovery(index: index, assessment: assessment, policy: policy, hasNewQualifiedSample: hasNewQualifiedSample)

        case .mildDeviation, .obviousDeviation:
            // 明显转轻微、方向变化、新读数都属于同一连续事件，不拆。
            recovery = nil
            extend(index: index, with: assessment)
            return DeviationEpisodeChange(continuedEpisodeID: activeEpisodeID)
        }
    }
}
