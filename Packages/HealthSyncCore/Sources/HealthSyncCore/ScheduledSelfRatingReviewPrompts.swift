import Foundation

/// 011h-1：把 011i/011j 的真实每日定时自评计划（仅 scheduledAt 非空者）对照到每日回顾的
/// 提示完成列表。新记录按 scheduledPromptEventID 精确对应；该字段出现前的旧记录只能用
/// 仍为 active 的定时自评、已 resolved 且 createdAt 不早于计划时点来推断，不能把跳过或
/// 睡眠回答计为完成。这里不读取系统通知是否送达，也不读取设置变更史。
public enum ScheduledSelfRatingReviewPrompts {
    public static func make(
        schedule: ScheduledSelfRatingState?,
        ratings: [SubjectiveRatingRecord],
        asOf: Date,
        calendar: Calendar = .current
    ) -> [PhoneStatusPromptCompletion] {
        guard let schedule else { return [] }
        let due: [(planID: String, promptID: String, scheduledAt: Date)] = schedule.decisions
            .compactMap { decision in
                guard let scheduledAt = decision.scheduledAt else { return nil }
                return (decision.plan.id,
                        ScheduledSelfRatingNotificationContract.promptEventID(forPlanID: decision.plan.id),
                        scheduledAt)
            }
            .sorted {
                if $0.scheduledAt != $1.scheduledAt { return $0.scheduledAt < $1.scheduledAt }
                return $0.promptID < $1.promptID
            }
        guard !due.isEmpty else { return [] }
        let active = ratings.filter { $0.state == .active && $0.createdAt <= asOf }
        var completedByPrompt: [String: Date] = [:]
        for prompt in due {
            if let exact = active
                .filter({ $0.context == .scheduledPrompt && $0.scheduledPromptEventID == prompt.promptID })
                .map(\.createdAt).min() {
                completedByPrompt[prompt.promptID] = exact
            }
        }
        // 旧 payload 缺失 scheduledPromptEventID：仅当计划已 resolved 且没有精确关联记录时推断。
        let resolved = Set(schedule.resolvedPlanIDs)
        let unlinked = active
            .filter { $0.context == .scheduledPrompt && $0.scheduledPromptEventID == nil }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
        for record in unlinked {
            let candidates = due.filter {
                $0.scheduledAt <= record.createdAt && resolved.contains($0.planID)
                    && completedByPrompt[$0.promptID] == nil
            }
            guard let match = candidates.last else { continue }
            completedByPrompt[match.promptID] = record.createdAt
        }
        return due.map {
            PhoneStatusPromptCompletion(id: $0.promptID, dueAt: $0.scheduledAt, completedAt: completedByPrompt[$0.promptID])
        }
    }
}
