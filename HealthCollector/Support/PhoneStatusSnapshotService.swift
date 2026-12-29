import Foundation
import HealthSyncCore
import SwiftData

/// 011q-1 审查修复：同一容器 / 同模式 / 同时刻 / 同输入指纹的在途快照计算只执行一次。
/// 并发调用共享同一个 Task 与结果；任务结束（成功或失败）后清除登记，后续输入或时间变化仍可重算。
actor SnapshotComputationCoalescer {
    private var inFlight: [String: (id: UUID, task: Task<Result<PhoneStatusStoredSnapshot, Error>, Never>)] = [:]
    /// 011q-9：不同输入/时点的任务依次执行落库；同键请求共享任务，避免旧任务晚返回覆盖新结果。
    private var tail: Task<Void, Never>?

    /// 011q-9：在把结果交给任何等待者之前先清除登记。否则共享任务的旧等待者拿到结果后
    /// 按自己的 now 复核失败再入队时，可能又加入这个已完成的任务，形成循环。
    private func finish(key: String, token: UUID) {
        if inFlight[key]?.id == token { inFlight[key] = nil }
    }

    func coalesce(
        key: String,
        operation: @escaping @Sendable () async throws -> PhoneStatusStoredSnapshot
    ) async throws -> PhoneStatusStoredSnapshot {
        if let existing = inFlight[key] {
            return try await existing.task.value.get()
        }
        let previous = tail
        let token = UUID()
        // 全量重建在后台共享；用 utility 避免与启动解码、首屏交互争抢用户发起级 CPU。
        let task = Task<Result<PhoneStatusStoredSnapshot, Error>, Never>.detached(priority: .utility) { [weak self] in
            await previous?.value
            let result: Result<PhoneStatusStoredSnapshot, Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            await self?.finish(key: key, token: token)
            return result
        }
        inFlight[key] = (token, task)
        tail = Task.detached { _ = await task.value }
        return try await task.value.get()
    }
}

/// 011q-9：共享任务按调用方自己的 now / 最新输入指纹 / 排除区间复核仍不新鲜时，重试耗尽后的明确错误。
enum PhoneStatusSnapshotFreshnessError: LocalizedError, Equatable {
    case unresolvedAfterRetries(attempts: Int)

    var errorDescription: String? {
        switch self {
        case .unresolvedAfterRetries(let attempts):
            return "快照计算期间数据或时刻持续变化，复核仍不新鲜（已尝试 \(attempts) 次），请稍后重试。"
        }
    }
}

/// 011p：状态快照唯一的后台计算入口。调用方必须在 MainActor 之外/后台任务里调用；
/// 内部自建 ModelContext，不把主线程上下文带进后台。
enum PhoneStatusSnapshotService {
    private static let coalescer = SnapshotComputationCoalescer()

    /// 011r-1：确认运动/手动结束会改变确认排除区间，在途计算不能把旧排除的结果交给新请求。
    private static func exclusionSignature(_ exclusions: [BaselineExcludedInterval]) -> String {
        // 011q-9：kind 也参与键。快照新鲜度按完整 BaselineExcludedInterval 比较，
        // 同 id/起止/确认时间但 kind 不同不能共享同一在途全量。按完整签名排序保证与入参顺序无关。
        exclusions.map {
            "\($0.kind.rawValue)|\($0.id)|\($0.start.timeIntervalSince1970)|\($0.end.timeIntervalSince1970)|\($0.confirmedAt.timeIntervalSince1970)"
        }.sorted().joined(separator: ";")
    }

    /// 011q-9 / DEF-011-026：在途共享键只含容器/模式/排除区间，不含 now，也不含输入指纹。
    /// 启动补采/修复会持续改样本并改变指纹；若每个指纹各起一个任务且共用 tail 串行，
    /// 已过时的计算会排在最新请求之前，并在完成后又覆盖新快照。同范围只允许一个在途全量，
    /// 期间到达的所有输入版本都等待并复用它；结果能否交付仍由调用方按自己的 now/最新指纹复核。
    static func coalescingKey(
        container: ModelContainer, isDemo: Bool,
        exclusions: [BaselineExcludedInterval] = []
    ) -> String {
        "\(ObjectIdentifier(container))|\(isDemo)|\(exclusionSignature(exclusions))"
    }

