import Foundation

/// 011e 通知与卡片契约的候选参数。所有时间阈值都以事件起点或明确的动作时间为锚；
/// 数字仍是待真实分发、跨设备与长测验证的候选值，不是医学或隐私结论。
public struct NotificationCardPolicy: Codable, Equatable, Sendable {
    public var policyVersion: String
    /// 距事件起点不超过该值且数据仍有效，才可询问当前感受；否则按发生时间回顾。
    public var currentQuestionWindowSeconds: TimeInterval
    /// 距事件起点不超过该值（含边界）仍可提醒；超过后不再推送，只留历史待补记。
    public var pushStopAfterEventSeconds: TimeInterval
    /// 超过该值自动归档；归档仍允许用户补记。
    public var archiveAfterEventSeconds: TimeInterval
    /// 未完成的同一事件每 30 分钟催一次；稍后也按 30 分钟。
    public var unfilledRetryIntervalSeconds: TimeInterval
    /// 已评分后，新鲜证据确认仍偏离，再过 15 分钟问一次变化。
    public var followUpDelaySeconds: TimeInterval
    /// 不同偏离事件/提醒之间的最短间隔。
    public var minimumDifferentDeviationSpacingSeconds: TimeInterval
    /// 定时自评与刚完成的评分至少间隔 30 分钟。
    public var scheduledReminderMinGapAfterRatingSeconds: TimeInterval

    public init(
        policyVersion: String = "011e-notification-candidate-v1",
        currentQuestionWindowSeconds: TimeInterval = 900,
        pushStopAfterEventSeconds: TimeInterval = 3600,
        archiveAfterEventSeconds: TimeInterval = 86_400,
        unfilledRetryIntervalSeconds: TimeInterval = 1800,
        followUpDelaySeconds: TimeInterval = 900,
        minimumDifferentDeviationSpacingSeconds: TimeInterval = 900,
        scheduledReminderMinGapAfterRatingSeconds: TimeInterval = 1800
    ) {
        self.policyVersion = policyVersion
        self.currentQuestionWindowSeconds = currentQuestionWindowSeconds
        self.pushStopAfterEventSeconds = pushStopAfterEventSeconds
        self.archiveAfterEventSeconds = archiveAfterEventSeconds
        self.unfilledRetryIntervalSeconds = unfilledRetryIntervalSeconds
        self.followUpDelaySeconds = followUpDelaySeconds
        self.minimumDifferentDeviationSpacingSeconds = minimumDifferentDeviationSpacingSeconds
        self.scheduledReminderMinGapAfterRatingSeconds = scheduledReminderMinGapAfterRatingSeconds
    }

    public static let candidateV1 = NotificationCardPolicy()
}

/// 一条通知为什么出现。定时自评与偏离触发共用中性问题，但来源分开审计。
public enum NotificationTrigger: String, Codable, Hashable, Sendable {
    case deviationInitial
    case deviationRetry
    case changeFollowUp
    case scheduledSelfRating

    public var displayName: String {
        switch self {
        case .deviationInitial: return "偏离首次询问"
        case .deviationRetry: return "未填写追溯催促"
        case .changeFollowUp: return "评分后变化追问"
        case .scheduledSelfRating: return "定时自评"
        }
    }

    public var promptText: String {
        switch self {
        case .changeFollowUp:
            return "好了一些／差不多／更严重了／重新评分"
        case .deviationInitial, .deviationRetry, .scheduledSelfRating:
            return "现在感觉怎么样？"
        }
    }

    /// 只有定时自评才可计为独立随机样本；偏离评分不能冒充定时样本。
    public var countsAsIndependentScheduledSample: Bool {
        self == .scheduledSelfRating
    }
}

public enum NotificationQuestionTiming: String, Codable, Hashable, Sendable {
    case current
    case retrospective
    case changeFollowUp

    public var displayName: String {
        switch self {
        case .current: return "当前感受"
        case .retrospective: return "按发生时间回顾"
        case .changeFollowUp: return "变化追问"
        }
    }
}

