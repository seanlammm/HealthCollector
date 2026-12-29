import Foundation

/// 纯值类型、可序列化的通知与卡片状态机。时间完全由调用者的模拟时钟驱动；
/// 不读取系统时钟，也不接触 HealthKit 数据。所有提醒以事件发生时间为锚。
public struct NotificationCardEngine: Codable, Equatable, Sendable {
    public var policy: NotificationCardPolicy
    public private(set) var cards: [NotificationCard]
    public private(set) var notifications: [NotificationIntent]
    public private(set) var suppressions: [NotificationSuppressionRecord]
    public private(set) var deferrals: [NotificationDeferralRecord]
    /// 最近一次真正发出的偏离相关提醒（用于 15 分钟不同事件最短间隔）。
    public private(set) var lastDeviationNotificationAt: Date?
    /// 最近一次完成的评分（用于定时自评的 30 分钟冲突规则）。
    public private(set) var lastRatingCompletionAt: Date?

    public init(policy: NotificationCardPolicy = .candidateV1) {
        self.policy = policy
        self.cards = []
        self.notifications = []
        self.suppressions = []
        self.deferrals = []
        self.lastDeviationNotificationAt = nil
        self.lastRatingCompletionAt = nil
    }

    private func index(of eventID: String) -> Int? {
        return cards.firstIndex { $0.id == eventID }
    }

    private func dataIsValid(_ card: NotificationCard, at now: Date) -> Bool {
        guard let validUntil = card.dataValidUntil else { return false }
        return validUntil >= now
    }

    /// 从事件起点后的第一个 30 分钟锚点开始找，严格晚于 now 的下一锚点。
    /// 因此迟到、查看、重发不会从 now 重新计时；稍后提醒也仍以事件起点为硬截止。
    private func nextRetryAnchor(after now: Date, startedAt: Date) -> Date? {
        let deadline = startedAt.addingTimeInterval(policy.pushStopAfterEventSeconds)
        var cursor = startedAt.addingTimeInterval(policy.unfilledRetryIntervalSeconds)
        while cursor <= deadline {
            if cursor > now { return cursor }
            cursor = cursor.addingTimeInterval(policy.unfilledRetryIntervalSeconds)
        }
        return nil
    }

    private func nextDueIndex(at now: Date) -> Int? {
        let due = cards.indices.filter { index in
            let card = cards[index]
            // 待到期的除了未填催促，也包括已评分后按新鲜证据排出的变化追问。
            guard card.status == .awaitingRating || card.status == .rated,
                  let next = card.nextNotificationAt else { return false }
            return next <= now
        }
        return due.sorted { left, right in
            let leftAt = cards[left].nextNotificationAt ?? .distantFuture
            let rightAt = cards[right].nextNotificationAt ?? .distantFuture
            if leftAt != rightAt { return leftAt < rightAt }
            if cards[left].startedAt != cards[right].startedAt {
                return cards[left].startedAt < cards[right].startedAt
            }
            return cards[left].id < cards[right].id
        }.first
    }

    /// 超过 60 分钟只留历史待补记；超过 24 小时归档（归档仍可补记）。
    private mutating func applyTimeTransitions(at now: Date) {
        for index in cards.indices {
            let status = cards[index].status
            guard status == .awaitingRating || status == .historicalPending else { continue }
            let age = now.timeIntervalSince(cards[index].startedAt)
            if age > policy.archiveAfterEventSeconds {
                cards[index].status = .archived
                cards[index].archivedAt = now
                cards[index].archiveReason = .expiredAfter24Hours
                cards[index].nextNotificationAt = nil
                cards[index].nextTrigger = nil
                cards[index].updatedAt = now
            } else if status == .awaitingRating && age > policy.pushStopAfterEventSeconds {
                cards[index].status = .historicalPending
                cards[index].nextNotificationAt = nil
                cards[index].nextTrigger = nil
                cards[index].updatedAt = now
            }
        }
    }

