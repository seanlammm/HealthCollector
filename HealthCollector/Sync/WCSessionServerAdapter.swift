import Foundation
import HealthSyncCore
import WatchConnectivity

/// 真实 WCSession 的 iPhone 适配器；delegate 回调内先读出文件内容，
/// 因为系统在回调返回后会回收 Documents/Inbox 中的临时文件。
@MainActor
final class WCSessionServerAdapter: NSObject, WatchSyncServerSession, WCSessionDelegate {
    private let session: WCSession
    private let diagnosticsDirectory: URL?
    var onReceiveFile: ((Data, [String: Any]?) -> Void)?
    var onReceiveState: (([String: Any]) -> Void)?
    var onActivated: (() -> Void)?
    var onWatchStateChanged: (() -> Void)?
    var onReachabilityChanged: (() -> Void)?
    /// DEF-011-001：手表的提醒/评分/账本经 userInfo 队列到达；只在主线程处理。
    var onDeviceNotification: ((DeviceNotificationSyncMessage) -> Void)?
    /// 收到文件时若系统仍报告「手表 App 未安装」，说明安装态缓存失效，
    /// 回执通道会被系统丢弃；用该回调触发重新激活尝试。
    var onInstallStateStale: (() -> Void)?
    private(set) var lastActivationError: String?
    private(set) var refreshAttemptCount = 0

    init(
        session: WCSession = .default,
        diagnosticsDirectory: URL? = WCSessionServerAdapter.defaultDiagnosticsDirectory()
    ) {
        self.session = session
        self.diagnosticsDirectory = diagnosticsDirectory
        super.init()
    }

    nonisolated static func defaultDiagnosticsDirectory() -> URL {
        WatchSyncInboxStore.defaultDirectory()
            .deletingLastPathComponent()
            .appendingPathComponent("diagnostics", isDirectory: true)
    }

    var activationState: WatchServerActivationState {
        guard WCSession.isSupported() else { return .unsupported }
        switch session.activationState {
        case .activated: return .activated
        case .inactive: return .inactive
        case .notActivated: return .notActivated
        @unknown default: return .notActivated
        }
    }

    var isPaired: Bool {
        session.isPaired
    }

    var isWatchAppInstalled: Bool {
        session.isWatchAppInstalled
    }

    var isReachable: Bool { session.isReachable }

    /// 配对正常但系统报告手表 App 未安装：可能真是卸载，也可能是缓存失效。
    var isInstallStateStale: Bool {
        guard WCSession.isSupported() else { return false }
        return session.isPaired && !session.isWatchAppInstalled
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        session.delegate = self
        session.activate()
    }

    /// 尝试刷新 WCSession 的安装态缓存。
    ///
    /// 2026-12-03/04 真机：配对正常、手表 App 确实安装且能持续发文件，但
    /// iPhone 侧 isWatchAppInstalled 自发变 false 后，所有 iPhone→手表回执
    /// 都被系统丢弃（ackContextFailed: Watch app is not installed.），
    /// 重新启动 App 也不恢复。这里再次调用 activate 是最小代价的刷新动作；
    /// 是否真正刷新由真机诊断确认，无效时上层降级为提示用户重装手表 App。
    @discardableResult
    func refreshSession() -> Bool {
        guard WCSession.isSupported() else { return false }
        refreshAttemptCount += 1
        log(
            "sessionRefreshRequested",
            detail: "attempt=\(refreshAttemptCount) state=\(session.activationState.rawValue) paired=\(session.isPaired) installed=\(session.isWatchAppInstalled)"
        )
        session.activate()
        return true
    }

    func sendAck(_ ack: SyncAck) throws {
        let userInfo = try HealthSyncWire.ackUserInfo(for: ack)
        session.transferUserInfo(userInfo)
        log("ackSent", detail: describe(ack))
    }

    func updateAckContext(_ ack: SyncAck) throws {
        let payload = try HealthSyncWire.ackUserInfo(for: ack)
        do {
            try session.updateApplicationContext(payload)
            log("ackContextSent", detail: describe(ack))
        } catch {
            log("ackContextFailed", detail: error.localizedDescription + " | " + describe(ack))
            throw error
        }
    }

