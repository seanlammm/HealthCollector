import Foundation

/// 011j 把 011c/011d 的持续事件和 011e 的提醒卡片状态串成一个可持久化的值。
/// 它仍是纯契约：时间由调用方传入，不读系统时钟，也不接触系统通知。
public struct StatusIntegrationState: Codable, Equatable, Sendable {
    /// DEF-011-021：v2 起，saved 状态里没有样本水位的旧 tracker 会在解码时登记补种标记。
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var enabled: Bool
    public var tracker: DeviationEpisodeTracker
    public var engine: NotificationCardEngine
    public var lastEvaluatedAt: Date?
    public var lastAssessmentStatus: DeviationStatus?
    public var lastStartedEpisodeID: String?
    public var lastEndedEpisodeID: String?
    public var lastEndReason: DeviationEpisodeEndReason?
    /// 最近一次由系统层成功提交的 UNNotificationRequest 对应的 intent ID。
    public var lastSystemScheduledIntentIDs: [String]
    public var lastResponseAt: Date?
    public var lastResponseIntentID: String?
    public var lastResponseWasDefaultAction: Bool?
    /// 011q-11：用户点开的那条具体通知与它原定的提醒时间；只记录已点击的提醒，不是下一次催评。
    /// 旧状态文件没有该字段时为 nil，不补造。
    public var presentedNotificationIntentID: String?
    public var presentedNotificationReminderAt: Date?
    /// DEF-011-002：每日定时自评计划/系统通知提交状态；旧状态文件没有该字段时为 nil。
    public var scheduledSelfRating: ScheduledSelfRatingState?
    /// DEF-011-001：双端提醒轮次与原始评分提交的账本。旧状态/旧流程没有它时为空账本，不补造提交。
    public var deviceRoundLedger: DeviceNotificationRoundLedger

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        enabled: Bool = false,
        tracker: DeviationEpisodeTracker = DeviationEpisodeTracker(),
        engine: NotificationCardEngine = NotificationCardEngine(),
        lastEvaluatedAt: Date? = nil,
        lastAssessmentStatus: DeviationStatus? = nil,
        lastStartedEpisodeID: String? = nil,
        lastEndedEpisodeID: String? = nil,
        lastEndReason: DeviationEpisodeEndReason? = nil,
        lastSystemScheduledIntentIDs: [String] = [],
        lastResponseAt: Date? = nil,
        lastResponseIntentID: String? = nil,
        lastResponseWasDefaultAction: Bool? = nil,
        presentedNotificationIntentID: String? = nil,
        presentedNotificationReminderAt: Date? = nil,
        scheduledSelfRating: ScheduledSelfRatingState? = nil,
        deviceRoundLedger: DeviceNotificationRoundLedger = DeviceNotificationRoundLedger()
    ) {
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.tracker = tracker
        self.engine = engine
        self.lastEvaluatedAt = lastEvaluatedAt
        self.lastAssessmentStatus = lastAssessmentStatus
        self.lastStartedEpisodeID = lastStartedEpisodeID
        self.lastEndedEpisodeID = lastEndedEpisodeID
        self.lastEndReason = lastEndReason
        self.lastSystemScheduledIntentIDs = lastSystemScheduledIntentIDs
        self.lastResponseAt = lastResponseAt
        self.lastResponseIntentID = lastResponseIntentID
        self.lastResponseWasDefaultAction = lastResponseWasDefaultAction
        self.presentedNotificationIntentID = presentedNotificationIntentID
        self.presentedNotificationReminderAt = presentedNotificationReminderAt
        self.scheduledSelfRating = scheduledSelfRating
        self.deviceRoundLedger = deviceRoundLedger
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, enabled, tracker, engine, lastEvaluatedAt, lastAssessmentStatus
        case lastStartedEpisodeID, lastEndedEpisodeID, lastEndReason, lastSystemScheduledIntentIDs
        case lastResponseAt, lastResponseIntentID, lastResponseWasDefaultAction, scheduledSelfRating
        case presentedNotificationIntentID, presentedNotificationReminderAt, deviceRoundLedger
    }

    /// DEF-011-021：011s 写入的 schemaVersion 1 状态没有 latestSeenMetricSampleIDs。
    /// 解码旧版本时把它迁移为当前版本，并为缺少水位的旧 tracker 登记“首次评估只补种、
    /// 不算新采样”的待补种标记。更高版本原样保留，让加载层继续拒绝且不覆盖原文件。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        let enabled = try container.decode(Bool.self, forKey: .enabled)
        var tracker = try container.decode(DeviationEpisodeTracker.self, forKey: .tracker)
        let engine = try container.decode(NotificationCardEngine.self, forKey: .engine)
        let lastEvaluatedAt = try container.decodeIfPresent(Date.self, forKey: .lastEvaluatedAt)
        let lastAssessmentStatus = try container.decodeIfPresent(DeviationStatus.self, forKey: .lastAssessmentStatus)
        let lastStartedEpisodeID = try container.decodeIfPresent(String.self, forKey: .lastStartedEpisodeID)
        let lastEndedEpisodeID = try container.decodeIfPresent(String.self, forKey: .lastEndedEpisodeID)
        let lastEndReason = try container.decodeIfPresent(DeviationEpisodeEndReason.self, forKey: .lastEndReason)
        let lastSystemScheduledIntentIDs = try container.decode([String].self, forKey: .lastSystemScheduledIntentIDs)
        let lastResponseAt = try container.decodeIfPresent(Date.self, forKey: .lastResponseAt)
        let lastResponseIntentID = try container.decodeIfPresent(String.self, forKey: .lastResponseIntentID)
        let lastResponseWasDefaultAction = try container.decodeIfPresent(Bool.self, forKey: .lastResponseWasDefaultAction)
        let presentedNotificationIntentID = try container.decodeIfPresent(String.self, forKey: .presentedNotificationIntentID)
        let presentedNotificationReminderAt = try container.decodeIfPresent(Date.self, forKey: .presentedNotificationReminderAt)
        let scheduledSelfRating = try container.decodeIfPresent(ScheduledSelfRatingState.self, forKey: .scheduledSelfRating)
        let deviceRoundLedger = try container.decodeIfPresent(DeviceNotificationRoundLedger.self, forKey: .deviceRoundLedger)
            ?? DeviceNotificationRoundLedger()

        var migratedSchemaVersion = schemaVersion
        if schemaVersion == 1 {
            // 旧版本没有样本水位，无法证明首评的样本此前未被旧版本评估过；即使没有
            // 历史事件也要先补种一次，不能把升级前已有的新鲜样本当作新采样。
            tracker.prepareLegacySampleWatermarkMigration()
            migratedSchemaVersion = Self.currentSchemaVersion
        }

        self.init(
            schemaVersion: migratedSchemaVersion,
            enabled: enabled,
            tracker: tracker,
            engine: engine,
            lastEvaluatedAt: lastEvaluatedAt,
            lastAssessmentStatus: lastAssessmentStatus,
            lastStartedEpisodeID: lastStartedEpisodeID,
            lastEndedEpisodeID: lastEndedEpisodeID,
            lastEndReason: lastEndReason,
            lastSystemScheduledIntentIDs: lastSystemScheduledIntentIDs,
            lastResponseAt: lastResponseAt,
            lastResponseIntentID: lastResponseIntentID,
            lastResponseWasDefaultAction: lastResponseWasDefaultAction,
            presentedNotificationIntentID: presentedNotificationIntentID,
            presentedNotificationReminderAt: presentedNotificationReminderAt,
            scheduledSelfRating: scheduledSelfRating,
            deviceRoundLedger: deviceRoundLedger
        )
    }
}

