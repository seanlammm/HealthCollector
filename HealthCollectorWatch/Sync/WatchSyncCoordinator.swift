import Foundation
import HealthSyncCore

/// 手表端发送协调器：状态走 applicationContext，批次文件走 transferFile，
/// iPhone 回执走 transferUserInfo（由手机端发起、手表在 delegate 中接收）。
///
/// 批次只有收到回执后才从队列删除；传输失败或未激活都保留队列等待重试。
@MainActor
final class WatchSyncCoordinator {
    let deviceID: String
    private let queue: WatchPendingQueue
    private let session: WatchSessionTransport
    private let statusProvider: @MainActor () async -> WatchSyncState
    private let maxBatchesPerFlush: Int
    private let sendRetryInterval: TimeInterval
    private let maxRetryInterval: TimeInterval
    private let diagnosticsDirectory: URL?

    private(set) var isFlushing = false
    private(set) var lastError: String?
    private(set) var lastAckAt: Date?

    init(
        deviceID: String,
        queue: WatchPendingQueue,
        session: WatchSessionTransport,
        maxBatchesPerFlush: Int = 64,
        sendRetryInterval: TimeInterval = 300,
        maxRetryInterval: TimeInterval = 2 * 60 * 60,
        diagnosticsDirectory: URL? = nil,
        statusProvider: @escaping @MainActor () async -> WatchSyncState
    ) {
        self.deviceID = deviceID
        self.queue = queue
        self.session = session
        self.maxBatchesPerFlush = maxBatchesPerFlush
        self.sendRetryInterval = sendRetryInterval
        self.maxRetryInterval = maxRetryInterval
        self.diagnosticsDirectory = diagnosticsDirectory
        self.statusProvider = statusProvider
        bindSession()
    }

    /// 激活会话；已激活时立即发送一次状态并尝试清空待发批次。
    func activate() async {
        session.activate()
        if session.activationState == .activated {
            await flush()
        }
    }

    /// 发送待发批次，随后刷新状态快照。
    ///
    /// 2026-12-03 真机发现：WCSession 的 `outstandingFileTransfers` 在 iPhone 长时间休眠/
    /// 被杀后可能一直不回落，旧逻辑按它算可用槽位会把队列永久卡死（7 批待发、只反复
    /// 重发 2 个旧批），因此改为按「最近发送时间」节流。
    ///
    /// 2026-12-08 真机又发现第二层卡死：用「未回执批次数 < maxInFlightBatches」算可用槽位，
    /// 当 iPhone 锁屏 8 小时收不到回执时，窗口会被同样几批永久占满——通宵实测 16 批新数据
    /// 从未发出，而旧 6 批被重发 18 份。现在改为**窗口滑动**：未回执不影响新批次发送，
    /// 只对同一批做指数退避（`sendRetryInterval` 起、每次翻倍、上限 `maxRetryInterval`）。
    /// iPhone 侧按 batchID 幂等去重，重复投递只耗流量不产生重复样本。
    func flush() async {
        guard !isFlushing else { return }
        guard session.activationState == .activated else {
            lastError = "sessionNotActivated"
            return
        }
        isFlushing = true
        defer { isFlushing = false }

        let now = Date()
        let entries = await queue.pendingEntries()
        let eligible = entries.filter { entry in
            guard let lastSentAt = entry.lastSentAt else { return true }
            return now.timeIntervalSince(lastSentAt) >= retryDelay(attempts: entry.attemptCount)
        }
        let limit = min(maxBatchesPerFlush, eligible.count)
        guard limit > 0 else {
            await sendState()
            return
        }

        var sentIDs: [String] = []
        for entry in eligible.prefix(limit) {
            guard let url = await queue.batchFileURL(for: entry.batchID) else { continue }
            let metadata: [String: Any] = [
                HealthSyncWire.typeKey: HealthSyncWire.batchType,
                HealthSyncWire.batchIDKey: entry.batchID,
                HealthSyncWire.deviceIDKey: deviceID,
                HealthSyncWire.contractVersionKey: HealthSyncContract.version
            ]
            do {
                try session.transferFile(at: url, metadata: metadata)
                sentIDs.append(entry.batchID)
                lastError = nil
            } catch {
                lastError = "transferFileFailed: " + error.localizedDescription
                break
            }
        }
        if !sentIDs.isEmpty {
            _ = try? await queue.markSent(batchIDs: sentIDs, at: now)
            let stats = await queue.stats()
            log("flush", detail: "sent=\(sentIDs.count) pending=\(stats.batchCount)")
        }
        await sendState()
    }

