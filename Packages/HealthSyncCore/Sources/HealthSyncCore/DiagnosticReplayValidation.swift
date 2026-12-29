import Foundation

/// 011w：一次回放实际冻结的输入清单（不含任何样本标识或健康明细）。
public struct DiagnosticReplayInputManifest: Codable, Equatable, Sendable {
    public let observationCount: Int
    public let metricCounts: [String: Int]
    public let recordedArrivalTimeCount: Int
    public let simulatedArrivalTimeCount: Int
    public let acceptedQualityCount: Int
    public let rejectedQualityCount: Int
    public let ignoredFutureSampledCount: Int
    public let wakeAnchorCount: Int
    public let candidateEvaluationTimeCount: Int
    public let evaluatedTimeCount: Int
    public let wasDownsampled: Bool
    public let baselineHistoryObservationCount: Int
    /// 011r-1：参与回放规则指纹的确认排除区间条数；旧报告缺失时保留 nil。
    public let confirmedExclusionCount: Int?

    public init(
        observationCount: Int,
        metricCounts: [String: Int],
        recordedArrivalTimeCount: Int,
        simulatedArrivalTimeCount: Int,
        acceptedQualityCount: Int,
        rejectedQualityCount: Int,
        ignoredFutureSampledCount: Int,
        wakeAnchorCount: Int,
        candidateEvaluationTimeCount: Int,
        evaluatedTimeCount: Int,
        wasDownsampled: Bool,
        baselineHistoryObservationCount: Int,
        confirmedExclusionCount: Int? = nil
    ) {
        self.observationCount = observationCount
        self.metricCounts = metricCounts
        self.recordedArrivalTimeCount = recordedArrivalTimeCount
        self.simulatedArrivalTimeCount = simulatedArrivalTimeCount
        self.acceptedQualityCount = acceptedQualityCount
        self.rejectedQualityCount = rejectedQualityCount
        self.ignoredFutureSampledCount = ignoredFutureSampledCount
        self.wakeAnchorCount = wakeAnchorCount
        self.candidateEvaluationTimeCount = candidateEvaluationTimeCount
        self.evaluatedTimeCount = evaluatedTimeCount
        self.wasDownsampled = wasDownsampled
        self.baselineHistoryObservationCount = baselineHistoryObservationCount
        self.confirmedExclusionCount = confirmedExclusionCount
    }
}

/// 011w：从回放结果计算的覆盖、陈旧误判与规则冻结报告。
/// 只有存在分母时才给比例；分母为 0 时为 nil，调用方必须显示“不判定”。
public struct DiagnosticReplayValidation: Codable, Equatable, Sendable {
    public let inputVersion: String?
    public let resultVersion: String
    public let ruleFingerprint: String?
    public let deviationPolicyVersion: String
    public let baselinePolicyVersion: String
    public let evaluatedPointCount: Int
    public let judgedPointCount: Int
    public let pointCoverage: Double?
    public let evaluatedMinuteCount: Int
    public let judgedMinuteCount: Int
    public let minuteCoverage: Double?
    public let freshnessWindowSeconds: TimeInterval?
    public let judgedPointWithEvidenceCount: Int
    public let staleJudgedPointCount: Int
    public let staleJudgedRate: Double?
    public let boundaryJudgedPointCount: Int
    public let maximumJudgedEvidenceAgeSeconds: TimeInterval?
    public let policyMismatchPointCount: Int
    public let freshnessMismatchPointCount: Int
    public let isRuleFrozen: Bool
    public let input: DiagnosticReplayInputManifest?

    public static let definitions: [String] = [
        "事件覆盖：非弃权回放点数 ÷ 已评估回放点数；分母为 0 不判定。",
        "分钟覆盖：至少有一个非弃权回放点的分钟数 ÷ 有回放点的分钟数；分母为 0 不判定。",
        "陈旧误判：非弃权回放点中，最新证据的采样时间距评估时点超过有效期的点数 ÷ 有证据的非弃权回放点数；恰好到期仍有效并单列，分母为 0 不判定。",
        "规则冻结：有回放点，且每个点的偏离/基线规则版本和有效期都与回放结果记录一致。"
    ]

