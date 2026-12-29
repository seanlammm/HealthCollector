import Foundation

public struct DiagnosticCoverageSummary: Codable, Equatable, Sendable {
    public let windowSeconds: TimeInterval
    public let monitoredSeconds: TimeInterval
    public let abstainedSeconds: TimeInterval
    public let missingSeconds: TimeInterval
    public let coverageFraction: Double
    public let gapCount: Int
    public let longestGapSeconds: TimeInterval

    public init(
        windowSeconds: TimeInterval,
        monitoredSeconds: TimeInterval,
        abstainedSeconds: TimeInterval,
        missingSeconds: TimeInterval,
        coverageFraction: Double,
        gapCount: Int,
        longestGapSeconds: TimeInterval
    ) {
        self.windowSeconds = windowSeconds
        self.monitoredSeconds = monitoredSeconds
        self.abstainedSeconds = abstainedSeconds
        self.missingSeconds = missingSeconds
        self.coverageFraction = coverageFraction
        self.gapCount = gapCount
        self.longestGapSeconds = longestGapSeconds
    }
}

public struct DiagnosticLatencySummary: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let p50Seconds: Double?
    public let p85Seconds: Double?
    public let p90Seconds: Double?
    public let p99Seconds: Double?
    public let maxSeconds: Double?

    public static let empty = DiagnosticLatencySummary(sampleCount: 0)

    public init(
        sampleCount: Int,
        p50Seconds: Double? = nil,
        p85Seconds: Double? = nil,
        p90Seconds: Double? = nil,
        p99Seconds: Double? = nil,
        maxSeconds: Double? = nil
    ) {
        self.sampleCount = sampleCount
        self.p50Seconds = p50Seconds
        self.p85Seconds = p85Seconds
        self.p90Seconds = p90Seconds
        self.p99Seconds = p99Seconds
        self.maxSeconds = maxSeconds
    }

    public init(timing: CapabilityProbeTimingSummary) {
        self.init(
            sampleCount: timing.usableCount,
            p50Seconds: timing.p50Seconds,
            p85Seconds: timing.p85Seconds,
            p90Seconds: timing.p90Seconds,
            p99Seconds: timing.p99Seconds,
            maxSeconds: timing.maxSeconds
        )
    }
}

public struct DiagnosticEnergySummary: Codable, Equatable, Sendable {
    public let pointCount: Int
    public let startPercent: Double?
    public let endPercent: Double?
    public let dropPercent: Double?
    public let percentPointsPerHour: Double?
    public let lowPowerModePointCount: Int

    public static let empty = DiagnosticEnergySummary(pointCount: 0, lowPowerModePointCount: 0)

    public init(
        pointCount: Int,
        startPercent: Double? = nil,
        endPercent: Double? = nil,
        dropPercent: Double? = nil,
        percentPointsPerHour: Double? = nil,
        lowPowerModePointCount: Int = 0
    ) {
        self.pointCount = pointCount
        self.startPercent = startPercent
        self.endPercent = endPercent
        self.dropPercent = dropPercent
        self.percentPointsPerHour = percentPointsPerHour
        self.lowPowerModePointCount = lowPowerModePointCount
    }
}

/// 只包含聚合后的基线数值与版本，不含证据样本 ID 或来源名称。
public struct DiagnosticBaselineFact: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let lookback: BaselineLookback
    public let context: BaselineContextKey
    public let maturityPhase: BaselineMaturityPhase
    public let maturitySource: BaselineMaturitySource
    public let effectiveDayCount: Int
    public let sampleCount: Int
    public let coverage: Double
    public let median: Double
    public let p10: Double
    public let p90: Double
    public let qualityIssueCounts: [String: Int]
    public let policyVersion: String

    public init(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        context: BaselineContextKey,
        maturityPhase: BaselineMaturityPhase,
        maturitySource: BaselineMaturitySource,
        effectiveDayCount: Int,
        sampleCount: Int,
        coverage: Double,
        median: Double,
        p10: Double,
        p90: Double,
        qualityIssueCounts: [String: Int],
        policyVersion: String
    ) {
        self.metric = metric
        self.lookback = lookback
        self.context = context
        self.maturityPhase = maturityPhase
        self.maturitySource = maturitySource
        self.effectiveDayCount = effectiveDayCount
        self.sampleCount = sampleCount
        self.coverage = coverage
        self.median = median
        self.p10 = p10
        self.p90 = p90
        self.qualityIssueCounts = qualityIssueCounts
        self.policyVersion = policyVersion
    }

    public init(version: BaselineVersion) {
        self.init(
            metric: version.metric,
            lookback: version.lookback,
            context: version.context,
            maturityPhase: version.effectiveMaturityPhase,
            maturitySource: version.maturitySource,
            effectiveDayCount: version.maturity.effectiveDayCount,
            sampleCount: version.sampleCount,
            coverage: version.maturity.coverage,
            median: version.distribution.median,
            p10: version.distribution.p10,
            p90: version.distribution.p90,
            qualityIssueCounts: version.qualityIssueCounts,
            policyVersion: version.policy.policyVersion
        )
    }
}

