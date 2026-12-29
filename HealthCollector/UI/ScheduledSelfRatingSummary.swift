import Foundation
import UserNotifications
import HealthSyncCore

/// DEF-011-006：页面只能把“已启用、权限可送达且确有成功提交记录”的未来提醒称作下一次。
/// 关闭后 coordinator 会保留本地计划但清空 submittedNotificationIdentifiers；
/// 这里刻意不从 decisions 推断下一次，避免把未提交的本地计划显示成已安排通知。
enum ScheduledSelfRatingSummaryPresentation {
    static func canDeliver(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral:
            return true
        default:
            return false
        }
    }

    static func nextSubmittedReminderDate(
        schedule: ScheduledSelfRatingState?,
        isEnabled: Bool,
        authorizationStatus: UNAuthorizationStatus,
        now: Date = .now
    ) -> Date? {
        guard isEnabled, canDeliver(authorizationStatus), let schedule else { return nil }
        return schedule.submittedNotificationIdentifiers
            .compactMap { ScheduledSelfRatingNotificationContract.scheduledAt(fromReminderIdentifier: $0) }
            .filter { $0 > now }
            .min()
    }
}
