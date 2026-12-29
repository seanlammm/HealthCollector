import Foundation
import HealthSyncCore
import SwiftData

/// 011q-14：集中同步触发、后台分块自动补算历史状态。
///
/// - 每个 `(ModelContainer, isDemo)` 同一时刻只有一个补算任务在写；新请求到来时只保留最新输入，
///   取消旧任务（已保存的批次保留），旧任务结束后再开始最新请求，避免旧结果覆盖新状态。
/// - 数据库读取失败时不写任何行（不会把“暂不可读”当“无数据”）；下次请求/触发会重试。
/// - 不读写 `PhoneStatusHistoryEntity` / `PhoneStatusSnapshotEntity` / 提醒 / 待评。
struct PhoneStatusHistoryBackfillRequest: Sendable {
    let container: ModelContainer
    let isDemo: Bool
    let observations: [BaselineObservation]
    let exclusions: [BaselineExcludedInterval]
    let calendar: Calendar
    let now: Date

    var key: String { "\(ObjectIdentifier(container))|\(isDemo)" }

    /// 同一输入与同一 5 分钟结算桶内的重复触发不重跑；新样本、排除、日历时区变化会改变它。
    var inputSignature: Int {
        var hasher = Hasher()
        hasher.combine(isDemo)
        hasher.combine(nowBucket)
        hasher.combine(calendar.timeZone.identifier)
        hasher.combine(calendar.timeZone.secondsFromGMT(for: now))
        hasher.combine(calendar.firstWeekday)
        hasher.combine(calendar.minimumDaysInFirstWeek)
        hasher.combine(calendar.locale?.identifier)
        for observation in observations {
            hasher.combine(observation.id)
            hasher.combine(observation.metric)
            hasher.combine(observation.value)
            hasher.combine(observation.unit)
            hasher.combine(observation.sampledAt)
            hasher.combine(observation.sampleEndedAt)
            hasher.combine(observation.arrivalAt)
            hasher.combine(observation.source)
            hasher.combine(observation.activity)
            hasher.combine(observation.quality)
            hasher.combine(observation.qualityIssues)
        }
        for exclusion in exclusions { hasher.combine(exclusion) }
        return hasher.finalize()
    }

    private var nowBucket: Int { Int(floor(now.timeIntervalSinceReferenceDate / 300)) }
}

enum PhoneStatusHistoryBackfillScheduler {
    static let shared = PhoneStatusHistoryBackfillActor()

    /// 同步入口：可在后台上下文、快照服务返回点或页面任务中直接调用，不阻塞调用方。
    static func enqueue(
        container: ModelContainer,
        isDemo: Bool,
        observations: [BaselineObservation],
        exclusions: [BaselineExcludedInterval],
        calendar: Calendar,
        now: Date
    ) {
        let request = PhoneStatusHistoryBackfillRequest(
            container: container, isDemo: isDemo, observations: observations,
            exclusions: exclusions, calendar: calendar, now: now
        )
        Task(priority: .utility) { await shared.enqueue(request) }
    }
}

