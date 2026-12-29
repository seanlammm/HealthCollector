import Foundation
import HealthKit
import Observation
import SwiftData
import UIKit

/// 后台 observer 对账使用的纯数据。SwiftData 的读取/写入在独立上下文完成，
/// 不把模型对象或 HealthKit 服务跨出主线程。
struct BackgroundObserverStatusUpdate: Sendable {
    let identifier: String
    let status: String
}

struct BackgroundObserverSelectionPlan: Sendable {
    let desiredIdentifiers: [String]
}

/// 默认启用、用户可关闭的 HealthKit observer + background delivery。
/// 公开 API 不保证进程常驻、不保证系统一定唤醒；这里只承诺：
/// 注册成功、回调可完成、失败有限退避、下次启动/前台做锚点补拉。
///
/// 关键状态区分：
/// - `isEnabled` 是用户长期偏好（持久化），演示模式下不会被改写；
/// - `isActive` 是当前进程是否真的有 observer；
/// - 切演示/不可用走 `suspendForModeChange()`，只停止运行时不改偏好；
/// - 用户关闭走 `setEnabled(false)`，先停止再返回，不受演示 guard 影响。
@MainActor
@Observable
final class BackgroundDeliveryManager {
    private let service: HealthKitService
    private let coordinator: CollectionCoordinator
    private let scheduler: BackgroundObserverScheduler
    private let defaults: UserDefaults
    private let eventLog: BackgroundObserverEventLog
    private let availability: () -> Bool
    private let entitlement: () -> Bool
    private var retryTasks: [String: Task<Void, Never>] = [:]
    private var statusWriteTask: Task<Void, Never>?

    static let enabledKey = "HealthCollector.backgroundDeliveryEnabled"
    static let lastCatchUpKey = "HealthCollector.backgroundDeliveryLastCatchUp"

    /// 首次安装、或从未改过开关时默认开启；显式关闭过则保留用户选择。
    /// 不用 `bool(forKey:)`，因为它把“未设置”和“显式关闭”都返回 false。
    nonisolated static func enabledPreference(in defaults: UserDefaults) -> Bool {
        (defaults.object(forKey: enabledKey) as? Bool) ?? true
    }