    /// 新建一张持续偏离事件卡。重复 ID 幂等拒绝。
    /// 开发版没有每日事件/催促/通知合计上限，本函数也不设日配额。
    @discardableResult
    public mutating func registerDeviationEvent(
        id: String,
        startedAt: Date,
        at now: Date,
        dataValidUntil: Date? = nil
    ) -> Bool {
        guard index(of: id) == nil else { return false }
        var card = NotificationCard(id: id, startedAt: startedAt, createdAt: now)
        card.dataValidUntil = dataValidUntil
        let age = now.timeIntervalSince(startedAt)
        if age > policy.archiveAfterEventSeconds {
            card.status = .archived
            card.archivedAt = now
            card.archiveReason = .expiredAfter24Hours
        } else if age > policy.pushStopAfterEventSeconds {
            card.status = .historicalPending
        } else {
            card.status = .awaitingRating
            card.nextNotificationAt = now
            card.nextTrigger = .deviationInitial
        }
        card.updatedAt = now
        cards.append(card)
        return true
    }

    /// 推进模拟时钟并发出所有到期的通知。同一个事件可以多次通知，但每次都有独立记录。
    @discardableResult
    public mutating func advance(to now: Date) -> [NotificationIntent] {
        applyTimeTransitions(at: now)
        var delivered: [NotificationIntent] = []

        while let index = nextDueIndex(at: now) {
            guard let dueAt = cards[index].nextNotificationAt else { break }

            if let last = lastDeviationNotificationAt {
                let earliest = last.addingTimeInterval(policy.minimumDifferentDeviationSpacingSeconds)
                if dueAt < earliest {
                    let deadline = cards[index].startedAt.addingTimeInterval(policy.pushStopAfterEventSeconds)
                    if earliest > deadline {
                        suppressions.append(NotificationSuppressionRecord(
                            eventID: cards[index].id,
                            reason: .differentDeviationSpacing,
                            recordedAt: now,
                            scheduledAt: dueAt,
                            nextAttemptAt: nil
                        ))
                        cards[index].status = .historicalPending
                        cards[index].nextNotificationAt = nil
                        cards[index].nextTrigger = nil
                        cards[index].updatedAt = now
                        continue
                    }
                    deferrals.append(NotificationDeferralRecord(
                        eventID: cards[index].id,
                        from: dueAt,
                        to: earliest,
                        recordedAt: now
                    ))
                    cards[index].nextNotificationAt = earliest
                    cards[index].updatedAt = now
                    continue
                }
            }

            let trigger = cards[index].nextTrigger ?? .deviationRetry
            let timing: NotificationQuestionTiming
            if trigger == .changeFollowUp {
                timing = .changeFollowUp
            } else if now.timeIntervalSince(cards[index].startedAt) <= policy.currentQuestionWindowSeconds,
                      dataIsValid(cards[index], at: now) {
                timing = .current
            } else {
                timing = .retrospective
            }

            let ordinal = cards[index].notificationIDs.count
            let intent = NotificationIntent(
                id: cards[index].id + "::" + trigger.rawValue + "::" + String(ordinal),
                eventID: cards[index].id,
                trigger: trigger,
                questionTiming: timing,
                scheduledAt: dueAt,
                deliveredAt: now,
                promptText: trigger.promptText,
                policyVersion: policy.policyVersion
            )
            notifications.append(intent)
            delivered.append(intent)
            cards[index].notificationIDs.append(intent.id)
            cards[index].lastNotificationAt = now
            cards[index].lastNotificationTiming = timing
            cards[index].updatedAt = now
            lastDeviationNotificationAt = now

            if trigger == .changeFollowUp {
                cards[index].followUpDeliveredCount += 1
                cards[index].nextNotificationAt = nil
                cards[index].nextTrigger = nil
            } else {
                let next = nextRetryAnchor(after: now, startedAt: cards[index].startedAt)
                cards[index].nextNotificationAt = next
                cards[index].nextTrigger = next == nil ? nil : .deviationRetry
            }
        }
        return delivered
    }

