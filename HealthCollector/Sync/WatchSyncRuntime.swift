import Foundation
import HealthSyncCore
import SwiftData
import UIKit
import WatchConnectivity

/// iPhone 端手表同步运行时。App 启动即激活 WCSession，确保后台投递能把
/// 进程拉起；收件箱/状态库/导入器初始化失败只记录，不影响主 App。
@MainActor
final class WatchSyncRuntime {
    static let shared = WatchSyncRuntime()

    private var serverSession: WCSessionServerAdapter?
    private(set) var inbox: WatchSyncInboxStore?
    private(set) var statusStore: WatchSyncStatusStore?
    private(set) var service: WatchSyncReceiveService?
    private(set) var ledger: WatchDeviceSyncStore?
    private(set) var eventLog: WatchSyncEventLog?
    private(set) var importCoordinator: WatchImportCoordinator?
    private(set) var recovery: WatchSessionRecoveryController?
    private(set) var startupError: String?
    private var exportBusyProvider: WatchImportCoordinator.ExportBusyProvider?
    private var didActivate = false
    private var phoneStatusPublisher: PhoneWatchStatusPublisher?
    private(set) var phoneStatusLastError: String?

    /// 只对最近仍在上报状态的设备补发回执；更旧的状态文件属于已重装/换表的旧设备，
    /// 按它补发只会产生 ackDeviceMismatch 噪声（2026-12-08 真机）。
    private static let ackFreshnessWindow: TimeInterval = 30 * 60

    private init() {
        guard WCSession.isSupported() else {
            startupError = "watchConnectivityUnsupported"
            return
        }
        let session = WCSessionServerAdapter()
        serverSession = session
        do {
            let inbox = try WatchSyncInboxStore(directory: WatchSyncInboxStore.defaultDirectory())
            let statusStore = try WatchSyncStatusStore(directory: WatchSyncStatusStore.defaultDirectory())
            self.inbox = inbox
            self.statusStore = statusStore
            self.service = WatchSyncReceiveService(
                session: session,
                inbox: inbox,
                statusStore: statusStore
            )
        } catch {
            startupError = "initFailed: " + error.localizedDescription
        }
    }

    func activate(container: ModelContainer?) {
        guard !didActivate else { return }
        didActivate = true

        if let container {
            let publisher = PhoneWatchStatusPublisher { [weak self] message in
                self?.deliverPhoneStatusIfPossible(message)
            }
            phoneStatusPublisher = publisher
            Task { @MainActor [weak self] in
                self?.publishPersistedPhoneStatus(from: container)
            }
        }

        if let container, let inbox, let service {
            do {
                let ledger = try WatchDeviceSyncStore(directory: WatchDeviceSyncStore.defaultDirectory())
                let eventLog = try WatchSyncEventLog(directory: WatchSyncEventLog.defaultDirectory())
                let coordinator = WatchImportCoordinator(
                    inbox: inbox,
                    receiveService: service,
                    importer: WatchBatchImporter(container: container),
                    ledger: ledger,
                    eventLog: eventLog,
                    exportBusyProvider: exportBusyProvider ?? { false },
                    acknowledgePendingMinimumInterval: 300,
                    onEffectiveImport: { _ in
                        await LiveStatusIntegrationCoordinator.shared.refreshOrQueue(
                            context: container.mainContext,
                            isDemo: false,
                            trigger: .watchImport
                        )
                    }
                )
                if let exportBusyProvider {
                    coordinator.bindExportBusyProvider(exportBusyProvider)
                }
                self.ledger = ledger
                self.eventLog = eventLog
                self.importCoordinator = coordinator
                service.onBatchReceived = { [weak coordinator] _ in
                    coordinator?.enqueue()
                }
                // 手表状态里仍有 pending 批次时补发累计回执，修复真机上丢失的回执。
                service.onStateSnapshot = { [weak self] state in
                    // 手表上报的待发批次 ID 也要参与对账：回执整段丢失时
                    // 不能只靠「最近 200 个已处理批次」的窗口。
                    let reported = state.pendingBatchIDs ?? []
                    Task { @MainActor in
                        // 收到在服役设备的状态，说明它的 deviceID 是当前的；
                        // 顺便把重装/换表留下的旧台账并进这台设备。
                        await self?.mergeHistoricalInstances(into: state.deviceID)
                        guard state.pendingBatchCount > 0 || !reported.isEmpty else { return }
                        await self?.importCoordinator?.acknowledgePending(
                            deviceID: state.deviceID,
                            reportedBatchIDs: reported
                        )
                    }
                }
                Task { @MainActor in
                    await self.mergeHistoricalInstancesFromNewestRecentState()
                    await coordinator.processPendingInbox()
                    if let statusStore {
                        for state in await statusStore.recentStates(within: Self.ackFreshnessWindow)
                        where state.pendingBatchCount > 0 {
                            await coordinator.acknowledgePending(deviceID: state.deviceID)
                        }
                    }
                }
            } catch {
                startupError = (startupError ?? "") + "\nimportCoordinatorFailed: " + error.localizedDescription
            }
        }

        wireSessionRecovery()
        wireDeviceNotifications(container: container)
        service?.activate()
    }

