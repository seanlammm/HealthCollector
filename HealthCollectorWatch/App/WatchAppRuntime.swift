import Foundation
import HealthKit
import HealthSyncCore
import Observation
import WatchKit

/// 手表端运行时：把授权、采集、待发队列、后台观察者与 WatchConnectivity
/// 串成一条真实链路。界面只读取这里的状态并发起动作，不直接触碰 HealthKit。
@MainActor
@Observable
final class WatchAppRuntime {
    static let shared = WatchAppRuntime()

    nonisolated static let backfillWindow: TimeInterval = WatchCollectionEngine.defaultBackfillWindow

    /// 单次前台采集的软截止时间。20 秒在旧顺序下会被前 6 类耗尽，
    /// 睡眠排到第 7 位时经常读不到；这里留出 25 秒并把睡眠提前。
    nonisolated static let collectionBudgetSeconds: TimeInterval = 25

    /// 队列高水位：达到后暂停新采集，等发送腾出空间，避免首启回填把队列顶到上限产生 gap。
    /// 32 MB / 400 批约为队列上限（64 MB / 600 批）的一半。
    nonisolated static let queueBackpressureBytes = 32 * 1024 * 1024
    nonisolated static let queueBackpressureBatches = 400

    let authorization: WatchAuthorizationService
    private(set) var deviceID: String
    private(set) var queueStats = WatchQueueStats.empty
    private(set) var lastRun: WatchCollectionRunResult?
    private(set) var lastCollectionAt: Date?
    private(set) var lastFlushAttemptAt: Date?
    private(set) var lastError: String?
    private(set) var isCollecting = false
    private(set) var isStarted = false
    private(set) var backgroundRegisteredCount = 0
    private(set) var sessionStateText = "未启动"

    private let anchorStore: WatchAnchorStoring
    private let catchUp = WatchCatchUpCoordinator()
    private var queue: WatchPendingQueue?
    private var sync: WatchSyncCoordinator?
    private var transport: WCSessionWatchTransport?
    private var didActivatePhoneStatusChannel = false
    private var backgroundDelivery: WatchBackgroundDelivery?
    private var buffer = WatchBatchBuffer()
    private var lastBatchByType: [String: WatchLastBatch] = [:]
    private var isRunningTests: Bool

    private static let sequenceKey = "HealthCollectorWatch.lastBatchSequence"

    init(
        authorization: WatchAuthorizationService? = nil,
        anchorStore: WatchAnchorStoring? = nil,
        deviceIDStore: WatchDeviceIDStore? = nil,
        isRunningTests: Bool? = nil
    ) {
        self.authorization = authorization ?? WatchAuthorizationService()
        self.anchorStore = anchorStore ?? UserDefaultsWatchAnchorStore()
        self.isRunningTests = isRunningTests
            ?? (ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
            || ProcessInfo.processInfo.arguments.contains("-HealthCollectorWatchTests")
        self.deviceID = (deviceIDStore ?? WatchDeviceIDStore()).loadOrCreate()
    }

    // MARK: - 生命周期

    /// 启动链路：授权状态 → 待发队列 → WCSession → 后台观察者 → 启动补采 → 发送。
    func start() async {
        guard !isStarted else { return }
        isStarted = true

        guard !isRunningTests else {
            lastError = "单元测试环境不启动健康采集"
            sessionStateText = "测试环境"
            return
        }

        // 011f-1：手机权威状态属于展示通道，先于 HealthKit 授权与可用性接起；
        // 即使用户未授权或 HealthKit 不可用，也仍可收到手机的当前判定。
        startPhoneStatusChannelIfNeeded()

        guard HKHealthStore.isHealthDataAvailable() else {
            await authorization.refresh()
            lastError = "HealthKit 不可用"
            sessionStateText = "HealthKit 不可用"
            return
        }

        guard queue == nil else { return }
        do {
            queue = try WatchPendingQueue(directory: WatchPendingQueue.defaultDirectory())
        } catch {
            lastError = "待发队列初始化失败：" + error.localizedDescription
            return
        }

        // 先接起 WCSession 通道，再等授权/注册观察者：后台拉起（HealthKit 唤醒或
        // 回执送达）时没有界面，任何前置等待都可能让进程在设置 delegate 前被挂起。
        let deviceID = self.deviceID
        let transport = self.transport ?? WCSessionWatchTransport()
        self.transport = transport
        transport.onPhoneStatus = { message in
            WatchDashboardStore.shared.receivePhoneWatchStatus(message)
        }
        let coordinator = WatchSyncCoordinator(
            deviceID: deviceID,
            queue: queue!,
            session: transport,
            diagnosticsDirectory: WCSessionWatchTransport.defaultDiagnosticsDirectory(),
            statusProvider: { [weak self] in
                if let self {
                    return await self.makeState()
                }
                return WatchSyncState(
                    deviceID: deviceID,
                    watchOSVersion: Self.osVersionText,
                    appVersion: Self.appVersionText
                )
            }
        )
        self.sync = coordinator

        backgroundDelivery = WatchBackgroundDelivery(onUpdate: { [weak self] in
            await self?.requestBackgroundCatchUp()
        })

        logLifecycle("runtimeStarted", detail: "pid=\(ProcessInfo.processInfo.processIdentifier)")
        updateSessionStateText()
        await coordinator.activate()
        updateSessionStateText()
        WatchDeviceNotificationService.shared.syncLedgerOnConnectivityChange()
        await refreshAuthorization()
        await refreshQueueStats()
        await catchUp.requestCatchUp { [weak self] in
            await self?.collectAndSync(reason: "启动")
        }
        updateSessionStateText()

        // WCSession 激活是异步的：激活完成后补一次发送，避免首启丢队。
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self?.manualFlush()
        }
    }

