import Foundation

/// 一个每日定时自评窗口（本地日历上的起止时间，均为闭区间语义）。
public struct ScheduledSelfRatingSlot: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let windowStart: Date
    public let windowEnd: Date
    public let isRandomized: Bool

    public init(id: String, windowStart: Date, windowEnd: Date, isRandomized: Bool) {
        self.id = id
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.isRandomized = isRandomized
    }
}

public struct ScheduledSelfRatingPlan: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let slotID: String
    public let windowStart: Date
    public let windowEnd: Date
    public let proposedAt: Date
    public let isRandomized: Bool

    public init(
        id: String,
        slotID: String,
        windowStart: Date,
        windowEnd: Date,
        proposedAt: Date,
        isRandomized: Bool
    ) {
        self.id = id
        self.slotID = slotID
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.proposedAt = proposedAt
        self.isRandomized = isRandomized
    }
}

public enum ScheduledSelfRatingDecisionReason: String, Codable, Hashable, Sendable {
    case scheduled
    case postponedForRecentRating
    case cancelledBeyondWindow

    public var displayName: String {
        switch self {
        case .scheduled: return "按计划"
        case .postponedForRecentRating: return "与刚完成的评分冲突，推迟"
        case .cancelledBeyondWindow: return "推迟会越窗，取消"
        }
    }
}

public struct ScheduledSelfRatingDecision: Codable, Equatable, Hashable, Sendable {
    public let plan: ScheduledSelfRatingPlan
    public let originalAt: Date
    public let scheduledAt: Date?
    public let reason: ScheduledSelfRatingDecisionReason
    public let conflictingRatingAt: Date?

    public init(
        plan: ScheduledSelfRatingPlan,
        originalAt: Date,
        scheduledAt: Date?,
        reason: ScheduledSelfRatingDecisionReason,
        conflictingRatingAt: Date?
    ) {
        self.plan = plan
        self.originalAt = originalAt
        self.scheduledAt = scheduledAt
        self.reason = reason
        self.conflictingRatingAt = conflictingRatingAt
    }
}

/// 研究版默认五个窗口的候选规划与随机选点。用注入的种子保证同一计划可重放；
/// 中三窗随机一次，其余窗口是固定候选。可改为自定义窗口后用 plans(from:seed:)。
public enum ScheduledSelfRatingPlanner {
    private static func pickFixedTime(day: Date, hour: Int, minute: Int, calendar: Calendar) -> Date {
        if let value = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) {
            return value
        }
        return calendar.startOfDay(for: day).addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
    }

    public static func defaultSlots(
        for day: Date,
        calendar: Calendar = .current,
        wakeAt: Date,
        expectedBedtimeAt: Date?
    ) -> [ScheduledSelfRatingSlot] {
        let morningStart = pickFixedTime(day: day, hour: 10, minute: 0, calendar: calendar)
        let morningEnd = pickFixedTime(day: day, hour: 11, minute: 0, calendar: calendar)
        let afternoonStart = pickFixedTime(day: day, hour: 14, minute: 0, calendar: calendar)
        let afternoonEnd = pickFixedTime(day: day, hour: 15, minute: 0, calendar: calendar)
        let eveningStart = pickFixedTime(day: day, hour: 17, minute: 30, calendar: calendar)
        let eveningEnd = pickFixedTime(day: day, hour: 18, minute: 30, calendar: calendar)
        let afterWake = wakeAt.addingTimeInterval(1800)

        var slots: [ScheduledSelfRatingSlot] = [
            ScheduledSelfRatingSlot(id: "afterWake", windowStart: afterWake, windowEnd: afterWake, isRandomized: false),
            ScheduledSelfRatingSlot(id: "morning", windowStart: morningStart, windowEnd: morningEnd, isRandomized: true),
            ScheduledSelfRatingSlot(id: "afternoon", windowStart: afternoonStart, windowEnd: afternoonEnd, isRandomized: true),
            ScheduledSelfRatingSlot(id: "evening", windowStart: eveningStart, windowEnd: eveningEnd, isRandomized: true)
        ]
        if let bedtime = expectedBedtimeAt {
            let beforeBed = bedtime.addingTimeInterval(-1800)
            slots.append(ScheduledSelfRatingSlot(id: "beforeBed", windowStart: beforeBed, windowEnd: beforeBed, isRandomized: false))
        }
        return slots
    }

    /// SplitMix64：整数混合保证跨进程同一种子/索引得到同一点。
    private static func splitMix64(_ input: UInt64) -> UInt64 {
        var value = input &+ 0x9E3779B97F4A7C15
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }

    public static func plans(from slots: [ScheduledSelfRatingSlot], seed: UInt64) -> [ScheduledSelfRatingPlan] {
        return slots.enumerated().map { offset, slot in
            var proposed = slot.windowStart
            if slot.isRandomized && slot.windowEnd > slot.windowStart {
                let span = max(1, Int(slot.windowEnd.timeIntervalSince(slot.windowStart)))
                let mixed = splitMix64(seed &+ UInt64(offset) &* 0x9E3779B97F4A7C15)
                proposed = slot.windowStart.addingTimeInterval(TimeInterval(Int(mixed % UInt64(span))))
            }
            return ScheduledSelfRatingPlan(
                id: slot.id + "@" + String(Int(slot.windowStart.timeIntervalSince1970)),
                slotID: slot.id,
                windowStart: slot.windowStart,
                windowEnd: slot.windowEnd,
                proposedAt: proposed,
                isRandomized: slot.isRandomized
            )
        }
    }

    public static func defaultPlans(
        for day: Date,
        calendar: Calendar = .current,
        wakeAt: Date,
        expectedBedtimeAt: Date?,
        seed: UInt64
    ) -> [ScheduledSelfRatingPlan] {
        return plans(from: defaultSlots(for: day, calendar: calendar, wakeAt: wakeAt, expectedBedtimeAt: expectedBedtimeAt), seed: seed)
    }
}

/// 与刚完成评分冲突的窗口规划解析。只考虑窗口终点前的评分（不用窗口结束后的未来数据）。
public struct ScheduledSelfRatingResolver: Equatable, Sendable {
    public let policy: NotificationCardPolicy

    public init(policy: NotificationCardPolicy = .candidateV1) {
        self.policy = policy
    }

    public func decide(
        plan: ScheduledSelfRatingPlan,
        ratingCompletionTimes: [Date]
    ) -> ScheduledSelfRatingDecision {
        let latest = ratingCompletionTimes.filter { $0 <= plan.windowEnd }.max()
        if let latest = latest {
            let earliestAllowed = latest.addingTimeInterval(policy.scheduledReminderMinGapAfterRatingSeconds)
            if plan.proposedAt < earliestAllowed {
                if earliestAllowed <= plan.windowEnd {
                    return ScheduledSelfRatingDecision(
                        plan: plan,
                        originalAt: plan.proposedAt,
                        scheduledAt: earliestAllowed,
                        reason: .postponedForRecentRating,
                        conflictingRatingAt: latest
                    )
                }
                return ScheduledSelfRatingDecision(
                    plan: plan,
                    originalAt: plan.proposedAt,
                    scheduledAt: nil,
                    reason: .cancelledBeyondWindow,
                    conflictingRatingAt: latest
                )
            }
        }
        return ScheduledSelfRatingDecision(
            plan: plan,
            originalAt: plan.proposedAt,
            scheduledAt: plan.proposedAt,
            reason: .scheduled,
            conflictingRatingAt: latest
        )
    }
}