public struct StatusIntegrationUpdate: Equatable, Sendable {
    public let startedEpisodeID: String?
    public let continuedEpisodeID: String?
    public let endedEpisodeID: String?
    public let endedReason: DeviationEpisodeEndReason?
    public let didRegisterNewCard: Bool
    public let dueIntents: [NotificationIntent]
    /// 规则版本边界冻结旧活动事件时，需立即从系统通知中心撤销的旧 intent。
    public let retractedIntentIDs: [String]

    public init(
        startedEpisodeID: String? = nil,
        continuedEpisodeID: String? = nil,
        endedEpisodeID: String? = nil,
        endedReason: DeviationEpisodeEndReason? = nil,
        didRegisterNewCard: Bool = false,
        dueIntents: [NotificationIntent] = [],
        retractedIntentIDs: [String] = []
    ) {
        self.startedEpisodeID = startedEpisodeID
        self.continuedEpisodeID = continuedEpisodeID
        self.endedEpisodeID = endedEpisodeID
        self.endedReason = endedReason
        self.didRegisterNewCard = didRegisterNewCard
        self.dueIntents = dueIntents
        self.retractedIntentIDs = retractedIntentIDs
    }

    public var isEmpty: Bool {
        startedEpisodeID == nil && continuedEpisodeID == nil && endedEpisodeID == nil && dueIntents.isEmpty
    }
}

