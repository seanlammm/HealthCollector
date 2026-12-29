import Foundation
import CryptoKit

/// 011i：诊断回放的范围。默认最近 90 天，用户可按需单独选择全部历史。
public enum DiagnosticReplayHistoryScope: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case recent90Days
    case allHistory

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .recent90Days: return "最近 90 天"
        case .allHistory: return "全部历史"
        }
    }

    /// 近 90 天沿用 011g 的滚动窗口：本地日起点减 89 天至 asOf。
    public func windowStart(now: Date, calendar: Calendar) -> Date? {
        guard self == .recent90Days else { return nil }
        let dayStart = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -89, to: dayStart)
    }
}

/// arrivalTimeAvailable == false 时，回放只能把采样时间当作到达时间并明确标记为模拟，
/// 不能悄悄声称当时真的已经知道这条数据。
public struct DiagnosticReplayObservation: Equatable, Sendable {
    public let observation: BaselineObservation
    public let arrivalTimeAvailable: Bool

    public init(observation: BaselineObservation, arrivalTimeAvailable: Bool = true) {
        self.observation = observation
        self.arrivalTimeAvailable = arrivalTimeAvailable
    }
}

public struct DiagnosticReplaySideEffects: Codable, Equatable, Sendable {
    public let notificationsScheduled: Int
    public let pendingItemsCreated: Int
    public let originalJudgmentsOverwritten: Int
    public let subjectiveRatingsCreated: Int

    public static let none = DiagnosticReplaySideEffects()

    public init(
        notificationsScheduled: Int = 0,
        pendingItemsCreated: Int = 0,
        originalJudgmentsOverwritten: Int = 0,
        subjectiveRatingsCreated: Int = 0
    ) {
        self.notificationsScheduled = notificationsScheduled
        self.pendingItemsCreated = pendingItemsCreated
        self.originalJudgmentsOverwritten = originalJudgmentsOverwritten
        self.subjectiveRatingsCreated = subjectiveRatingsCreated
    }

    public var isIsolated: Bool {
        notificationsScheduled == 0 && pendingItemsCreated == 0
            && originalJudgmentsOverwritten == 0 && subjectiveRatingsCreated == 0
    }
}

/// 一个回放时点的离线判断。它只是当时的诊断结果；修改阈值后的结果另存为实验，
/// 不覆盖原来的判定，也不产生通知或任务。
public struct DiagnosticReplayPoint: Codable, Equatable, Sendable {
    public let at: Date
    public let status: DeviationStatus
    public let band: BaselineBand?
    public let direction: BaselineDirection?
    public let isTriggerEligible: Bool
    public let confirmationBasis: DeviationConfirmationBasis?
    public let supportingMetrics: [BaselineMetric]
    public let abstentionReason: DeviationAbstentionReason?
    public let qualifyingHeartRateSampleIDs: [String]
    public let qualifyingBaselineVersionIDs: [String]
    public let latestHeartRateSampleID: String?
    public let latestHeartRateSampledAt: Date?
    public let confidence: BaselineConfidence?
    public let maturityPhase: BaselineMaturityPhase?
    public let maturitySource: BaselineMaturitySource?
    public let requiredSampleCount: Int?
    public let requiredSpanSeconds: TimeInterval?
    public let policyVersion: String
    public let baselinePolicyVersion: String
    /// 011s：等权联合判定的参与指标、样本与基线版本；旧报告无此字段时为 nil。
    public let jointDecision: DeviationJointDecision?
    /// 011w：这个回放点实际采用的急性样本有效期（秒）；旧报告为 nil。
    public let acuteFreshnessSeconds: TimeInterval?
    /// 011r-1：回放该时点按当时可见输入重算的完整综合评分快照；旧回放为 nil，
    /// 旧报告按自己的 policyVersion 原样阅读，不拿新规则覆盖。
    public let scoreReport: DeviationScoreAssessment?

