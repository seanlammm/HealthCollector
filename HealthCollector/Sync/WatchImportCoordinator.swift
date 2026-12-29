import Foundation
import HealthSyncCore

/// iPhone 端导入调度：串行处理收件箱，导出快照期间排队，成功后回执并清收件箱。
///
/// 失败语义：
/// - 校验/映射失败：整批拒绝并回执 rejected，然后删除收件，避免毒批无限重试。
/// - 存储失败：不回执、不删收件，保留待下次重试。
/// - 回执失败：批次已入库，收件保留；下次按台账认出已导入，只补回执。
@MainActor
final class WatchImportCoordinator {
    typealias ExportBusyProvider = @MainActor () -> Bool
    typealias EffectiveImportEvaluator = @MainActor (WatchImportResult) async -> LiveStatusRefreshOutcome

    private let inbox: WatchSyncInboxStore
    private let receiveService: WatchSyncReceiveService
    private let importer: WatchBatchImporter
    private let ledger: WatchDeviceSyncStore
    private let eventLog: WatchSyncEventLog
    private var exportBusyProvider: ExportBusyProvider
    private let sleep: (UInt64) async -> Void
    private let exportWaitAttempts: Int
    private let exportWaitIntervalNanoseconds: UInt64
    /// 同一份「按台账补发的累计回执」在窗口内不重复发送；0 表示不去重。
    private let acknowledgePendingMinimumInterval: TimeInterval
    private let now: () -> Date
    /// 只在收件导入确实写入手机库、并已回执/记事件后调用；评估失败不回滚导入。
    private let onEffectiveImport: EffectiveImportEvaluator?
    private var lastPendingAckSignature: [String: String] = [:]
    private var lastPendingAckAt: [String: Date] = [:]
    private var processingWaiters: [CheckedContinuation<Void, Never>] = []

    private(set) var isProcessing = false
    private var rerunRequested = false
    private(set) var lastError: String?
    private(set) var lastImportAt: Date?
    private(set) var lastResult: WatchImportResult?
    private(set) var effectiveImportCount = 0
    private(set) var effectiveEvaluationSuccessCount = 0
    private(set) var lastEffectiveImportEvaluation: LiveStatusRefreshOutcome?