actor PhoneStatusHistoryBackfillActor {
    private var pending: [String: PhoneStatusHistoryBackfillRequest] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    private var tokens: [String: UUID] = [:]
    private var runningSignature: [String: Int] = [:]
    private var completedSignature: [String: Int] = [:]
    /// 最近一次失败原因（脱敏，仅用于调试/测试）；成功不清空直到下次成功。
    private(set) var lastFailure: [String: String] = [:]

    func enqueue(_ request: PhoneStatusHistoryBackfillRequest) {
        let key = request.key
        let signature = request.inputSignature
        // 同一输入在途或刚完成时不取消、不重建；载入页或短暂状态变化只触发一次补算。
        if runningSignature[key] == signature { return }
        if running[key] == nil, completedSignature[key] == signature { return }
        if let pending = pending[key], pending.inputSignature == signature { return }
        pending[key] = request
        if let task = running[key] {
            // 保留已有批；取消当前任务后由完成回调启动最新合并请求。
            task.cancel()
        } else {
            start(key: key)
        }
    }

    private func start(key: String) {
        guard let request = pending.removeValue(forKey: key) else { return }
        let token = UUID()
        tokens[key] = token
        runningSignature[key] = request.inputSignature
        let task = Task.detached(priority: .utility) { await Self.process(request) }
        running[key] = task
        Task { [weak self] in
            _ = await task.value
            await self?.finished(key: key, token: token)
        }
    }

    private func finished(key: String, token: UUID) {
        guard tokens[key] == token else { return }
        running[key] = nil
        tokens[key] = nil
        runningSignature[key] = nil
        if pending[key] != nil { start(key: key) }
    }

    /// 测试观察点：等待指定模式当前任务（含合并后的最新请求）静默。
    func waitForIdle(isDemo: Bool, container: ModelContainer) async {
        let key = "\(ObjectIdentifier(container))|\(isDemo)"
        while running[key] != nil {
            let task = running[key]
            _ = await task?.value
            // 给 finished 回调一次执行机会；若已启动新任务则继续等。
            await Task.yield()
        }
    }

    private static func process(_ request: PhoneStatusHistoryBackfillRequest) async {
        let rule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        let context = ModelContext(request.container)
        let windowStart = request.now.addingTimeInterval(-PhoneStatusHistoryBackfillStore.windowSeconds)
        do {
            var cached = try PhoneStatusHistoryBackfillStore.cachedPoints(
                context: context, isDemo: request.isDemo, ruleFingerprint: rule,
                windowStart: windowStart, windowEnd: request.now
            )
            var cursor = windowStart
            let engine = PhoneStatusBackfillEngine()
            var unsavedBatches = 0
            while !Task.isCancelled {
                let result = engine.run(
                    observations: request.observations,
                    exclusions: request.exclusions,
                    windowStart: cursor,
                    windowEnd: request.now,
                    calendar: request.calendar,
                    computedAt: request.now,
                    existing: cached,
                    ruleFingerprint: rule,
                    batchLimit: PhoneStatusHistoryBackfillStore.batchLimit,
                    shouldCancel: { Task.isCancelled }
                )
                if !result.points.isEmpty {
                    try PhoneStatusHistoryBackfillStore.upsert(
                        context: context, points: result.points,
                        isDemo: request.isDemo, ruleFingerprint: rule, save: false
                    )
                    unsavedBatches += 1
                    // 每批保存会让 @Query 观察者重组 42 次；每 8 批落盘，既不改变完整性又保留中断断点。
                    if unsavedBatches >= 8 {
                        try context.save()
                        unsavedBatches = 0
                    }
                    var byTarget = Dictionary(
                        cached.map { (HealthSyncDate.milliseconds(from: $0.targetAt), $0) },
                        uniquingKeysWith: { _, new in new }
                    )
                    for point in result.points {
                        byTarget[HealthSyncDate.milliseconds(from: point.targetAt)] = PhoneStatusBackfillCachedPoint(
                            targetAt: point.targetAt, inputFingerprint: point.inputFingerprint,
                            ruleFingerprint: point.ruleFingerprint
                        )
                    }
                    cached = Array(byTarget.values)
                }
                if Task.isCancelled {
                    // 取消前把已生成批次与断点一起落盘；不裁剪、不记完成。
                    try context.save()
                    break
                }
                guard let next = result.nextTarget, result.hasMore else {
                    // 一轮完整结束才裁剪过期/旧规则行；取消时保留已保存的断点缓存。
                    try context.save()
                    try PhoneStatusHistoryBackfillStore.prune(
                        context: context, isDemo: request.isDemo,
                        ruleFingerprint: rule, now: request.now
                    )
                    await PhoneStatusHistoryBackfillScheduler.shared.note(
                        success: request.key, signature: request.inputSignature
                    )
                    return
                }
                guard next > cursor else {
                    try context.save()
                    break
                }
                cursor = next
            }
        } catch {
            // 读取/写入失败：不写空结果，保留已持久化的旧批次；等下次触发重试。
            await PhoneStatusHistoryBackfillScheduler.shared.note(failure: request.key, message: error.localizedDescription)
        }
    }

    private func note(success key: String, signature: Int) {
        lastFailure[key] = nil
        completedSignature[key] = signature
    }
    private func note(failure key: String, message: String) {
        lastFailure[key] = message
        completedSignature[key] = nil
    }

    /// 测试/调试只读：最近一次失败文案（空表示最近一次成功或尚未运行）。
    func failureDescription(for key: String) -> String? { lastFailure[key] }
}