    /// 回到前台：刷新授权与后台登记，再发一次待发批次。
    func handleActivation() async {
        guard isStarted else {
            await start()
            return
        }
        guard !isRunningTests else { return }
        updateSessionStateText()
        await refreshAuthorization()
        await refreshQueueStats()
        await manualFlush()
        WatchDeviceNotificationService.shared.syncLedgerOnConnectivityChange()
        await catchUp.requestCatchUp { [weak self] in
            await self?.collectAndSync(reason: "前台")
        }
    }

    private func startPhoneStatusChannelIfNeeded() {
        let channel = transport ?? WCSessionWatchTransport()
        transport = channel
        channel.onPhoneStatus = { message in
            WatchDashboardStore.shared.receivePhoneWatchStatus(message)
        }
        let notifications = WatchDeviceNotificationService.shared
        notifications.onSend = { [weak channel] message in
            guard let channel else { return false }
            do {
                try channel.sendDeviceNotification(message)
                return true
            } catch {
                return false
            }
        }
        channel.onDeviceNotification = { message in
            Task { @MainActor in
                await WatchDeviceNotificationService.shared.receive(message)
            }
        }
        channel.onReachabilityChanged = { [weak self] in
            Task { @MainActor in
                WatchDeviceNotificationService.shared.syncLedgerOnConnectivityChange()
                await self?.handleActivation()
            }
        }
        if !didActivatePhoneStatusChannel {
            didActivatePhoneStatusChannel = true
            channel.activate()
        }
    }

    // MARK: - 手动动作

    func manualCollectAndSync() async {
        await catchUp.requestCatchUp { [weak self] in
            await self?.collectAndSync(reason: "手动")
        }
    }

    func manualFlush() async {
        guard let sync else { return }
        lastFlushAttemptAt = .now
        await sync.flush()
        updateSessionStateText()
        await refreshQueueStats()
    }

    func refreshAuthorization() async {
        await authorization.refresh()
        guard let plan = authorization.plan, let backgroundDelivery else {
            backgroundRegisteredCount = 0
            return
        }
        let statuses = Dictionary(
            uniqueKeysWithValues: plan.statuses.map { ($0.identifier, $0.status) }
        )
        let errors = await backgroundDelivery.start(authorization: statuses)
        backgroundRegisteredCount = backgroundDelivery.registeredIdentifiers.count
        if let first = errors.values.first {
            lastError = "后台登记失败：" + first
        }
    }

    func refreshDiagnostics() async {
        await refreshQueueStats()
        updateSessionStateText()
    }

    // MARK: - 采集与入队

