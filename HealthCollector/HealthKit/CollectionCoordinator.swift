import Foundation
import HealthKit
import HealthSyncCore
import Observation
import SwiftData

enum HistoryScope: String, CaseIterable, Identifiable, Hashable {
    case thirtyDays
    case all

    var id: String { rawValue }
    var label: String { self == .thirtyDays ? "最近 30 天" : "全部可访问历史" }
    var detail: String {
        self == .thirtyDays
            ? "快速试用入口，不能代表全历史导出。"
            : "从系统可返回的最早样本开始回填；仍受授权、来源与系统保留限制。"
    }

    func startDate(now: Date = .now) -> Date? {
        switch self {
        case .thirtyDays: return now.addingTimeInterval(-30 * 86_400)
        case .all: return nil
        }
    }
}

struct TypeCollectionStats {
    var fetched: Int = 0
    /// 仅统计真正的健康样本/记录；静态特征（生日、血型等）不计入。
    /// 撤权后静态特征仍可能读到，不能让它掩盖“没有读到任何样本”。
    var sampleFetched: Int = 0
    var stored: Int = 0
    var deleted: Int = 0
    var lastSampleDate: Date?
    var payloadNote: String?
}

/// 一轮手动采集的可见结果。HealthKit 不会把“读取授权被撤销/拒绝”作为错误返回：
/// 撤权后查询只会得到 0 条，所以必须单独呈现“0 条”，不能只说“处理完成”。
struct CollectionRunSummary: Equatable {
    let processed: Int
    let total: Int
    let fetched: Int
    /// 不含生日、血型等静态特征；判断是否读到健康样本只看这个计数。
    var sampleFetched: Int = 0
    let stored: Int
    /// 本轮真正处理的删除数。删除事件也证明读取权限可用，不能当成“没读到”。
    var deleted: Int = 0
    let failed: Int
    let cancelled: Bool
    /// 0 新样本时做一次历史探测；探测到旧样本说明权限仍可用，只是增量没有变化。
    var probeFoundSample: Bool = false

    /// 全部类型都失败时不再归因于权限；失败详情由“最近失败”呈现。
    /// 只读取到静态特征也算“没有读到样本”，否则撤权后会被 5 条特征值掩盖。
    /// 删除事件或历史探测成功都证明读取链路可用，不能误报权限问题。
    var readNothing: Bool {
        !cancelled && sampleFetched == 0 && deleted == 0 && !probeFoundSample && failed < total
    }

    var message: String {
        let progress = "处理 \(processed)/\(total) 个类型"
        if cancelled {
            return "本轮采集已暂停或取消：\(progress)，读取 \(fetched) 条，新增或更新 \(stored) 条。"
        }
        if readNothing {
            var text = "本轮采集结束：\(progress)，但未读取到任何健康样本。"
            if fetched > 0 {
                text += "仅读取到 \(fetched) 条静态特征值（如生日、血型），它们不能证明样本读取权限可用。"
            }
            text += "系统不会把读取权限被撤销或拒绝作为错误返回。"
            if failed > 0 {
                text += "另有 \(failed) 个类型失败，见最近失败。"
            }
            return text
        }
        if sampleFetched == 0 && deleted > 0 {
            var text = "本轮采集结束：\(progress)，没有新增健康样本；处理了 \(deleted) 条删除，新增或更新 \(stored) 条"
            if failed > 0 {
                text += "，\(failed) 个类型失败"
            }
            return text + "。"
        }
        if sampleFetched == 0 && probeFoundSample {
            var text = "本轮采集结束：\(progress)，没有新增或删除样本（增量已是最新）"
            if failed > 0 {
                text += "，\(failed) 个类型失败"
            }
            return text + "。"
        }
        var text = "本轮采集结束：\(progress)，读取 \(fetched) 条，新增或更新 \(stored) 条"
        if deleted > 0 {
            text += "，处理 \(deleted) 条删除"
        }
        if failed > 0 {
            text += "，\(failed) 个类型失败"
        }
        return text + "。"
    }
}

enum BackgroundCollectionOutcome: Equatable {
    case collected
    case disabled
    case busy
    case unsupported
    case cancelled
    case failed
    case demo
}

/// 用户主动同步（可等待）的结构化结果。
/// `summary` 仅在真正跑完/取消了一轮手动采集时有值；不可执行、演示与排队取消时为 nil。
struct ManualSyncResult: Equatable {
    enum Status: String, Equatable {
        case succeeded
        case noReadableSamples
        case partialFailure
        case failed
        case cancelled
        case notExecutable
        case demo
    }

    let status: Status
    let message: String
    let summary: CollectionRunSummary?
    /// 条件恢复后是否值得让用户重试（例如导出准备/后台占用/取消）。
    let canRetry: Bool

    var isSuccess: Bool { status == .succeeded }
    var processed: Int { summary?.processed ?? 0 }
    var total: Int { summary?.total ?? 0 }
    var stored: Int { summary?.stored ?? 0 }
    var failed: Int { summary?.failed ?? 0 }

    init(status: Status, message: String, summary: CollectionRunSummary? = nil, canRetry: Bool) {
        self.status = status
        self.message = message
        self.summary = summary
        self.canRetry = canRetry
    }

    /// 把一轮真实手动采集的 summary 归类为结果；不改变 summary 的原有文案。
    init(summary: CollectionRunSummary) {
        let status: Status
        if summary.cancelled {
            status = .cancelled
        } else if summary.total > 0 && summary.failed >= summary.total {
            status = .failed
        } else if summary.failed > 0 {
            status = .partialFailure
        } else if summary.readNothing {
            status = .noReadableSamples
        } else {
            status = .succeeded
        }
        self.init(status: status, message: summary.message, summary: summary, canRetry: status != .succeeded)
    }

    static func notExecutable(_ message: String, canRetry: Bool) -> ManualSyncResult {
        ManualSyncResult(status: .notExecutable, message: message, canRetry: canRetry)
    }
}

@MainActor
@Observable
final class CollectionCoordinator {
    private let app: AppState
    let service = HealthKitService()

    var isRunning = false
    var isPaused = false
    /// 导出快照准备期间占用同一 job 槽位；采集/observer/载荷重试都会被拒绝。
    private(set) var isExportingSnapshot = false
    var currentTypeName: String?
    var progressDone = 0
    var progressTotal = 0
    var lastMessage: String?
    var lastError: String?
    /// 最近一轮手动采集的读取/写入计数；用于识别撤权后“0 条但显示完成”的假成功。
    private(set) var lastRunSummary: CollectionRunSummary?
    /// 用户已点“开始/继续采集”，但槽位被后台补拉/整理占用；任务结束后自动开始。
    private(set) var isManualStartQueued = false
    /// 启动注册 observer 时，系统会立即回调大量类型；首个回调占住槽位后，
    /// 其余回调只能拿到 busy。若此时正好要补拉，先记住意图，等当前任务释放后再补拉，
    /// 否则启动/回前台的全量补拉会被这波回调永久压掉。
    private(set) var isCatchUpPending = false

    /// 当前占用采集槽位的来源。UI 只能用手动来源驱动“暂停/取消”，
    /// 否则后台 observer/补拉会让控制区在“开始”和“暂停”之间来回闪。
    var activeJobSource: CollectionJobSource? { jobGate.active }
    var isManualCollectionRunning: Bool {
        isRunning && jobGate.active == .manual
    }
    var isBackgroundCollectionRunning: Bool {
        guard isRunning, let source = jobGate.active else { return false }
        return source == .background || source == .catchUp || source == .payloadRetry
    }

    var selectedScope: HistoryScope {
        didSet { AppPreferences.defaults.set(selectedScope.rawValue, forKey: Self.scopeKey) }
    }

    private var pauseRequested = false
    private var activeTask: Task<Void, Never>?
    private let jobGate = CollectionJobGate()
    /// 等待本轮手动同步结果的调用方（主动 syncNow 或后台占用时排队的 syncNow 共享同一轮）。
    @ObservationIgnored private var manualSyncWaiters: [CheckedContinuation<ManualSyncResult, Never>] = []
    /// 测试/诊断可观察：当前等待手动同步结果的调用方数量。
    var manualSyncWaiterCount: Int { manualSyncWaiters.count }
    /// 仅测试注入：替代真正的 HealthKit 手动采集执行体；默认 nil 时保持原采集流程。
    @ObservationIgnored var manualRunOverride: (@MainActor ([TypeRegistryEntry], Date, HistoryScope) async -> CollectionRunSummary?)?
    private var lastBackgroundOutcome: BackgroundCollectionOutcome?
    private var fixedBoundary = Date()
    private static let scopeKey = "HealthCollector.historyScope"
    static let defaultSelectionVersionKey = "HealthCollector.defaultTypeSelectionVersion"
    private static let batchLimit = 500

    init(app: AppState) {
        self.app = app
        let stored = AppPreferences.defaults.string(forKey: Self.scopeKey)
        self.selectedScope = HistoryScope(rawValue: stored ?? "") ?? .thirtyDays
    }

    var context: ModelContext? { app.container?.mainContext }
    var realContext: ModelContext? { app.realContainer?.mainContext }
    var isDemo: Bool { app.isDemo }

