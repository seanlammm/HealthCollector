import Foundation

/// DEF-011-002：把 011e 的“定时自评”候选计划接成可持久化的每日调度状态。
/// 这里只做纯计算：给定时点、评分完成时间和日历，产出应保留/应新增的系统通知。
/// 系统权限、UNUserNotificationCenter 提交与 BGTaskScheduler 都在调用层。
public enum ScheduledSelfRatingNotificationContract {
    public static let reminderPrefix = "011j-scheduled-reminder-"
    public static let promptEventPrefix = "011j-scheduled-prompt-"
    public static let threadIdentifier = "011j-scheduled-self-rating"

    public static func promptEventID(forPlanID planID: String) -> String {
        promptEventPrefix + planID
    }

    public static func planID(fromPromptEventID eventID: String) -> String? {
        guard eventID.hasPrefix(promptEventPrefix) else { return nil }
        let planID = String(eventID.dropFirst(promptEventPrefix.count))
        return planID.isEmpty ? nil : planID
    }

    public static func reminderIdentifier(forPlanID planID: String, scheduledAt: Date) -> String {
        reminderPrefix + planID + "@" + String(Int(scheduledAt.timeIntervalSince1970.rounded()))
    }

    /// plan.id 自身含一个 @（slot@windowStart），因此按最后一个 @ 分隔追加的时点。
    public static func planID(fromReminderIdentifier identifier: String) -> String? {
        guard identifier.hasPrefix(reminderPrefix) else { return nil }
        let body = String(identifier.dropFirst(reminderPrefix.count))
        guard let separator = body.lastIndex(of: "@") else { return nil }
        let planID = String(body[..<separator])
        return planID.isEmpty ? nil : planID
    }

    public static func scheduledAt(fromReminderIdentifier identifier: String) -> Date? {
        guard identifier.hasPrefix(reminderPrefix) else { return nil }
        let body = String(identifier.dropFirst(reminderPrefix.count))
        guard let separator = body.lastIndex(of: "@") else { return nil }
        guard let seconds = TimeInterval(String(body[body.index(after: separator)...])) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public static let promptText = NotificationTrigger.scheduledSelfRating.promptText
}

public struct ScheduledSelfRatingDayState: Codable, Equatable, Sendable {
    public let dayStart: Date
    public var decisions: [ScheduledSelfRatingDecision]

    public init(dayStart: Date, decisions: [ScheduledSelfRatingDecision]) {
        self.dayStart = dayStart
        self.decisions = decisions
    }
}

public struct ScheduledSelfRatingState: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let defaultWakeMinuteOfDay = 7 * 60
    public static let defaultBedtimeMinuteOfDay = 23 * 60

    public var schemaVersion: Int
    public var wakeMinuteOfDay: Int
    public var bedtimeMinuteOfDay: Int
    public var days: [ScheduledSelfRatingDayState]
    /// 已成功提交到系统、仍可能待发送的 reminder identifier。由调用层在系统 add 成功后回填。
    public var submittedNotificationIdentifiers: [String]
    /// 当前在待评页展示的定时自评 plan id。
    public var pendingPlanID: String?
    /// 011q-11：用户点开的那条 reminder 与其原定时间；旧 payload 缺键为 nil，不补造。
    public var pendingReminderIdentifier: String?
    public var pendingReminderScheduledAt: Date?
    public var resolvedPlanIDs: [String]
    public var lastReconciledAt: Date?

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        wakeMinuteOfDay: Int = Self.defaultWakeMinuteOfDay,
        bedtimeMinuteOfDay: Int = Self.defaultBedtimeMinuteOfDay,
        days: [ScheduledSelfRatingDayState] = [],
        submittedNotificationIdentifiers: [String] = [],
        pendingPlanID: String? = nil,
        pendingReminderIdentifier: String? = nil,
        pendingReminderScheduledAt: Date? = nil,
        resolvedPlanIDs: [String] = [],
        lastReconciledAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.wakeMinuteOfDay = wakeMinuteOfDay
        self.bedtimeMinuteOfDay = bedtimeMinuteOfDay
        self.days = days
        self.submittedNotificationIdentifiers = submittedNotificationIdentifiers
        self.pendingPlanID = pendingPlanID
        self.pendingReminderIdentifier = pendingReminderIdentifier
        self.pendingReminderScheduledAt = pendingReminderScheduledAt
        self.resolvedPlanIDs = resolvedPlanIDs
        self.lastReconciledAt = lastReconciledAt
    }

    public var decisions: [ScheduledSelfRatingDecision] { days.flatMap(\.decisions) }

    public func decision(forPlanID planID: String) -> ScheduledSelfRatingDecision? {
        decisions.first { $0.plan.id == planID }
    }

    public func decision(forPromptEventID eventID: String) -> ScheduledSelfRatingDecision? {
        guard let planID = ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: eventID) else { return nil }
        return decision(forPlanID: planID)
    }

    public func decision(forReminderIdentifier identifier: String) -> ScheduledSelfRatingDecision? {
        guard let planID = ScheduledSelfRatingNotificationContract.planID(fromReminderIdentifier: identifier) else { return nil }
        return decision(forPlanID: planID)
    }
}