    public init(replay: DiagnosticReplayResult, calendar: Calendar = .current) {
        let points = replay.points
        let judged = points.filter { $0.status != .abstained }
        let evaluatedMinutes = Set(points.map { Self.minuteStart(for: $0.at, calendar: calendar) })
        let judgedMinutes = Set(judged.map { Self.minuteStart(for: $0.at, calendar: calendar) })
        let thresholds = points.compactMap(\.acuteFreshnessSeconds)
        let uniqueThresholds = Set(thresholds)
        let freshnessWindow = replay.acuteFreshnessSeconds ?? (uniqueThresholds.count == 1 ? thresholds.first : nil)
        var judgedWithEvidence = 0
        var staleJudged = 0
        var boundaryJudged = 0
        var maximumAge: TimeInterval?
        for point in judged {
            guard let sampledAt = point.latestEvidenceSampledAt else { continue }
            judgedWithEvidence += 1
            let age = point.at.timeIntervalSince(sampledAt)
            maximumAge = max(maximumAge ?? age, age)
            guard let freshnessWindow else { continue }
            if age > freshnessWindow { staleJudged += 1 }
            else if age == freshnessWindow { boundaryJudged += 1 }
        }
        let policyMismatch = points.filter {
            $0.policyVersion != replay.deviationPolicyVersion
                || $0.baselinePolicyVersion != replay.baselinePolicyVersion
        }.count
        let freshnessMismatch = replay.acuteFreshnessSeconds.map { expected in
            points.filter { $0.acuteFreshnessSeconds != expected }.count
        } ?? 0
        self.inputVersion = replay.inputVersion
        self.resultVersion = replay.resultVersion
        self.ruleFingerprint = replay.ruleFingerprint
        self.deviationPolicyVersion = replay.deviationPolicyVersion
        self.baselinePolicyVersion = replay.baselinePolicyVersion
        self.evaluatedPointCount = points.count
        self.judgedPointCount = judged.count
        self.pointCoverage = points.isEmpty ? nil : Double(judged.count) / Double(points.count)
        self.evaluatedMinuteCount = evaluatedMinutes.count
        self.judgedMinuteCount = judgedMinutes.count
        self.minuteCoverage = evaluatedMinutes.isEmpty ? nil : Double(judgedMinutes.count) / Double(evaluatedMinutes.count)
        self.freshnessWindowSeconds = freshnessWindow
        self.judgedPointWithEvidenceCount = judgedWithEvidence
        self.staleJudgedPointCount = staleJudged
        self.staleJudgedRate = (freshnessWindow != nil && judgedWithEvidence > 0)
            ? Double(staleJudged) / Double(judgedWithEvidence) : nil
        self.boundaryJudgedPointCount = boundaryJudged
        self.maximumJudgedEvidenceAgeSeconds = maximumAge
        self.policyMismatchPointCount = policyMismatch
        self.freshnessMismatchPointCount = freshnessMismatch
        self.isRuleFrozen = !points.isEmpty && policyMismatch == 0
            && freshnessMismatch == 0 && replay.acuteFreshnessSeconds != nil
        self.input = replay.inputManifest
    }

    /// 被保留为候选点的回放时点数 ÷ 回放前候选时点数；显式传入的时点也按同一清单计算。
    public var timePointCoverage: Double? {
        guard let candidate = input?.candidateEvaluationTimeCount, candidate > 0 else { return nil }
        return Double(evaluatedPointCount) / Double(candidate)
    }

    private static func minuteStart(for date: Date, calendar: Calendar) -> Date {
        if let interval = calendar.dateInterval(of: .minute, for: date) { return interval.start }
        return Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 60) * 60)
    }
}
