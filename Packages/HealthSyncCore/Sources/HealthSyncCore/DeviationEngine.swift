import Foundation

/// 011r-1：从读数到三档状态的入口。
/// 六条动态基线、5 分钟格中位数、Z 分数与 7/30/90 天 + 心率/HRV 两层权重全部由
/// `DeviationScoreEngine` 在同一次评估内从原始观测重算；旧的 30 天主参考/百分位/等权
/// 联合语义已停用，`DeviationAssessment` 的旧字段仅用于 UI 与旧快照解码兼容。
public enum DeviationDetector {
    /// 011r-1：本轮只看心率与 SDNN。RMSSD 不参与，也不与 SDNN 混算或重复计权。
    public static let acuteJudgmentMetrics: [BaselineMetric] = [.heartRate, .hrvSDNN]
    /// 每日回顾仍保留原三项摘要（心率、SDNN、RMSSD）；这只是展示摘要，不参与评分或触发。
    public static let dailyReviewSummaryMetrics: [BaselineMetric] = [.heartRate, .hrvSDNN, .hrvRMSSD]

    /// 兼容旧调用签名：`evaluation` 与 `confirmedWakeAnchor` 不再参与 011r-1 的评分；
    /// 新评分只读原始观测、asOf、日历与已确认排除区间。
    public static func assess(
        evaluation: BaselineEvaluation,
        observations: [BaselineObservation],
        asOf: Date,
        calendar: Calendar,
        confirmedWakeAnchor: BaselineWakeAnchor? = nil,
        policy: DeviationPolicy = .candidateV1,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        scorePolicy: DeviationScorePolicy = .current
    ) -> DeviationAssessment {
        let report = DeviationScoreEngine.assess(
            observations: observations,
            asOf: asOf,
            calendar: calendar,
            confirmedExclusions: confirmedExclusions,
            policy: scorePolicy
        )
        return assessment(from: report, evaluationAsOf: evaluation.asOf)
    }

    public static func assess(
        observations: [BaselineObservation],
        asOf: Date,
        calendar: Calendar,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        scorePolicy: DeviationScorePolicy = .current
    ) -> DeviationAssessment {
        let report = DeviationScoreEngine.assess(
            observations: observations,
            asOf: asOf,
            calendar: calendar,
            confirmedExclusions: confirmedExclusions,
            policy: scorePolicy
        )
        return assessment(from: report, evaluationAsOf: asOf)
    }

    /// 把 011r-1 的评分报告映射为旧的 DeviationAssessment 字段（兼容 UI、事件跟踪与旧快照）。
    public static func assessment(
        from report: DeviationScoreAssessment,
        evaluationAsOf: Date
    ) -> DeviationAssessment {
        let metricResults = [BaselineMetric.heartRate, .hrvSDNN].compactMap { metric in
            report.metricResult(for: metric).map { acuteMetricResult(from: $0, report: report) }
        }
        let available = report.availableMetrics
        let leading = dominantDirection(report)
        let band = report.band.map { legacyBand($0, direction: leading) }
        let status = report.band?.status ?? .abstained
        let abstention: DeviationAbstentionReason? = report.isAvailable ? nil : {
            switch report.unavailableReason {
            case .staleReading?: return .staleReading
            case .missingReading?: return .missingReading
            case .insufficientBaseline?: return .insufficientScoreBaseline
            case nil: return .insufficientScoreBaseline
            }
        }()
        let basis: DeviationConfirmationBasis? = report.isAvailable ? confirmationBasis(for: available) : nil
        let latestEvidence = report.metricResults.compactMap { $0.isFresh ? $0.latestSampledAt : nil }.max()
        let joint: DeviationJointDecision? = report.isAvailable
            ? DeviationJointDecision(
                participatingMetrics: available,
                decisionSampleIDs: report.participantSampleIDs,
                decisionBaselineVersionIDs: report.participantWindowIDs,
                latestEvidenceSampledAt: latestEvidence,
                conflictingMetrics: report.direction == .mixed ? available : []
            )
            : nil
        return DeviationAssessment(
            asOf: report.asOf,
            evaluationAsOf: evaluationAsOf,
            policyVersion: report.policyVersion,
            status: status,
            band: band,
            confidence: nil,
            maturityPhase: nil,
            maturitySource: nil,
            baselineVersionID: report.participantWindowIDs.first,
            selectedContext: nil,
            acuteMetricResults: metricResults,
            qualifyingHeartRateSampleIDs: report.metricResult(for: .heartRate)?.isFresh == true ? report.participantSampleIDs : [],
            qualifyingBaselineVersionIDs: report.participantWindowIDs,
            qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: nil,
            latestHeartRateSampledAt: report.metricResult(for: .heartRate)?.latestSampledAt,
            requiredSampleCount: nil,
            requiredSpanSeconds: nil,
            confirmationBasis: basis,
            supportingMetrics: available,
            isTriggerEligible: report.band == .obvious,
            abstentionReason: abstention,
            hasReducedConfidence: false,
            jointDecision: joint,
            acuteFreshnessSeconds: report.policy.freshnessSeconds,
            scoreReport: report
        )
    }