    /// 打开 App 或查看卡片不算完成：只记录查看时间，不改变下一条催促。
    @discardableResult
    public mutating func recordOpened(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID) else { return false }
        cards[index].openedAt.append(now)
        cards[index].updatedAt = now
        return true
    }

    /// 稍后：从稍后动作起 30 分钟后再试，但不得越过事件起点的 60 分钟硬截止。
    /// 无法再排期时转历史待补记并返回 nil。
    @discardableResult
    public mutating func recordSnooze(eventID: String, at now: Date) -> Date? {
        guard let index = index(of: eventID), cards[index].status == .awaitingRating else { return nil }
        let deadline = cards[index].startedAt.addingTimeInterval(policy.pushStopAfterEventSeconds)
        let candidate = now.addingTimeInterval(policy.unfilledRetryIntervalSeconds)
        if candidate > deadline {
            cards[index].status = .historicalPending
            cards[index].nextNotificationAt = nil
            cards[index].nextTrigger = nil
            cards[index].updatedAt = now
            return nil
        }
        cards[index].snoozedAt.append(now)
        cards[index].nextNotificationAt = candidate
        cards[index].nextTrigger = .deviationRetry
        cards[index].updatedAt = now
        return candidate
    }

    /// 带时间评分的链接。评分后停止未填催促；同一卡可追加多次带时间评分。
    @discardableResult
    public mutating func recordRating(
        eventID: String,
        ratingID: UUID,
        at now: Date,
        isBackfill: Bool = false
    ) -> Bool {
        guard let index = index(of: eventID) else { return false }
        let status = cards[index].status
        guard status == .awaitingRating || status == .rated || status == .historicalPending || status == .archived else {
            return false
        }
        cards[index].ratings.append(NotificationCardRating(ratingID: ratingID, recordedAt: now, isBackfill: isBackfill))
        cards[index].status = .rated
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        lastRatingCompletionAt = now
        return true
    }

    @discardableResult
    public mutating func recordSkip(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID), cards[index].status.isOpen else { return false }
        cards[index].status = .skipped
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    /// 011j-1：只把该卡的这一刻记为「正在睡觉」。不追加五档评分，不更新评分完成时间，
    /// 不清除其他卡的待评，也不推断整段睡眠。
    @discardableResult
    public mutating func recordSleepingAtReminder(eventID: String, answerID: UUID, at now: Date) -> Bool {
        guard let index = index(of: eventID), cards[index].status.isOpen else { return false }
        cards[index].status = .sleepingAtReminder
        cards[index].sleepAtReminderAnswerID = answerID
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    @discardableResult
    public mutating func recordUnsure(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID), cards[index].status.isOpen else { return false }
        cards[index].status = .unsure
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    @discardableResult
    public mutating func archive(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID), cards[index].status != .archived else { return false }
        cards[index].status = .archived
        cards[index].archivedAt = now
        cards[index].archiveReason = .manual
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    /// 011r-1：评分规则版本边界冻结旧活动事件后，停止旧卡的待发提醒与追问并留档。
    /// 不改写原事件编号、评分或历史通知；与用户手动归档分开记录原因。
    @discardableResult
    public mutating func archiveForRuleChange(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID), cards[index].status != .archived else { return false }
        cards[index].status = .archived
        cards[index].archivedAt = now
        cards[index].archiveReason = .ruleChanged
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    /// 011r-1：用户确认「我正在运动」。事件原编号、原判定、峰值与结束时间都不变，
    /// 只另存确认时间并停止该事件后续的待发、重试与追问；不得自动填写压力等级。
    /// 重复确认不改变已保存的确认时间，返回 false。
    @discardableResult
    public mutating func confirmMotion(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID), cards[index].motionConfirmedAt == nil,
              cards[index].status == .awaitingRating || cards[index].status == .rated
                || cards[index].status == .historicalPending else { return false }
        cards[index].status = .motionConfirmed
        cards[index].motionConfirmedAt = now
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    /// 011r-1：用户手动结束该事件后，停止该事件后续提醒与追问，保留原事件记录与评分。
    @discardableResult
    public mutating func recordManualEnd(eventID: String, at now: Date) -> Bool {
        guard let index = index(of: eventID) else { return false }
        let status = cards[index].status
        guard status != .motionConfirmed, status != .manuallyEnded else { return false }
        cards[index].status = .manuallyEnded
        cards[index].nextNotificationAt = nil
        cards[index].nextTrigger = nil
        cards[index].updatedAt = now
        return true
    }

    /// 全部归档：只影响还在队列里的待评/历史待补记卡，返回受影响数量。
    @discardableResult
    public mutating func archiveAll(at now: Date) -> Int {
        var count = 0
        for index in cards.indices where cards[index].status.isOpen {
            cards[index].status = .archived
            cards[index].archivedAt = now
            cards[index].archiveReason = .manual
            cards[index].nextNotificationAt = nil
            cards[index].nextTrigger = nil
            cards[index].updatedAt = now
            count += 1
        }
        return count
    }

    /// 评分后收到新的偏离证据，才可在 15 分钟后追问一次。未评分、证据不偏离或不是新鲜证据
    /// 都不排期；首次追问送达后只有明显偏离才可再次追问。返回下一次追问时间。
    @discardableResult
    public mutating func recordFreshEvidence(
        eventID: String,
        status: DeviationStatus,
        at now: Date
    ) -> Date? {
        guard let index = index(of: eventID), cards[index].status == .rated else { return nil }
        guard status == .mildDeviation || status == .obviousDeviation else { return nil }
        if cards[index].followUpDeliveredCount > 0 && status != .obviousDeviation {
            return nil
        }
        cards[index].freshEvidence.append(NotificationCardFreshEvidence(status: status, recordedAt: now))
        let candidate = now.addingTimeInterval(policy.followUpDelaySeconds)
        if let existing = cards[index].nextNotificationAt, existing <= candidate {
            cards[index].updatedAt = now
            return existing
        }
        cards[index].nextNotificationAt = candidate
        cards[index].nextTrigger = .changeFollowUp
        cards[index].updatedAt = now
        return candidate
    }

    @discardableResult
    public mutating func recordFollowUpResponse(
        eventID: String,
        response: NotificationFollowUpResponse,
        at now: Date
    ) -> Bool {
        guard let index = index(of: eventID), cards[index].followUpDeliveredCount > 0 else { return false }
        cards[index].followUpResponses.append(NotificationCardFollowUpResponse(response: response, recordedAt: now))
        cards[index].updatedAt = now
        return true
    }

    /// 记录一次因睡眠/专注/勿扰/驾驶/权限等被抑制的到期提醒；这次提醒算已消费，
    /// 下一次仍按事件起点锚点排，不会延长 60 分钟硬截止。
    @discardableResult
    public mutating func suppressNextNotification(
        eventID: String,
        reason: NotificationSuppressionReason,
        at now: Date
    ) -> Bool {
        guard let index = index(of: eventID),
              cards[index].status == .awaitingRating || cards[index].status == .rated,
              let due = cards[index].nextNotificationAt, due <= now else { return false }
        if cards[index].status == .rated {
            // 011q-9：评分后的变化追问是一次性排期，被睡眠/权限等抑制时记为已消费，
            // 不改写已评分状态，也不复用未评催促的 60 分钟重试锚点。
            suppressions.append(NotificationSuppressionRecord(
                eventID: eventID,
                reason: reason,
                recordedAt: now,
                scheduledAt: due,
                nextAttemptAt: nil
            ))
            cards[index].nextNotificationAt = nil
            cards[index].nextTrigger = nil
            cards[index].updatedAt = now
            return true
        }
        let next = nextRetryAnchor(after: now, startedAt: cards[index].startedAt)
        suppressions.append(NotificationSuppressionRecord(
            eventID: eventID,
            reason: reason,
            recordedAt: now,
            scheduledAt: due,
            nextAttemptAt: next
        ))
        cards[index].nextNotificationAt = next
        cards[index].nextTrigger = next == nil ? nil : .deviationRetry
        if next == nil { cards[index].status = .historicalPending }
        cards[index].updatedAt = now
        return true
    }

    /// 最新优先，每张持续事件卡只出现一次。跳过/归档后再取下张。
    public func openCardsNewestFirst() -> [NotificationCard] {
        return cards.filter { $0.isOpenForCardQueue }.sorted { left, right in
            if left.startedAt != right.startedAt { return left.startedAt > right.startedAt }
            return left.id < right.id
        }
    }

    public func nextCardToPresent() -> NotificationCard? {
        return openCardsNewestFirst().first
    }
}