public struct ScheduledSelfRatingReminder: Equatable, Sendable {
    public let notificationIdentifier: String
    public let promptEventID: String
    public let planID: String
    public let scheduledAt: Date
    public let promptText: String

    public init(notificationIdentifier: String, promptEventID: String, planID: String, scheduledAt: Date, promptText: String) {
        self.notificationIdentifier = notificationIdentifier
        self.promptEventID = promptEventID
        self.planID = planID
        self.scheduledAt = scheduledAt
        self.promptText = promptText
    }
}

public struct ScheduledSelfRatingReconciliation: Equatable, Sendable {
    public let desiredNotificationIdentifiers: [String]
    public let notificationIdentifiersToRemove: [String]
    public let remindersToAdd: [ScheduledSelfRatingReminder]

    public init(
        desiredNotificationIdentifiers: [String],
        notificationIdentifiersToRemove: [String],
        remindersToAdd: [ScheduledSelfRatingReminder]
    ) {
        self.desiredNotificationIdentifiers = desiredNotificationIdentifiers
        self.notificationIdentifiersToRemove = notificationIdentifiersToRemove
        self.remindersToAdd = remindersToAdd
    }
}

public enum ScheduledSelfRatingScheduleEngine {
    /// 只重算还没有冻结的计划；已经过去的决定保留原计划、原因与冲突时间，便于对账。
    /// 与刚完成评分冲突时由 ScheduledSelfRatingResolver 推后至少 30 分钟并给出原因；越窗则取消。
    /// selectDuePrompt 为 false 时只补全计划/提醒，不抢占另一个已存在的待评卡。
    public static func reconcile(
        state: inout ScheduledSelfRatingState,
        now: Date,
        ratingCompletionTimes: [Date],
        calendar: Calendar = .current,
        selectDuePrompt: Bool = true
    ) -> ScheduledSelfRatingReconciliation {
        let resolver = ScheduledSelfRatingResolver()
        let completionTimes = Array(Set(ratingCompletionTimes.filter { $0 <= now })).sorted()
        let todayStart = calendar.startOfDay(for: now)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart) ?? todayStart.addingTimeInterval(86_400)

        for dayStart in [todayStart, tomorrowStart] {
            if let index = state.days.firstIndex(where: { $0.dayStart == dayStart }) {
                for decisionIndex in state.days[index].decisions.indices {
                    let previous = state.days[index].decisions[decisionIndex]
                    let isFinal: Bool = {
                        if let scheduledAt = previous.scheduledAt { return scheduledAt <= now }
                        return previous.originalAt <= now
                    }()
                    if !isFinal {
                        state.days[index].decisions[decisionIndex] = resolver.decide(
                            plan: previous.plan,
                            ratingCompletionTimes: completionTimes
                        )
                    }
                }
            } else {
                let plans = defaultPlans(forDayStart: dayStart, calendar: calendar, state: state)
                let decisions = plans.map { resolver.decide(plan: $0, ratingCompletionTimes: completionTimes) }
                state.days.append(ScheduledSelfRatingDayState(dayStart: dayStart, decisions: decisions))
            }
        }