public struct DiagnosticJudgmentSummary: Codable, Equatable, Sendable {
    public let pointCount: Int
    public let outcomeCounts: [String: Int]
    public let triggerEligibleCount: Int
    public let confirmationBasisCounts: [String: Int]
    public let confidenceCounts: [String: Int]
    public let maturityCounts: [String: Int]
    public let suppressionCounts: [String: Int]
    /// 011r-1 回放中已有综合评分的点数与分档计数；旧版回放没有 scoreReport 时为 nil。
    public let scoreAvailablePointCount: Int?
    public let scoreBandCounts: [String: Int]?

    public init(
        pointCount: Int,
        outcomeCounts: [String: Int],
        triggerEligibleCount: Int,
        confirmationBasisCounts: [String: Int],
        confidenceCounts: [String: Int],
        maturityCounts: [String: Int],
        suppressionCounts: [String: Int],
        scoreAvailablePointCount: Int? = nil,
        scoreBandCounts: [String: Int]? = nil
    ) {
        self.pointCount = pointCount
        self.outcomeCounts = outcomeCounts
        self.triggerEligibleCount = triggerEligibleCount
        self.confirmationBasisCounts = confirmationBasisCounts
        self.confidenceCounts = confidenceCounts
        self.maturityCounts = maturityCounts
        self.suppressionCounts = suppressionCounts
        self.scoreAvailablePointCount = scoreAvailablePointCount
        self.scoreBandCounts = scoreBandCounts
    }

    public init(replay: DiagnosticReplayResult, suppressionCounts: [String: Int] = [:]) {
        let scoreReports = replay.points.compactMap(\.scoreReport)
        self.init(
            pointCount: replay.points.count,
            outcomeCounts: replay.statusCounts,
            triggerEligibleCount: replay.triggerEligibleCount,
            confirmationBasisCounts: Self.counts(replay.points.compactMap { $0.confirmationBasis?.rawValue }),
            confidenceCounts: Self.counts(replay.points.compactMap { $0.confidence?.rawValue }),
            maturityCounts: Self.counts(replay.points.compactMap { $0.maturityPhase?.rawValue }),
            suppressionCounts: suppressionCounts,
            scoreAvailablePointCount: scoreReports.isEmpty ? nil : scoreReports.filter(\.isAvailable).count,
            scoreBandCounts: scoreReports.isEmpty ? nil : Self.counts(scoreReports.compactMap { $0.band?.rawValue })
        )
    }

    public static func counts(_ values: [String]) -> [String: Int] {
        var result: [String: Int] = [:]
        for value in values { result[value, default: 0] += 1 }
        return result
    }
}

public struct DiagnosticSyncSummary: Codable, Equatable, Sendable {
    public let isComplete: Bool
    public let pendingBatchCount: Int
    public let pendingSampleCount: Int
    public let pendingBytes: Int
    public let gapCount: Int
    public let gapSamples: Int
    public let rejectedBatchCount: Int
    public let statusReasons: [String]

    public init(
        isComplete: Bool,
        pendingBatchCount: Int = 0,
        pendingSampleCount: Int = 0,
        pendingBytes: Int = 0,
        gapCount: Int = 0,
        gapSamples: Int = 0,
        rejectedBatchCount: Int = 0,
        statusReasons: [String] = []
    ) {
        self.isComplete = isComplete
        self.pendingBatchCount = pendingBatchCount
        self.pendingSampleCount = pendingSampleCount
        self.pendingBytes = pendingBytes
        self.gapCount = gapCount
        self.gapSamples = gapSamples
        self.rejectedBatchCount = rejectedBatchCount
        self.statusReasons = statusReasons
    }
}