/// 已经实际生成的模拟通知记录。scheduledAt 是原定目标，deliveredAt 是模拟时钟上的实际发出时间。
public struct NotificationIntent: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let eventID: String?
    public let trigger: NotificationTrigger
    public let questionTiming: NotificationQuestionTiming
    public let scheduledAt: Date
    public let deliveredAt: Date
    public let promptText: String
    public let policyVersion: String
    public let dedupeKey: String

    public init(
        id: String,
        eventID: String?,
        trigger: NotificationTrigger,
        questionTiming: NotificationQuestionTiming,
        scheduledAt: Date,
        deliveredAt: Date,
        promptText: String,
        policyVersion: String
    ) {
        self.id = id
        self.eventID = eventID
        self.trigger = trigger
        self.questionTiming = questionTiming
        self.scheduledAt = scheduledAt
        self.deliveredAt = deliveredAt
        self.promptText = promptText
        self.policyVersion = policyVersion
        self.dedupeKey = policyVersion + "|" + id + "|" + HealthSyncDate.string(from: scheduledAt)
    }

    public var countsAsIndependentScheduledSample: Bool {
        trigger.countsAsIndependentScheduledSample
    }
}

public enum NotificationCardStatus: String, Codable, Hashable, Sendable {
    case awaitingRating
    case rated
    case skipped
    case unsure
    case historicalPending
    case archived
    case sleepingAtReminder
    /// 011r-1：用户确认这次偏离是运动，停止该事件后续提醒并留档。
    case motionConfirmed
    /// 011r-1：用户手动结束了这次偏离事件，停止该事件后续提醒并留档。
    case manuallyEnded

    public var displayName: String {
        switch self {
        case .awaitingRating: return "待评"
        case .rated: return "已评分"
        case .skipped: return "已跳过"
        case .unsure: return "记不清"
        case .historicalPending: return "历史待补记"
        case .archived: return "已归档"
        case .sleepingAtReminder: return "已答：正在睡觉"
        case .motionConfirmed: return "已确认为运动"
        case .manuallyEnded: return "已手动结束"
        }
    }

    public var isOpen: Bool {
        self == .awaitingRating || self == .historicalPending
    }
}

public struct NotificationCardRating: Codable, Equatable, Hashable, Sendable {
    public let ratingID: UUID
    public let recordedAt: Date
    public let isBackfill: Bool

    public init(ratingID: UUID, recordedAt: Date, isBackfill: Bool = false) {
        self.ratingID = ratingID
        self.recordedAt = recordedAt
        self.isBackfill = isBackfill
    }
}

public enum NotificationFollowUpResponse: String, Codable, Hashable, CaseIterable, Sendable {
    case better
    case similar
    case worse
    case reRate

    public var displayName: String {
        switch self {
        case .better: return "好了一些"
        case .similar: return "差不多"
        case .worse: return "更严重了"
        case .reRate: return "重新评分"
        }
    }
}

public struct NotificationCardFollowUpResponse: Codable, Equatable, Hashable, Sendable {
    public let response: NotificationFollowUpResponse
    public let recordedAt: Date

    public init(response: NotificationFollowUpResponse, recordedAt: Date) {
        self.response = response
        self.recordedAt = recordedAt
    }
}

public struct NotificationCardFreshEvidence: Codable, Equatable, Hashable, Sendable {
    public let status: DeviationStatus
    public let recordedAt: Date

    public init(status: DeviationStatus, recordedAt: Date) {
        self.status = status
        self.recordedAt = recordedAt
    }
}

public enum NotificationArchiveReason: String, Codable, Hashable, Sendable {
    case manual
    case expiredAfter24Hours
    /// 011r-1：旧评分规则活动事件被新版本冻结，仅留历史记录并停止提醒。
    case ruleChanged

    public var displayName: String {
        switch self {
        case .manual: return "手动归档"
        case .expiredAfter24Hours: return "超过 24 小时归档"
        case .ruleChanged: return "评分规则版本变更后归档"
        }
    }
}

