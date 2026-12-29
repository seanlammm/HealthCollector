import Foundation

/// 011r-2 回放报告只含聚合计数与统计，不含观测 ID、数值、具体时刻或自由文本。
public struct ShortTermReplayReport: Codable, Equatable, Sendable {
    public let reportVersion: String
    public let inputSchemaVersion: Int
    public let rulesVersion: String
    public let timeZoneIdentifier: String
    public let accounting: ShortTermReplayAccounting
    /// 仅显式 arrivalAt 合格的行；这是主分母。
    public let primary: ShortTermReplayAggregate
    /// 只含合法但缺 arrivalAt 的行，假设 arrivalAt=sampledAt 单独重放；不得与主结果混算。
    public let simulatedMissingArrival: ShortTermReplayAggregate
}

public struct ShortTermReplayAccounting: Codable, Equatable, Sendable {
    public let inputRowCount: Int
    /// 显式 arrivalAt >= sampledAt 且 sampleEndedAt >= sampledAt 的 accepted 行。
    public let primaryEligibleRowCount: Int
    /// 其余字段合法、仅缺 arrivalAt 的 accepted 行；属于独立模拟档。
    public let missingArrivalRowCount: Int
    public let rejectedRowCount: Int
    public let arrivalBeforeSampleRowCount: Int
    public let endedBeforeSampledRowCount: Int
    /// 结构不合法、未知 metric/quality、坏单位、非有限值等；不输出细节。
    public let invalidRowCount: Int
}

public enum ShortTermReplayEvaluationMode: String, Codable, Sendable {
    case primaryObservedArrival
    case simulatedMissingArrival
}

public struct ShortTermReplayAggregate: Codable, Equatable, Sendable {
    public let mode: ShortTermReplayEvaluationMode
    public let isSimulated: Bool
    public let rowCount: Int
    public let activeExclusionCount: Int
    public let metrics: [ShortTermReplayMetricSummary]
    public let composite: ShortTermReplayCompositeSummary
    public let upside: [ShortTermReplayUpsideSummary]
    public let candidates: [ShortTermReplayCandidateSummary]
}

public struct ShortTermReplayMetricSummary: Codable, Equatable, Sendable {
    public let metric: ShortTermReplayMetric
    public let preferredWindowMinutes: Int
    /// 该指标锚点改变且新锚点仍新鲜的时刻数；三窗共用这个分母。
    public let judgmentPointCount: Int
    public let windows: [ShortTermReplayWindowSummary]
}

public enum ShortTermReplayUnavailableReason: String, Codable, CaseIterable, Sendable {
    /// primary/recent 均没有可用基线（含缺周期、MAD 零等）。
    case baselineUnavailable
    /// 基线可用，但窗口未达到独立参考门槛。
    case insufficientReference
}

public struct ShortTermReplayReasonCount: Codable, Equatable, Sendable {
    public let reason: ShortTermReplayUnavailableReason
    public let count: Int
    public let rate: Double?
}

/// 有效格/独立读数按 0、1、2、3+ 归档；HR 为本地自然日 5 分钟格，SDNN 为独立读数。
public struct ShortTermReplayCountDistribution: Codable, Equatable, Sendable {
    public let zero: Int
    public let one: Int
    public let two: Int
    public let threeOrMore: Int
    public let total: Int
}

public struct ShortTermReplayWindowSummary: Codable, Equatable, Sendable {
    public let windowMinutes: Int
    public let isPreferred: Bool
    public let judgmentPointCount: Int
    /// 达到窗口参考门槛（HR >=3 个独立 5 分钟格；SDNN >=1 条独立历史读数）的次数。
    public let thresholdMetCount: Int
    public let thresholdMetRate: Double?
    /// 基线可用且达到参考门槛，能够算出短期分数的次数。
    public let shortTermScoredCount: Int
    /// 达到门槛且短期原始分为恰好 0（有效零分，非缺样）的次数。
    public let validZeroShortScoreCount: Int
    /// 每个缺失判定只归一个原因；与 shortTermScoredCount 互斥且合计为总判定点。
    public let missingReasons: [ShortTermReplayReasonCount]
    public let referenceCountDistribution: ShortTermReplayCountDistribution
    /// SDNN 恰有一条独立历史参照的次数（仍达到门槛并参与分数）。
    public let singleReferenceCount: Int
}

public struct ShortTermReplayScoreDistribution: Codable, Equatable, Sendable {
    public let below60: Int
    public let from60ToUnder80: Int
    public let atLeast80: Int
    public let total: Int
}

public struct ShortTermReplayCompositeSummary: Codable, Equatable, Sendable {
    /// HR 或 SDNN 新判定时刻的并集去重数；综合不另按单指标分母加权。
    public let judgmentPointCount: Int
    public let scoredCount: Int
    public let scoredRate: Double?
    public let r1ScoredCount: Int
    public let r1ScoredRate: Double?
    public let r1ScoreDistribution: ShortTermReplayScoreDistribution
}

public struct ShortTermReplayUpsideSummary: Codable, Equatable, Sendable {
    public let upsidePoints: Int
    /// HR 与 SDNN 各自的新判定点（只计基础分可得者），跨两指标求和。
    public let singleMetricScoredCount: Int
    public let singleMetricCappedCount: Int
    public let singleMetricRawScoreOver100Count: Int
    public let singleMetricCapRate: Double?
    public let compositeScoredCount: Int
    public let compositeScoreDistribution: ShortTermReplayScoreDistribution
    /// 同一时刻综合基础分低于 60、加上短期增量后达到 60 的点数。
    public let threshold60CrossingCount: Int
    /// 同一时刻综合基础分低于 80、加上短期增量后达到 80 的点数。
    public let threshold80CrossingCount: Int
}

public enum ShortTermReplayCandidateVariant: String, Codable, CaseIterable, Sendable {
    case u5, u10, u15, r1
}

/// 综合分数序列的阈值候选。它们是离线规则观察信号，不是通知送达或真实事件引擎。
public struct ShortTermReplayCandidateSummary: Codable, Equatable, Sendable {
    public let variant: ShortTermReplayCandidateVariant
    /// 连续明显段新起且该时刻整体基础分 <80。只对 U 变体统计。
    public let shortTermCrossingCount: Int
    /// 连续明显段新起且该时刻整体基础分 >=80。只对 U 变体统计。
    public let sustainedBaseCount: Int
    /// r1 原有明显段新起候选。只对 r1 统计。
    public let existingR1Count: Int
    /// 连续明显段后紧接着首个综合分 <60 的次数；不等于恢复判定/送达。
    public let recoverySignalCount: Int
    /// 新起候选与恢复信号之和；每段只在首点计一次新起，不逐点重复。
    public let totalCount: Int
}