    private func collectAndSync(reason: String) async {
        guard !isCollecting else { return }
        guard let queue else {
            lastError = "待发队列未就绪"
            return
        }
        let pendingStats = await queue.stats()
        if pendingStats.byteCount >= Self.queueBackpressureBytes
            || pendingStats.batchCount >= Self.queueBackpressureBatches {
            lastError = "待发队列积压（\(pendingStats.batchCount) 批 / \(pendingStats.byteCount / 1024) KB），本轮跳过采集，等待发送后继续"
            await refreshQueueStats()
            return
        }
        isCollecting = true
        defer { isCollecting = false }

        lastError = nil
        await authorization.refresh()
        let statuses = authorizationStatuses()
        guard statuses.values.contains(where: { $0 == .requested || $0 == .granted }) else {
            lastError = "尚未完成读取授权"
            return
        }

        await refreshAuthorization()
        buffer.reset()

        let engine = WatchCollectionEngine(
            dataStore: WatchHealthKitStore(),
            anchorStore: anchorStore
        )
        let deadline = Date().addingTimeInterval(Self.collectionBudgetSeconds)
        let run = await engine.collect(
            requirements: WatchTypeSubset.collectionRequirements,
            authorization: statuses,
            deadline: deadline,
            sink: { [weak self] page in
                guard let self else { return }
                try await self.appendPage(page)
            }
        )

        do {
            try await flushBuffer()
        } catch {
            lastError = "写入待发队列失败：" + error.localizedDescription
        }

        lastRun = run
        lastCollectionAt = run.finishedAt
        // 只记录类型、耗时、页数、样本数与状态，不含任何健康数值。
        let timings = run.results.map {
            "\($0.displayName):\($0.durationMilliseconds)ms/\($0.pageCount)p/\($0.sampleCount)s/\($0.status.rawValue)"
        }.joined(separator: "|")
        logLifecycle(
            "collectionRun",
            detail: "budget=\(Int(Self.collectionBudgetSeconds))s; finished=\(run.finishedAt.timeIntervalSince1970); \(timings)"
        )
        if let failed = run.failedTypes.first {
            lastError = "采集失败（" + failed.displayName + "）："
                + (failed.errorDescription ?? "未知错误")
        } else if run.totalSamples == 0, run.totalDeletions == 0 {
            if let first = run.results.first {
                lastError = "本次未读到新样本（" + first.status.rawValue + "）"
            }
        }

        await refreshQueueStats()
        await manualFlush()
        await queue.stats()
    }

    private func appendPage(_ page: WatchCollectionPage) async throws {
        while !buffer.append(page) {
            try await flushBuffer()
        }
        WatchDashboardStore.shared.ingest(page)
        if buffer.isFull {
            try await flushBuffer()
        }
    }

    private func flushBuffer() async throws {
        guard let content = buffer.take() else { return }
        try await enqueue(
            samples: content.samples,
            deletions: content.deletions,
            rangeStart: content.rangeStart,
            rangeEnd: content.rangeEnd
        )
    }

    /// 单批仍超限时二分重试，避免整页数据因字节上限被丢弃。
    private func enqueue(
        samples: [WatchSampleDTO],
        deletions: [WatchDeletionDTO],
        rangeStart: Date,
        rangeEnd: Date
    ) async throws {
        guard !samples.isEmpty || !deletions.isEmpty else { return }
        guard let queue else { return }

        do {
            let sequence = nextSequence()
            let batch = try WatchSyncBatch(
                deviceID: deviceID,
                deviceModel: WKInterfaceDevice.current().model,
                deviceLocalizedName: WKInterfaceDevice.current().name,
                watchOSVersion: Self.osVersionText,
                appVersion: Self.appVersionText,
                sequence: sequence,
                rangeStart: rangeStart,
                rangeEnd: rangeEnd,
                samples: samples,
                deletions: deletions
            )
            _ = try await queue.enqueue(batch)
            UserDefaults.standard.set(sequence, forKey: Self.sequenceKey)
            for identifier in Set(batch.samples.map(\.typeIdentifier)) {
                lastBatchByType[identifier] = WatchLastBatch(
                    batchID: batch.batchID,
                    rangeEnd: batch.rangeEnd
                )
            }
        } catch {
            if samples.count > 1 {
                let middle = samples.count / 2
                try await enqueue(
                    samples: Array(samples[..<middle]),
                    deletions: [],
                    rangeStart: rangeStart,
                    rangeEnd: rangeEnd
                )
                try await enqueue(
                    samples: Array(samples[middle...]),
                    deletions: deletions,
                    rangeStart: rangeStart,
                    rangeEnd: rangeEnd
                )
                return
            }
            throw error
        }
    }