    /// 011p：读共享快照；新鲜就直接复用（不读 90 天），否则在后台按需重算一次。
    static func loadOrRecompute(
        container: ModelContainer,
        isDemo: Bool,
        now: Date = .now,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        episodes: [DeviationEpisode]? = nil,
        pendingPrompt: PhonePendingPrompt? = nil
    ) async throws -> PhoneStatusStoredSnapshot {
        let maximumAttempts = 3
        for attempt in 1...maximumAttempts {
            let context = ModelContext(container)
            let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: isDemo)
            // 先走无需等待的复用路径：已有快照按本调用方 now 仍新鲜时直接返回。
            if let stored = try PhoneStatusSnapshotStore.load(context: context, isDemo: isDemo),
               PhoneStatusSnapshotStore.staleness(
                   stored: stored, now: now, currentInputStamp: stamp,
                   calendar: stored.data.calendar, confirmedExclusions: confirmedExclusions
               ) == .fresh {
                // 011q-14：复用已加载观测后台补算历史；不等待、不改变当前快照返回。
                PhoneStatusHistoryBackfillScheduler.enqueue(
                    container: container, isDemo: isDemo, observations: stored.data.observations,
                    exclusions: confirmedExclusions, calendar: stored.data.calendar, now: now
                )
                return stored
            }
            let key = coalescingKey(
                container: container, isDemo: isDemo, exclusions: confirmedExclusions
            )
            let candidate = try await coalescer.coalesce(key: key) {
                try computeAndStoreUncoalesced(
                    container: container, isDemo: isDemo, now: now,
                    episodes: episodes, pendingPrompt: pendingPrompt,
                    confirmedExclusions: confirmedExclusions
                )
            }
            // 011q-9：共享任务可能由更早 now 的请求启动，等待期间也可能跨过 4h 边界、输入或排除区间变化。
            // 必须按本调用方的 now + 最新指纹 + 本调用排除区间复核；不新鲜就重试，绝不把旧结果当 fresh 交出。
            let afterContext = ModelContext(container)
            let currentStamp = try PhoneStatusSnapshotStore.inputStamp(context: afterContext, isDemo: isDemo)
            if PhoneStatusSnapshotStore.staleness(
                stored: candidate, now: now, currentInputStamp: currentStamp,
                calendar: candidate.data.calendar, confirmedExclusions: confirmedExclusions
            ) == .fresh {
                // 011q-14：只在新快照确认有效后触发补算，复用本次已加载的观测。
                PhoneStatusHistoryBackfillScheduler.enqueue(
                    container: container, isDemo: isDemo, observations: candidate.data.observations,
                    exclusions: confirmedExclusions, calendar: candidate.data.calendar, now: now
                )
                return candidate
            }
        }
        throw PhoneStatusSnapshotFreshnessError.unresolvedAfterRetries(attempts: maximumAttempts)
    }

    /// 011h-1：每日回顾每次打开、切回或刷新，都按本次查看时刻从 00:00 重建当天。
    /// 这不能复用“今天早先算好的”快照，也不写回首页共享快照或追加历史记录。
    static func computeForCurrentView(
        container: ModelContainer,
        isDemo: Bool,
        now: Date = .now,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) async throws -> PhoneStatusStoredSnapshot {
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: ModelContext(container), isDemo: isDemo)
        let key = "current-view|\(ObjectIdentifier(container))|\(isDemo)|\(now.timeIntervalSince1970)|\(stamp)|\(exclusionSignature(confirmedExclusions))"
        return try await coalescer.coalesce(key: key) {
            let context = ModelContext(container)
            let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: isDemo)
            let data = try PhoneStatusDataBuilder.live(
                context: context, isDemo: isDemo, now: now,
                episodes: nil, pendingPrompt: nil, confirmedExclusions: confirmedExclusions
            )
            return PhoneStatusStoredSnapshot(
                data: data,
                asOf: data.asOf,
                generatedAt: now,
                dayKey: PhoneStatusSnapshotStore.dayKey(for: now, calendar: data.calendar),
                ruleFingerprint: PhoneStatusSnapshotStore.ruleFingerprint(),
                inputStamp: stamp
            )
        }
    }

    /// 计算并持久化一份当前快照。返回的元数据含 dayKey / ruleFingerprint / inputStamp。
    @discardableResult
    static func computeAndStore(
        container: ModelContainer,
        isDemo: Bool,
        now: Date = .now,
        episodes: [DeviationEpisode]? = nil,
        pendingPrompt: PhonePendingPrompt? = nil,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) async throws -> PhoneStatusStoredSnapshot {
        // 与 loadOrRecompute 共用不含 now/输入指纹的键：计算期间写入改变指纹也不会另起
        // 一个排在旧任务后面的全量；当前任务结束后由调用方复核最新指纹，再共享下一次计算。
        let key = coalescingKey(container: container, isDemo: isDemo, exclusions: confirmedExclusions)
        let stored = try await coalescer.coalesce(key: key) {
            try computeAndStoreUncoalesced(
                container: container, isDemo: isDemo, now: now,
                episodes: episodes, pendingPrompt: pendingPrompt,
                confirmedExclusions: confirmedExclusions
            )
        }
        // 011q-14：同步完成后的集中触发点；复用刚读入的观测，后台分块补算。
        PhoneStatusHistoryBackfillScheduler.enqueue(
            container: container, isDemo: isDemo, observations: stored.data.observations,
            exclusions: confirmedExclusions, calendar: stored.data.calendar, now: now
        )
        return stored
    }

    private static func computeAndStoreUncoalesced(
        container: ModelContainer,
        isDemo: Bool,
        now: Date,
        episodes: [DeviationEpisode]? = nil,
        pendingPrompt: PhonePendingPrompt? = nil,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) throws -> PhoneStatusStoredSnapshot {
        let clock = ContinuousClock()
        let computeStartedAt = clock.now
        let context = ModelContext(container)
        // 先取输入指纹再读数据：计算期间若有新写入，下次比较仍会判为 inputChanged 而重算。
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: isDemo)
        let data = try PhoneStatusDataBuilder.live(
            context: context,
            isDemo: isDemo,
            now: now,
            episodes: episodes,
            pendingPrompt: pendingPrompt,
            confirmedExclusions: confirmedExclusions
        )
        // 011r-4：60 秒自动权重复核宽限和下一分钟 tick 以实际完成时刻为锚，
        // 不能继续用 asOf（起算时刻）；一次慢计算完成后应立刻成为可复用快照。
        let elapsed = computeStartedAt.duration(to: clock.now)
        let elapsedSeconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000
        let completedAt = now.addingTimeInterval(max(0, elapsedSeconds))
        return try PhoneStatusSnapshotStore.save(
            data, context: context, isDemo: isDemo, generatedAt: now,
            completedAt: completedAt, inputStamp: stamp
        )
    }
}