public struct DiagnosticExperimentSummary: Codable, Equatable, Sendable {
    public let isExperiment: Bool
    public let revision: Int
    public let historyCount: Int
    public let parameters: DiagnosticExperimentParameters

    public init(isExperiment: Bool, revision: Int, historyCount: Int, parameters: DiagnosticExperimentParameters) {
        self.isExperiment = isExperiment
        self.revision = revision
        self.historyCount = historyCount
        self.parameters = parameters
    }

    public init(ledger: DiagnosticExperimentLedger) {
        self.init(
            isExperiment: ledger.isExperiment,
            revision: ledger.revision,
            historyCount: ledger.history.count,
            parameters: ledger.parameters
        )
    }
}

public struct DiagnosticReplaySummary: Codable, Equatable, Sendable {
    public let scope: DiagnosticReplayHistoryScope
    public let windowStart: Date
    public let windowEnd: Date
    public let pointCount: Int
    public let episodeCount: Int
    public let triggerEligibleCount: Int
    public let imputedArrivalTimeCount: Int
    public let wasDownsampled: Bool
    public let sideEffects: DiagnosticReplaySideEffects
    public let deviationPolicyVersion: String
    public let baselinePolicyVersion: String
    public let isExperiment: Bool
    public let limitations: [String]

    public init(replay: DiagnosticReplayResult) {
        scope = replay.scope
        windowStart = replay.windowStart
        windowEnd = replay.windowEnd
        pointCount = replay.points.count
        episodeCount = replay.episodeCount
        triggerEligibleCount = replay.triggerEligibleCount
        imputedArrivalTimeCount = replay.imputedArrivalTimeCount
        wasDownsampled = replay.wasDownsampled
        sideEffects = replay.sideEffects
        deviationPolicyVersion = replay.deviationPolicyVersion
        baselinePolicyVersion = replay.baselinePolicyVersion
        isExperiment = replay.isExperiment
        limitations = replay.limitations
    }
}

/// 011i 的默认对外诊断摘要：只有聚合计数、数值、版本、时间窗口与实验配置；
/// 不包含姓名、设备名、来源名、样本/事件/评分 ID、自由文本或逐条健康历史。
/// 011o 对账：每行的原始有效、纳入、排除之和必须对平；不包含样本身份、
/// 证据指纹或基线版本哈希，只保留指标、参照、情境、窗口与排除原因计数。
public struct DiagnosticReconciliationFact: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let reference: BaselineReconciliationReference
    public let context: BaselineContextKey?
    public let windowStart: Date
    public let windowEnd: Date
    public let rawValidCount: Int
    public let includedCount: Int
    public let excludedCount: Int
    public let exclusionReasons: [BaselineReconciliationReasonCount]
    /// 011v 脱敏利用率与覆盖率摘要。旧报告可缺这些键，解码后为 nil。
    public let sampleUtilization: Double?
    public let coverage: Double?
    public let effectiveDayCount: Int?
    public let observedDaySpan: Int?

    public init(row: BaselineReconciliationRow) {
        self.metric = row.metric
        self.reference = row.reference
        self.context = row.context
        self.windowStart = row.windowStart
        self.windowEnd = row.windowEnd
        self.rawValidCount = row.rawValidCount
        self.includedCount = row.includedCount
        self.excludedCount = row.excludedCount
        self.exclusionReasons = row.exclusionReasons
        self.sampleUtilization = row.sampleUtilization
        self.coverage = row.coverage
        self.effectiveDayCount = row.effectiveDayCount
        self.observedDaySpan = row.observedDaySpan
    }

    public var referenceDisplayName: String { reference.displayName }
    public var reconciles: Bool {
        rawValidCount == includedCount + excludedCount
            && excludedCount == exclusionReasons.reduce(0) { $0 + $1.count }
    }
}