/// 同一持续偏离事件一张卡。卡持有通知、带时间的评分链接、查看/稍后动作而不改传感器事实。
public struct NotificationCard: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let startedAt: Date
    public let createdAt: Date
    public var updatedAt: Date
    public var status: NotificationCardStatus
    public var dataValidUntil: Date?
    public var notificationIDs: [String]
    public var ratings: [NotificationCardRating]
    public var followUpResponses: [NotificationCardFollowUpResponse]
    public var freshEvidence: [NotificationCardFreshEvidence]
    public var openedAt: [Date]
    public var snoozedAt: [Date]
    public var nextNotificationAt: Date?
    public var nextTrigger: NotificationTrigger?
    public var lastNotificationAt: Date?
    public var lastNotificationTiming: NotificationQuestionTiming?
    public var followUpDeliveredCount: Int
    public var archivedAt: Date?
    public var archiveReason: NotificationArchiveReason?
    /// 011j-1：独立睡眠回答的 ID；此卡未回答睡眠时为空。
    public var sleepAtReminderAnswerID: UUID?
    /// 011r-1：用户确认「我正在运动」的时间。事件起点始终取原首次异常判定时间，不用确认时间。
    public var motionConfirmedAt: Date?

    public init(id: String, startedAt: Date, createdAt: Date) {
        self.id = id
        self.startedAt = startedAt
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.status = .awaitingRating
        self.dataValidUntil = nil
        self.notificationIDs = []
        self.ratings = []
        self.followUpResponses = []
        self.freshEvidence = []
        self.openedAt = []
        self.snoozedAt = []
        self.nextNotificationAt = nil
        self.nextTrigger = nil
        self.lastNotificationAt = nil
        self.lastNotificationTiming = nil
        self.followUpDeliveredCount = 0
        self.archivedAt = nil
        self.archiveReason = nil
        self.sleepAtReminderAnswerID = nil
        self.motionConfirmedAt = nil
    }

    /// 当前是否可以出现在正常打开的待评卡片队列中（最新优先由引擎排序）。
    public var isOpenForCardQueue: Bool {
        self.status == .awaitingRating || self.status == .historicalPending
    }
}

public enum NotificationSuppressionReason: String, Codable, Hashable, Sendable {
    case sleep
    case focus
    case doNotDisturb
    case driving
    case authorizationDenied
    case differentDeviationSpacing

    public var displayName: String {
        switch self {
        case .sleep: return "睡眠暂停"
        case .focus: return "专注模式"
        case .doNotDisturb: return "勿扰模式"
        case .driving: return "驾驶不即时操作"
        case .authorizationDenied: return "通知权限未允许"
        case .differentDeviationSpacing: return "不同偏离提醒最短间隔"
        }
    }
}

public struct NotificationSuppressionRecord: Codable, Equatable, Hashable, Sendable {
    public let eventID: String
    public let reason: NotificationSuppressionReason
    public let recordedAt: Date
    public let scheduledAt: Date?
    public let nextAttemptAt: Date?

    public init(
        eventID: String,
        reason: NotificationSuppressionReason,
        recordedAt: Date,
        scheduledAt: Date?,
        nextAttemptAt: Date?
    ) {
        self.eventID = eventID
        self.reason = reason
        self.recordedAt = recordedAt
        self.scheduledAt = scheduledAt
        self.nextAttemptAt = nextAttemptAt
    }
}

public struct NotificationDeferralRecord: Codable, Equatable, Hashable, Sendable {
    public let eventID: String
    public let from: Date
    public let to: Date
    public let recordedAt: Date

    public init(eventID: String, from: Date, to: Date, recordedAt: Date) {
        self.eventID = eventID
        self.from = from
        self.to = to
        self.recordedAt = recordedAt
    }
}

public enum NotificationDevice: String, Codable, Hashable, Sendable {
    case phone
    case watch
}

public struct DeviceNotificationDelivery: Codable, Equatable, Hashable, Sendable {
    public let intentID: String
    public let eventID: String?
    public let device: NotificationDevice
    public let deliveredAt: Date
    public let dedupeKey: String

    public init(intent: NotificationIntent, device: NotificationDevice, deliveredAt: Date) {
        self.intentID = intent.id
        self.eventID = intent.eventID
        self.device = device
        self.deliveredAt = deliveredAt
        self.dedupeKey = intent.dedupeKey
    }
}

public enum DeviceDeliveryDecision: String, Codable, Equatable, Sendable {
    case accepted
    case duplicateOnSameDevice
    case cancelledBecauseEventCompleted
}