public enum StatusIntegrationReducer {
    /// 消费一个固定时点的偏离判定：先更新持续事件，再给新事件建一张卡片，
    /// 最后按传入的 now 发到期 intent。调用方负责持久化 state 并把 dueIntents
    /// 提交给系统通知中心；重复调用同一 assessment 不会重复建卡或重复发同一 intent。
    /// 传入 suppressionReason 时，在 advance 之前先把所有到期卡片记为抑制，
    /// 用于通知权限不可用等场景，避免把未提交系统的提醒误记成已发 intent。
    @discardableResult
    public static func consume(
        assessment: DeviationAssessment,
        at now: Date,
        state: inout StatusIntegrationState,
        suppressDueFor suppressionReason: NotificationSuppressionReason? = nil
    ) -> StatusIntegrationUpdate {
        let change = state.tracker.consume(assessment)
        var registered = false
        var retractedIntentIDs: [String] = []
        if let startedID = change.startedEpisodeID,
           let episode = state.tracker.episodes.first(where: { $0.id == startedID }) {
            let validUntil = assessment.latestEvidenceSampledAt.map {
                $0.addingTimeInterval(DeviationPolicy.candidateV1.immediateWindowSeconds)
            }
            registered = state.engine.registerDeviationEvent(
                id: episode.id,
                startedAt: episode.startedAt,
                at: now,
                dataValidUntil: validUntil
            )
            state.lastStartedEpisodeID = episode.id
        }
        if let endedID = change.endedEpisodeID {
            state.lastEndedEpisodeID = endedID
            state.lastEndReason = change.endReason
            if change.endReason == .ruleChanged {
                _ = state.engine.archiveForRuleChange(eventID: endedID, at: now)
                retractedIntentIDs = retractQueuedIntents(eventID: endedID, state: &state)
            }
        }
        if let suppressionReason {
            let dueIDs = state.engine.cards
                .filter { $0.status == .awaitingRating || $0.status == .rated }
                .filter { card in card.nextNotificationAt.map { $0 <= now } ?? false }
                .map(\.id)
            for id in dueIDs {
                _ = state.engine.suppressNextNotification(eventID: id, reason: suppressionReason, at: now)
            }
        }
        let dueIntents = state.engine.advance(to: now)
        state.lastEvaluatedAt = now
        state.lastAssessmentStatus = assessment.status
        return StatusIntegrationUpdate(
            startedEpisodeID: change.startedEpisodeID,
            continuedEpisodeID: change.continuedEpisodeID,
            endedEpisodeID: change.endedEpisodeID,
            endedReason: change.endReason,
            didRegisterNewCard: registered,
            dueIntents: dueIntents,
            retractedIntentIDs: retractedIntentIDs
        )
    }

    /// 011r-1：把指定事件确认为运动。原事件编号与判定不变，只另存确认时间。
    /// 返回该事件已生成、需从系统通知中心撤销（并移出已提交清单）的 intent ID。
    /// 重复确认幂等：返回空数组，不改确认时间、不重建事件或提醒。
    @discardableResult
    public static func confirmMotion(
        eventID: String,
        at now: Date,
        state: inout StatusIntegrationState
    ) -> [String] {
        // 两处状态必须一起成功：先改副本，任一失败都不改原状态、不返回 intent。
        // DEF-011-018：已恢复/已关闭/归档的终态事件在这里必须整体拒绝。
        var proposed = state
        guard proposed.tracker.confirmMotion(episodeID: eventID, at: now),
              proposed.engine.confirmMotion(eventID: eventID, at: now) else { return [] }
        state = proposed
        return retractQueuedIntents(eventID: eventID, state: &state)
    }

    /// 011r-1：用户手动结束当前活动事件。结束后该事件后续提醒/追问停止，
    /// 直到新的独立偏离才能重新提醒。返回需撤销的 intent ID。
    @discardableResult
    public static func endActiveEpisode(
        at now: Date,
        state: inout StatusIntegrationState
    ) -> [String] {
        guard let eventID = state.tracker.activeEpisodeID else { return [] }
        let change = state.tracker.endActiveEpisode(at: now)
        guard change.endedEpisodeID != nil else { return [] }
        state.lastEndedEpisodeID = change.endedEpisodeID
        state.lastEndReason = change.endReason
        _ = state.engine.recordManualEnd(eventID: eventID, at: now)
        return retractQueuedIntents(eventID: eventID, state: &state)
    }

    /// 该事件已经生成过的 intents 全部视为撤销目标；已提交系统清单里的同 ID 一并移除。
    private static func retractQueuedIntents(
        eventID: String,
        state: inout StatusIntegrationState
    ) -> [String] {
        let ids = state.engine.notifications.filter { $0.eventID == eventID }.map(\.id)
        let idSet = Set(ids)
        state.lastSystemScheduledIntentIDs.removeAll { idSet.contains($0) }
        return ids
    }
}