/// 011r-1：一次六窗候选重算的脱敏事实。保留门槛、M/MAD/Z、分数与失败原因，
/// 不导出锚点样本时刻或任何样本/窗口标识。
public struct DiagnosticScoreWindowFact: Codable, Equatable, Sendable {
    public let lookback: BaselineLookback
    public let candidateIndex: Int
    public let bandMinutes: Int
    public let windowStart: Date
    public let windowEnd: Date
    public let effectiveDayCount: Int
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

    public init(window: DeviationScoreWindow) {
        lookback = window.lookback
        candidateIndex = window.candidateIndex
        bandMinutes = window.bandMinutes
        windowStart = window.windowStart
        windowEnd = window.windowEnd
        effectiveDayCount = window.effectiveDayCount
        coverageDaySpan = window.coverageDaySpan
        coverage = window.coverage
        cellCount = window.cellCount
        median = window.median
        mad = window.mad
        relativeDispersion = window.relativeDispersion
        latestValue = window.latestValue
        zScore = window.zScore
        score = window.score
        direction = window.direction
        failures = window.failures
    }
}

public struct DiagnosticScorePeriodFact: Codable, Equatable, Sendable {
    public let lookback: BaselineLookback
    public let selectedIndex: Int?
    public let weight: Double
    public let normalizedWeight: Double?
    public let score: Double?
    public let direction: DeviationScoreDirection?
    public let contribution: Double?
    public let failures: [DeviationScoreFailure]
    public let attempts: [DiagnosticScoreWindowFact]

    public init(period: DeviationScorePeriod) {
        lookback = period.lookback
        selectedIndex = period.selectedIndex
        weight = period.weight
        normalizedWeight = period.normalizedWeight
        score = period.score
        direction = period.direction
        contribution = period.contribution
        failures = period.failures
        attempts = period.attempts.map(DiagnosticScoreWindowFact.init(window:))
    }
}

/// 单个指标的脱敏评分事实：基线周期、动态权重与最终贡献；不含最新样本 ID。
/// 011r-5 起附加 finalScore 与 sanitized shortTerm，旧摘要无这些键时仍可解码。
public struct DiagnosticScoreMetricFact: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let freshSampleCount: Int
    public let latestValue: Double?
    public let latestSampledAt: Date?
    public let ageSeconds: TimeInterval?
    public let decayFactor: Double?
    public let isFresh: Bool
    public let unavailableReason: DeviationScoreUnavailableReason?
    public let availablePeriodWeightSum: Double
    public let completeness: Double
    public let periodScore: Double?
    public let band: DeviationScoreBand?
    public let direction: DeviationScoreDirection?
    public let baseWeight: Double
    public let effectiveWeight: Double?
    public let normalizedWeight: Double?
    public let contribution: Double?
    public let periods: [DiagnosticScorePeriodFact]
    /// 011r-5 的正式单指标分（基础分 + 实际短期加分，封顶 100）；旧报告为 nil。
    public let finalScore: Double?
    /// 011r-5 的短期变化事实；有意不含参与样本标识。旧报告为 nil。
    public let shortTerm: DiagnosticScoreShortTermFact?

    public init(result: DeviationScoreMetricResult) {
        metric = result.metric
        freshSampleCount = result.freshSampleCount
        latestValue = result.latestValue
        latestSampledAt = result.latestSampledAt
        ageSeconds = result.ageSeconds
        decayFactor = result.decayFactor
        isFresh = result.isFresh
        unavailableReason = result.unavailableReason
        availablePeriodWeightSum = result.availablePeriodWeightSum
        completeness = result.completeness
        periodScore = result.periodScore
        band = result.band
        direction = result.direction
        baseWeight = result.baseWeight
        effectiveWeight = result.effectiveWeight
        normalizedWeight = result.normalizedWeight
        contribution = result.contribution
        periods = result.periods.map(DiagnosticScorePeriodFact.init(period:))
        finalScore = result.finalScore
        shortTerm = result.shortTerm.map(DiagnosticScoreShortTermFact.init(evaluation:))
    }
}