    public init(
        at: Date,
        status: DeviationStatus,
        band: BaselineBand?,
        direction: BaselineDirection?,
        isTriggerEligible: Bool,
        confirmationBasis: DeviationConfirmationBasis?,
        supportingMetrics: [BaselineMetric],
        abstentionReason: DeviationAbstentionReason?,
        qualifyingHeartRateSampleIDs: [String],
        qualifyingBaselineVersionIDs: [String],
        latestHeartRateSampleID: String?,
        latestHeartRateSampledAt: Date?,
        confidence: BaselineConfidence?,
        maturityPhase: BaselineMaturityPhase?,
        maturitySource: BaselineMaturitySource?,
        requiredSampleCount: Int?,
        requiredSpanSeconds: TimeInterval?,
        policyVersion: String,
        baselinePolicyVersion: String,
        jointDecision: DeviationJointDecision? = nil,
        acuteFreshnessSeconds: TimeInterval? = nil,
        scoreReport: DeviationScoreAssessment? = nil
    ) {
        self.at = at
        self.status = status
        self.band = band
        self.direction = direction
        self.isTriggerEligible = isTriggerEligible
        self.confirmationBasis = confirmationBasis
        self.supportingMetrics = supportingMetrics
        self.abstentionReason = abstentionReason
        self.qualifyingHeartRateSampleIDs = qualifyingHeartRateSampleIDs
        self.qualifyingBaselineVersionIDs = qualifyingBaselineVersionIDs
        self.latestHeartRateSampleID = latestHeartRateSampleID
        self.latestHeartRateSampledAt = latestHeartRateSampledAt
        self.confidence = confidence
        self.maturityPhase = maturityPhase
        self.maturitySource = maturitySource
        self.requiredSampleCount = requiredSampleCount
        self.requiredSpanSeconds = requiredSpanSeconds
        self.policyVersion = policyVersion
        self.baselinePolicyVersion = baselinePolicyVersion
        self.jointDecision = jointDecision
        self.acuteFreshnessSeconds = acuteFreshnessSeconds
        self.scoreReport = scoreReport
    }

    public var latestEvidenceSampledAt: Date? {
        jointDecision?.latestEvidenceSampledAt ?? latestHeartRateSampledAt
    }

    public var decisionSampleIDs: [String] {
        jointDecision?.decisionSampleIDs ?? qualifyingHeartRateSampleIDs
    }

    public var decisionBaselineVersionIDs: [String] {
        jointDecision?.decisionBaselineVersionIDs ?? qualifyingBaselineVersionIDs
    }
}

public struct DiagnosticReplayResult: Codable, Equatable, Sendable {
    public let scope: DiagnosticReplayHistoryScope
    public let windowStart: Date
    public let windowEnd: Date
    public let points: [DiagnosticReplayPoint]
    public let episodeCount: Int
    public let statusCounts: [String: Int]
    public let triggerEligibleCount: Int
    public let imputedArrivalTimeCount: Int
    public let wasDownsampled: Bool
    public let sideEffects: DiagnosticReplaySideEffects
    public let deviationPolicyVersion: String
    public let baselinePolicyVersion: String
    public let isExperiment: Bool
    public let limitations: [String]
    /// 011w：回放输入快照的版本、固定输入清单、规则指纹与本次使用的有效期。
    /// 都是新增可选字段，旧报告仍可解码；新回放一律写入。
    public let inputVersion: String?
    public let inputManifest: DiagnosticReplayInputManifest?
    public let ruleFingerprint: String?
    public let acuteFreshnessSeconds: TimeInterval?