    private static func confirmationBasis(for metrics: [BaselineMetric]) -> DeviationConfirmationBasis {
        let hasHeartRate = metrics.contains(.heartRate)
        let hasHRV = metrics.contains(.hrvSDNN)
        if hasHeartRate && hasHRV { return .joint }
        return hasHeartRate ? .heartRateOnly : .hrvOnly
    }

    /// 方向不参与分数，但在必须选一个旧 BaselineBand 方向时，用贡献最大的指标方向。
    static func dominantDirection(_ report: DeviationScoreAssessment) -> BaselineDirection {
        if let direction = report.direction?.baselineDirection, direction != .within {
            return direction
        }
        if report.direction == .mixed {
            let lead = report.metricResults.max { ($0.contribution ?? 0) < ($1.contribution ?? 0) }
            if let direction = lead?.direction?.baselineDirection, direction != .within {
                return direction
            }
        }
        return .within
    }

    static func legacyBand(_ band: DeviationScoreBand, direction: BaselineDirection) -> BaselineBand {
        switch band {
        case .similar: return .similar
        case .mild: return direction == .lower ? .mildLower : .mildHigher
        case .obvious: return direction == .lower ? .obviousLower : .obviousHigher
        }
    }

    private static func acuteMetricResult(
        from result: DeviationScoreMetricResult,
        report: DeviationScoreAssessment
    ) -> DeviationAcuteMetricResult {
        let leading = dominantDirection(report)
        let views: [DeviationLookbackView] = result.periods.map { period in
            let band: BaselineBand? = period.band.map {
                legacyBand($0, direction: period.direction?.baselineDirection ?? leading)
            }
            return DeviationLookbackView(
                lookback: period.lookback,
                band: band,
                maturityPhase: nil,
                maturitySource: nil,
                baselineVersionID: period.selectedWindow?.resultID,
                context: nil,
                confidence: nil,
                fallbackReasons: [],
                abstentionReason: band == nil ? .insufficientBaseline : nil
            )
        }
        let issue: String?
        if result.isFresh {
            issue = nil
        } else if result.latestSampledAt != nil {
            issue = "读数已过期（超过 4 小时）"
        } else {
            issue = "无合格样本"
        }
        return DeviationAcuteMetricResult(
            metric: result.metric,
            freshSampleCount: result.freshSampleCount,
            latestSampleID: result.latestSampleID,
            latestValue: result.latestValue,
            latestSampledAt: result.latestSampledAt,
            lookbackViews: views,
            freshnessIssue: issue,
            auxiliaryView: views.first { $0.lookback == .recent }
        )
    }

    public static func sampleComesBefore(_ left: BaselineObservation, _ right: BaselineObservation) -> Bool {
        if left.sampledAt != right.sampledAt { return left.sampledAt < right.sampledAt }
        if left.arrivalAt != right.arrivalAt { return left.arrivalAt < right.arrivalAt }
        if left.id != right.id { return left.id < right.id }
        if left.value != right.value { return left.value < right.value }
        return left.unit < right.unit
    }
}