/// 短期变化/实际加分的脱敏事实。这里刻意不包含 anchorSampleID；只保留采样时刻与计算依据。
public struct DiagnosticScoreShortTermFact: Codable, Equatable, Sendable {
    public let anchorSampledAt: Date
    public let referenceWindowMinutes: Int
    public let referenceValue: Double?
    public let referenceCount: Int
    public let requiredReferenceCount: Int
    public let baselineLookback: BaselineLookback?
    public let baselineMedian: Double?
    public let baselineMAD: Double?
    public let thresholdMet: Bool
    public let delta: Double?
    public let direction: DeviationScoreDirection?
    public let directionalDistance: Double?
    public let zScore: Double?
    public let shortTermScore: Double?
    public let rawGain: Double?
    public let appliedGain: Double?
    public let wasCapped: Bool
    public let unavailableReason: DeviationScoreShortTermUnavailableReason?

    public var isAvailable: Bool { shortTermScore != nil && unavailableReason == nil }

    public init(evaluation: DeviationScoreShortTermEvaluation) {
        anchorSampledAt = evaluation.anchorSampledAt
        referenceWindowMinutes = evaluation.referenceWindowMinutes
        referenceValue = evaluation.referenceValue
        referenceCount = evaluation.referenceCount
        requiredReferenceCount = evaluation.requiredReferenceCount
        baselineLookback = evaluation.baselineLookback
        baselineMedian = evaluation.baselineMedian
        baselineMAD = evaluation.baselineMAD
        thresholdMet = evaluation.thresholdMet
        delta = evaluation.delta
        direction = evaluation.direction
        directionalDistance = evaluation.directionalDistance
        zScore = evaluation.zScore
        shortTermScore = evaluation.shortTermScore
        rawGain = evaluation.rawGain
        appliedGain = evaluation.appliedGain
        wasCapped = evaluation.wasCapped
        unavailableReason = evaluation.unavailableReason
    }
}

/// 综合评分的脱敏导出：保留完整计算依据、权重与规则参数快照，排除参与者样本/窗口 ID。
public struct DiagnosticScoreReportSummary: Codable, Equatable, Sendable {
    public let policyVersion: String
    public let resultVersion: String
    public let asOf: Date
    public let timeZoneIdentifier: String
    public let score: Double?
    public let band: DeviationScoreBand?
    public let direction: DeviationScoreDirection?
    public let availableMetrics: [BaselineMetric]
    public let totalEffectiveWeight: Double
    public let unavailableReason: DeviationScoreUnavailableReason?
    public let excludedObservationCount: Int
    public let metricResults: [DiagnosticScoreMetricFact]
    /// 以下三项是 011r-5 起的可选规则事实；旧摘要没有这些键时仍可解码。
    public let scoringLookbacks: [BaselineLookback]?
    public let shortTermRule: DeviationScorePolicy.ShortTermRule?
    public let hrvWeightCurve: DeviationScorePolicy.HRVWeightCurve?

    public init(report: DeviationScoreAssessment) {
        policyVersion = report.policyVersion
        resultVersion = report.resultVersion
        asOf = report.asOf
        timeZoneIdentifier = report.timeZoneIdentifier
        score = report.score
        band = report.band
        direction = report.direction
        availableMetrics = report.availableMetrics
        totalEffectiveWeight = report.totalEffectiveWeight
        unavailableReason = report.unavailableReason
        excludedObservationCount = report.excludedObservationCount
        metricResults = report.metricResults.map(DiagnosticScoreMetricFact.init(result:))
        scoringLookbacks = report.policy.scoringLookbacks
        shortTermRule = report.policy.shortTermRule
        hrvWeightCurve = report.policy.hrvWeightCurve
    }
}