    public init(
        scope: DiagnosticReplayHistoryScope,
        windowStart: Date,
        windowEnd: Date,
        points: [DiagnosticReplayPoint],
        episodeCount: Int,
        statusCounts: [String: Int],
        triggerEligibleCount: Int,
        imputedArrivalTimeCount: Int,
        wasDownsampled: Bool,
        sideEffects: DiagnosticReplaySideEffects,
        deviationPolicyVersion: String,
        baselinePolicyVersion: String,
        isExperiment: Bool,
        limitations: [String],
        inputVersion: String? = nil,
        inputManifest: DiagnosticReplayInputManifest? = nil,
        ruleFingerprint: String? = nil,
        acuteFreshnessSeconds: TimeInterval? = nil
    ) {
        self.scope = scope
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.points = points
        self.episodeCount = episodeCount
        self.statusCounts = statusCounts
        self.triggerEligibleCount = triggerEligibleCount
        self.imputedArrivalTimeCount = imputedArrivalTimeCount
        self.wasDownsampled = wasDownsampled
        self.sideEffects = sideEffects
        self.deviationPolicyVersion = deviationPolicyVersion
        self.baselinePolicyVersion = baselinePolicyVersion
        self.isExperiment = isExperiment
        self.limitations = limitations
        self.inputVersion = inputVersion
        self.inputManifest = inputManifest
        self.ruleFingerprint = ruleFingerprint
        self.acuteFreshnessSeconds = acuteFreshnessSeconds
    }

    /// 011w：把回放结果的完整内容冻结成一个可比较的版本（不改动原判定）。
    public var resultVersion: String {
        let canonical = (try? HealthSyncJSON.encode(self)) ?? Data()
        return "replay-result-v1-" + String(HealthSyncJSON.sha256Hex(canonical).prefix(24))
    }

    public func count(for status: DeviationStatus) -> Int { statusCounts[status.rawValue] ?? 0 }
}

public struct DiagnosticReplayTimeSelection: Equatable, Sendable {
    public let times: [Date]
    public let candidateCount: Int
    public let wasDownsampled: Bool

    public init(times: [Date], candidateCount: Int, wasDownsampled: Bool) {
        self.times = times
        self.candidateCount = candidateCount
        self.wasDownsampled = wasDownsampled
    }
}

/// 可在诊断页试验的参数字段。初始值恰好复制 011d candidateV1；改动后产生新的
/// experiment policyVersion，原 candidate 判定保持不变。
public struct DiagnosticExperimentParameters: Codable, Equatable, Hashable, Sendable {
    public var immediateWindowSeconds: TimeInterval
    public var maximumConsecutiveGapSeconds: TimeInterval
    public var cautiousHeartRateOnlyMinimumSampleCount: Int
    public var cautiousHeartRateOnlyMinimumSpanSeconds: TimeInterval
    public var gradedHeartRateOnlyMinimumSampleCount: Int
    public var gradedHeartRateOnlyMinimumSpanSeconds: TimeInterval
    public var stableHeartRateOnlyMinimumSampleCount: Int
    public var stableHeartRateOnlyMinimumSpanSeconds: TimeInterval

    public static let candidateDefaults = DiagnosticExperimentParameters()

    public init(
        immediateWindowSeconds: TimeInterval = 14_400,
        maximumConsecutiveGapSeconds: TimeInterval = 300,
        cautiousHeartRateOnlyMinimumSampleCount: Int = 4,
        cautiousHeartRateOnlyMinimumSpanSeconds: TimeInterval = 600,
        gradedHeartRateOnlyMinimumSampleCount: Int = 3,
        gradedHeartRateOnlyMinimumSpanSeconds: TimeInterval = 300,
        stableHeartRateOnlyMinimumSampleCount: Int = 2,
        stableHeartRateOnlyMinimumSpanSeconds: TimeInterval = 60
    ) {
        self.immediateWindowSeconds = immediateWindowSeconds
        self.maximumConsecutiveGapSeconds = maximumConsecutiveGapSeconds
        self.cautiousHeartRateOnlyMinimumSampleCount = cautiousHeartRateOnlyMinimumSampleCount
        self.cautiousHeartRateOnlyMinimumSpanSeconds = cautiousHeartRateOnlyMinimumSpanSeconds
        self.gradedHeartRateOnlyMinimumSampleCount = gradedHeartRateOnlyMinimumSampleCount
        self.gradedHeartRateOnlyMinimumSpanSeconds = gradedHeartRateOnlyMinimumSpanSeconds
        self.stableHeartRateOnlyMinimumSampleCount = stableHeartRateOnlyMinimumSampleCount
        self.stableHeartRateOnlyMinimumSpanSeconds = stableHeartRateOnlyMinimumSpanSeconds
    }