    var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledKey) }
    }

    /// 当前是否有已注册 observer。与用户偏好分开，避免演示模式把偏好改掉。
    private(set) var isActive = false
    private(set) var lastStatusMessage: String?
    private(set) var lastReconciledAt: Date?
    private(set) var lastCatchUpAt: Date?
    private(set) var lastObserverAt: Date?
    /// 只记录 App 处于后台时的 observer 回调，避免打开 App 后的前台回调把证据冲掉。
    private(set) var recentObserverEvents: [BackgroundObserverEvent] = []

    var entitlementConfigured: Bool { entitlement() }

    init(
        service: HealthKitService,
        coordinator: CollectionCoordinator,
        backend: BackgroundObserverBackend? = nil,
        defaults: UserDefaults = AppPreferences.defaults,
        eventLog: BackgroundObserverEventLog? = nil,
        availability: @escaping () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        entitlement: @escaping () -> Bool = {
            (Bundle.main.object(forInfoDictionaryKey: "HealthKitBackgroundDeliveryEntitlementEnabled") as? Bool) ?? false
        }
    ) {
        self.service = service
        self.coordinator = coordinator
        self.scheduler = BackgroundObserverScheduler(
            backend: backend ?? HealthKitObserverBackend(service: service)
        )
        self.defaults = defaults
        let log = eventLog ?? BackgroundObserverEventLog(defaults: defaults)
        self.eventLog = log
        self.availability = availability
        self.entitlement = entitlement
        self.isEnabled = Self.enabledPreference(in: defaults)
        self.recentObserverEvents = log.load()
    }

    /// 可观察家族：HKSampleType 的公开 observer。活动摘要/特征/附件/凭证/用药概念
    /// 没有同等的 HKSampleType observer，逐项返回 unsupported，不假装常驻。
    nonisolated static func unsupportedReason(for entry: TypeRegistryEntry) -> String? {
        switch entry.key {
        case "special.activitySummary": return "活动摘要不是 HKSampleType，没有 observer/background delivery"
        case "special.attachment": return "附件按需读取，无全库枚举/observer"
        case "special.verifiableClinicalRecord": return "凭证查询没有 HKSampleType observer"
        case "special.userAnnotatedMedication": return "用药概念查询不是 HKSampleType observer"
        default:
            if entry.family == "characteristic" { return "基本特征不是 HKSampleType，只能前台快照" }
            return nil
        }
    }

    // MARK: - User intent

    @discardableResult
    func setEnabled(_ enabled: Bool) async -> String {
        if !enabled {
            // 停止路径必须无条件先执行：演示模式、HealthKit 不可用、entitlement
            // 缺失都不能让 observer/重试/采集中途继续。
            isEnabled = false
            await stopRuntime(cancelCollection: true)
            let message = coordinator.isDemo
                ? "已关闭后台交付偏好；演示模式不会注册 observer。"
                : "已停止 background delivery；系统仍不会承诺任何常驻后台。"
            lastStatusMessage = message
            return message
        }

        guard !coordinator.isDemo else {
            let message = "演示模式不注册后台交付，也不改写后台开关偏好。"
            lastStatusMessage = message
            return message
        }
        guard availability() else {
            let message = "本设备不支持 HealthKit。"
            lastStatusMessage = message
            return message
        }
        guard entitlementConfigured else {
            // 构建本身没有 background-delivery entitlement 时拒绝开启，
            // 避免显示一个系统永远不会交付的“已开启”。
            isEnabled = false
            await stopRuntime(cancelCollection: false)
            let message = "未配置 HealthKit background-delivery entitlement；未注册 observer。"
            lastStatusMessage = message
            return message
        }

        isEnabled = true
        let report = await reconcileObservers()
        let message = describe(report)
        lastStatusMessage = message
        return message
    }

    // MARK: - Lifecycle

    /// 启动后恢复：真实模式按持久偏好恢复 observer，并补拉一次；
    /// 演示模式只停止运行时，不碰偏好。
    func prepareAfterLaunch() async {
        let enabledAtStart = isEnabled
        PerformanceProbe011p.event("def005.prepare.begin", ["enabled": enabledAtStart])
        guard !coordinator.isDemo, availability() else {
            await stopRuntime(cancelCollection: false)
            PerformanceProbe011p.event("def005.prepare.end", ["enabled": enabledAtStart, "skipped": true])
            return
        }
        if isEnabled {
            _ = await reconcileObservers()
            PerformanceProbe011p.event("def005.prepare.reconciled", ["enabled": enabledAtStart])
        } else {
            await stopRuntime(cancelCollection: false)
            PerformanceProbe011p.event("def005.prepare.reconciled", ["enabled": enabledAtStart])
        }
        // 前台补拉不依赖后台开关或 background-delivery entitlement：
        // 大退/重启后即使从未开启 observer，也要用已有 anchor 补一次漏。
        await catchUpIfNeeded(force: true)
        PerformanceProbe011p.event("def005.prepare.end", ["enabled": enabledAtStart])
    }

    /// scenePhase == .active：重新对齐 observer 集合（去掉已停用类型、
    /// 恢复缺失类型），再按约定做前台补拉。
    func applicationDidBecomeActive() async {
        guard !coordinator.isDemo, availability() else {
            await stopRuntime(cancelCollection: false)
            return
        }
        PerformanceProbe011p.event("def005.bg.reconcile.begin")
        if isEnabled {
            _ = await reconcileObservers()
        } else {
            await stopRuntime(cancelCollection: false)
        }
        PerformanceProbe011p.event("def005.bg.reconcile.end")
        await catchUpIfNeeded()
        PerformanceProbe011p.event("def005.bg.catchUp.end")
    }

    /// 切到演示/真实模式：停止运行时但不改用户长期偏好。
    func suspendForModeChange() async {
        await stopRuntime(cancelCollection: true)
    }

    /// 切回真实模式：只有偏好仍为 true 才恢复原设置。
    func resumeAfterModeChange() async {
        guard !coordinator.isDemo, availability() else {
            await stopRuntime(cancelCollection: false)
            return
        }
        if isEnabled {
            _ = await reconcileObservers()
        } else {
            await stopRuntime(cancelCollection: false)
        }
        await catchUpIfNeeded(force: true)
    }

    /// 类型启停后调用：已停用类型立即 stop，已启用类型按需补注册。
    func reconcileObservers() async -> BackgroundObserverScheduler.Report {
        guard !coordinator.isDemo, availability(), isEnabled else {
            await stopRuntime(cancelCollection: false)
            return BackgroundObserverScheduler.Report()
        }
        scheduler.resume()
        // 先等上一轮状态写入完成，避免旧 "registered" 在新结果后面落盘。
        await statusWriteTask?.value
        let desired = await desiredObserverIdentifiers()
        PerformanceProbe011p.event("def005.reconcile.desired", ["count": desired.count])
        let report = await scheduler.reconcile(
            desiredIdentifiers: desired,
            onUpdate: { [weak self] identifier, error, completion in
                guard let self else {
                    // manager 释放也必须完成系统回调，避免拖住后续 observer 交付。
                    completion()
                    return
                }
                self.observerFired(identifier: identifier, error: error, completion: completion)
            }
        )
        PerformanceProbe011p.event("def005.reconcile.scheduler", [
            "started": report.started.count, "alreadyActive": report.alreadyActive.count,
            "failures": report.failures.count
        ])
        isActive = scheduler.activeCount > 0

        var updates: [BackgroundObserverStatusUpdate] = []
        for identifier in report.started {
            let frequency = BackgroundDeliveryFrequency.label(for: identifier)
            updates.append(BackgroundObserverStatusUpdate(
                identifier: identifier, status: "registered(\(frequency))"
            ))
        }
        for failure in report.failures {
            if failure.errorCode == HKError.Code.errorDatabaseInaccessible.rawValue {
                // 锁屏时健康数据库受保护，enable 会失败；这不是永久配置错误，
                // 回前台/解锁后必须重试，不能一直显示“未注册”。
                updates.append(BackgroundObserverStatusUpdate(
                    identifier: failure.identifier, status: "enableDeferredLocked: \(failure.message)"
                ))
            } else {
                updates.append(BackgroundObserverStatusUpdate(
                    identifier: failure.identifier, status: "enableFailed: \(failure.message)"
                ))
            }
        }
        for identifier in report.stopped {
            updates.append(BackgroundObserverStatusUpdate(
                identifier: identifier, status: "disabled"
            ))
        }
        await persistObserverStatuses(updates)
        lastReconciledAt = .now
        lastStatusMessage = describe(report)
        return report
    }

    // MARK: - Registration

    private func desiredObserverIdentifiers() async -> [String] {
        guard let container = coordinator.realContext?.container else { return [] }
        let supportsHealthRecords = service.supportsHealthRecords
        let healthRecordsEntitlementConfigured = service.healthRecordsEntitlementConfigured
        let operatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
        return await Task.detached(priority: .utility) {
            Self.loadObserverSelectionPlan(
                container: container,
                supportsHealthRecords: supportsHealthRecords,
                healthRecordsEntitlementConfigured: healthRecordsEntitlementConfigured,
                operatingSystemVersion: operatingSystemVersion
            ).desiredIdentifiers
        }.value
    }

    /// DEF-011-005：类型目录可能数百项，不能用主线程 mainContext fetch/save。
    /// 用独立 ModelContext 一次性算出期望 observer 并保存不支持原因，完成后再回主线程注册。
    nonisolated static func loadObserverSelectionPlan(
        container: ModelContainer,
        supportsHealthRecords: Bool,
        healthRecordsEntitlementConfigured: Bool,
        operatingSystemVersion: OperatingSystemVersion
    ) -> BackgroundObserverSelectionPlan {
        let context = ModelContext(container)
        let states = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false && $0.enabled == true }
        ))) ?? []
        var desired: [String] = []
        var changed = false
        for state in states {
            guard let entry = TypeRegistry.entry(forIdentifier: state.identifier) else { continue }
            if let reason = BackgroundDeliveryManager.unsupportedReason(for: entry) {
                state.backgroundDeliveryStatus = "unsupported: \(reason)"
                changed = true
                continue
            }
            guard entry.isImplemented else {
                state.backgroundDeliveryStatus = "notImplemented"
                changed = true
                continue
            }
            if entry.requiresSpecialAccess,
               !supportsHealthRecords || !healthRecordsEntitlementConfigured {
                state.backgroundDeliveryStatus = "requiresSpecialAccess"
                changed = true
                continue
            }
            guard entry.supports(operatingSystemVersion: operatingSystemVersion),
                  HealthKitTypeFactory.objectType(
                      for: entry, operatingSystemVersion: operatingSystemVersion
                  ) is HKSampleType
            else {
                state.backgroundDeliveryStatus = "unsupportedOSOrType"
                changed = true
                continue
            }
            desired.append(entry.identifier)
        }
        if changed { try? context.save() }
        return BackgroundObserverSelectionPlan(desiredIdentifiers: desired)
    }

    private func describe(_ report: BackgroundObserverScheduler.Report) -> String {
        if report.failures.isEmpty {
            return "当前 \(scheduler.activeCount) 个 observer 处于注册状态（心率请求 immediate，其余 hourly）；成功回调不等于系统保证常驻。"
        }
        let locked = report.failures.filter {
            $0.errorCode == HKError.Code.errorDatabaseInaccessible.rawValue
        }.count
        let details = report.failures
            .prefix(6)
            .map { "\($0.identifier)：\($0.message)" }
            .joined(separator: "；")
        if locked > 0 {
            return "当前 \(scheduler.activeCount) 个 observer；\(report.failures.count) 个未注册，其中 \(locked) 个因锁屏暂不可用，解锁回前台会重试：\(details)"
        }
        return "当前 \(scheduler.activeCount) 个 observer；\(report.failures.count) 个未注册：\(details)"
    }

    // MARK: - Observer callback

    private func observerFired(
        identifier: String,
        error: Error?,
        completion: @escaping () -> Void
    ) {
        // 系统 completion 必须且只调用一次；无论成功、失败、取消或 self 已释放。
        let gate = BackgroundCompletionGate(completion)
        // 回调时刻的 App 状态才是证据；collectInBackground 结束时 App 可能已被用户打开。
        let firedAt = Date()
        let appState = UIApplication.shared.applicationState
        if let error {
            enqueueStatusUpdate(
                identifier: identifier, status: "observerError: \(error.localizedDescription)"
            )
            recordObserverEvent(
                identifier: identifier,
                appState: appState,
                outcome: "回调错误：\(error.localizedDescription)",
                isError: true,
                at: firedAt
            )
            gate.complete()
            return
        }
        let backgroundEventID = recordObserverEvent(
            identifier: identifier,
            appState: appState,
            outcome: "收到回调，开始采集",
            isError: false,
            at: firedAt
        )
        Task { @MainActor [weak self] in
            guard let self else {
                gate.complete()
                return
            }
            let outcome = await self.coordinator.collectInBackground(identifier: identifier)
            self.lastObserverAt = .now
            // 单类型 observer 成功不能更新 lastCatchUpKey：否则一个类型刚交付，
            // 就把“启动/回前台全量补拉”压掉一小时，其他类型漏掉的窗口永远补不上。
            let resultText: String
            switch outcome {
            case .collected:
                resultText = "已交付"
                self.enqueueStatusUpdate(identifier: identifier, status: "observerDelivered")
            case .failed:
                resultText = "采集失败，稍后重试"
                self.enqueueStatusUpdate(identifier: identifier, status: "observerCollectFailed")
            case .cancelled:
                resultText = "已取消"
                self.enqueueStatusUpdate(identifier: identifier, status: "observerCancelled")
            case .busy:
                // 启动注册 observer 时会出现集中回调；首个回调占住槽位，其余会 busy。
                // coordinator 已记下 pending，等当前任务释放后统一补拉，不能再写“已跳过”
                // 让用户以为这条数据永久丢了。
                resultText = "被其他采集任务占用，已排队补拉"
                self.enqueueStatusUpdate(identifier: identifier, status: "observerQueuedCatchUp")
            case .disabled:
                resultText = "类型已停用"
                self.enqueueStatusUpdate(identifier: identifier, status: "disabled")
            case .unsupported, .demo:
                resultText = "当前不支持"
                self.enqueueStatusUpdate(identifier: identifier, status: "unsupported")
            }
            let stateLabel = Self.appStateLabel(appState)
            if let backgroundEventID {
                self.recentObserverEvents = self.eventLog.update(
                    id: backgroundEventID,
                    outcome: resultText,
                    isError: outcome == .failed
                )
            }
            self.lastStatusMessage = "observer 回调：\(identifier) \(resultText)（\(stateLabel)）。"
            if outcome == .failed {
                self.scheduleRetry(identifier: identifier, attempt: 1)
            }
            gate.complete()
        }
    }

    /// 只把 App 在后台时的回调写入持久记录。打开 App 触发的 observer 回调属于前台行为，
    /// 不写入这里，否则一次打开就会用 203 条记录把真正的后台证据冲掉。
    @discardableResult
    private func recordObserverEvent(
        identifier: String,
        appState: UIApplication.State,
        outcome: String,
        isError: Bool,
        at: Date
    ) -> UUID? {
        guard appState == .background else { return nil }
        let displayName = TypeRegistry.entry(forIdentifier: identifier)?.chineseName ?? identifier
        let event = BackgroundObserverEvent(
            at: at,
            identifier: identifier,
            displayName: displayName,
            appState: Self.appStateLabel(appState),
            outcome: outcome,
            isError: isError
        )
        recentObserverEvents = eventLog.append(event)
        return event.id
    }

    func clearObserverEvents() {
        eventLog.clear()
        recentObserverEvents = []
    }

    private static func appStateLabel(_ state: UIApplication.State) -> String {
        switch state {
        case .active: return "前台"
        case .background: return "后台"
        case .inactive: return "非活跃"
        @unknown default: return "未知"
        }
    }

    private func scheduleRetry(identifier: String, attempt: Int) {
        guard isEnabled, isActive, BackgroundRetryPolicy.shouldRetry(attempt: attempt) else { return }
        guard let state = coordinator.realState(forIdentifier: identifier), state.enabled else { return }
        retryTasks[identifier]?.cancel()
        let delay = BackgroundRetryPolicy.delay(attempt: attempt)
        retryTasks[identifier] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.isEnabled, self.isActive else { return }
            guard let state = self.coordinator.realState(forIdentifier: identifier),
                  state.enabled else { return }
            let outcome = await self.coordinator.collectInBackground(identifier: identifier)
            switch outcome {
            case .collected:
                await self.persistObserverStatuses([
                    BackgroundObserverStatusUpdate(identifier: identifier, status: "retryDelivered")
                ])
                self.retryTasks[identifier] = nil
            case .failed:
                self.scheduleRetry(identifier: identifier, attempt: attempt + 1)
            case .cancelled, .disabled, .busy, .unsupported, .demo:
                self.retryTasks[identifier] = nil
            }
        }
    }

    /// 重启/回前台补拉：不依赖后台唤醒或后台开关，用同一 anchor 检查点补漏。
    /// 启动时 force 一次；回前台默认 5 分钟内不重复全量补拉，避免频繁查询。
    func catchUpIfNeeded(force: Bool = false, minimumInterval: TimeInterval = 300) async {
        guard !coordinator.isDemo, availability(), coordinator.realContext != nil else { return }
        let last = defaults.double(forKey: Self.lastCatchUpKey)
        let age = Date().timeIntervalSince1970 - last
        guard force || last == 0 || age > minimumInterval else { return }
        // 采集互斥由 coordinator 统一处理：已有手动/后台任务时，补拉会记成
        // pending，等当前任务释放后自动再跑。这里不能直接 return，否则启动时
        // 注册 observer 触发的回调会把这轮全量补拉永久挡掉。
        PerformanceProbe011p.event("def005.catchUp.begin", ["force": force])
        let didRun = await coordinator.catchUpInBackground()
        PerformanceProbe011p.event("def005.catchUp.end", ["didRun": didRun])
        if didRun {
            lastCatchUpAt = .now
            defaults.set(Date().timeIntervalSince1970, forKey: Self.lastCatchUpKey)
        }
    }

    // MARK: - Stop

    private func stopRuntime(cancelCollection: Bool) async {
        let stopped = await scheduler.suspend()
        isActive = false
        for task in retryTasks.values { task.cancel() }
        retryTasks.removeAll()
        await persistObserverStatuses(stopped.map {
            BackgroundObserverStatusUpdate(identifier: $0, status: "disabled")
        })
        if !isEnabled {
            lastStatusMessage = "后台 observer 已关闭；前台打开/回前台仍会用已保存锚点补拉一次。"
        }
        if cancelCollection {
            coordinator.cancel()
        }
    }

    /// 观测回调不等待落盘，但批量写入与对账写入必须串行，避免较早结果最后覆盖。
    /// 始终写真实 context：切到演示模式时也要如实标记真实 observer 已停止。
    private func enqueueStatusUpdate(identifier: String, status: String) {
        guard let container = coordinator.realContext?.container else { return }
        let previous = statusWriteTask
        let update = BackgroundObserverStatusUpdate(identifier: identifier, status: status)
        statusWriteTask = Task.detached(priority: .utility) {
            if let previous { await previous.value }
            Self.writeObserverStatuses([update], container: container)
        }
    }

    private func persistObserverStatuses(_ updates: [BackgroundObserverStatusUpdate]) async {
        guard !updates.isEmpty, let container = coordinator.realContext?.container else { return }
        let previous = statusWriteTask
        let task = Task.detached(priority: .utility) {
            if let previous { await previous.value }
            Self.writeObserverStatuses(updates, container: container)
        }
        statusWriteTask = task
        await task.value
    }

    /// 独立上下文批量处理观察回调/注册结果，不再按每条 observer 各做一次主线程 fetch+save。
    nonisolated static func writeObserverStatuses(
        _ updates: [BackgroundObserverStatusUpdate],
        container: ModelContainer
    ) {
        guard !updates.isEmpty else { return }
        let context = ModelContext(container)
        let states = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false }
        ))) ?? []
        var firstByIdentifier: [String: TypeStateEntity] = [:]
        for state in states where firstByIdentifier[state.identifier] == nil {
            firstByIdentifier[state.identifier] = state
        }
        let now = Date()
        var changed = false
        for update in updates {
            guard let state = firstByIdentifier[update.identifier] else { continue }
            state.backgroundDeliveryStatus = update.status
            state.updatedAt = now
            changed = true
        }
        if changed { try? context.save() }
    }
}

/// 保证系统 observer completion 只调用一次。即使回调路径重复、
/// Task 被取消或 self 提前释放，也不会漏调/重调。
final class BackgroundCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let completion: () -> Void

    init(_ completion: @escaping () -> Void) {
        self.completion = completion
    }

    func complete() {
        lock.lock()
        if completed {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        completion()
    }
}
