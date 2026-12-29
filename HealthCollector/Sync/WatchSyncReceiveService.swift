import Foundation
import HealthSyncCore

enum WatchServerActivationState: Equatable {
    case unsupported
    case notActivated
    case inactive
    case activated
}

/// iPhone 端 WCSession 的最小抽象，便于接收服务单测不依赖真实配对。
@MainActor
protocol WatchSyncServerSession: AnyObject {
    var activationState: WatchServerActivationState { get }
    var isPaired: Bool { get }
    var isWatchAppInstalled: Bool { get }
    var onReceiveFile: ((Data, [String: Any]?) -> Void)? { get set }
    var onReceiveState: (([String: Any]) -> Void)? { get set }
    var onActivated: (() -> Void)? { get set }

    func activate()
    func sendAck(_ ack: SyncAck) throws
    /// 除 transferUserInfo 外的可靠回执通道：走 applicationContext。
    func updateAckContext(_ ack: SyncAck) throws
    /// 尝试刷新 WCSession 的安装态缓存；同步返回是否发起刷新。
    @discardableResult
    func refreshSession() -> Bool
}

/// iPhone 端接收服务：文件批次落收件箱，状态快照落状态库。
///
/// 成功收到批次不会立刻回执；只有导入流水线确认合并后，才由上层调
/// `acknowledge(batchIDs:deviceID:)`。解码/落盘失败则立即回执拒绝原因。
@MainActor
final class WatchSyncReceiveService {
    private let session: WatchSyncServerSession
    private let inbox: WatchSyncInboxStore
    private let statusStore: WatchSyncStatusStore

    private(set) var lastError: String?
    private(set) var lastReceivedAt: Date?
    private(set) var lastState: WatchSyncState?
    /// 最近一次回执投递失败原因；为空表示两条通道都成功写入系统队列。
    private(set) var lastAckDeliveryError: String?
    /// 最近一次回执时系统的安装态缓存仍报「未安装」（真机已知假象，仅作诊断）。
    private(set) var lastDeliveryInstallStateStale = false
    var onBatchReceived: ((WatchSyncBatch) -> Void)?
    /// 收到手表状态快照后回调，用于对手表仍认为未确认的批次补发累计回执。
    var onStateSnapshot: ((WatchSyncState) -> Void)?
    /// 回执投递失败（含系统报告手表 App 未安装）时回调，用于触发会话自愈。
    var onAckDeliveryFailure: (() -> Void)?
    /// WCSession 重新激活完成后的回调。
    var onSessionActivated: (() -> Void)?

    init(
        session: WatchSyncServerSession,
        inbox: WatchSyncInboxStore,
        statusStore: WatchSyncStatusStore
    ) {
        self.session = session
        self.inbox = inbox
        self.statusStore = statusStore
    }

    func activate() {
        session.onReceiveFile = { [weak self] data, metadata in
            guard let self else { return }
            Task { @MainActor in
                await self.handleReceivedFileData(data, metadata: metadata)
            }
        }
        session.onReceiveState = { [weak self] context in
            guard let self else { return }
            Task { @MainActor in
                await self.handleStateContext(context)
            }
        }
        session.onActivated = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.lastError = nil
                self.onSessionActivated?()
            }
        }
        session.activate()
    }

    /// 处理收到的批次文件；文件内容已在 delegate 回调内读出。
    func handleReceivedFileData(_ data: Data, metadata: [String: Any]?) async {
        let batch: WatchSyncBatch
        do {
            batch = try HealthSyncCodec.decodeBatch(from: data)
        } catch {
            lastError = "decodeBatchFailed: " + String(describing: error)
            rejectFromMetadata(metadata, reason: rejectionReason(for: error))
            return
        }

        do {
            _ = try await inbox.ingest(batch)
            lastReceivedAt = .now
            lastError = nil
            onBatchReceived?(batch)
        } catch {
            lastError = "ingestBatchFailed: " + error.localizedDescription
            rejectFromMetadata(metadata, reason: .storageFailed)
        }
    }

    /// 处理 applicationContext 中的手表状态快照。
    func handleStateContext(_ context: [String: Any]) async {
        guard let state = HealthSyncWire.decodeState(from: context) else {
            lastError = "invalidStateContext"
            return
        }
        do {
            try await statusStore.save(state)
            lastState = state
            lastReceivedAt = .now
            lastError = nil
            onStateSnapshot?(state)
        } catch {
            lastError = "saveStateFailed: " + error.localizedDescription
        }
    }

    /// 导入合并成功后回执；失败抛出，由上层决定重试。
    func acknowledge(batchIDs: [String], deviceID: String) throws {
        guard !batchIDs.isEmpty else { return }
        try sendAck(deviceID: deviceID, ackedBatchIDs: batchIDs, rejected: [])
    }

    /// 导入判定失败（不可重试）后回执拒绝，避免手表无限重发。
    func reject(batchIDs: [String], deviceID: String, reason: SyncRejectionReason) throws {
        guard !batchIDs.isEmpty else { return }
        let rejected = batchIDs.map { SyncRejectedBatch(batchID: $0, reason: reason) }
        try sendAck(deviceID: deviceID, ackedBatchIDs: [], rejected: rejected)
    }

    // MARK: - 内部

    private func rejectFromMetadata(_ metadata: [String: Any]?, reason: SyncRejectionReason) {
        guard let batchID = metadata?[HealthSyncWire.batchIDKey] as? String,
              let deviceID = metadata?[HealthSyncWire.deviceIDKey] as? String else { return }
        do {
            try sendAck(
                deviceID: deviceID,
                ackedBatchIDs: [],
                rejected: [SyncRejectedBatch(batchID: batchID, reason: reason)]
            )
        } catch {
            lastError = "sendRejectionFailed: " + error.localizedDescription
        }
    }

    private func sendAck(
        deviceID: String,
        ackedBatchIDs: [String],
        rejected: [SyncRejectedBatch]
    ) throws {
        let ack = SyncAck(
            deviceID: deviceID,
            ackedBatchIDs: ackedBatchIDs,
            rejected: rejected
        )
        try ack.validate()
        try session.sendAck(ack)
        // 2026-12-03 真机：transferUserInfo 回执曾连续丢失（手表队列已导入却始终不删），
        // 因此额外写一份到 applicationContext；两条通道都幂等，手表按 batchID 去重。
        do {
            try session.updateAckContext(ack)
            lastAckDeliveryError = nil
        } catch {
            // 2026-12-04 真机：系统安装态缓存自发失效（installed=false）后，
            // applicationContext 被丢弃并抛错，transferUserInfo 静默丢失。
            lastAckDeliveryError = "ackContextFailed: " + error.localizedDescription
            onAckDeliveryFailure?()
        }
        // 2026-12-08 真机：isWatchAppInstalled 会自发变 false（系统安装态缓存假象），
        // 上一次带这个假标志时，每条回执都被额外标记失败并触发一轮重激活自愈。
        // 真正的投递结果已由上面两条通道的抛错反映；这里只保留状态供诊断读取，
        // 不再单凭该标志判失败或触发自愈。
        if !session.isWatchAppInstalled {
            lastDeliveryInstallStateStale = true
        } else {
            lastDeliveryInstallStateStale = false
        }
    }

    private func rejectionReason(for error: any Error) -> SyncRejectionReason {
        if let validation = error as? HealthSyncValidationError,
           case .unsupportedContractVersion = validation {
            return .unsupportedContractVersion
        }
        return .invalidPayload
    }
}