    init(
        inbox: WatchSyncInboxStore,
        receiveService: WatchSyncReceiveService,
        importer: WatchBatchImporter,
        ledger: WatchDeviceSyncStore,
        eventLog: WatchSyncEventLog,
        exportBusyProvider: @escaping ExportBusyProvider = { false },
        sleep: @escaping (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        exportWaitAttempts: Int = 60,
        exportWaitIntervalNanoseconds: UInt64 = 1_000_000_000,
        acknowledgePendingMinimumInterval: TimeInterval = 0,
        now: @escaping () -> Date = Date.init,
        onEffectiveImport: EffectiveImportEvaluator? = nil
    ) {
        self.inbox = inbox
        self.receiveService = receiveService
        self.importer = importer
        self.ledger = ledger
        self.eventLog = eventLog
        self.exportBusyProvider = exportBusyProvider
        self.sleep = sleep
        self.exportWaitAttempts = exportWaitAttempts
        self.exportWaitIntervalNanoseconds = exportWaitIntervalNanoseconds
        self.acknowledgePendingMinimumInterval = acknowledgePendingMinimumInterval
        self.now = now
        self.onEffectiveImport = onEffectiveImport
    }

    func bindExportBusyProvider(_ provider: @escaping ExportBusyProvider) {
        exportBusyProvider = provider
    }

    /// 收到新批次或 App 启动时调用；并发调用合并为一次补跑。
    func enqueue(_ batch: WatchSyncBatch? = nil) {
        Task { @MainActor in
            await self.processPendingInbox()
        }
    }

    func processPendingInbox() async {
        if isProcessing {
            rerunRequested = true
            await withCheckedContinuation { continuation in
                processingWaiters.append(continuation)
            }
            return
        }
        isProcessing = true
        defer {
            isProcessing = false
            let waiters = processingWaiters
            processingWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        repeat {
            rerunRequested = false
            await processOnce()
        } while rerunRequested
    }

    private func processOnce() async {
        let batches = await inbox.pendingBatches().sorted { $0.sequence < $1.sequence }
        for batch in batches {
            guard await waitForExportIdle() else {
                lastError = "exportBusy"
                try? await eventLog.append(
                    WatchSyncEvent(at: .now, kind: "batchQueuedForExport", deviceID: batch.deviceID, batchID: batch.batchID)
                )
                return
            }

            if await ledger.isImported(batchID: batch.batchID, deviceID: batch.deviceID) {
                await acknowledgeAndRemove(batch, kind: "batchAlreadyImported")
                continue
            }

            do {
                let result = try importer.importBatch(batch)
                try await ledger.recordImported(
                    batch: batch,
                    inserted: result.inserted,
                    updated: result.updated,
                    skippedTombstoned: result.skippedTombstoned,
                    deletions: result.deletionCount
                )
                lastResult = result
                lastImportAt = .now
                lastError = nil
                await acknowledgeAndRemove(batch, kind: "batchImported")
                try? await eventLog.append(
                    WatchSyncEvent(
                        at: .now,
                        kind: "batchImported",
                        deviceID: batch.deviceID,
                        batchID: batch.batchID,
                        detail: nil,
                        sampleCount: result.inserted + result.updated,
                        deletionCount: result.deletionCount
                    )
                )
                if result.inserted + result.updated + result.deletionCount > 0,
                   let onEffectiveImport {
                    effectiveImportCount += 1
                    let outcome = await onEffectiveImport(result)
                    lastEffectiveImportEvaluation = outcome
                    if outcome == .evaluated { effectiveEvaluationSuccessCount += 1 }
                }
            } catch let error as WatchImportError {
                switch error {
                case .storageFailed(let detail):
                    lastError = "storageFailed: " + detail
                    try? await eventLog.append(
                        WatchSyncEvent(
                            at: .now,
                            kind: "batchImportFailed",
                            deviceID: batch.deviceID,
                            batchID: batch.batchID,
                            detail: "storageFailed"
                        )
                    )
                    return
                case .unsupportedContractVersion(let version):
                    await rejectAndRemove(batch, reason: .unsupportedContractVersion, detail: "contractVersion:\(version)")
                case .invalidBatch(let detail):
                    await rejectAndRemove(batch, reason: .invalidPayload, detail: detail)
                case .mappingFailed(let detail):
                    await rejectAndRemove(batch, reason: .mappingFailed, detail: detail)
                }
            } catch {
                lastError = "importUnexpected: " + error.localizedDescription
                return
            }
        }
    }

    /// 按台账里已处理过的批次补发累计回执。
    ///
    /// 真机 2026-12-03：个别 batch 的 transferUserInfo 回执丢失后，手表会一直保留该批并
    /// 挤占发送窗口；收到手表状态（仍报 pending）时补发一次累计回执即可自愈。
    /// 按台账补发累计回执。
    ///
    /// - Parameter reportedBatchIDs: 手表状态里上报的待发批次 ID。真机上 iPhone→
    ///   手表的回执可能整段丢失；这些 ID 里凡台账已确认导入的，就一并回执，
    ///   避免只依赖最近 200 个已处理批次的窗口。
    func acknowledgePending(deviceID: String, reportedBatchIDs: [String] = []) async {
        guard let record = await ledger.record(deviceID: deviceID) else { return }
        let processed = Set(record.processedBatchIDs)
        let reportedImported = reportedBatchIDs.filter { processed.contains($0) }
        var candidates = Array(record.processedBatchIDs.suffix(200))
        candidates.append(contentsOf: reportedImported)
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return }
        // 2026-12-08 真机：手表每次唤醒都会发一份状态快照，之前每次快照都补发
        // 一整轮累计回执（一次夜间上百条重复 ack）。同一份回执在窗口内只发一次。
        let signature = unique.joined(separator: "|")
        let sentAt = now()
        if acknowledgePendingMinimumInterval > 0,
           lastPendingAckSignature[deviceID] == signature,
           let last = lastPendingAckAt[deviceID],
           sentAt.timeIntervalSince(last) < acknowledgePendingMinimumInterval {
            return
        }
        do {
            try receiveService.acknowledge(batchIDs: unique, deviceID: deviceID)
            lastPendingAckSignature[deviceID] = signature
            lastPendingAckAt[deviceID] = sentAt
            lastError = nil
        } catch {
            lastError = "ackFailed: " + error.localizedDescription
            try? await eventLog.append(
                WatchSyncEvent(
                    at: .now,
                    kind: "ackFailed",
                    deviceID: deviceID,
                    batchID: nil,
                    detail: "acknowledgePending"
                )
            )
        }
    }

    private func acknowledgeAndRemove(_ batch: WatchSyncBatch, kind: String) async {
        do {
            try receiveService.acknowledge(batchIDs: [batch.batchID], deviceID: batch.deviceID)
            _ = try? await inbox.remove(batchIDs: [batch.batchID])
        } catch {
            lastError = "ackFailed: " + error.localizedDescription
            try? await eventLog.append(
                WatchSyncEvent(
                    at: .now,
                    kind: "ackFailed",
                    deviceID: batch.deviceID,
                    batchID: batch.batchID,
                    detail: nil
                )
            )
        }
        if kind == "batchAlreadyImported" {
            try? await eventLog.append(
                WatchSyncEvent(at: .now, kind: kind, deviceID: batch.deviceID, batchID: batch.batchID)
            )
        }
    }

    private func rejectAndRemove(_ batch: WatchSyncBatch, reason: SyncRejectionReason, detail: String) async {
        do {
            try receiveService.reject(batchIDs: [batch.batchID], deviceID: batch.deviceID, reason: reason)
            try? await ledger.recordRejected(batch: batch, reason: detail)
            _ = try? await inbox.remove(batchIDs: [batch.batchID])
            lastError = "batchRejected:" + detail
        } catch {
            lastError = "rejectFailed: " + error.localizedDescription
        }
        try? await eventLog.append(
            WatchSyncEvent(
                at: .now,
                kind: "batchRejected",
                deviceID: batch.deviceID,
                batchID: batch.batchID,
                detail: detail
            )
        )
    }

    private func waitForExportIdle() async -> Bool {
        var attempts = 0
        while exportBusyProvider() {
            guard attempts < exportWaitAttempts else { return false }
            attempts += 1
            await sleep(exportWaitIntervalNanoseconds)
        }
        return true
    }
}
