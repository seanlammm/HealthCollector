import Foundation

/// iPhone 端 WCSession 自愈策略。
///
/// 2026-12-04 真机：WCSession 的「手表 App 已安装」缓存会在长时间空闲后自发
/// 变成 false（配对正常、文件仍能从手表送来），此后所有 iPhone→手表回执都被
/// 系统丢弃，手表队列永不收敛。这里按节流重新激活会话，并在重激活完成后用
/// 台账里的已处理批次补发累计回执；若刷新无效，则由上层把状态暴露给用户
/// （数据不会丢：导入仍幂等，手表队列在回执恢复后自动清空）。
@MainActor
final class WatchSessionRecoveryController {
    static let defaultMinInterval: TimeInterval = 120

    private let minInterval: TimeInterval
    private let now: () -> Date
    private let refreshSession: () -> Bool
    private let resendAcknowledgements: () async -> Void

    private(set) var lastRefreshAt: Date?
    private(set) var refreshRequestCount = 0
    private(set) var resendCount = 0
    private(set) var skippedByThrottleCount = 0

    init(
        minInterval: TimeInterval = WatchSessionRecoveryController.defaultMinInterval,
        now: @escaping () -> Date = Date.init,
        refreshSession: @escaping () -> Bool,
        resendAcknowledgements: @escaping () async -> Void
    ) {
        self.minInterval = minInterval
        self.now = now
        self.refreshSession = refreshSession
        self.resendAcknowledgements = resendAcknowledgements
    }

    /// 请求刷新会话；节流窗口内或底层拒绝时返回 false。
    @discardableResult
    func requestRefresh() -> Bool {
        if let last = lastRefreshAt, now().timeIntervalSince(last) < minInterval {
            skippedByThrottleCount += 1
            return false
        }
        guard refreshSession() else { return false }
        lastRefreshAt = now()
        refreshRequestCount += 1
        return true
    }

    /// 会话重新激活完成后补发累计回执。
    func sessionDidActivate() async {
        resendCount += 1
        await resendAcknowledgements()
    }
}