    // MARK: - 状态

    private func refreshQueueStats() async {
        queueStats = await queue?.stats() ?? .empty
    }

    private func makeState() async -> WatchSyncState {
        let stats = await queue?.stats() ?? .empty
        // 上报最旧的 32 个待发批次 ID：回执丢失后 iPhone 可据此对账补发，
        // 不再受「最近 200 个已处理批次」窗口限制。
        let pendingIDs = Array((await queue?.pendingBatchIDs() ?? []).prefix(32))
        return WatchSyncState(
            deviceID: deviceID,
            deviceModel: WKInterfaceDevice.current().model,
            deviceLocalizedName: WKInterfaceDevice.current().name,
            watchOSVersion: Self.osVersionText,
            appVersion: Self.appVersionText,
            authorization: authorizationStatuses(),
            pendingBatchCount: stats.batchCount,
            pendingSampleCount: stats.sampleCount,
            pendingBytes: stats.byteCount,
            pendingBatchIDs: pendingIDs,
            lastCollectionAt: lastCollectionAt,
            lastFlushAttemptAt: lastFlushAttemptAt,
            lastBatchByType: lastBatchByType,
            gapCount: stats.gapCount,
            rejectedBatchCount: 0,
            lastErrorCode: lastError ?? sync?.lastError
        )
    }

    private func authorizationStatuses() -> [String: WatchAuthorizationStatus] {
        guard let plan = authorization.plan else { return [:] }
        return Dictionary(uniqueKeysWithValues: plan.statuses.map { ($0.identifier, $0.status) })
    }

    /// 生命周期诊断：只记事件与 PID，不含健康数值，供真机取证后台拉起链路。
    private func logLifecycle(_ kind: String, detail: String? = nil) {
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "watch", kind: kind, detail: detail),
            toDirectory: WCSessionWatchTransport.defaultDiagnosticsDirectory()
        )
    }

    private func updateSessionStateText() {
        switch transport?.activationState {
        case .activated: sessionStateText = "已连接 iPhone"
        case .inactive: sessionStateText = "会话未激活"
        case .notActivated: sessionStateText = "正在激活会话"
        case .unsupported: sessionStateText = "设备不支持 WatchConnectivity"
        case nil: sessionStateText = isStarted ? "会话未启动" : "未启动"
        }
    }

    // MARK: - 界面派生

    var authorizationRequestedCount: Int {
        guard let plan = authorization.plan else { return 0 }
        return plan.statuses.filter { $0.status == .requested || $0.status == .granted }.count
    }

    var authorizationTotalCount: Int {
        authorization.plan?.statuses.count ?? WatchTypeSubset.requirements.count
    }

    var authorizationSummary: String {
        "\(authorizationRequestedCount)/\(authorizationTotalCount) 已请求"
    }

    var queueSummary: String {
        "\(queueStats.batchCount) 批 · \(queueStats.sampleCount) 样本 · \(queueStats.byteCount / 1024) KB"
    }

    var syncErrorText: String? { sync?.lastError }

    var lastAckAt: Date? { sync?.lastAckAt }

    var lastRunSampleCount: Int { lastRun?.totalSamples ?? 0 }

    var lastRunDeletionCount: Int { lastRun?.totalDeletions ?? 0 }

    var lastRunFailedCount: Int { lastRun?.failedTypes.count ?? 0 }

    // MARK: - 基础信息

    private static var osVersionText: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private static var appVersionText: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private func nextSequence() -> Int {
        UserDefaults.standard.integer(forKey: Self.sequenceKey) + 1
    }

    /// 后台 observer 必须 Wait 到真实采集/同步完成（及忙时合并补跑），再释放 HealthKit completion。
    private func requestBackgroundCatchUp() async {
        await catchUp.requestCatchUp { [weak self] in
            await self?.collectAndSync(reason: "后台")
        }
    }
}
