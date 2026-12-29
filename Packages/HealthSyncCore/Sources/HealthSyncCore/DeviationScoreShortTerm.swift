import Foundation

/// 011r-5：011r-2 的短期变化规则正式接入评分。它只给单指标加分，不在综合分重复加。
public enum DeviationScoreShortTermUnavailableReason: String, Codable, Hashable, Sendable {
    case baselineUnavailable
    case insufficientReference
    case nonFinite

    public var displayName: String {
        switch self {
        case .baselineUnavailable: return "基线参照不可用"
        case .insufficientReference: return "短期参照样本不足"
        case .nonFinite: return "参照统计不可计算"
        }
    }
}

/// 一条指标的近期变化（相对短期参照）与相对长期基线的实际加分。
/// shortTermScore == 0 是有效的零分；nil 才表示短期变化未参与。
public struct DeviationScoreShortTermEvaluation: Codable, Equatable, Sendable {
    public let anchorSampleID: String?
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
}

enum DeviationScoreShortTermCalculator {
    private struct HeartRateCellKey: Hashable {
        let dayStart: Date
        let index: Int
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return (sorted[middle - 1] + sorted[middle]) / 2
    }

    /// 主基线优先：先取 30 天的整组 B/MAD，不可用则整组回退 7 天，不跨组拼接。
    private static func baseline(policy: DeviationScorePolicy, periods: [DeviationScorePeriod]) -> (BaselineLookback, DeviationScoreWindow)? {
        for lookback in [BaselineLookback.primary, .recent] {
            guard let window = periods.first(where: { $0.lookback == lookback })?.selectedWindow,
                  let median = window.median, median.isFinite,
                  let mad = window.mad, mad.isFinite, mad > 0 else { continue }
            return (lookback, window)
        }
        return nil
    }

    static func evaluate(metric: BaselineMetric, latest: BaselineObservation, periods: [DeviationScorePeriod], accepted: [BaselineObservation], calendar: Calendar, activeExclusions: [BaselineExcludedInterval], policy: DeviationScorePolicy) -> DeviationScoreShortTermEvaluation {
        let rule = policy.shortTermRule ?? DeviationScorePolicy.ShortTermRule()
        let windowMinutes = metric == .heartRate ? rule.heartRateWindowMinutes : rule.hrvWindowMinutes
        let required = metric == .heartRate ? rule.minimumHeartRateCells : rule.minimumHRVSamples
        let anchor = latest.sampledAt
        let lower = anchor.addingTimeInterval(-Double(windowMinutes) * 60)
        let inWindow = accepted.filter { observation in
            guard observation.metric == metric, observation.sampledAt >= lower, observation.sampledAt < anchor else { return false }
            return !activeExclusions.contains { $0.contains(observation.sampledAt) }
        }

        let reference: Double?
        let count: Int
        if metric == .heartRate {
            var cells: [HeartRateCellKey: [Double]] = [:]
            let cellSeconds = policy.cellMinutes * 60
            for observation in inWindow {
                let dayStart = calendar.startOfDay(for: observation.sampledAt)
                let index = Int(floor(max(0, observation.sampledAt.timeIntervalSince(dayStart)) / Double(max(1, cellSeconds))))
                // 真实日界与格序号共同构成键，跨日、DST 不合并格。
                let key = HeartRateCellKey(dayStart: dayStart, index: index)
                cells[key, default: []].append(observation.value)
            }
            let cellMedians = cells.values.compactMap { median($0) }
            reference = median(cellMedians)
            count = cellMedians.count
        } else {
            reference = median(inWindow.map(\.value))
            count = inWindow.count
        }
        let thresholdMet = reference != nil && count >= required
        let baselinePair = baseline(policy: policy, periods: periods)
        let delta = reference.map { latest.value - $0 }
        let direction: DeviationScoreDirection? = delta.map { $0 > 0 ? .higher : ($0 < 0 ? .lower : .centered) }
        var unavailable: DeviationScoreShortTermUnavailableReason?
        if !thresholdMet { unavailable = .insufficientReference }
        else if baselinePair == nil { unavailable = .baselineUnavailable }

        if unavailable == nil, let delta, let reference, let pair = baselinePair,
           let baselineMedian = pair.1.median, let baselineMAD = pair.1.mad {
            let baselineDelta = latest.value - baselineMedian
            let directional: Double
            if delta != 0, baselineDelta != 0, delta.sign == baselineDelta.sign {
                directional = min(abs(delta), abs(baselineDelta))
            } else {
                directional = 0
            }
            let denominator = 1.4826 * baselineMAD
            let z = directional / denominator
            guard z.isFinite else {
                return DeviationScoreShortTermEvaluation(anchorSampleID: latest.id, anchorSampledAt: anchor, referenceWindowMinutes: windowMinutes, referenceValue: reference, referenceCount: count, requiredReferenceCount: required, baselineLookback: pair.0, baselineMedian: baselineMedian, baselineMAD: baselineMAD, thresholdMet: thresholdMet, delta: delta, direction: direction, directionalDistance: directional, zScore: z, shortTermScore: nil, rawGain: nil, appliedGain: nil, wasCapped: false, unavailableReason: .nonFinite)
            }
            let squared = z * z
            let shortScore = squared.isFinite ? 100 * squared / (1 + squared) : 100
            let baseScore = weightedBase(periods: periods, policy: policy)
            let rawGain = rule.maximumBonusPoints * shortScore / 100
            let rawTotal = (baseScore ?? 0) + rawGain
            let final = min(100, rawTotal)
            let applied = baseScore.map { final - $0 }
            return DeviationScoreShortTermEvaluation(anchorSampleID: latest.id, anchorSampledAt: anchor, referenceWindowMinutes: windowMinutes, referenceValue: reference, referenceCount: count, requiredReferenceCount: required, baselineLookback: pair.0, baselineMedian: baselineMedian, baselineMAD: baselineMAD, thresholdMet: thresholdMet, delta: delta, direction: direction, directionalDistance: directional, zScore: z, shortTermScore: shortScore, rawGain: rawGain, appliedGain: applied, wasCapped: rawTotal > 100 + 1e-9 && baseScore != nil, unavailableReason: baseScore == nil ? .baselineUnavailable : nil)
        }

        return DeviationScoreShortTermEvaluation(anchorSampleID: latest.id, anchorSampledAt: anchor, referenceWindowMinutes: windowMinutes, referenceValue: reference, referenceCount: count, requiredReferenceCount: required, baselineLookback: baselinePair?.0, baselineMedian: baselinePair?.1.median, baselineMAD: baselinePair?.1.mad, thresholdMet: thresholdMet, delta: delta, direction: direction, directionalDistance: nil, zScore: nil, shortTermScore: nil, rawGain: nil, appliedGain: nil, wasCapped: false, unavailableReason: unavailable)
    }

    static func weightedBase(periods: [DeviationScorePeriod], policy: DeviationScorePolicy) -> Double? {
        let pairs = periods.compactMap { period -> (Double, Double)? in
            guard policy.effectiveScoringLookbacks.contains(period.lookback), let score = period.score else { return nil }
            return (score, period.weight)
        }
        let weight = pairs.reduce(0) { $0 + $1.1 }
        guard weight > 0 else { return nil }
        return pairs.reduce(0) { $0 + $1.0 * $1.1 } / weight
    }
}
