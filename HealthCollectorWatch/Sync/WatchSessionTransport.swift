import Foundation
import HealthSyncCore
import WatchConnectivity

enum WatchSessionActivationState: Equatable {
    case unsupported
    case notActivated
    case inactive
    case activated
}

enum WatchConnectivityTransportError: LocalizedError {
    case invalidPayload

    var errorDescription: String? { "提醒消息无效" }
}

/// 手表端 WCSession 的最小抽象，便于 coordinator 单测不依赖真实配对。
@MainActor
protocol WatchSessionTransport: AnyObject {
    var activationState: WatchSessionActivationState { get }
    var outstandingFileCount: Int { get }
    var onAck: ((SyncAck) -> Void)? { get set }
    var onPhoneStatus: ((PhoneWatchStatusMessage) -> Void)? { get set }
    var onDeviceNotification: ((DeviceNotificationSyncMessage) -> Void)? { get set }
    var onReachabilityChanged: (() -> Void)? { get set }
    var onFileTransferFinished: ((String, String?) -> Void)? { get set }
    var onActivated: (() -> Void)? { get set }

    func activate()
    func updateApplicationContext(_ context: [String: Any]) throws
    func transferFile(at url: URL, metadata: [String: Any]) throws
}

/// 真实 WCSession 适配器：只做信封收发与状态映射，不含业务。
@MainActor
final class WCSessionWatchTransport: NSObject, WatchSessionTransport, WCSessionDelegate {
    private let session: WCSession
    private let diagnosticsDirectory: URL?
    var onAck: ((SyncAck) -> Void)?
    /// 011f-1：手机下发的当前状态；revision 门控与持久化由 dashboard store 负责。
    var onPhoneStatus: ((PhoneWatchStatusMessage) -> Void)?
    /// DEF-011-001：手机下发的单轮提醒、对端评分或设备账本。
    var onDeviceNotification: ((DeviceNotificationSyncMessage) -> Void)?
    var onReachabilityChanged: (() -> Void)?
    var onFileTransferFinished: ((String, String?) -> Void)?
    var onActivated: (() -> Void)?
    private(set) var lastActivationError: String?

    init(
        session: WCSession = .default,
        diagnosticsDirectory: URL? = WCSessionWatchTransport.defaultDiagnosticsDirectory()
    ) {
        self.session = session
        self.diagnosticsDirectory = diagnosticsDirectory
        super.init()
    }

    nonisolated static func defaultDiagnosticsDirectory() -> URL {
        WatchPendingQueue.defaultDirectory()
            .deletingLastPathComponent()
            .appendingPathComponent("diagnostics", isDirectory: true)
    }

    var activationState: WatchSessionActivationState {
        guard WCSession.isSupported() else { return .unsupported }
        switch session.activationState {
        case .activated: return .activated
        case .inactive: return .inactive
        case .notActivated: return .notActivated
        @unknown default: return .notActivated
        }
    }

    var outstandingFileCount: Int {
        session.outstandingFileTransfers.count
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        session.delegate = self
        session.activate()
    }

    func updateApplicationContext(_ context: [String: Any]) throws {
        try session.updateApplicationContext(context)
    }

    func transferFile(at url: URL, metadata: [String: Any]) throws {
        _ = session.transferFile(url, metadata: metadata)
    }

    var isReachable: Bool { session.isReachable }

    /// 请求交给系统队列后即返回，不把它当成已送达；跨端去重由设备账本负责。
    func sendDeviceNotification(_ message: DeviceNotificationSyncMessage) throws {
        guard message.isValid else { throw WatchConnectivityTransportError.invalidPayload }
        let payload = try HealthSyncWire.deviceNotificationUserInfo(for: message)
        session.transferUserInfo(payload)
        log("deviceNotificationSent", detail: "kind=\(message.kind.rawValue) sender=\(message.sender.rawValue)")
    }

    // MARK: - WCSessionDelegate

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let errorDescription = error?.localizedDescription
        Task { @MainActor in
            self.lastActivationError = errorDescription
            self.log("activation", detail: "state=\(activationState.rawValue) error=\(errorDescription ?? "none")")
            if activationState == .activated {
                self.onActivated?()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let notification = HealthSyncWire.decodeDeviceNotification(from: userInfo) {
            Task { @MainActor in
                self.log("deviceNotificationUserInfoReceived", detail: "kind=\(notification.kind.rawValue)")
                self.onDeviceNotification?(notification)
            }
            return
        }
        if let message = HealthSyncWire.decodePhoneStatus(from: userInfo) {
            Task { @MainActor in
                self.log("phoneStatusUserInfoReceived", detail: "revision=\(message.revision) state=\(message.snapshot.status.rawValue)")
                self.onPhoneStatus?(message)
            }
            return
        }
        guard let ack = HealthSyncWire.decodeAck(from: userInfo) else { return }
        Task { @MainActor in
            self.log("ackUserInfoReceived", detail: "acked=\(ack.ackedBatchIDs.count)")
            self.onAck?(ack)
        }
    }

    /// iPhone 除 transferUserInfo 外还会把回执写入 applicationContext（更可靠的补发通道）。
    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        if let notification = HealthSyncWire.decodeDeviceNotification(from: applicationContext) {
            Task { @MainActor in
                self.log("deviceNotificationContextReceived", detail: "kind=\(notification.kind.rawValue)")
                self.onDeviceNotification?(notification)
            }
            return
        }
        if let message = HealthSyncWire.decodePhoneStatus(from: applicationContext) {
            Task { @MainActor in
                self.log("phoneStatusContextReceived", detail: "revision=\(message.revision) state=\(message.snapshot.status.rawValue)")
                self.onPhoneStatus?(message)
            }
            return
        }
        guard let ack = HealthSyncWire.decodeAck(from: applicationContext) else { return }
        Task { @MainActor in
            self.log("ackContextReceived", detail: "acked=\(ack.ackedBatchIDs.count)")
            self.onAck?(ack)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didFinish fileTransfer: WCSessionFileTransfer,
        error: (any Error)?
    ) {
        let batchID = fileTransfer.file.metadata?[HealthSyncWire.batchIDKey] as? String
        let errorDescription = error?.localizedDescription
        guard let batchID else { return }
        Task { @MainActor in
            self.log(
                "fileTransferFinished",
                detail: "batchID=\(batchID) error=\(errorDescription ?? "none")"
            )
            self.onFileTransferFinished?(batchID, errorDescription)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.log("reachabilityChanged", detail: "reachable=\(reachable)")
            self.onReachabilityChanged?()
        }
    }

    // MARK: - 诊断

    private func log(_ kind: String, detail: String?) {
        guard let diagnosticsDirectory else { return }
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "watch", kind: kind, detail: detail),
            toDirectory: diagnosticsDirectory
        )
    }
}