public struct DeviceRatingCompletionReceipt: Codable, Equatable, Hashable, Sendable {
    public let eventID: String
    public let ratingID: UUID
    public let ratingLevel: SubjectiveRatingLevel
    public let device: NotificationDevice
    public let completedAt: Date

    public init(
        eventID: String,
        ratingID: UUID,
        ratingLevel: SubjectiveRatingLevel,
        device: NotificationDevice,
        completedAt: Date
    ) {
        self.eventID = eventID
        self.ratingID = ratingID
        self.ratingLevel = ratingLevel
        self.device = device
        self.completedAt = completedAt
    }
}

public struct CrossDeviceRatingConflict: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let eventID: String
    public let earlier: DeviceRatingCompletionReceipt
    public let later: DeviceRatingCompletionReceipt
    public let detectedAt: Date

    public init(
        id: String,
        eventID: String,
        earlier: DeviceRatingCompletionReceipt,
        later: DeviceRatingCompletionReceipt,
        detectedAt: Date
    ) {
        self.id = id
        self.eventID = eventID
        self.earlier = earlier
        self.later = later
        self.detectedAt = detectedAt
    }
}

/// 双端投递的本地账本：同设备重放只接收一次；一端完成后，同步到达即撤销另一端的后续提醒。
/// 离线时两端都完成的冲突保留两份回执，不悄悄丢弃或覆盖。
public struct DeviceNotificationLedger: Codable, Equatable, Sendable {
    public private(set) var deliveries: [DeviceNotificationDelivery] = []
    public private(set) var completionReceipts: [DeviceRatingCompletionReceipt] = []
    public private(set) var conflicts: [CrossDeviceRatingConflict] = []

    public init() {}

    private func deliveryKey(device: NotificationDevice, dedupeKey: String) -> String {
        return device.rawValue + "|" + dedupeKey
    }

    public func isCompleted(_ eventID: String) -> Bool {
        return completionReceipts.contains { $0.eventID == eventID }
    }

    @discardableResult
    public mutating func recordDelivery(
        _ intent: NotificationIntent,
        on device: NotificationDevice,
        at recordedAt: Date
    ) -> DeviceDeliveryDecision {
        if let eventID = intent.eventID, isCompleted(eventID) {
            return .cancelledBecauseEventCompleted
        }
        let key = deliveryKey(device: device, dedupeKey: intent.dedupeKey)
        if deliveries.contains(where: { deliveryKey(device: $0.device, dedupeKey: $0.dedupeKey) == key }) {
            return .duplicateOnSameDevice
        }
        deliveries.append(DeviceNotificationDelivery(intent: intent, device: device, deliveredAt: recordedAt))
        return .accepted
    }

    /// 记录一个端上的完成；同一设备同一评分幂等。另一端不同等级的回执转为冲突留痕。
    @discardableResult
    public mutating func recordCompletion(
        eventID: String,
        ratingID: UUID,
        ratingLevel: SubjectiveRatingLevel,
        device: NotificationDevice,
        at completedAt: Date
    ) -> CrossDeviceRatingConflict? {
        if completionReceipts.contains(where: { $0.device == device && $0.ratingID == ratingID }) {
            return nil
        }
        let incoming = DeviceRatingCompletionReceipt(
            eventID: eventID,
            ratingID: ratingID,
            ratingLevel: ratingLevel,
            device: device,
            completedAt: completedAt
        )
        if let existingConflict = conflicts.first(where: { $0.eventID == eventID && $0.later.ratingID == ratingID }) {
            completionReceipts.append(incoming)
            return existingConflict
        }
        let previous = completionReceipts.last(where: { $0.eventID == eventID })
        completionReceipts.append(incoming)
        guard let previous = previous, previous.device != device, previous.ratingLevel != ratingLevel else {
            return nil
        }
        let conflict = CrossDeviceRatingConflict(
            id: "device-conflict-" + String(conflicts.count + 1),
            eventID: eventID,
            earlier: previous,
            later: incoming,
            detectedAt: completedAt
        )
        conflicts.append(conflict)
        return conflict
    }
}