    /// DEF-011-001：把双端提醒路由接到同一份设备账本。
    /// 这里只报告可用性、转发消息和持久化远端原始评分；是否发提醒由协调器按路由决定。
    private func wireDeviceNotifications(container: ModelContainer?) {
        guard let serverSession else { return }
        let coordinator = LiveStatusIntegrationCoordinator.shared
        coordinator.deviceAvailabilityProvider = { [weak self] in
            let foreground = UIApplication.shared.applicationState == .active
            guard let session = self?.serverSession else {
                return DeviceNotificationAvailability(phoneInForeground: foreground, watchAvailable: false, watchReachable: false)
            }
            let available = session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
            return DeviceNotificationAvailability(
                phoneInForeground: foreground,
                watchAvailable: available,
                watchReachable: available && session.isReachable
            )
        }
        coordinator.watchMessageSender = { [weak self] message in
            guard let session = self?.serverSession else { return }
            do {
                try session.sendDeviceNotification(message)
            } catch {
                SyncDiagnostics.append(SyncDiagnosticEvent(
                    side: "iphone", kind: "deviceNotificationSendFailed",
                    detail: "kind=\(message.kind.rawValue) error=\(error.localizedDescription)"
                ), toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory())
            }
        }
        coordinator.remoteRatingPersister = { [weak self] submission in
            guard let self, let container else { return }
            let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
            let record = SubjectiveRatingRecord(
                id: submission.ratingID,
                createdAt: submission.submittedAt,
                occurredAt: submission.submittedAt,
                psychologicalStress: submission.ratingLevel,
                context: .deviationPrompt,
                source: submission.device == .watch ? .watch : .phone,
                sourceDeviceID: nil,
                promptEventID: submission.eventID,
                promptIntentID: submission.roundID
            )
            do {
                _ = try repository.save(record)
            } catch {
                self.phoneStatusLastError = "远端评分落盘失败：" + error.localizedDescription
            }
        }
        serverSession.onDeviceNotification = { message in
            Task { @MainActor in
                _ = coordinator.receiveDeviceNotification(message)
            }
        }
        serverSession.onReachabilityChanged = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                coordinator.broadcastLedgerToWatch()
                if let container {
                    _ = await coordinator.refreshOrQueue(
                        context: container.mainContext,
                        isDemo: false,
                        trigger: .unspecified
                    )
                }
            }
        }
    }

    /// 回执通道自愈：系统安装态缓存失效时按节流重激活会话并补发累计回执。
    private func wireSessionRecovery() {
        guard let serverSession else { return }
        let recovery = WatchSessionRecoveryController(
            refreshSession: { [weak serverSession] in
                guard let serverSession else { return false }
                return serverSession.refreshSession()
            },
            resendAcknowledgements: { [weak self] in
                await self?.resendPendingAcknowledgements()
            }
        )
        self.recovery = recovery
        service?.onAckDeliveryFailure = { [weak recovery] in
            recovery?.requestRefresh()
        }
        service?.onSessionActivated = { [weak self, weak recovery] in
            Task { @MainActor in
                self?.resendPhoneStatusIfPossible()
                LiveStatusIntegrationCoordinator.shared.broadcastLedgerToWatch()
                await recovery?.sessionDidActivate()
            }
        }
        serverSession.onInstallStateStale = { [weak recovery] in
            WatchAckChannelHealth.noteStale()
            recovery?.requestRefresh()
        }
        serverSession.onWatchStateChanged = { [weak self, weak serverSession, weak recovery] in
            guard let serverSession else { return }
            if serverSession.isWatchAppInstalled {
                WatchAckChannelHealth.noteHealthy()
                Task { @MainActor in
                    self?.resendPhoneStatusIfPossible()
                    LiveStatusIntegrationCoordinator.shared.broadcastLedgerToWatch()
                    await recovery?.sessionDidActivate()
                }
            } else {
                recovery?.requestRefresh()
            }
        }
    }

    /// 011f-1：真实快照保存后的发布入口；手表通道未就绪时保留最新消息，激活/重连再补发。
    func phoneStatusDidSave(_ stored: PhoneStatusStoredSnapshot) {
        guard let phoneStatusPublisher else { return }
        phoneStatusPublisher.publish(stored: stored)
    }

    private func publishPersistedPhoneStatus(from container: ModelContainer) {
        let context = ModelContext(container)
        do {
            guard let stored = try PhoneStatusSnapshotStore.load(context: context, isDemo: false) else { return }
            phoneStatusPublisher?.publish(stored: stored)
        } catch {
            phoneStatusLastError = "phoneStatusLoadFailed: " + error.localizedDescription
        }
    }

    private func deliverPhoneStatusIfPossible(_ message: PhoneWatchStatusMessage) {
        guard let serverSession,
              serverSession.activationState == .activated,
              serverSession.isPaired,
              serverSession.isWatchAppInstalled else { return }
        do {
            try serverSession.sendPhoneStatus(message)
            phoneStatusLastError = nil
        } catch {
            phoneStatusLastError = error.localizedDescription
            SyncDiagnostics.append(
                SyncDiagnosticEvent(
                    side: "iphone",
                    kind: "phoneStatusSendFailed",
                    detail: "revision=\(message.revision) state=\(message.snapshot.status.rawValue) error=\(error.localizedDescription)"
                ),
                toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
            )
        }
    }

    private func resendPhoneStatusIfPossible() {
        phoneStatusPublisher?.resendLatest()
    }

    /// 对手表仍报 pending 的设备补发累计回执，并重试收件箱里的批次。
    private func resendPendingAcknowledgements() async {
        guard let coordinator = importCoordinator, let statusStore else { return }
        for state in await statusStore.recentStates(within: Self.ackFreshnessWindow)
        where state.pendingBatchCount > 0 {
            await coordinator.acknowledgePending(
                deviceID: state.deviceID,
                reportedBatchIDs: state.pendingBatchIDs ?? []
            )
        }
        await coordinator.processPendingInbox()
    }

    /// 启动/导出时没有实时状态快照，就按最近更新的状态文件选出当前设备再归并。
    /// 最近状态都超过 12 小时（例如刚重装、手表还没上报）时不做任何事，等实时快照，
    /// 避免把即将上报的新设备误当成旧实例并进别人。
    private func mergeHistoricalInstancesFromNewestRecentState() async {
        guard let statusStore else { return }
        let entries = await statusStore.allStateEntries()
        guard let newest = entries.max(by: { $0.modifiedAt < $1.modifiedAt }),
              Date().timeIntervalSince(newest.modifiedAt) < Self.historyMergeRetireWindow
        else { return }
        await mergeHistoricalInstances(into: newest.state.deviceID)
    }

    /// 与导出的退役判定保持一致：12 小时内没有更新视为历史实例。
    private static let historyMergeRetireWindow: TimeInterval = 12 * 60 * 60

    /// 把重装/换表遗留的旧 deviceID 台账并入当前设备，并归档旧状态快照。
    ///
    /// 2026-12-09 真机：签名到期重装后 deviceID 由 2C3FA21E 变为 28914F66，
    /// 旧台账（175 批/22,942 条）与孤儿实例（39 批/15,446 条、gap 31）留在目录里，
    /// manifest 按 4 台设备分裂统计。归并后只保留当前设备一条记录，旧缺口作为
    /// legacyGap 记录在案、不再参与完整性判定。
    private func mergeHistoricalInstances(into deviceID: String) async {
        guard let ledger else { return }
        do {
            // 旧实例的缺口往往只存在于状态快照里（台账 gapCount 为 0 的情况很常见），
            // 归档状态文件前先把它捞出来，归并后补记成 legacyGap。
            let entries = await statusStore?.allStateEntries() ?? []
            let staleIDs = Set(entries
                .filter { Date().timeIntervalSince($0.modifiedAt) > Self.historyMergeRetireWindow }
                .map(\.state.deviceID))
            let stateGapCount = entries
                .filter { staleIDs.contains($0.state.deviceID) }
                .reduce(0) { $0 + $1.state.gapCount }

            let merge = try await ledger.mergeHistoricalRecords(into: deviceID)
            if merge.didMerge {
                let archivedStates = (try? await statusStore?.archiveStates(deviceIDs: merge.mergedDeviceIDs)) ?? []
                // 同一批缺口可能既记在旧台账 gapCount、也记在旧状态快照 gapCount 里，
                // 取两者较大值避免重复计数（legacy 只用于展示，不参与完整性判定）。
                let legacyGaps = max(merge.legacyGapCount, stateGapCount)
                let legacyGapSamples = merge.legacyGapSamples
                let toppedUp = try? await ledger.recordLegacyGaps(
                    deviceID: deviceID,
                    gapCount: legacyGaps,
                    gapSamples: legacyGapSamples
                )
                let recordedGaps = toppedUp?.legacyGapCount ?? legacyGaps
                let recordedGapSamples = toppedUp?.legacyGapSamples ?? legacyGapSamples
                SyncDiagnostics.append(
                    SyncDiagnosticEvent(
                        side: "iphone",
                        kind: "deviceHistoryMerged",
                        detail: "primary=\(deviceID) merged=\(merge.mergedDeviceIDs.count) states=\(archivedStates.count) legacyGaps=\(recordedGaps) legacyGapSamples=\(recordedGapSamples)"
                    ),
                    toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
                )
                try? await eventLog?.append(
                    WatchSyncEvent(
                        at: .now,
                        kind: "deviceHistoryMerged",
                        deviceID: deviceID,
                        batchID: nil,
                        detail: merge.mergedDeviceIDs.joined(separator: ",")
                    )
                )
                return
            }

            // 归并已发生过、但旧状态里的缺口还没记进台账（本次改动之前的构建）：
            // 从 archived/ 还原一次，只增不减、幂等。
            guard let record = await ledger.record(deviceID: deviceID),
                  let mergedIDs = record.mergedDeviceIDs, !mergedIDs.isEmpty
            else { return }
            let archivedGaps = await statusStore?.archivedGapTotals(deviceIDs: Set(mergedIDs)) ?? 0
            let currentGaps = record.legacyGapCount ?? 0
            guard archivedGaps > currentGaps else { return }
            let toppedUp = try? await ledger.recordLegacyGaps(
                deviceID: deviceID,
                gapCount: archivedGaps,
                gapSamples: record.legacyGapSamples ?? 0
            )
            SyncDiagnostics.append(
                SyncDiagnosticEvent(
                    side: "iphone",
                    kind: "deviceHistoryMerged",
                    detail: "primary=\(deviceID) merged=0 states=0 legacyGaps=\(toppedUp?.legacyGapCount ?? archivedGaps) legacyGapSamples=\(toppedUp?.legacyGapSamples ?? 0)"
                ),
                toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
            )
        } catch {
            SyncDiagnostics.append(
                SyncDiagnosticEvent(
                    side: "iphone",
                    kind: "deviceHistoryMergeFailed",
                    detail: "primary=\(deviceID) error=\(error.localizedDescription)"
                ),
                toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
            )
        }
    }

    /// App 回到前台时确保 WCSession 仍处于 activated；安装态缓存失效时触发自愈。
    ///
    /// 2026-12-03 真机发现：手表长时间飞行模式后，iPhone 仍能收文件/状态，
    /// 但回执（transferUserInfo + applicationContext）不再抵达手表；
    /// 2026-12-04 进一步确认：系统 isWatchAppInstalled 自发变 false 后，
    /// 重启 App 也不恢复，只能靠重装手表 App 或会话刷新尝试。
    func reensureSession() {
        guard let serverSession else { return }
        if serverSession.activationState != .activated {
            serverSession.activate()
            return
        }
        if serverSession.isInstallStateStale {
            recovery?.requestRefresh()
            return
        }
        resendPhoneStatusIfPossible()
    }

    /// 后台刷新入口（BGAppRefreshTask 拉起）：等会话激活后处理已到达的文件并补发回执。
    ///
    /// 锁屏期间 WatchConnectivity 不会投递文件；解锁后的后台窗口里系统会把
    /// 进程拉起几秒，这里要把「收件箱入库 → 回执补发」尽量在一次预算内做完。
    ///
    /// 2026-12-08 真机：handler 刚跑完时收件箱还是空的，文件约 5 ms 后才投递
    /// （bgRefreshFinished 与 fileReceived 只差约 230 ms）；若立刻 setTaskCompleted，
    /// 异步导入来不及执行，文件会一直挂在收件箱里。因此激活后加一个 settle 轮询，
    /// 把窗口内到达的文件也当次导入并回执。
    ///
    /// 返回 false 表示会话在预算内没能激活（回执通道不可用，交给下次前台/下次刷新）。
    struct BackgroundDrainResult: Equatable {
        let sessionReady: Bool
        let effectiveImports: Int
        let successfulEvaluations: Int
        let lastEvaluation: LiveStatusRefreshOutcome?

        /// 无有效导入时只验证回执通道；有导入时必须每个有效批次都真实评估完成。
        var succeeded: Bool {
            guard sessionReady else { return false }
            if effectiveImports == 0 { return true }
            return successfulEvaluations == effectiveImports
        }
    }

    /// 保留旧布尔契约（仅表示会话/回执通道可用）；后台任务判定请用详细结果。
    @discardableResult
    func drainForBackgroundRefresh(timeout: TimeInterval = 10, settle: TimeInterval = 6) async -> Bool {
        await drainForBackgroundRefreshDetailed(timeout: timeout, settle: settle).succeeded
    }

    func drainForBackgroundRefreshDetailed(
        timeout: TimeInterval = 10,
        settle: TimeInterval = 6
    ) async -> BackgroundDrainResult {
        let effectiveBefore = importCoordinator?.effectiveImportCount ?? 0
        let successBefore = importCoordinator?.effectiveEvaluationSuccessCount ?? 0
        guard let serverSession else {
            return BackgroundDrainResult(sessionReady: false, effectiveImports: 0, successfulEvaluations: 0, lastEvaluation: nil)
        }
        if serverSession.activationState != .activated {
            serverSession.activate()
            let deadline = Date(timeIntervalSinceNow: timeout)
            while serverSession.activationState != .activated, Date() < deadline {
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        let ready = serverSession.activationState == .activated
        let pendingBefore = await inbox?.stats().batchCount ?? 0
        if ready {
            await resendPendingAcknowledgements()
        } else {
            // 回执通道没接上也先把已经到达的文件入库，避免下次重复投递。
            await importCoordinator?.processPendingInbox()
        }
        let remaining = await BackgroundInboxSettler.run(
            configuration: .init(settle: settle),
            pendingCount: { [weak self] in
                await self?.inbox?.stats().batchCount ?? 0
            },
            drain: { [weak self] in
                await self?.importCoordinator?.processPendingInbox()
            }
        )
        let effectiveNow = importCoordinator?.effectiveImportCount ?? 0
        let successNow = importCoordinator?.effectiveEvaluationSuccessCount ?? 0
        let newEffective = max(0, effectiveNow - effectiveBefore)
        let newSuccess = max(0, successNow - successBefore)
        let lastEvaluation = newEffective > 0 ? importCoordinator?.lastEffectiveImportEvaluation : nil
        SyncDiagnostics.append(
            SyncDiagnosticEvent(
                side: "iphone",
                kind: "bgRefreshDrained",
                detail: "ready=\(ready) pendingBefore=\(pendingBefore) pendingAfter=\(remaining) effectiveImports=\(newEffective) evaluated=\(newSuccess) evaluation=\(lastEvaluation?.rawValue ?? "notRequested")"
            ),
            toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
        )
        return BackgroundDrainResult(
            sessionReady: ready,
            effectiveImports: newEffective,
            successfulEvaluations: newSuccess,
            lastEvaluation: lastEvaluation
        )
    }

    func bindExportBusyProvider(_ provider: @escaping WatchImportCoordinator.ExportBusyProvider) {
        exportBusyProvider = provider
        importCoordinator?.bindExportBusyProvider(provider)
    }

    /// 导出开始时读取一次手表同步元数据（收件箱、手表状态、已导入台账）。
    /// 只读计数/时间戳，不导入文件、不读取健康数值；未初始化时返回空快照。
    func exportSnapshot() async -> ExportWatchSyncSnapshot {
        guard let inbox, let statusStore else { return .empty }
        // 导出前先归并历史 deviceID 台账，保证 manifest 只按当前设备统计。
        await mergeHistoricalInstancesFromNewestRecentState()
        let summaries = await inbox.summaries()
        let entries = await statusStore.allStateEntries()
        let records: [WatchDeviceSyncRecord]
        if let ledger {
            records = await ledger.allRecords()
        } else {
            records = []
        }
        return ExportWatchSyncSnapshot.make(
            inboxSummaries: summaries,
            records: records,
            states: entries.map(\.state),
            stateModifiedAt: Dictionary(
                uniqueKeysWithValues: entries.map { ($0.state.deviceID, $0.modifiedAt) }
            )
        )
    }
}