    public init(policy: DeviationPolicy) {
        self.init(
            immediateWindowSeconds: policy.acuteFreshnessSeconds,
            maximumConsecutiveGapSeconds: policy.maximumConsecutiveGapSeconds,
            cautiousHeartRateOnlyMinimumSampleCount: policy.cautious.heartRateOnly.minimumSampleCount,
            cautiousHeartRateOnlyMinimumSpanSeconds: policy.cautious.heartRateOnly.minimumSpanSeconds,
            gradedHeartRateOnlyMinimumSampleCount: policy.graded.heartRateOnly.minimumSampleCount,
            gradedHeartRateOnlyMinimumSpanSeconds: policy.graded.heartRateOnly.minimumSpanSeconds,
            stableHeartRateOnlyMinimumSampleCount: policy.stable.heartRateOnly.minimumSampleCount,
            stableHeartRateOnlyMinimumSpanSeconds: policy.stable.heartRateOnly.minimumSpanSeconds
        )
    }

    public var isCandidateDefault: Bool { self == Self.candidateDefaults }

    private var policyFingerprint: String {
        let data = (try? HealthSyncJSON.encode(self)) ?? Data(String(describing: self).utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(12))
    }

    /// 只有改动过参数才产生实验版本；原候选版本号保持 011d-deviation-candidate-v1。
    public func effectivePolicy(base: DeviationPolicy = .candidateV1) -> DeviationPolicy {
        if isCandidateDefault || self == DiagnosticExperimentParameters(policy: base) { return base }
        var result = base
        result.policyVersion = "011d-deviation-experiment-\(policyFingerprint)"
        result.immediateWindowSeconds = immediateWindowSeconds
        result.acuteFreshnessSeconds = immediateWindowSeconds
        result.maximumConsecutiveGapSeconds = maximumConsecutiveGapSeconds
        result.cautious = DeviationPhaseRule(
            corroborated: base.cautious.corroborated,
            heartRateOnly: DeviationConfirmationRequirement(
                minimumSampleCount: cautiousHeartRateOnlyMinimumSampleCount,
                minimumSpanSeconds: cautiousHeartRateOnlyMinimumSpanSeconds
            )
        )
        result.graded = DeviationPhaseRule(
            corroborated: base.graded.corroborated,
            heartRateOnly: DeviationConfirmationRequirement(
                minimumSampleCount: gradedHeartRateOnlyMinimumSampleCount,
                minimumSpanSeconds: gradedHeartRateOnlyMinimumSpanSeconds
            )
        )
        result.stable = DeviationPhaseRule(
            corroborated: base.stable.corroborated,
            heartRateOnly: DeviationConfirmationRequirement(
                minimumSampleCount: stableHeartRateOnlyMinimumSampleCount,
                minimumSpanSeconds: stableHeartRateOnlyMinimumSpanSeconds
            )
        )
        return result
    }
}

public enum DiagnosticExperimentHistoryAction: String, Codable, Hashable, Sendable {
    case saved
    case restoredDefaults

    public var displayName: String {
        switch self {
        case .saved: return "保存实验参数"
        case .restoredDefaults: return "恢复候选默认值"
        }
    }
}

public struct DiagnosticExperimentHistoryEntry: Codable, Equatable, Sendable {
    public let revision: Int
    public let changedAt: Date
    public let action: DiagnosticExperimentHistoryAction
    public let parameters: DiagnosticExperimentParameters

    public init(revision: Int, changedAt: Date, action: DiagnosticExperimentHistoryAction, parameters: DiagnosticExperimentParameters) {
        self.revision = revision
        self.changedAt = changedAt
        self.action = action
        self.parameters = parameters
    }
}