    /// 011f-1：手机当前状态走可靠的 userInfo 队列；不回写 applicationContext，避免覆盖回执。
    func sendPhoneStatus(_ message: PhoneWatchStatusMessage) throws {
        guard message.isValid else { return }
        let userInfo = try HealthSyncWire.phoneStatusUserInfo(for: message)
        session.transferUserInfo(userInfo)
        log(
            "phoneStatusSent",
            detail: "revision=\(message.revision) state=\(message.snapshot.status.rawValue) paired=\(session.isPaired) installed=\(session.isWatchAppInstalled) outstandingUserInfo=\(session.outstandingUserInfoTransfers.count)"
        )
    }

    /// 提醒消息与现有健康批次走不同的 typeKey，不会混入同步入站处理。
    func sendDeviceNotification(_ message: DeviceNotificationSyncMessage) throws {
        guard message.isValid else { return }
        let userInfo = try HealthSyncWire.deviceNotificationUserInfo(for: message)
        session.transferUserInfo(userInfo)
        log("deviceNotificationSent", detail: "kind=\(message.kind.rawValue) sender=\(message.sender.rawValue) round=\(message.roundID ?? message.intent?.id ?? "snapshot") reachable=\(session.isReachable)")
    }

    // MARK: - 诊断

    private func log(_ kind: String, detail: String?) {
        guard let diagnosticsDirectory else { return }
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "iphone", kind: kind, detail: detail),
            toDirectory: diagnosticsDirectory
        )
    }

    /// 回执诊断只记计数与 WCSession 状态，不记健康数值。
    private func describe(_ ack: SyncAck) -> String {
        var parts = [
            "acked=\(ack.ackedBatchIDs.count)",
            "rejected=\(ack.rejected.count)",
            "state=\(session.activationState.rawValue)",
            "paired=\(session.isPaired)",
            "installed=\(session.isWatchAppInstalled)",
            "outstandingUserInfo=\(session.outstandingUserInfoTransfers.count)",
            "outstandingFile=\(session.outstandingFileTransfers.count)"
        ]
        if let last = ack.ackedBatchIDs.last {
            parts.append("lastAckID=\(last)")
        }
        return parts.joined(separator: " ")
    }

    // MARK: - WCSessionDelegate

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let errorDescription = error?.localizedDescription
        let installed = session.isWatchAppInstalled
        let paired = session.isPaired
        Task { @MainActor in
            self.lastActivationError = errorDescription
            self.log(
                "activation",
                detail: "state=\(activationState.rawValue) paired=\(paired) installed=\(installed) error=\(errorDescription ?? "none")"
            )
            if activationState == .activated {
                self.onActivated?()
            }
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let installed = session.isWatchAppInstalled
        let paired = session.isPaired
        Task { @MainActor in
            self.log("watchStateChanged", detail: "paired=\(paired) installed=\(installed)")
            self.onWatchStateChanged?()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let data = try? Data(contentsOf: file.fileURL) else { return }
        let metadata = file.metadata
        let installed = session.isWatchAppInstalled
        let paired = session.isPaired
        let batchID = metadata?[HealthSyncWire.batchIDKey] as? String ?? "nil"
        Task { @MainActor in
            self.log(
                "fileReceived",
                detail: "bytes=\(data.count) paired=\(paired) installed=\(installed) batchID=\(batchID)"
            )
            if paired && !installed {
                self.onInstallStateStale?()
            }
            self.onReceiveFile?(data, metadata)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.onReceiveState?(applicationContext)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let message = HealthSyncWire.decodeDeviceNotification(from: userInfo) else { return }
        Task { @MainActor in
            self.log("deviceNotificationReceived", detail: "kind=\(message.kind.rawValue) sender=\(message.sender.rawValue) round=\(message.roundID ?? message.intent?.id ?? "snapshot")")
            self.onDeviceNotification?(message)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.log("reachabilityChanged", detail: "reachable=\(reachable)")
            self.onReachabilityChanged?()
        }
    }
}