    /// 同一批的重试退避：从未发送过（attempts=0）立即发；发过 n 次后等
    /// `sendRetryInterval` × 2^(n-1)，上限 `maxRetryInterval`（2 小时）。
    private func retryDelay(attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        let exponent = min(attempts - 1, 8)
        return min(sendRetryInterval * pow(2, Double(exponent)), maxRetryInterval)
    }

    /// 应用 iPhone 回执；只处理本机 deviceID，重复回执幂等。
    func handleAck(_ ack: SyncAck) async {
        log(
            "ackReceived",
            detail: "acked=\(ack.ackedBatchIDs.count) rejected=\(ack.rejected.count) device=\(ack.deviceID.prefix(8))"
        )
        do {
            try ack.validate()
        } catch {
            lastError = "invalidAck: " + String(describing: error)
            log("ackInvalid", detail: String(describing: error))
            return
        }
        guard ack.deviceID == deviceID else {
            lastError = "ackDeviceMismatch"
            log("ackDeviceMismatch", detail: "ack=\(ack.deviceID.prefix(8)) local=\(deviceID.prefix(8))")
            return
        }
        let rejectedIDs = ack.rejected.map(\.batchID)
        do {
            let removed = try await queue.acknowledge(batchIDs: ack.ackedBatchIDs)
            _ = try await queue.discard(batchIDs: rejectedIDs)
            lastAckAt = ack.serverTime
            lastError = rejectedIDs.isEmpty ? nil : "batchRejected:" + String(rejectedIDs.count)
            let stats = await queue.stats()
            log("ackApplied", detail: "removed=\(removed) remaining=\(stats.batchCount)")
        } catch {
            lastError = "applyAckFailed: " + error.localizedDescription
            log("ackApplyFailed", detail: error.localizedDescription)
            return
        }
        await sendState()
        await flush()
    }

    // MARK: - 诊断

    /// 回执链路诊断：只记计数/状态，不含健康数值。
    private func log(_ kind: String, detail: String?) {
        guard let diagnosticsDirectory else { return }
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "watch", kind: kind, detail: detail),
            toDirectory: diagnosticsDirectory
        )
    }

    /// 文件传输完成回调：成功无需处理（等回执），失败清除发送标记并保留队列，下一轮立即重试。
    func handleFileTransferFinished(batchID: String, errorDescription: String?) async {
        guard let errorDescription else { return }
        lastError = "fileTransferFailed(" + batchID + "): " + errorDescription
        _ = try? await queue.clearSent(batchIDs: [batchID])
    }

    // MARK: - 内部

    private func bindSession() {
        session.onAck = { [weak self] ack in
            guard let self else { return }
            Task { @MainActor in
                await self.handleAck(ack)
            }
        }
        session.onFileTransferFinished = { [weak self] batchID, errorDescription in
            guard let self else { return }
            Task { @MainActor in
                await self.handleFileTransferFinished(batchID: batchID, errorDescription: errorDescription)
            }
        }
        session.onActivated = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.flush()
            }
        }
    }

    private func sendState() async {
        let state = await statusProvider()
        do {
            let context = try HealthSyncWire.stateContext(for: state)
            try session.updateApplicationContext(context)
        } catch {
            lastError = "sendStateFailed: " + error.localizedDescription
        }
    }
}