public struct DiagnosticExperimentLedger: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var revision: Int
    public var updatedAt: Date
    public var parameters: DiagnosticExperimentParameters
    public var history: [DiagnosticExperimentHistoryEntry]

    public init(
        schemaVersion: Int = 1,
        revision: Int = 0,
        updatedAt: Date = Date(),
        parameters: DiagnosticExperimentParameters = .candidateDefaults,
        history: [DiagnosticExperimentHistoryEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.updatedAt = updatedAt
        self.parameters = parameters
        self.history = history
    }

    public var isExperiment: Bool { !parameters.isCandidateDefault }
}

public enum DiagnosticAuditLayer: String, Codable, CaseIterable, Hashable, Sendable {
    case rawFact
    case judgmentAtTime
    case userFeedback
    case offlineRecomputation

    public var displayName: String {
        switch self {
        case .rawFact: return "原始事实"
        case .judgmentAtTime: return "当时判断"
        case .userFeedback: return "用户反馈"
        case .offlineRecomputation: return "离线重算"
        }
    }
}

public enum DiagnosticAuditOperationSource: String, Codable, Hashable, Sendable {
    case automatic
    case manual
    case replay
    case experiment

    public var displayName: String {
        switch self {
        case .automatic: return "自动"
        case .manual: return "用户手动"
        case .replay: return "离线回放"
        case .experiment: return "实验参数"
        }
    }
}

/// 审计记录只描述层级与引用关系，不含自由文本或健康数值。用于确保事实、当时判断、
/// 用户反馈与离线重算不互相覆盖（组合层记录，不是自动写入的审计账本）。
public struct DiagnosticAuditRecord: Codable, Equatable, Sendable {
    public let recordID: String
    public let layer: DiagnosticAuditLayer
    public let eventID: String?
    public let segmentID: String?
    public let sampleReferences: [String]
    public let judgmentQuality: String?
    public let judgmentVersion: String?
    public let notificationPlanID: String?
    public let notificationPlannedAt: Date?
    public let notificationObservedAt: Date?
    public let suppressionReason: NotificationSuppressionReason?
    public let operationSource: DiagnosticAuditOperationSource?
    public let ratingContext: SubjectiveRatingContext?
    public let ratingAt: Date?
    public let factorKinds: [SubjectiveFactorKind]
    public let ratingChangeKind: SubjectiveRatingChangeKind?
    public let isExperiment: Bool
    public let syncState: String?
    public let recordedAt: Date

    public init(
        recordID: String,
        layer: DiagnosticAuditLayer,
        eventID: String? = nil,
        segmentID: String? = nil,
        sampleReferences: [String] = [],
        judgmentQuality: String? = nil,
        judgmentVersion: String? = nil,
        notificationPlanID: String? = nil,
        notificationPlannedAt: Date? = nil,
        notificationObservedAt: Date? = nil,
        suppressionReason: NotificationSuppressionReason? = nil,
        operationSource: DiagnosticAuditOperationSource? = nil,
        ratingContext: SubjectiveRatingContext? = nil,
        ratingAt: Date? = nil,
        factorKinds: [SubjectiveFactorKind] = [],
        ratingChangeKind: SubjectiveRatingChangeKind? = nil,
        isExperiment: Bool = false,
        syncState: String? = nil,
        recordedAt: Date = Date()
    ) {
        self.recordID = recordID
        self.layer = layer
        self.eventID = eventID
        self.segmentID = segmentID
        self.sampleReferences = sampleReferences
        self.judgmentQuality = judgmentQuality
        self.judgmentVersion = judgmentVersion
        self.notificationPlanID = notificationPlanID
        self.notificationPlannedAt = notificationPlannedAt
        self.notificationObservedAt = notificationObservedAt
        self.suppressionReason = suppressionReason
        self.operationSource = operationSource
        self.ratingContext = ratingContext
        self.ratingAt = ratingAt
        self.factorKinds = factorKinds
        self.ratingChangeKind = ratingChangeKind
        self.isExperiment = isExperiment
        self.syncState = syncState
        self.recordedAt = recordedAt
    }
}
