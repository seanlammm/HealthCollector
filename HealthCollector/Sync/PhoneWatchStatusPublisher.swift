import Foundation
import HealthSyncCore

/// 011f-1：手机作为唯一权威来源，为每次保存生成单调递增的 revision。
/// revision 在发送前写入偏好设置；进程重启后继续递增，手表端据此拒绝旧包。
@MainActor
final class PhoneWatchStatusPublisher {
    static let defaultRevisionKey = "HealthCollector.phoneWatchStatus.revision"

    private let defaults: UserDefaults
    private let revisionKey: String
    private let deliver: (PhoneWatchStatusMessage) -> Void
    private(set) var latestMessage: PhoneWatchStatusMessage?

    init(
        defaults: UserDefaults = .standard,
        revisionKey: String = PhoneWatchStatusPublisher.defaultRevisionKey,
        deliver: @escaping (PhoneWatchStatusMessage) -> Void
    ) {
        self.defaults = defaults
        self.revisionKey = revisionKey
        self.deliver = deliver
    }

    @discardableResult
    func publish(stored: PhoneStatusStoredSnapshot) -> PhoneWatchStatusMessage {
        publish(snapshot: WatchComplicationSnapshot(assessment: stored.data.assessment))
    }

    @discardableResult
    func publish(snapshot: WatchComplicationSnapshot) -> PhoneWatchStatusMessage {
        let persisted = (defaults.object(forKey: revisionKey) as? NSNumber)?.int64Value ?? 0
        let previous = max(persisted, latestMessage?.revision ?? 0)
        let next: Int64 = previous == .max ? 1 : previous + 1
        defaults.set(NSNumber(value: next), forKey: revisionKey)
        let message = PhoneWatchStatusMessage(revision: next, snapshot: snapshot)
        latestMessage = message
        deliver(message)
        return message
    }

    /// 会话激活、手表恢复连接时重发最新同一 revision；接收端幂等忽略重复。
    func resendLatest() {
        guard let latestMessage else { return }
        deliver(latestMessage)
    }
}