    func realState(forIdentifier identifier: String) -> TypeStateEntity? {
        guard let realContext else { return nil }
        return try? realContext.fetch(
            FetchDescriptor<TypeStateEntity>(predicate: #Predicate {
                $0.identifier == identifier && $0.isDemo == false
            })
        ).first
    }

    // MARK: - Type states

    @discardableResult
    func ensureTypeStates(enableStandard: Bool = false) -> Int {
        guard let context else { return 0 }
        let existing = (try? context.fetch(FetchDescriptor<TypeStateEntity>())) ?? []
        let keys = Set(existing.map(\.key))
        var created = 0
        for entry in TypeRegistry.entries {
            let key = "\(isDemo ? "demo" : "real")|\(entry.identifier)"
            if keys.contains(key) { continue }
            let isStandard = entry.accessGroup == "standard"
            // 真实库新建状态按当前默认集合（11 类）启用；演示库保持旧行为，
            // 避免默认范围切换改掉演示数据的可浏览类型。
            let defaultEnabled = !isDemo && DefaultTypeSelection.includes(entry: entry)
            let state = TypeStateEntity(
                identifier: entry.identifier,
                isDemo: isDemo,
                enabled: defaultEnabled || (enableStandard && isStandard),
                historyScope: selectedScope.rawValue
            )
            context.insert(state)
            created += 1
        }
        if created > 0 { try? context.save() }
        return created
    }

    /// 默认集合版本提升时迁移真实库：v1→v2 只补开新增的 HRV RMSSD，
    /// 保留此前的手动启停；新库或更早旧库一次性重设为当前默认集合。
    /// 版本未提升时不会覆盖用户在本机手动做的启停选择。
    @discardableResult
    func applyDefaultTypeSelectionIfNeeded(defaults: UserDefaults = AppPreferences.defaults) -> Int {
        guard !isDemo else { return 0 }
        let selection = DefaultTypeSelection.shared
        guard selection.version > 0 else { return 0 }
        let appliedVersion = defaults.integer(forKey: Self.defaultSelectionVersionKey)
        guard selection.version > appliedVersion else { return 0 }
        guard let context else { return 0 }
        ensureTypeStates()
        let states = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false }
        ))) ?? []
        var changed = 0
        if appliedVersion == 1 && selection.version == 2 {
            let additions = DefaultTypeSelection.version2AddedKeys
            for state in states {
                guard let entry = TypeRegistry.entry(forIdentifier: state.identifier),
                      additions.contains(entry.key),
                      !state.enabled
                else { continue }
                state.enabled = true
                state.updatedAt = .now
                changed += 1
            }
            if changed > 0 { try? context.save() }
            defaults.set(selection.version, forKey: Self.defaultSelectionVersionKey)
            if changed > 0 {
                lastMessage = "已补开 HRV RMSSD 采集（集合版本 \(selection.version)），并保留此前的其他启用/停用选择。"
            }
            return changed
        }
        for state in states {
            guard let entry = TypeRegistry.entry(forIdentifier: state.identifier) else { continue }
            let desired = selection.keys.contains(entry.key)
            if state.enabled != desired {
                state.enabled = desired
                state.updatedAt = .now
                changed += 1
            }
        }
        if changed > 0 { try? context.save() }
        defaults.set(selection.version, forKey: Self.defaultSelectionVersionKey)
        if changed > 0 {
            lastMessage = "默认采集范围已收窄到 \(selection.keys.count) 类（集合版本 \(selection.version)），共调整 \(changed) 个类型。"
        }
        return changed
    }

    func enableAllStandardTypes() {
        guard let context else { return }
        ensureTypeStates()
        let states = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false }
        ))) ?? []
        if isDemo {
            let demoStates = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
                predicate: #Predicate { $0.isDemo == true }
            ))) ?? []
            for state in demoStates {
                if let entry = TypeRegistry.entry(forIdentifier: state.identifier),
                   entry.accessGroup == "standard",
                   entry.isSupportedByCurrentOS {
                    state.enabled = true
                }
            }
        } else {
            for state in states {
                if let entry = TypeRegistry.entry(forIdentifier: state.identifier),
                   entry.accessGroup == "standard",
                   entry.isSupportedByCurrentOS {
                    state.enabled = true
                }
            }
        }
        try? context.save()
        lastMessage = "已启用普通类型组；临床、凭证、附件仍需单独选择。"
    }

    func setEnabled(_ entry: TypeRegistryEntry, enabled: Bool) {
        guard let context else { return }
        let key = "\(isDemo ? "demo" : "real")|\(entry.identifier)"
        let descriptor = FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.key == key })
        if let state = try? context.fetch(descriptor).first {
            state.enabled = enabled
            state.updatedAt = .now
        } else {
            let state = TypeStateEntity(identifier: entry.identifier, isDemo: isDemo, enabled: enabled, historyScope: selectedScope.rawValue)
            context.insert(state)
        }
        try? context.save()
    }

    func state(for entry: TypeRegistryEntry) -> TypeStateEntity? {
        guard let context else { return nil }
        let key = "\(isDemo ? "demo" : "real")|\(entry.identifier)"
        return try? context.fetch(
            FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.key == key })
        ).first
    }

    // MARK: - Authorization

    /// 按 Apple API 规则逐类型分流，并把实际是否发起、结果写回台账。
    /// - correlation 不直接请求父类型，只请求其成员类型；
    /// - requiresPerObjectAuthorization 的类型走 requestPerObjectReadAuthorization；
    /// - 临床/CDA/凭证先检查 supportsHealthRecords 与 entitlement 配置；
    /// - 临床组单独请求，不给普通组拖累。
    func requestAuthorization() async {
        guard !isDemo else {
            lastMessage = "演示模式不请求系统健康权限。"
            return
        }
        guard HKHealthStore.isHealthDataAvailable() else {
            lastError = "本设备不支持 HealthKit。"
            return
        }
        guard let context else { return }
        lastError = nil
        ensureTypeStates()
        let allStates = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false }
        ))) ?? []
        let states = allStates.filter { $0.enabled }
        let entries = states.compactMap { TypeRegistry.entry(forIdentifier: $0.identifier) }
        guard !entries.isEmpty else {
            lastError = "没有已启用的类型。请先在目录中启用类型组。"
            return
        }

        let plan = AuthorizationPlanner.makePlan(
            entries: entries,
            supportsHealthRecords: service.supportsHealthRecords,
            entitlementConfigured: service.healthRecordsEntitlementConfigured
        )
        var stateByIdentifier: [String: TypeStateEntity] = [:]
        for state in allStates {
            stateByIdentifier[state.identifier] = state
        }

        // 先把未发起的逐类型状态写入台账，避免统一 requested=true。
        for (identifier, item) in plan.ledger {
            guard let state = stateByIdentifier[identifier] else { continue }
            state.authorizationRequested = item.attempted
            state.lastAuthorizationResult = item.result
            state.updatedAt = .now
        }
        try? context.save()

        var failures: [String] = []

        if !plan.standardTypes.isEmpty {
            let outcome = await service.requestReadAuthorization(types: Set(plan.standardTypes))
            let result = outcome.completed
                ? "requested（普通授权；系统不暴露逐类型读取结果）"
                : "failed: \(outcome.errorDescription ?? "未知错误")"
            for identifier in plan.standardDirectOwnerKeys {
                guard let state = stateByIdentifier[identifier] else { continue }
                state.authorizationRequested = true
                state.authorizationRequestedAt = .now
                state.lastAuthorizationResult = result
                state.updatedAt = .now
            }
            for identifier in plan.standardChildOwnerKeys {
                guard let state = stateByIdentifier[identifier] else { continue }
                let owners = plan.correlationChildOwners[identifier] ?? []
                state.authorizationRequested = true
                state.authorizationRequestedAt = .now
                state.lastAuthorizationResult = outcome.completed
                    ? "requestedAsCorrelationChild: \(owners.joined(separator: ","))"
                    : "failedAsCorrelationChild: \(outcome.errorDescription ?? "未知错误")"
                state.updatedAt = .now
            }
            if !outcome.completed {
                failures.append("普通组：\(outcome.errorDescription ?? "未知错误")")
            }
            try? context.save()
        }

        for request in plan.perObjectRequests {
            let outcome = await service.requestPerObjectReadAuthorization(type: request.type, predicate: nil)
            if let state = stateByIdentifier[request.entry.key] {
                state.authorizationRequested = true
                state.authorizationRequestedAt = .now
                state.lastAuthorizationResult = outcome.completed
                    ? "perObjectRequested（系统按对象授权；未披露逐对象选择结果）"
                    : "perObjectFailed: \(outcome.errorDescription ?? "未知错误")"
                state.updatedAt = .now
            }
            if !outcome.completed {
                failures.append("\(request.entry.chineseName)：\(outcome.errorDescription ?? "未知错误")")
            }
            try? context.save()
        }

        if !plan.clinicalTypes.isEmpty {
            let outcome = await service.requestReadAuthorization(types: Set(plan.clinicalTypes))
            let result = outcome.completed
                ? "requested（临床特殊组；系统不暴露逐类型读取结果）"
                : "failed: \(outcome.errorDescription ?? "未知错误")"
            for identifier in plan.clinicalOwnerKeys {
                guard let state = stateByIdentifier[identifier] else { continue }
                state.authorizationRequested = true
                state.authorizationRequestedAt = .now
                state.lastAuthorizationResult = result
                state.updatedAt = .now
            }
            if !outcome.completed {
                failures.append("临床组：\(outcome.errorDescription ?? "未知错误")")
            }
            try? context.save()
        }

        if plan.requestedTargetCount == 0 {
            lastMessage = "没有可发起的授权目标；逐类型原因已写入台账（unsupportedOS、requiresSpecialAccess、onDemandOnly、mappingMissing 或未实现）。"
        } else if failures.isEmpty {
            lastMessage = "已按类型分流请求 \(plan.requestedTargetCount) 个授权目标（普通 \(plan.standardTypes.count)、逐对象 \(plan.perObjectRequests.count)、临床 \(plan.clinicalTypes.count)）；系统不暴露逐类型读取结果。空结果不能判定拒绝。"
        } else {
            lastError = failures.joined(separator: "；")
            lastMessage = "部分授权组失败；普通组、逐对象组、临床组互不合并，详见类型台账。"
        }
    }

    // MARK: - Export snapshot lock

    /// 导出准备必须与采集/载荷重试互斥。快照阶段只读数据库并把结果写入 staging；
    /// 拿到槽位后新的手动/后台任务会得到 busy，而不是边采集边导出。
    func beginExportSnapshot() -> Bool {
        guard !isRunning else { return false }
        // 附件读取也占用同一 job 槽位；已经开始的 await 附件生命周期会在
        // 解码/写载荷期间一直持有它，因此这里会明确拒绝，而不是等它写完。
        guard jobGate.acquire(.exportSnapshot) else { return false }
        isExportingSnapshot = true
        lastMessage = "正在准备导出快照；采集、附件与载荷写入不会在准备期间进行。"
        return true
    }

    func endExportSnapshot() {
        guard jobGate.release(.exportSnapshot) else { return }
        isExportingSnapshot = false
        lastMessage = "导出快照已冻结，采集可继续。"
        drainPendingCatchUp()
    }

    // MARK: - Collection control

    /// 所有手动/后台/重试/补拉都必须先抢到同一个 job 槽位。
    /// MainActor 上 check-and-set 之间没有 await，因此两个 observer 与手动请求
    /// 不会同时进入同一个 SwiftData context。
    private func acquire(_ source: CollectionJobSource) -> Bool {
        guard jobGate.acquire(source) else { return false }
        isRunning = true
        return true
    }

    private func release(_ source: CollectionJobSource) {
        guard jobGate.release(source) else { return }
        activeTask = nil
        isRunning = false
        isPaused = false
        pauseRequested = false
        currentTypeName = nil
        // 用户在后台补拉期间点过“开始/继续采集”：等后台任务真正释放槽位后
        // 再排队启动手动采集，避免后台状态把手动按钮变成“暂停/取消”。
        if isManualStartQueued, source != .manual {
            scheduleQueuedManualStartIfNeeded()
        }
        // 启动注册 observer 时，系统会为大量类型立刻回调；第一个回调占住槽位，
        // 其余回调拿到 busy。若此时前台补拉被挡掉，不能就此丢掉整轮补拉。
        // 先记下 pending，等当前任务释放后再补一次；补拉本身仍走同一 job 槽位。
        if source != .catchUp {
            drainPendingCatchUp()
        }
    }

    /// 当前任务释放后补做被挡掉的全量补拉。避免在 release 内直接 await，
    /// 否则新任务会和旧任务的收尾在同一调用栈里递归。
    private func drainPendingCatchUp() {
        guard isCatchUpPending, !isRunning, !isExportingSnapshot else { return }
        isCatchUpPending = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.catchUpInBackground()
        }
    }

    /// 非手动任务释放槽位后自动补跑排队中的手动采集（含 syncNow 等待者）。
    private func scheduleQueuedManualStartIfNeeded() {
        guard isManualStartQueued else { return }
        Task { @MainActor [weak self] in
            guard let self, self.isManualStartQueued else { return }
            self.start()
        }
    }

    private func enabledRealStates(in context: ModelContext) -> [TypeStateEntity] {
        (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false && $0.enabled == true }
        ))) ?? []
    }

    private func orderedManualEntries(for states: [TypeStateEntity]) -> [TypeRegistryEntry] {
        states.compactMap { TypeRegistry.entry(forIdentifier: $0.identifier) }
            .filter { $0.isImplemented }
            .sorted { lhs, rhs in
                let order = ["quantity": 0, "category": 1, "characteristic": 2, "correlation": 3, "document": 4, "scoredAssessment": 5, "clinical": 6, "special": 7]
                return (order[lhs.family] ?? 9, lhs.key) < (order[rhs.family] ?? 9, rhs.key)
            }
    }

    /// 占用 `.manual` 槽位并启动一轮手动采集。调用方已在这之前完成全部校验。
    @discardableResult
    private func launchManualRun(entries: [TypeRegistryEntry], states: [TypeStateEntity], context: ModelContext) -> Bool {
        guard acquire(.manual) else { return false }
        pauseRequested = false
        isPaused = false
        progressDone = 0
        progressTotal = entries.count
        lastError = nil
        lastMessage = nil
        lastRunSummary = nil
        fixedBoundary = .now
        for state in states {
            state.historyScope = selectedScope.rawValue
        }
        try? context.save()

        let boundary = fixedBoundary
        let scope = selectedScope
        activeTask = Task { [weak self] in
            guard let self else { return }
            let summary = await self.performManualRun(entries: entries, boundary: boundary, scope: scope)
            self.finishManualRun(summary)
        }
        return true
    }

    private func performManualRun(
        entries: [TypeRegistryEntry],
        boundary: Date,
        scope: HistoryScope
    ) async -> CollectionRunSummary? {
        if let manualRunOverride {
            return await manualRunOverride(entries, boundary, scope)
        }
        return await run(entries: entries, boundary: boundary, scope: scope)
    }

    /// 所有手动采集的收尾都走这里：先释放槽位（可能触发排队补跑/待处理补拉），
    /// 再把本轮真实结果交给所有等待者。summary 缺失也要 resume，不能让调用方永久挂起。
    private func finishManualRun(_ summary: CollectionRunSummary?) {
        let result: ManualSyncResult
        if let summary {
            // run(...) 已在结束时写入同值；测试替身路径也走这里，保证等待者、lastRunSummary 与 lastMessage 一致。
            lastRunSummary = summary
            lastMessage = summary.message
            result = ManualSyncResult(summary: summary)
        } else if Task.isCancelled {
            result = ManualSyncResult(status: .cancelled, message: "本轮采集已取消；已完成批次保留。", canRetry: true)
            lastMessage = result.message
        } else {
            result = ManualSyncResult(status: .failed, message: "本轮采集未能完成：本地数据暂不可用。", canRetry: true)
            lastMessage = result.message
        }
        release(.manual)
        resolveManualSyncWaiters(result)
    }

    /// 等待中的调用方共享同一轮手动采集的结果；统一在 MainActor 上 resume。
    private func waitForManualSync() async -> ManualSyncResult {
        await withCheckedContinuation { continuation in
            manualSyncWaiters.append(continuation)
        }
    }

    private func resolveManualSyncWaiters(_ result: ManualSyncResult) {
        guard !manualSyncWaiters.isEmpty else { return }
        let waiters = manualSyncWaiters
        manualSyncWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    // MARK: - Active sync (awaitable result)

    /// 主动同步入口：开始一轮手动采集并等待其真正结束。
    /// - 手动采集正在运行或已排队（后台任务占用槽位）：加入同一轮，不重复启动。
    /// - 后台补拉/载荷任务/附件读取占用槽位：记为排队意图，等 release 后自动补跑再返回。
    /// - 演示模式、导出快照准备中、没有启用类型、本地容器未就绪：立即返回不可执行的结构化结果。
    /// - 不会把上一轮的 `lastRunSummary` 当成本次结果；只有本轮结束（或取消）才会 resume。
    func syncNow() async -> ManualSyncResult {
        if isDemo {
            lastMessage = "演示模式使用内存合成数据，不调用 HealthKit。"
            return ManualSyncResult(status: .demo, message: lastMessage!, canRetry: false)
        }
        if isExportingSnapshot {
            lastMessage = "导出快照准备中，暂不开始采集；准备完成后可继续。"
            return .notExecutable(lastMessage!, canRetry: true)
        }
        if isManualCollectionRunning || isManualStartQueued {
            return await waitForManualSync()
        }
        if isRunning || jobGate.isBusy {
            // 后台 observer/补拉/载荷任务/附件读取占用槽位：不重复启动，排队等待自动补跑。
            isManualStartQueued = true
            lastMessage = nil
            lastError = nil
            return await waitForManualSync()
        }
        guard let context else {
            let message = "本地数据容器尚未就绪，暂时无法开始采集。"
            lastMessage = message
            return .notExecutable(message, canRetry: true)
        }
        lastError = nil
        ensureTypeStates()
        let states = enabledRealStates(in: context)
        let entries = orderedManualEntries(for: states)
        guard !entries.isEmpty else {
            let message = "没有已启用的类型。请先在类型目录启用至少一组。"
            lastError = message
            return .notExecutable(message, canRetry: false)
        }
        guard launchManualRun(entries: entries, states: states, context: context) else {
            let message = "暂时无法开始手动采集，请稍后再试。"
            lastMessage = message
            return .notExecutable(message, canRetry: true)
        }
        // launchManualRun 与这里都在当前 MainActor 同步段内：Task 还没机会执行，waiters 先注册。
        return await waitForManualSync()
    }

    func start() {
        isManualStartQueued = false
        guard !isDemo else {
            lastMessage = "演示模式使用内存合成数据，不调用 HealthKit。"
            resolveManualSyncWaiters(ManualSyncResult(status: .demo, message: lastMessage!, canRetry: false))
            return
        }
        if isRunning {
            // 后台 observer/补拉/载荷重试占用槽位时，不把 UI 变成暂停/取消；
            // 记录用户意图，等 release 后自动开始。
            if jobGate.active != .manual {
                isManualStartQueued = true
                lastMessage = nil
                lastError = nil
            }
            return
        }
        guard !isExportingSnapshot else {
            lastMessage = "导出快照准备中，暂不开始采集；准备完成后可继续。"
            resolveManualSyncWaiters(.notExecutable(lastMessage!, canRetry: true))
            return
        }
        guard let context else {
            let message = "本地数据容器尚未就绪，暂时无法开始采集。"
            lastMessage = message
            resolveManualSyncWaiters(.notExecutable(message, canRetry: true))
            return
        }
        lastError = nil
        ensureTypeStates()
        let states = enabledRealStates(in: context)
        let entries = orderedManualEntries(for: states)
        guard !entries.isEmpty else {
            lastError = "没有已启用的类型。请先在类型目录启用至少一组。"
            resolveManualSyncWaiters(.notExecutable(lastError!, canRetry: false))
            return
        }
        guard launchManualRun(entries: entries, states: states, context: context) else {
            if jobGate.isBusy {
                // 排队的启动窗口内槽位又被其他非手动任务（如附件）占用：保留排队意图，等下一次 release。
                isManualStartQueued = true
                lastMessage = nil
                lastError = nil
            } else {
                let message = "暂时无法开始手动采集，请稍后再试。"
                lastMessage = message
                resolveManualSyncWaiters(.notExecutable(message, canRetry: true))
            }
            return
        }
    }

    func pause() {
        guard isManualCollectionRunning else { return }
        pauseRequested = true
        isPaused = true
        lastMessage = "正在暂停；当前批次完成后停止，检查点已保存。"
    }

    func resume() {
        if isManualCollectionRunning {
            pauseRequested = false
            isPaused = false
            return
        }
        start()
    }

    /// 取消“后台占用时排队的手动采集”，不会取消正在跑的后台任务。
    func cancelManualStartQueue() {
        guard isManualStartQueued else { return }
        isManualStartQueued = false
        lastMessage = "已取消排队；后台整理完成后不会自动开始手动采集。"
        resolveManualSyncWaiters(ManualSyncResult(status: .cancelled, message: lastMessage!, canRetry: true))
    }

    func cancel() {
        isManualStartQueued = false
        guard isRunning || activeTask != nil else {
            // 没有任务时不要留下 pauseRequested=true，否则后续前台补拉会被误停。
            pauseRequested = false
            isPaused = false
            // 仅剩排队的手动同步等待者（例如附件占用槽位）：排队已取消，立即 resume。
            if !manualSyncWaiters.isEmpty {
                lastMessage = "已取消等待中的手动同步。"
                resolveManualSyncWaiters(ManualSyncResult(status: .cancelled, message: lastMessage!, canRetry: true))
            }
            return
        }
        pauseRequested = true
        isPaused = false
        activeTask?.cancel()
        lastMessage = "采集已取消；正在执行的 HealthKit 查询已 stop，已完成批次保留。"
        // 当前运行的不是手动采集（后台/载荷/补拉）时，排队的手动请求不会自动开始：
        // 立即以取消结束等待者。手动采集运行中则等 finishManualRun 带本轮真实 summary 统一 resume。
        if !isManualCollectionRunning {
            resolveManualSyncWaiters(ManualSyncResult(status: .cancelled, message: lastMessage!, canRetry: true))
        }
        // 不在这里把 isRunning 置 false：旧任务退出前继续保持互斥，
        // 由任务自己的 release 释放槽位，避免新旧 context/查询并发。
    }

    private func run(entries: [TypeRegistryEntry], boundary: Date, scope: HistoryScope) async -> CollectionRunSummary? {
        guard let context else { return nil }
        let payloadStore = PayloadStore(isDemo: false)
        let environmentID = app.currentEnvironment(in: context)?.environmentID
        let mapper = SampleMapper(
            service: service,
            payloadStore: payloadStore,
            environmentID: environmentID
        )

        await retryPendingPayloads(mapper: mapper, context: context)

        var runFetched = 0
        var runSampleFetched = 0
        var runStored = 0
        var runDeleted = 0
        var runFailed = 0

        for entry in entries {
            if pauseRequested || Task.isCancelled { break }
            currentTypeName = entry.chineseName
            let stateKey = "real|\(entry.identifier)"
            let state = try? context.fetch(
                FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.key == stateKey })
            ).first
            guard let state, state.enabled else {
                progressDone += 1
                continue
            }
            state.lastAttemptAt = .now
            // 台账显示实际稳定的检查点窗口起点；不能每次滚动显示 boundary-30d，
            // 而实际 anchor 查询从更早的首次起点开始。
            state.queryStart = ledgerQueryStart(
                entry: entry,
                scope: scope,
                boundary: boundary,
                context: context
            )
            state.queryEnd = boundary
            state.checkpointStatus = "running"
            state.lastError = nil
            state.updatedAt = .now
            if !entry.isSupportedByCurrentOS {
                state.checkpointStatus = "unsupportedOS"
                state.payloadStatus = PayloadStatus.unsupported.rawValue
                try? context.save()
                progressDone += 1
                continue
            }
            try? context.save()

            do {
                let stats = try await collect(
                    entry: entry,
                    state: state,
                    boundary: boundary,
                    scope: scope,
                    mapper: mapper,
                    context: context
                )
                if Task.isCancelled || !state.enabled { throw CancellationError() }
                state.lastSuccessAt = .now
                runFetched += stats.fetched
                runSampleFetched += stats.sampleFetched
                runStored += stats.stored
                runDeleted += stats.deleted
                state.fetchedCount += stats.fetched
                state.storedCount += stats.stored
                state.deletedCount += stats.deleted
                if let lastDate = stats.lastSampleDate {
                    state.lastSampleDate = max(state.lastSampleDate ?? lastDate, lastDate)
                }
                if entry.key == "special.workoutRoute" {
                    await attachRouteRelations(context: context)
                }
                state.checkpointStatus = "complete"
                state.lastError = nil
                state.lastErrorCode = nil
                state.payloadStatus = stats.payloadNote ?? PayloadStatus.complete.rawValue
                state.updatedAt = .now
            } catch is CancellationError {
                context.rollback()
                let current = try? context.fetch(
                    FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.key == stateKey })
                ).first
                if current?.enabled == false {
                    current?.checkpointStatus = "disabled"
                    current?.lastError = nil
                    current?.lastErrorCode = nil
                } else {
                    current?.checkpointStatus = "paused"
                    current?.lastError = "已取消"
                    current?.lastErrorCode = "cancelled"
                }
                try? context.save()
                break
            } catch {
                context.rollback()
                let current = try? context.fetch(
                    FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.key == stateKey })
                ).first
                if current?.enabled == false {
                    // 停用后的迟到错误不得写成新的失败检查点，也不触发重试。
                    current?.checkpointStatus = "disabled"
                    current?.lastError = nil
                    current?.lastErrorCode = nil
                } else {
                    runFailed += 1
                    current?.lastError = error.localizedDescription
                    current?.lastErrorCode = (error as NSError).domain + "/\((error as NSError).code)"
                    current?.checkpointStatus = "failed"
                }
                current?.updatedAt = .now
                try? context.save()
            }
            progressDone += 1
        }
        let cancelledBeforeProbe = pauseRequested || Task.isCancelled
        // 0 新样本、0 删除时无法仅凭“查询返回空”区分“权限被撤销”和“增量已是最新”。
        // 做一次无锚点的历史探测：能读到旧样本，就说明读取权限仍在。
        var probeFoundSample = false
        if !cancelledBeforeProbe && runSampleFetched == 0 && runDeleted == 0 && runFailed < progressTotal {
            probeFoundSample = await hasReadableHistoricalSample(entries: entries)
        }
        let summary = CollectionRunSummary(
            processed: progressDone,
            total: progressTotal,
            fetched: runFetched,
            sampleFetched: runSampleFetched,
            stored: runStored,
            deleted: runDeleted,
            failed: runFailed,
            cancelled: cancelledBeforeProbe || pauseRequested || Task.isCancelled,
            probeFoundSample: probeFoundSample
        )
        lastRunSummary = summary
        lastMessage = summary.message
        if !app.isDemo {
            await LiveStatusIntegrationCoordinator.shared.refreshOrQueue(context: context, isDemo: false, trigger: .foregroundCollection)
        }
        return summary
    }

    /// 只在“0 新样本、0 删除”时调用。按常见数据类型优先探测一条历史样本：
    /// 能读到就说明读取权限仍在，只是本次增量没有变化；读不到才提示可能未授权。
    /// 探测不写台账、不推进 anchor，失败按“未探测到”处理。
    private func hasReadableHistoricalSample(entries: [TypeRegistryEntry]) async -> Bool {
        let priorityKeys = [
            "HKQuantityTypeIdentifierHeartRate",
            "HKQuantityTypeIdentifierStepCount",
            "HKCategoryTypeIdentifierSleepAnalysis",
            "HKQuantityTypeIdentifierActiveEnergyBurned",
            "HKWorkoutTypeIdentifier",
            "HKQuantityTypeIdentifierRestingHeartRate",
            "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "HKCategoryTypeIdentifierAppleStandHour"
        ]
        var ordered: [TypeRegistryEntry] = []
        var seen = Set<String>()
        for key in priorityKeys {
            guard let entry = entries.first(where: { $0.key == key }), seen.insert(entry.key).inserted else { continue }
            ordered.append(entry)
        }
        for entry in entries where seen.insert(entry.key).inserted {
            ordered.append(entry)
        }

        var probes = 0
        for entry in ordered {
            if Task.isCancelled || pauseRequested { return false }
            guard probes < 8,
                  entry.isSupportedByCurrentOS,
                  let sampleType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType
            else { continue }
            probes += 1
            if let samples = try? await service.samples(type: sampleType, predicate: nil, limit: 1),
               !samples.isEmpty {
                return true
            }
        }
        return false
    }

    // MARK: - Background collection

    /// 单个 observer 触发的后台补拉；不启动完整 UI 进度轮次。
    /// 返回枚举而不是 Bool：busy/disabled/cancelled 不应被当成失败并触发退避。
    func collectInBackground(identifier: String) async -> BackgroundCollectionOutcome {
        let entry = TypeRegistry.entry(forIdentifier: identifier)
        let state = realState(forIdentifier: identifier)
        let supported = entry?.isSupportedByCurrentOS == true && entry?.isImplemented == true
        let admission = CollectionStrategy.backgroundAdmission(
            isDemo: isDemo,
            stateEnabled: state?.enabled,
            typeSupported: supported,
            busy: isRunning || isExportingSnapshot
        )
        switch admission {
        case .demo: return .demo
        case .disabled: return .disabled
        case .unsupported: return .unsupported
        case .busy:
            // 启动/回前台注册 observer 会立刻产生一批回调；首个回调占住槽位时，
            // 其余类型不能永久丢弃，等槽位释放后统一补拉。
            // 如果占用者就是全量补拉本身，它已经覆盖所有启用类型，不必再排一轮。
            if jobGate.active != .catchUp {
                isCatchUpPending = true
            }
            return .busy
        case .allowed: break
        }
        guard let entry, let context = realContext else { return .unsupported }
        if entry.requiresSpecialAccess,
           !service.supportsHealthRecords || !service.healthRecordsEntitlementConfigured {
            return .unsupported
        }
        guard acquire(.background) else { return .busy }
        let boundary = Date()
        lastBackgroundOutcome = nil
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.performBackgroundCollection(
                entry: entry,
                boundary: boundary,
                context: context
            )
            self.lastBackgroundOutcome = outcome
            self.release(.background)
            if outcome == .collected {
                await LiveStatusIntegrationCoordinator.shared.refreshOrQueue(context: context, isDemo: false, trigger: .observerBackground)
            }
        }
        activeTask = task
        await task.value
        return lastBackgroundOutcome ?? .cancelled
    }

    /// 启动/回前台的一次性补拉，复用已有 anchor；不承诺后台常驻。
    /// 整个补拉占用同一个 job 槽位，期间手动/observer 请求会得到 busy。
    /// 返回是否真正启动并完成了一轮补拉，供调用方决定是否更新时间戳。
    @discardableResult
    func catchUpInBackground() async -> Bool {
        guard !isDemo, realContext != nil else { return false }
        if isRunning || isExportingSnapshot {
            if jobGate.active != .catchUp {
                isCatchUpPending = true
            }
            return false
        }
        guard acquire(.catchUp) else {
            isCatchUpPending = true
            return false
        }
        isCatchUpPending = false
        var completed = false
        let task = Task { [weak self] in
            guard let self else { return }
            completed = await self.performCatchUp()
            self.release(.catchUp)
        }
        activeTask = task
        await task.value
        return completed
    }

    /// 返回这轮补拉是否可视为完成：全部类型都失败（典型是锁屏导致
    /// databaseInaccessible）或中途取消时返回 false，调用方不要更新时间戳，
    /// 解锁/回到前台后才会重试。
    private func performCatchUp() async -> Bool {
        guard let context = realContext else { return false }
        let states = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false && $0.enabled == true }
        ))) ?? []
        var attempted = 0
        var collected = 0
        var failed = 0
        var cancelled = false
        for state in states {
            if Task.isCancelled || pauseRequested {
                cancelled = true
                break
            }
            guard state.enabled,
                  let entry = TypeRegistry.entry(forIdentifier: state.identifier),
                  entry.isImplemented,
                  entry.isSupportedByCurrentOS
            else { continue }
            if entry.requiresSpecialAccess,
               !service.supportsHealthRecords || !service.healthRecordsEntitlementConfigured {
                continue
            }
            attempted += 1
            let outcome = await performBackgroundCollection(
                entry: entry,
                boundary: Date(),
                context: context
            )
            switch outcome {
            case .collected:
                collected += 1
            case .failed:
                failed += 1
            case .busy, .cancelled, .disabled, .unsupported, .demo:
                break
            }
        }
        guard !cancelled else { return false }
        if attempted == 0 { return true }
        if collected > 0 {
            await LiveStatusIntegrationCoordinator.shared.refreshOrQueue(context: context, isDemo: false, trigger: .catchUp)
        }
        return collected > 0 || failed < attempted
    }

    private func performBackgroundCollection(
        entry: TypeRegistryEntry,
        boundary: Date,
        context: ModelContext
    ) async -> BackgroundCollectionOutcome {
        guard let state = realState(forIdentifier: entry.identifier), state.enabled else {
            return .disabled
        }
        if Task.isCancelled || pauseRequested { return .cancelled }
        let scope = selectedScope
        state.lastAttemptAt = boundary
        state.historyScope = scope.rawValue
        // 后台补拉也记录真实窗口：与手动路径使用同一稳定起点规则。
        state.queryStart = ledgerQueryStart(
            entry: entry,
            scope: scope,
            boundary: boundary,
            context: context
        )
        state.queryEnd = boundary
        state.checkpointStatus = "running"
        state.lastError = nil
        state.lastErrorCode = nil
        state.updatedAt = .now
        do {
            try context.save()
        } catch {
            context.rollback()
            return .failed
        }

        let payloadStore = PayloadStore(isDemo: false)
        let environmentID = app.currentEnvironment(in: context)?.environmentID
        let mapper = SampleMapper(service: service, payloadStore: payloadStore, environmentID: environmentID)
        do {
            let stats = try await collect(
                entry: entry,
                state: state,
                boundary: boundary,
                scope: scope,
                mapper: mapper,
                context: context
            )
            if Task.isCancelled { throw CancellationError() }
            guard state.enabled else {
                context.rollback()
                return .disabled
            }
            state.lastSuccessAt = .now
            state.fetchedCount += stats.fetched
            state.storedCount += stats.stored
            state.deletedCount += stats.deleted
            if let lastDate = stats.lastSampleDate {
                state.lastSampleDate = max(state.lastSampleDate ?? lastDate, lastDate)
            }
            state.checkpointStatus = "complete"
            state.lastError = nil
            state.lastErrorCode = nil
            state.payloadStatus = stats.payloadNote ?? PayloadStatus.complete.rawValue
            state.updatedAt = .now
            try context.save()
            return .collected
        } catch is CancellationError {
            context.rollback()
            let current = realState(forIdentifier: entry.identifier)
            if current?.enabled == false {
                current?.checkpointStatus = "disabled"
                current?.lastError = nil
                current?.lastErrorCode = nil
            } else {
                current?.checkpointStatus = "paused"
                current?.lastError = "已取消"
                current?.lastErrorCode = "cancelled"
            }
            current?.updatedAt = .now
            try? context.save()
            return current?.enabled == false ? .disabled : .cancelled
        } catch {
            context.rollback()
            let current = realState(forIdentifier: entry.identifier)
            if current?.enabled == false {
                // 停用/取消后不推进错误检查点，也不安排重试。
                current?.checkpointStatus = "disabled"
                current?.lastError = nil
                current?.lastErrorCode = nil
                current?.updatedAt = .now
                try? context.save()
                return .disabled
            }
            current?.lastError = error.localizedDescription
            current?.lastErrorCode = (error as NSError).domain + "/\((error as NSError).code)"
            current?.checkpointStatus = "failed"
            current?.updatedAt = .now
            try? context.save()
            return .failed
        }
    }

    // MARK: - Payload retry

    /// failed/partial 载荷行就是持久重试队列；锚点前进后仍可在重启后按样本 UUID 重新读取。
    /// 公共入口也走同一 job 槽位；手动采集内部直接复用已有槽位。
    func retryPendingPayloads() async {
        guard !isDemo, !isRunning, !isExportingSnapshot, realContext != nil else { return }
        guard acquire(.payloadRetry) else { return }
        activeTask = Task { [weak self] in
            guard let self else { return }
            if let context = self.realContext {
                await self.retryPendingPayloads(mapper: nil, context: context)
            }
            self.release(.payloadRetry)
        }
        await activeTask?.value
    }

    /// 修复历史 partial 数量样本：2026-12-09 之前 preferredUnits 首次调用失败时，
    /// 映射会把整轮数量样本写成 payloadStatus=partial 且没有 rawValue/rawUnit。
    /// 这里按 UUID 回读 HealthKit 原始样本，补回数值与单位；不改 UUID/类型/起止/来源。
    func repairPartialSamplePayloads(limit: Int = 200) async {
        guard !isDemo, !isExportingSnapshot, let context = realContext else { return }
        guard acquire(.payloadRepair) else { return }
        defer { release(.payloadRepair) }
        let summary = await SamplePayloadRepairer.repair(
            context: context,
            limit: limit,
            fetch: { [service] type, uuid in
                try await service.sample(type: type, uuid: uuid) as? HKQuantitySample
            },
            preferredUnits: { [service] identifiers in
                await Self.preferredUnits(for: identifiers, service: service)
            }
        )
        if summary.scanned > 0 {
            SyncDiagnostics.append(
                SyncDiagnosticEvent(side: "iphone", kind: "samplePayloadRepair", detail: summary.detail),
                toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
            )
        }
    }

    /// 一次性修完历史积压：2026-11-02…11-24 首次 30 天回填时 preferredUnits 冷启动失败，
    /// 3.5 万条数量样本被写成 partial 且没有 rawValue/rawUnit（原始样本仍在 HealthKit）。
    /// 按类型批量回读 UUID，避免逐条查询；每轮 400 条、总计最多 10 万条。
    /// 修复完成后每轮启动只需一次 count 查询即可跳过，不会重复扫描。
    func repairAllPartialSamplePayloads(batchSize: Int = 400, totalLimit: Int = 100_000) async {
        guard !isDemo, !isExportingSnapshot, let context = realContext else { return }
        guard acquire(.payloadRepair) else { return }
        defer { release(.payloadRepair) }
        let summary = await SamplePayloadRepairer.repairAll(
            context: context,
            totalLimit: totalLimit,
            batchSize: batchSize,
            fetchBatch: { [service] types, uuids in
                guard let type = types.first else { return [:] }
                return try await service.quantitySamples(type: type, uuids: uuids)
            },
            preferredUnits: { [service] identifiers in
                await Self.preferredUnits(for: identifiers, service: service)
            }
        )
        if summary.scanned > 0 {
            SyncDiagnostics.append(
                SyncDiagnosticEvent(side: "iphone", kind: "samplePayloadRepairAll", detail: summary.detail),
                toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
            )
        }
    }

    private static func preferredUnits(
        for identifiers: [String],
        service: HealthKitService
    ) async -> [String: HKUnit] {
        let types = identifiers.compactMap {
            HKObjectType.quantityType(forIdentifier: HKQuantityTypeIdentifier(rawValue: $0))
        }
        guard !types.isEmpty else { return [:] }
        return await service.preferredUnits(for: types)
    }

    private func retryPendingPayloads(mapper: SampleMapper? = nil, context: ModelContext? = nil) async {
        guard !isDemo, let context = context ?? self.context else { return }
        let now = Date()
        let failed = (try? context.fetch(FetchDescriptor<SpecialPayloadEntity>(
            predicate: #Predicate { $0.isDemo == false && ($0.status == "failed" || $0.status == "partial") }
        ))) ?? []
        let due = failed.filter { payload in
            guard payload.sampleUUID != nil else { return false }
            if let next = payload.nextRetryAt, next > now { return false }
            return true
        }.prefix(50)
        guard !due.isEmpty else { return }

        let payloadStore = PayloadStore(isDemo: false)
        let environmentID = app.currentEnvironment(in: context)?.environmentID
        let mapper = mapper ?? SampleMapper(
            service: service,
            payloadStore: payloadStore,
            environmentID: environmentID
        )
        let quantityTypes = TypeRegistry.entries
            .filter { $0.family == "quantity" && $0.isSupportedByCurrentOS }
            .compactMap { HealthKitTypeFactory.objectType(for: $0) as? HKQuantityType }
        let units = await service.preferredUnits(for: quantityTypes)
        let enabledStates = (try? context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false && $0.enabled == true }
        ))) ?? []
        let enabledIdentifiers = Set(enabledStates.map(\.identifier))

        for payload in due {
            if Task.isCancelled || pauseRequested { return }
            // 与采集同一持久状态检查：已停用类型不再触发旧载荷重试。
            guard enabledIdentifiers.contains(payload.ownerKey) else { continue }
            guard let uuidString = payload.sampleUUID,
                  let uuid = UUID(uuidString: uuidString),
                  let entry = TypeRegistry.entry(forIdentifier: payload.ownerKey),
                  let objectType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType
            else { continue }
            do {
                guard let sample = try await service.sample(type: objectType, uuid: uuid) else { continue }
                let mapped = await mapper.map(sample, entry: entry, units: units, context: context)
                try SampleUpserter.persist(mapped: mapped, context: context)
            } catch is CancellationError {
                return
            } catch {
                payloadStore.recordFailure(
                    payloadID: payload.payloadID,
                    sampleUUID: payload.sampleUUID,
                    ownerKey: payload.ownerKey,
                    kind: payload.kind,
                    relativePath: payload.relativePath,
                    errorMessage: error.localizedDescription,
                    context: context
                )
                try? context.save()
            }
        }
    }

    // MARK: - Per route

    /// 用公开 predicateForObjects(from: workout) 建立训练与路线关系；
    /// 不根据时间邻近猜测关联。
    private func attachRouteRelations(context: ModelContext) async {
        let workouts = (try? context.fetch(FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.typeIdentifier == "HKWorkoutTypeIdentifier" }
        ))) ?? []
        for workoutSample in workouts {
            guard let uuid = UUID(uuidString: workoutSample.uuid) else { continue }
            do {
                let objects = try await service.samples(
                    type: HKObjectType.workoutType(),
                    predicate: HKQuery.predicateForObject(with: uuid),
                    limit: 1
                )
                guard let workout = objects.first as? HKWorkout else { continue }
                let routes = try await service.samples(
                    type: HKSeriesType.workoutRoute(),
                    predicate: HKQuery.predicateForObjects(from: workout)
                )
                for route in routes {
                    let routeUUID = route.uuid.uuidString
                    let storedRoute = try context.fetch(
                        FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.uuid == routeUUID })
                    ).first
                    guard storedRoute != nil else { continue }
                    let relation = SampleRelationEntity(
                        parentUUID: workoutSample.uuid,
                        childUUID: routeUUID,
                        role: "workoutRoute",
                        typeIdentifier: "special.workoutRoute",
                        isDemo: false
                    )
                    let key = relation.relationKey
                    let exists = try context.fetch(
                        FetchDescriptor<SampleRelationEntity>(predicate: #Predicate { $0.relationKey == key })
                    ).first
                    if exists == nil { context.insert(relation) }
                }
                try context.save()
            } catch is CancellationError {
                return
            } catch {
                // 关系失败不阻断路线样本本身；类型错误在台账中可见。
            }
        }
    }

    private func ledgerQueryStart(
        entry: TypeRegistryEntry,
        scope: HistoryScope,
        boundary: Date,
        context: ModelContext
    ) -> Date? {
        let key = "real|\(entry.identifier)|\(scope.rawValue)"
        let checkpoint = try? context.fetch(
            FetchDescriptor<SyncCheckpointEntity>(predicate: #Predicate { $0.key == key })
        ).first
        return CollectionStrategy.windowStart(
            scope: scope,
            boundary: boundary,
            existing: checkpoint?.predicateStart
        )
    }

    private func collect(
        entry: TypeRegistryEntry,
        state: TypeStateEntity?,
        boundary: Date,
        scope: HistoryScope,
        mapper: SampleMapper,
        context: ModelContext
    ) async throws -> TypeCollectionStats {
        guard state?.enabled == true else { throw CancellationError() }
        guard entry.isSupportedByCurrentOS else {
            throw HealthKitError.unsupportedOS("\(entry.chineseName)（需要 iOS \(entry.iosMin ?? "?")）")
        }
        switch entry.readRoute {
        case "characteristicSnapshot":
            return try collectCharacteristics(entry: entry, context: context)
        case "cdaDocumentQuery":
            return try await collectCDA(entry: entry, boundary: boundary, context: context)
        case "activitySummaryQuery":
            return try await collectActivitySummaries(entry: entry, boundary: boundary, scope: scope, context: context)
        case "annotatedMedicationQuery":
            return try await collectAnnotatedMedications(entry: entry, context: context)
        case "verifiableClinicalRecordQuery":
            return try await collectVerifiableRecords(entry: entry, boundary: boundary, context: context)
        case "attachmentOnDemand":
            state?.payloadStatus = PayloadStatus.onDemandOnly.rawValue
            return TypeCollectionStats(payloadNote: PayloadStatus.onDemandOnly.rawValue)
        default:
            return try await collectAnchoredSamples(
                entry: entry,
                state: state,
                boundary: boundary,
                scope: scope,
                mapper: mapper,
                context: context
            )
        }
    }

    private func collectAnchoredSamples(
        entry: TypeRegistryEntry,
        state: TypeStateEntity?,
        boundary: Date,
        scope: HistoryScope,
        mapper: SampleMapper,
        context: ModelContext
    ) async throws -> TypeCollectionStats {
        guard state?.enabled == true else { throw CancellationError() }
        guard let objectType = HealthKitTypeFactory.objectType(for: entry) else {
            throw HealthKitError.unavailable("无法构造对象类型：\(entry.identifier)")
        }
        guard let sampleType = objectType as? HKSampleType else {
            throw HealthKitError.unavailable("不是样本类型：\(entry.identifier)")
        }

        let checkpointKey = "real|\(entry.identifier)|\(scope.rawValue)"
        let checkpoint: SyncCheckpointEntity
        if let existing = try? context.fetch(
            FetchDescriptor<SyncCheckpointEntity>(predicate: #Predicate { $0.key == checkpointKey })
        ).first {
            checkpoint = existing
        } else {
            checkpoint = SyncCheckpointEntity(identifier: entry.identifier, scope: scope.rawValue, isDemo: false)
            context.insert(checkpoint)
        }

        // 稳定 predicate：30 天窗口起点只在首次建立检查点时确定，之后不随 lastSampleEnd
        // 或本次 boundary 移动；不设置 end，避免“窗口外变化被 anchor 消耗”而丢失。
        // scope 切换使用独立 checkpoint key；若 fingerprint 不匹配则丢弃旧 anchor 重建。
        let stableStart = CollectionStrategy.windowStart(
            scope: scope,
            boundary: boundary,
            existing: checkpoint.predicateStart
        )
        let fingerprint = CollectionStrategy.fingerprint(scope: scope, start: stableStart, end: nil)
        if let existingFingerprint = checkpoint.predicateFingerprint, existingFingerprint != fingerprint {
            checkpoint.anchorBase64 = nil
            checkpoint.lastSampleEnd = nil
        }
        checkpoint.predicateStart = stableStart
        checkpoint.predicateEnd = nil
        checkpoint.predicateFingerprint = fingerprint

        var anchor: HKQueryAnchor?
        if let data = checkpoint.anchorBase64.flatMap({ Data(base64Encoded: $0) }) {
            anchor = try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        }
        let predicate = HKQuery.predicateForSamples(withStart: stableStart, end: nil, options: [])

        var stats = TypeCollectionStats()
        var previousAnchor = checkpoint.anchorBase64
        while true {
            if pauseRequested || Task.isCancelled || state?.enabled != true { throw CancellationError() }
            do {
                let batch = try await service.anchoredBatch(
                    type: sampleType,
                    predicate: predicate,
                    anchor: anchor,
                    limit: Self.batchLimit
                )
                // 查询等待期间用户停用/取消时，返回的这一页也不能再落盘或推进 anchor。
                if Task.isCancelled || pauseRequested || state?.enabled != true {
                    throw CancellationError()
                }
                let mapped = await mapBatch(batch.samples, entry: entry, mapper: mapper, context: context)
                if Task.isCancelled || pauseRequested || state?.enabled != true {
                    throw CancellationError()
                }
                let persisted = try persist(mapped: mapped, context: context)
                stats.fetched += batch.samples.count
                stats.sampleFetched += batch.samples.count
                stats.stored += persisted.inserted + persisted.updated
                if let last = batch.samples.map(\.endDate).max() {
                    stats.lastSampleDate = max(stats.lastSampleDate ?? last, last)
                    if checkpoint.lastSampleEnd == nil || last > (checkpoint.lastSampleEnd ?? .distantPast) {
                        checkpoint.lastSampleEnd = last
                    }
                }
                let deletionTypeIdentifier = TypeRegistry.canonicalEntry(
                    forRuntimeIdentifier: sampleType.identifier
                )?.key ?? entry.key
                let deleted = try persistDeletions(
                    batch.deleted,
                    typeIdentifier: deletionTypeIdentifier,
                    context: context
                )
                stats.deleted += deleted

                anchor = batch.anchor
                let encoded = encodeAnchor(batch.anchor)
                checkpoint.anchorBase64 = encoded
                checkpoint.updatedAt = .now
                checkpoint.isComplete = batch.samples.count < Self.batchLimit && batch.deleted.count < Self.batchLimit
                do {
                    try context.save()
                } catch {
                    // 样本/删除已保存；检查点不能推进。回滚未保存的 anchor，下一次从头重读。
                    context.rollback()
                    throw error
                }

                if batch.samples.isEmpty && batch.deleted.isEmpty { break }
                // 删除密集页同样必须继续；不能只用 samples.count 判断。
                let pageFull = CollectionStrategy.shouldContinuePage(
                    sampleCount: batch.samples.count,
                    deletedCount: batch.deleted.count,
                    limit: Self.batchLimit
                )
                if !pageFull { break }
                if let previousAnchor, previousAnchor == encoded { break }
                previousAnchor = encoded
            } catch is CancellationError {
                context.rollback()
                throw CancellationError()
            } catch {
                context.rollback()
                throw error
            }
        }
        return stats
    }

    private func mapBatch(
        _ samples: [HKSample],
        entry: TypeRegistryEntry,
        mapper: SampleMapper,
        context: ModelContext
    ) async -> [MappedSample] {
        var mapped: [MappedSample] = []
        let quantityTypes = TypeRegistry.entries
            .filter { $0.family == "quantity" && $0.isSupportedByCurrentOS }
            .compactMap { HealthKitTypeFactory.objectType(for: $0) as? HKQuantityType }
        let units = await service.preferredUnits(for: quantityTypes)
        for sample in samples {
            // 运行时 identifier 可能同时对应旧别名和现代条目（声音暴露事件）。
            // 新样本统一归到非弃用的现代 catalog key；历史行保持原 key 不迁移。
            let sampleEntry = TypeRegistry.canonicalEntry(
                forRuntimeIdentifier: sample.sampleType.identifier
            ) ?? entry
            mapped.append(contentsOf: await mapper.map(sample, entry: sampleEntry, units: units, context: context))
        }
        return mapped
    }

    private func persist(mapped: [MappedSample], context: ModelContext) throws -> PersistResult {
        try SampleUpserter.persist(mapped: mapped, context: context)
    }

    private func persistDeletions(
        _ deleted: [HKDeletedObject],
        typeIdentifier: String,
        context: ModelContext
    ) throws -> Int {
        // HKDeletedObject 只有 uuid；系统删除时间未知，不能伪造成当前时间。
        return try SampleUpserter.persistDeletions(
            deleted.map { (uuid: $0.uuid, deletedAt: nil, deletedAtSource: "unknown") },
            typeIdentifier: typeIdentifier,
            context: context
        )
    }

    private func encodeAnchor(_ anchor: HKQueryAnchor?) -> String? {
        guard let anchor else { return nil }
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true) else {
            return nil
        }
        return data.base64EncodedString()
    }

    // MARK: - Characteristics

    private func collectCharacteristics(entry: TypeRegistryEntry, context: ModelContext) throws -> TypeCollectionStats {
        let now = Date()
        var valueJSON: String?
        var display = ""
        switch entry.identifier {
        case "HKCharacteristicTypeIdentifierBiologicalSex":
            if let object = try? service.store.biologicalSex() {
                let text: String
                switch object.biologicalSex {
                case .female: text = "female"
                case .male: text = "male"
                case .other: text = "other"
                default: text = "notSet"
                }
                valueJSON = JSONValue.string(["biologicalSex": text, "rawValue": object.biologicalSex.rawValue])
                display = text == "female" ? "女性" : text == "male" ? "男性" : text == "other" ? "其他" : "未设置"
            }
        case "HKCharacteristicTypeIdentifierBloodType":
            if let object = try? service.store.bloodType() {
                let text: String
                switch object.bloodType {
                case .aPositive: text = "A+"
                case .aNegative: text = "A-"
                case .bPositive: text = "B+"
                case .bNegative: text = "B-"
                case .abPositive: text = "AB+"
                case .abNegative: text = "AB-"
                case .oPositive: text = "O+"
                case .oNegative: text = "O-"
                default: text = "notSet"
                }
                valueJSON = JSONValue.string(["bloodType": text, "rawValue": object.bloodType.rawValue])
                display = text
            }
        case "HKCharacteristicTypeIdentifierDateOfBirth":
            if let components = try? service.store.dateOfBirthComponents() {
                let text = String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
                valueJSON = JSONValue.string([
                    "year": components.year ?? 0,
                    "month": components.month ?? 0,
                    "day": components.day ?? 0,
                ])
                display = text
            }
        case "HKCharacteristicTypeIdentifierFitzpatrickSkinType":
            if let object = try? service.store.fitzpatrickSkinType() {
                valueJSON = JSONValue.string(["skinTypeRawValue": object.skinType.rawValue])
                display = "Fitzpatrick \(object.skinType.rawValue)"
            }
        case "HKCharacteristicTypeIdentifierWheelchairUse":
            if let object = try? service.store.wheelchairUse() {
                valueJSON = JSONValue.string(["wheelchairUseRawValue": object.wheelchairUse.rawValue])
                display = object.wheelchairUse == .yes ? "使用轮椅" : object.wheelchairUse == .no ? "不使用轮椅" : "未设置"
            }
        case "HKCharacteristicTypeIdentifierActivityMoveMode":
            if #available(iOS 14.0, *), let object = try? service.store.activityMoveMode() {
                valueJSON = JSONValue.string(["activityMoveModeRawValue": object.activityMoveMode.rawValue])
                display = object.activityMoveMode == .activeEnergy ? "活动能量" : "活动时间"
            }
        default:
            break
        }
        guard let valueJSON else {
            return TypeCollectionStats(payloadNote: PayloadStatus.missing.rawValue)
        }
        let characteristicIdentifier = entry.identifier
        let latestDescriptor = FetchDescriptor<CharacteristicSnapshotEntity>(
            predicate: #Predicate { $0.typeIdentifier == characteristicIdentifier && $0.isDemo == false },
            sortBy: [SortDescriptor(\.observedAt, order: .reverse)]
        )
        let latest = try context.fetch(latestDescriptor).first
        if latest?.valueJSON != valueJSON {
            context.insert(
                CharacteristicSnapshotEntity(
                    typeIdentifier: entry.identifier,
                    observedAt: now,
                    valueJSON: valueJSON,
                    displayValue: display,
                    isDemo: false
                )
            )
            try context.save()
        }
        return TypeCollectionStats(fetched: 1, stored: latest?.valueJSON == valueJSON ? 0 : 1, lastSampleDate: now)
    }

    // MARK: - CDA documents

    private func collectCDA(entry: TypeRegistryEntry, boundary: Date, context: ModelContext) async throws -> TypeCollectionStats {
        guard case .available(_, let objectType) = HealthKitTypeFactory.resolve(for: entry),
              let documentType = objectType as? HKDocumentType
        else {
            throw HealthKitError.unavailable("无法构造文档类型：\(entry.identifier)")
        }
        let predicate = HKQuery.predicateForSamples(withStart: nil, end: boundary, options: [])
        let documents = try await service.documentSamples(type: documentType, predicate: predicate, includeData: true)
        let payloadStore = PayloadStore(isDemo: false)
        var stats = TypeCollectionStats()
        var payloadIncomplete = false
        for case let document as HKCDADocumentSample in documents {
            let uuidString = document.uuid.uuidString
            let data = document.document?.documentData
            var payloadStatus = PayloadStatus.missing
            var payloadError: String?
            if let data {
                let draft = PayloadDraft(
                    payloadID: "cda-\(uuidString)",
                    sampleUUID: uuidString,
                    ownerKey: entry.identifier,
                    kind: "cda",
                    fileName: "\(uuidString).xml",
                    data: data,
                    recordCount: 1
                )
                do {
                    payloadStatus = try payloadStore.write(draft, context: context).status == PayloadStatus.complete.rawValue ? .complete : .failed
                } catch {
                    payloadStatus = .failed
                    payloadError = error.localizedDescription
                    payloadIncomplete = true
                }
            }
            if data == nil { payloadIncomplete = true }
            let object: [String: Any] = [
                "title": document.document?.title ?? "",
                "authorName": document.document?.authorName ?? "",
                "custodianName": document.document?.custodianName ?? "",
                "patientName": document.document?.patientName ?? "",
                "byteCount": data?.count ?? 0,
            ]
            let sourceRevision = document.sourceRevision
            let os = sourceRevision.operatingSystemVersion
            let entity = SampleEntity(
                uuid: uuidString,
                typeIdentifier: entry.identifier,
                family: entry.family,
                startDate: document.startDate,
                endDate: document.endDate,
                valueKind: "document",
                valueJSON: JSONValue.string(object),
                sourceName: sourceRevision.source.name,
                sourceBundleIdentifier: sourceRevision.source.bundleIdentifier,
                sourceRevisionVersion: sourceRevision.version,
                sourceRevisionProductType: sourceRevision.productType,
                sourceRevisionOSVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                deviceName: document.device?.name,
                deviceModel: document.device?.model,
                deviceManufacturer: document.device?.manufacturer,
                deviceHardwareVersion: document.device?.hardwareVersion,
                deviceFirmwareVersion: document.device?.firmwareVersion,
                deviceSoftwareVersion: document.device?.softwareVersion,
                metadataJSON: document.metadata.map { JSONValue.string($0) },
                observedAt: .now,
                payloadStatus: payloadStatus.rawValue,
                payloadError: payloadError,
                isDemo: false
            )
            let result = try SampleUpserter.persist(mapped: [MappedSample(entity: entity, relations: [])], context: context)
            stats.stored += result.inserted + result.updated
            stats.fetched += 1
            stats.sampleFetched += 1
            stats.lastSampleDate = max(stats.lastSampleDate ?? document.endDate, document.endDate)
        }
        if payloadIncomplete {
            stats.payloadNote = PayloadStatus.partial.rawValue
        }
        try context.save()
        return stats
    }

    // MARK: - Activity summaries

    /// HealthKit 要求活动摘要谓词的 `DateComponents` 必须带 calendar。
    /// `Calendar.dateComponents(_:from:)` 返回的 `DateComponents.calendar` 是 nil，
    /// 直接传给 `HKQuery.predicate(forActivitySummariesBetweenStart:end:)` 会抛
    /// `NSInvalidArgumentException: startDateComponents: Date components require a calendar.`
    static func activitySummaryDateComponents(
        start: Date,
        end: Date,
        calendar: Calendar = .current
    ) -> (start: DateComponents, end: DateComponents) {
        var startComponents = calendar.dateComponents([.year, .month, .day], from: start)
        var endComponents = calendar.dateComponents([.year, .month, .day], from: end)
        startComponents.calendar = calendar
        endComponents.calendar = calendar
        startComponents.timeZone = calendar.timeZone
        endComponents.timeZone = calendar.timeZone
        return (startComponents, endComponents)
    }

    static func activitySummaryPredicate(
        start: Date,
        end: Date,
        calendar: Calendar = .current
    ) -> NSPredicate {
        let components = activitySummaryDateComponents(start: start, end: end, calendar: calendar)
        return HKQuery.predicate(
            forActivitySummariesBetweenStart: components.start,
            end: components.end
        )
    }

    private func collectActivitySummaries(
        entry: TypeRegistryEntry,
        boundary: Date,
        scope: HistoryScope,
        context: ModelContext
    ) async throws -> TypeCollectionStats {
        let calendar = Calendar.current
        let start = scope == .thirtyDays
            ? boundary.addingTimeInterval(-30 * 86_400)
            : calendar.date(from: DateComponents(year: 2014, month: 1, day: 1)) ?? boundary.addingTimeInterval(-3650 * 86_400)
        let predicate = Self.activitySummaryPredicate(start: start, end: boundary, calendar: calendar)
        let summaries = try await service.activitySummaries(predicate: predicate)
        var stats = TypeCollectionStats()
        var mapped: [MappedSample] = []
        mapped.reserveCapacity(summaries.count)
        for summary in summaries {
            let components = summary.dateComponents(for: calendar)
            let day = String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
            let uuid = "activity-summary-\(day)"
            var object: [String: Any] = ["date": day, "activityMoveMode": String(describing: summary.activityMoveMode)]
            object["activeEnergyBurned"] = summary.activeEnergyBurned.doubleValue(for: .kilocalorie())
            object["appleExerciseTimeMinutes"] = summary.appleExerciseTime.doubleValue(for: .minute())
            object["appleStandHours"] = summary.appleStandHours.doubleValue(for: .count())
            object["activeEnergyBurnedGoal"] = summary.activeEnergyBurnedGoal.doubleValue(for: .kilocalorie())
            if #available(iOS 16.0, *) {
                if let value = summary.exerciseTimeGoal { object["exerciseTimeGoalMinutes"] = value.doubleValue(for: .minute()) }
                if let value = summary.standHoursGoal { object["standHoursGoal"] = value.doubleValue(for: .count()) }
            }
            let startOfDay = calendar.startOfDay(for: components.date ?? boundary)
            let entity = SampleEntity(
                uuid: uuid,
                typeIdentifier: entry.identifier,
                family: entry.family,
                startDate: startOfDay,
                endDate: startOfDay.addingTimeInterval(86_399),
                valueKind: "activitySummary",
                valueJSON: JSONValue.string(object),
                sourceName: "HealthKit 活动摘要",
                observedAt: .now,
                payloadStatus: PayloadStatus.complete.rawValue,
                isDemo: false
            )
            mapped.append(MappedSample(entity: entity, relations: []))
            stats.fetched += 1
            stats.sampleFetched += 1
            stats.lastSampleDate = max(stats.lastSampleDate ?? entity.endDate, entity.endDate)
        }
        // 活动摘要一次 upsert：逐日 persist 会反复读取 tombstone 全表并逐次 save，
        // 在真机大库的前台 catch-up 中曾造成数秒主线程阻塞。
        if !mapped.isEmpty {
            let result = try SampleUpserter.persist(mapped: mapped, context: context)
            stats.stored += result.inserted + result.updated
        }
        return stats
    }

    // MARK: - Medications and credentials

    private func collectAnnotatedMedications(entry: TypeRegistryEntry, context: ModelContext) async throws -> TypeCollectionStats {
        guard #available(iOS 26.0, *) else {
            throw HealthKitError.unsupportedOS(entry.chineseName)
        }
        let medications = try await service.annotatedMedications(predicate: nil)
        let resolver = MedicationIdentityResolver(codec: HealthKitMedicationIdentityCodec.codec)
        var stats = TypeCollectionStats()
        for medication in medications {
            let codings = medication.medication.relatedCodings
                .map { coding in
                    [
                        "code": coding.code,
                        "system": coding.system,
                        "version": coding.version ?? "",
                    ]
                }
                .sorted { lhs, rhs in
                    (lhs["system"] ?? "", lhs["code"] ?? "") < (rhs["system"] ?? "", rhs["code"] ?? "")
                }
            let codingsJSON = (try? JSONSerialization.data(
                withJSONObject: codings,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )).flatMap { String(data: $0, encoding: .utf8) }

            // 公开 identifier 只有 domain，但支持 NSSecureCoding/NSCopying。
            // 本地映射用 isEqual 匹配并分配稳定 UUID；显示名/relatedCodings
            // 只进入展示与关系字段，不参与身份判断。
            let identity = HealthKitMedicationConceptIdentity(medication.medication.identifier)
            let resolution = try resolver.resolve(
                identity: identity,
                displayText: medication.medication.displayText,
                relatedCodingsJSON: codingsJSON,
                isDemo: false,
                context: context
            )

            var object: [String: Any] = [
                "nickname": medication.nickname ?? "",
                "isArchived": medication.isArchived,
                "hasSchedule": medication.hasSchedule,
                "displayText": medication.medication.displayText,
                "generalForm": String(describing: medication.medication.generalForm),
                "conceptDomain": medication.medication.identifier.domain.rawValue,
                "identityBasis": "secureCodingIdentifier",
                "appIdentityUUID": resolution.appUUID,
                "identifierArchiveBase64": resolution.identifierArchiveBase64,
                "relatedCodings": codings,
            ]
            object["identityMappingIsNew"] = resolution.isNew
            let uuid = "annotated-medication-\(resolution.appUUID)"
            let entity = SampleEntity(
                uuid: uuid,
                typeIdentifier: entry.identifier,
                family: entry.family,
                startDate: .now,
                endDate: .now,
                valueKind: "annotatedMedication",
                valueJSON: JSONValue.string(object),
                sourceName: "HealthKit 用药记录",
                observedAt: .now,
                payloadStatus: PayloadStatus.complete.rawValue,
                isDemo: false
            )
            let result = try SampleUpserter.persist(mapped: [MappedSample(entity: entity, relations: [])], context: context)
            stats.stored += result.inserted + result.updated
            stats.fetched += 1
            stats.sampleFetched += 1
        }
        try context.save()
        return stats
    }

    private func collectVerifiableRecords(entry: TypeRegistryEntry, boundary: Date, context: ModelContext) async throws -> TypeCollectionStats {
        guard #available(iOS 15.4, *) else {
            throw HealthKitError.unsupportedOS(entry.chineseName)
        }
        let descriptor = HKVerifiableClinicalRecordQueryDescriptor(
            recordTypes: [.covid19, .immunization, .laboratory, .recovery],
            sourceTypes: [],
            predicate: HKQuery.predicateForSamples(withStart: nil, end: boundary, options: [])
        )
        let records = try await descriptor.result(for: service.store)
        let payloadStore = PayloadStore(isDemo: false)
        var stats = TypeCollectionStats()
        var payloadIncomplete = false
        for record in records {
            let uuidString = record.uuid.uuidString
            let data = record.dataRepresentation
            let draft = PayloadDraft(
                payloadID: "verifiable-\(uuidString)",
                sampleUUID: uuidString,
                ownerKey: entry.identifier,
                kind: "verifiable_record",
                fileName: "\(uuidString).json",
                data: data,
                recordCount: 1
            )
            var status = PayloadStatus.failed
            var payloadError: String?
            do {
                status = try payloadStore.write(draft, context: context).status == PayloadStatus.complete.rawValue ? .complete : .failed
            } catch {
                payloadIncomplete = true
                payloadError = error.localizedDescription
            }
            let object: [String: Any] = [
                "recordTypes": record.recordTypes,
                "issuerIdentifier": record.issuerIdentifier,
                "itemNames": record.itemNames,
                "issuedDate": ISO8601DateFormatter.healthCollector.string(from: record.issuedDate),
                "relevantDate": ISO8601DateFormatter.healthCollector.string(from: record.relevantDate),
                "expirationDate": record.expirationDate.map { ISO8601DateFormatter.healthCollector.string(from: $0) } ?? "",
                "sourceType": record.sourceType ?? "",
                "byteCount": data.count,
            ]
            let sourceRevision = record.sourceRevision
            let os = sourceRevision.operatingSystemVersion
            let entity = SampleEntity(
                uuid: uuidString,
                typeIdentifier: entry.identifier,
                family: entry.family,
                startDate: record.startDate,
                endDate: record.endDate,
                valueKind: "verifiableClinicalRecord",
                valueJSON: JSONValue.string(object),
                sourceName: sourceRevision.source.name,
                sourceBundleIdentifier: sourceRevision.source.bundleIdentifier,
                sourceRevisionVersion: sourceRevision.version,
                sourceRevisionProductType: sourceRevision.productType,
                sourceRevisionOSVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                deviceName: record.device?.name,
                deviceModel: record.device?.model,
                deviceManufacturer: record.device?.manufacturer,
                deviceHardwareVersion: record.device?.hardwareVersion,
                deviceFirmwareVersion: record.device?.firmwareVersion,
                deviceSoftwareVersion: record.device?.softwareVersion,
                metadataJSON: record.metadata.map { JSONValue.string($0) },
                observedAt: .now,
                payloadStatus: status.rawValue,
                payloadError: payloadError,
                isDemo: false
            )
            let result = try SampleUpserter.persist(mapped: [MappedSample(entity: entity, relations: [])], context: context)
            stats.stored += result.inserted + result.updated
            stats.fetched += 1
            stats.sampleFetched += 1
            stats.lastSampleDate = max(stats.lastSampleDate ?? record.endDate, record.endDate)
        }
        if payloadIncomplete {
            stats.payloadNote = PayloadStatus.partial.rawValue
        }
        try context.save()
        return stats
    }

    // MARK: - Attachments (on demand)

    /// 附件读取会写载荷文件与 SpecialPayloadEntity；必须从开始 await 到落库完成
    /// 一直占用同一个 job 槽位，否则 beginExportSnapshot 会误以为载荷已冻结。
    /// 返回 nil 表示已获得槽位；调用方必须在 defer 中 endAttachmentLoad()。
    func beginAttachmentLoad() -> String? {
        guard !isDemo else { return "演示模式不访问健康库附件。" }
        guard !isExportingSnapshot else { return "导出快照准备中，暂不写入新载荷；请稍后重试。" }
        guard jobGate.acquire(.attachment) else {
            return "采集或载荷任务正在运行；请等待当前任务结束后再读取附件。"
        }
        return nil
    }

    func endAttachmentLoad() {
        guard jobGate.release(.attachment) else { return }
        // 附件读取也占同一槽位：结束后按 release 相同顺序补跑排队的手动采集/待处理补拉。
        scheduleQueuedManualStartIfNeeded()
        drainPendingCatchUp()
    }

    func loadAttachments(for sample: SampleEntity, context: ModelContext) async -> String {
        if let blocked = beginAttachmentLoad() { return blocked }
        defer { endAttachmentLoad() }
        guard let entry = TypeRegistry.entry(forIdentifier: sample.typeIdentifier),
              let objectType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType,
              let uuid = UUID(uuidString: sample.uuid)
        else { return "该记录不支持附件查询。" }
        do {
            let predicate = HKQuery.predicateForObject(with: uuid)
            let samples = try await service.samples(type: objectType, predicate: predicate, limit: 1)
            guard let object = samples.first else { return "健康库未返回该对象。" }
            let attachments = try await service.attachments(for: object)
            if attachments.isEmpty { return "该记录没有附件。" }
            let store = PayloadStore(isDemo: false)
            let incoming = StoragePaths.payloadsDirectory.appendingPathComponent(".incoming", isDirectory: true)
            try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
            var count = 0
            for attachment in attachments {
                let tempURL = incoming.appendingPathComponent("\(sample.uuid)-\(UUID().uuidString).part")
                do {
                    _ = try await service.streamAttachment(attachment, to: tempURL)
                    _ = try store.registerExistingFile(
                        payloadID: "attachment-\(attachment.identifier.uuidString)",
                        sampleUUID: sample.uuid,
                        ownerKey: sample.typeIdentifier,
                        kind: "attachment",
                        fileName: "\(attachment.identifier.uuidString)-\(SanitizeFileName.safe(attachment.name))",
                        sourceURL: tempURL,
                        recordCount: 1,
                        context: context
                    )
                    count += 1
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    store.recordFailure(
                        payloadID: "attachment-\(attachment.identifier.uuidString)",
                        sampleUUID: sample.uuid,
                        ownerKey: sample.typeIdentifier,
                        kind: "attachment",
                        relativePath: "attachment/\(attachment.identifier.uuidString)-\(SanitizeFileName.safe(attachment.name))",
                        errorMessage: error.localizedDescription,
                        context: context
                    )
                }
            }
            try context.save()
            return "已读取 \(count) 个附件（按块写入，失败会保留载荷状态）。"
        } catch {
            return "附件读取失败：\(error.localizedDescription)"
        }
    }
}