public struct DiagnosticSanitizedReport: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let reportKind: String
    public let generatedAt: Date
    public let appVersion: String
    public let containsFixtureData: Bool
    public let scope: DiagnosticReplayHistoryScope
    public let windowStart: Date
    public let windowEnd: Date
    public let coverage: DiagnosticCoverageSummary
    public let latency: DiagnosticLatencySummary
    public let energy: DiagnosticEnergySummary
    public let baselines: [DiagnosticBaselineFact]
    public let judgments: DiagnosticJudgmentSummary
    public let sync: DiagnosticSyncSummary
    public let experiment: DiagnosticExperimentSummary
    public let replay: DiagnosticReplaySummary
    public let redactionNotice: String
    public let limitations: [String]
    /// 可选字段：旧版摘要没有该键时仍可解码；新版 builder 总会写入。
    public let baselineReconciliation: [DiagnosticReconciliationFact]?
    /// 011w：回放覆盖、陈旧误判、规则冻结与输入/结果版本；旧摘要没有该键。
    public let replayValidation: DiagnosticReplayValidation?
    /// 011r-1：最新时点综合评分与六条动态基线的完整脱敏依据；旧版摘要没有该键。
    public let scoreReportSummary: DiagnosticScoreReportSummary?

    public static let defaultRedactionNotice = "仅含聚合计数、数值、版本与时间窗口；不含姓名、设备名、来源名、样本/事件/评分 ID、自由文本、逐条时间线或可定位的原始健康明细。"

    public init(
        schemaVersion: Int = 1,
        reportKind: String = "diagnosticSummary",
        generatedAt: Date,
        appVersion: String,
        containsFixtureData: Bool,
        scope: DiagnosticReplayHistoryScope,
        windowStart: Date,
        windowEnd: Date,
        coverage: DiagnosticCoverageSummary,
        latency: DiagnosticLatencySummary,
        energy: DiagnosticEnergySummary,
        baselines: [DiagnosticBaselineFact],
        judgments: DiagnosticJudgmentSummary,
        sync: DiagnosticSyncSummary,
        experiment: DiagnosticExperimentSummary,
        replay: DiagnosticReplaySummary,
        redactionNotice: String = DiagnosticSanitizedReport.defaultRedactionNotice,
        limitations: [String],
        baselineReconciliation: [DiagnosticReconciliationFact]? = nil,
        replayValidation: DiagnosticReplayValidation? = nil,
        scoreReportSummary: DiagnosticScoreReportSummary? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.reportKind = reportKind
        self.generatedAt = generatedAt
        self.appVersion = appVersion
        self.containsFixtureData = containsFixtureData
        self.scope = scope
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.coverage = coverage
        self.latency = latency
        self.energy = energy
        self.baselines = baselines
        self.judgments = judgments
        self.sync = sync
        self.experiment = experiment
        self.replay = replay
        self.redactionNotice = redactionNotice
        self.limitations = limitations
        self.baselineReconciliation = baselineReconciliation
        self.replayValidation = replayValidation
        self.scoreReportSummary = scoreReportSummary
    }
}

public enum DiagnosticSanitizedReportBuilder {
    public static func build(
        generatedAt: Date,
        appVersion: String,
        containsFixtureData: Bool,
        replay: DiagnosticReplayResult,
        baselineVersions: [BaselineVersion],
        coverage: DiagnosticCoverageSummary,
        latency: DiagnosticLatencySummary = .empty,
        energy: DiagnosticEnergySummary = .empty,
        sync: DiagnosticSyncSummary = DiagnosticSyncSummary(isComplete: false),
        experiment: DiagnosticExperimentLedger = DiagnosticExperimentLedger(),
        suppressionCounts: [String: Int] = [:],
        reconciliation: [BaselineReconciliationRow] = [],
        replayValidation: DiagnosticReplayValidation? = nil,
        scoreReport: DeviationScoreAssessment? = nil
    ) -> DiagnosticSanitizedReport {
        let scoreSummary = scoreReport.map(DiagnosticScoreReportSummary.init(report:))
        let hasScoreReport = scoreSummary != nil
        return DiagnosticSanitizedReport(
            generatedAt: generatedAt,
            appVersion: appVersion,
            containsFixtureData: containsFixtureData,
            scope: replay.scope,
            windowStart: replay.windowStart,
            windowEnd: replay.windowEnd,
            coverage: coverage,
            latency: latency,
            energy: energy,
            // 011r-1 新快照只导出六窗依据，不与旧 011r 三基线或 011o 对账混用。
            baselines: hasScoreReport ? [] : baselineVersions.map(DiagnosticBaselineFact.init(version:)),
            judgments: DiagnosticJudgmentSummary(replay: replay, suppressionCounts: suppressionCounts),
            sync: sync,
            experiment: DiagnosticExperimentSummary(ledger: experiment),
            replay: DiagnosticReplaySummary(replay: replay),
            limitations: replay.limitations,
            baselineReconciliation: hasScoreReport ? nil : reconciliation.map(DiagnosticReconciliationFact.init(row:)),
            replayValidation: replayValidation,
            scoreReportSummary: scoreSummary
        )
    }
}