        let pendingID = state.pendingPlanID
        if let pendingID,
           let decision = state.decision(forPlanID: pendingID),
           decision.scheduledAt != nil,
           !state.resolvedPlanIDs.contains(pendingID) {
            // 保留用户已经点击/自动到期的待评卡。
        } else {
            state.pendingPlanID = nil
        }
        if selectDuePrompt, state.pendingPlanID == nil {
            let due = state.decisions.filter { decision in
                guard let scheduledAt = decision.scheduledAt, scheduledAt <= now else { return false }
                guard !state.resolvedPlanIDs.contains(decision.plan.id) else { return false }
                let dueUntil = max(decision.plan.windowEnd, scheduledAt.addingTimeInterval(1800))
                return now <= dueUntil
            }
            state.pendingPlanID = due.max { lhs, rhs in
                (lhs.scheduledAt ?? .distantPast) < (rhs.scheduledAt ?? .distantPast)
            }?.plan.id
        }

        let upcoming = state.decisions.compactMap { decision -> (ScheduledSelfRatingDecision, Date)? in
            guard let scheduledAt = decision.scheduledAt, scheduledAt > now else { return nil }
            return (decision, scheduledAt)
        }.sorted { $0.1 < $1.1 }
        let desired = upcoming.map { decision, _ in
            ScheduledSelfRatingNotificationContract.reminderIdentifier(forPlanID: decision.plan.id, scheduledAt: decision.scheduledAt!)
        }
        let desiredSet = Set(desired)
        let submitted = state.submittedNotificationIdentifiers
        let toRemove = submitted.filter { !desiredSet.contains($0) }
        let submittedSet = Set(submitted)
        let toAdd = upcoming.compactMap { decision, scheduledAt -> ScheduledSelfRatingReminder? in
            let identifier = ScheduledSelfRatingNotificationContract.reminderIdentifier(forPlanID: decision.plan.id, scheduledAt: scheduledAt)
            guard !submittedSet.contains(identifier) else { return nil }
            return ScheduledSelfRatingReminder(
                notificationIdentifier: identifier,
                promptEventID: ScheduledSelfRatingNotificationContract.promptEventID(forPlanID: decision.plan.id),
                planID: decision.plan.id,
                scheduledAt: scheduledAt,
                promptText: ScheduledSelfRatingNotificationContract.promptText
            )
        }
        state.lastReconciledAt = now
        return ScheduledSelfRatingReconciliation(
            desiredNotificationIdentifiers: desired,
            notificationIdentifiersToRemove: toRemove,
            remindersToAdd: toAdd
        )
    }

    private static func defaultPlans(forDayStart dayStart: Date, calendar: Calendar, state: ScheduledSelfRatingState) -> [ScheduledSelfRatingPlan] {
        let wakeMinute = (0..<1440).contains(state.wakeMinuteOfDay) ? state.wakeMinuteOfDay : ScheduledSelfRatingState.defaultWakeMinuteOfDay
        let bedtimeMinute = (0..<1440).contains(state.bedtimeMinuteOfDay) ? state.bedtimeMinuteOfDay : ScheduledSelfRatingState.defaultBedtimeMinuteOfDay
        let noon = calendar.date(byAdding: .hour, value: 12, to: dayStart) ?? dayStart
        let wake = calendar.date(bySettingHour: wakeMinute / 60, minute: wakeMinute % 60, second: 0, of: noon) ?? noon
        let bedtime = calendar.date(bySettingHour: bedtimeMinute / 60, minute: bedtimeMinute % 60, second: 0, of: noon) ?? noon
        let seed = UInt64(bitPattern: Int64(dayStart.timeIntervalSince1970))
        return ScheduledSelfRatingPlanner.defaultPlans(
            for: dayStart,
            calendar: calendar,
            wakeAt: wake,
            expectedBedtimeAt: bedtimeMinute > wakeMinute ? bedtime : nil,
            seed: seed
        )
    }
}
