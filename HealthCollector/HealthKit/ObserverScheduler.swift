import Foundation
import HealthKit

typealias BackgroundObserverUpdateHandler = @MainActor (
    _ identifier: String,
    _ error: Error?,
    _ completion: @escaping () -> Void
) -> Void

/// 可注入的 observer 注册后端。生产实现直接调用 HKHealthStore；
/// 合成测试用 fake token 验证恢复/去重/停止，不构造真实查询。
@MainActor
protocol BackgroundObserverBackend: AnyObject {
    func register(identifier: String, onUpdate: @escaping BackgroundObserverUpdateHandler) -> AnyObject?
    func execute(_ token: AnyObject)
    func stop(_ token: AnyObject)
    func enableBackgroundDelivery(identifier: String) async -> AuthorizationOutcome
    func disableBackgroundDelivery(identifier: String) async
}

/// 后台交付频率：API 没有任意分钟档，只有 immediate/hourly/daily/weekly。
/// 心率是压力记录最关心的近实时数据，单独请求 immediate；其余类型保持 hourly，
/// 避免 203 个 observer 全部按最快频率唤醒。immediate 仍只是请求，系统可能延迟。
enum BackgroundDeliveryFrequency {
    static let immediateIdentifiers: Set<String> = [
        "HKQuantityTypeIdentifierHeartRate",
    ]

    static func frequency(for identifier: String) -> HKUpdateFrequency {
        immediateIdentifiers.contains(identifier) ? .immediate : .hourly
    }

    static func label(for identifier: String) -> String {
        immediateIdentifiers.contains(identifier) ? "immediate" : "hourly"
    }
}

/// DEF-011-005：观察者的 HKHealthStore 调用统一走这条专用串行后台队列。
/// `HKHealthStore.execute/stop` 是同步返回的方法，内部可能等待 healthd；
/// 203 个类型逐个在主线程发起时，这些同步等待会连成秒级 mainThreadGap。
/// SDK 已把 HKHealthStore/HKQuery/HKObjectType 标为 NS_SWIFT_SENDABLE，可在非主线程调用。
/// 串行队列保证同一轮里 execute 先于 enable、stop 先于 disable；suspend 仍等 disable
/// 的回调完成后再返回，迟到的旧 enable 仍由 settleStaleEnable 补 disable。
final class BackgroundObserverWorkQueue: @unchecked Sendable {
    private let queue: DispatchQueue

    init(label: String = "HealthCollector.BackgroundObserverWorkQueue") {
        queue = DispatchQueue(label: label)
    }

    /// 不等待结果的 HK 调用（execute/stop），按提交顺序在后台队列执行。
    func enqueue(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// 回调式 HK 调用：在队列上发起，经一次 continuation 把回调结果带回 async。
    /// 队列本身不阻塞等待回调；调用方的 await 保证后续调用排在回调完成之后。
    func run<T: Sendable>(
        _ operation: @escaping @Sendable (@escaping @Sendable (T) -> Void) -> Void
    ) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async {
                operation { value in
                    continuation.resume(returning: value)
                }
            }
        }
    }
}

@MainActor
final class HealthKitObserverBackend: BackgroundObserverBackend {
    private let service: HealthKitService

    init(service: HealthKitService) {
        self.service = service
    }

    func register(identifier: String, onUpdate: @escaping BackgroundObserverUpdateHandler) -> AnyObject? {
        guard let entry = TypeRegistry.entry(forIdentifier: identifier),
              let sampleType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType
        else { return nil }
        let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { _, completion, error in
            Task { @MainActor in
                onUpdate(identifier, error, completion)
            }
        }
        return query
    }

    func execute(_ token: AnyObject) {
        guard let query = token as? HKObserverQuery else { return }
        service.executeObserverQuery(query)
    }

    func stop(_ token: AnyObject) {
        guard let query = token as? HKObserverQuery else { return }
        service.stopObserverQuery(query)
    }

    func enableBackgroundDelivery(identifier: String) async -> AuthorizationOutcome {
        guard let entry = TypeRegistry.entry(forIdentifier: identifier),
              let sampleType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType
        else {
            return AuthorizationOutcome(
                requestedCount: 1,
                completed: false,
                errorDescription: "无法构造 HKSampleType"
            )
        }
        return await service.enableBackgroundDelivery(
            for: sampleType,
            frequency: BackgroundDeliveryFrequency.frequency(for: identifier)
        )
    }

    func disableBackgroundDelivery(identifier: String) async {
        guard let entry = TypeRegistry.entry(forIdentifier: identifier),
              let sampleType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType
        else { return }
        await service.disableBackgroundDelivery(for: sampleType)
    }
}

/// 统一维护“应该有哪些 observer、当前实际有哪些”。只增删差集，
/// 已注册且仍需要的 identifier 不会重复 execute。
@MainActor
final class BackgroundObserverScheduler {
    struct Failure: Equatable {
        let identifier: String
        let message: String
        /// HKError 原始码；锁屏导致的 databaseInaccessible 可重试，不应永久标成 enableFailed。
        var errorCode: Int? = nil
    }

    struct Report: Equatable {
        var started: [String] = []
        var alreadyActive: [String] = []
        var stopped: [String] = []
        var failures: [Failure] = []
    }

    private let backend: BackgroundObserverBackend
    private var tokens: [String: AnyObject] = [:]
    private(set) var isSuspended = false

    /// 每次 reconcile/suspend 都会推进 generation，并记录最新意图。
    /// enable 等 await 返回后必须用“当前 generation + 当前 desired + token 身份”
    /// 校验，不能拿进入 reconcile 时的局部 Set 判断，否则会把过期调用误报成 started。
    private var latestDesired: Set<String> = []
    private var generation = 0

    init(backend: BackgroundObserverBackend) {
        self.backend = backend
    }

    var activeIdentifiers: [String] { tokens.keys.sorted() }
    var activeCount: Int { tokens.count }

    func resume() {
        isSuspended = false
    }

    func reconcile(
        desiredIdentifiers: [String],
        onUpdate: @escaping BackgroundObserverUpdateHandler
    ) async -> Report {
        guard !isSuspended else { return Report() }

        // 同步记录本轮意图，任何在此之后开始的 reconcile/suspend 都会让本轮过期。
        generation &+= 1
        let generation = generation
        let desired = Set(desiredIdentifiers)
        latestDesired = desired
        var report = Report()

        for identifier in tokens.keys.sorted() where !desired.contains(identifier) {
            guard generation == self.generation else { return report }
            guard let token = tokens.removeValue(forKey: identifier) else { continue }
            backend.stop(token)
            await settleDeliveryAfterRemoval(identifier)
            guard generation == self.generation else { return report }
            report.stopped.append(identifier)
        }
        guard generation == self.generation else { return report }

        for (offset, identifier) in desired.sorted().enumerated() {
            guard generation == self.generation else { return report }
            // 首次恢复可能有 200+ 类型；系统回调/短 await 连续回到主 actor 时，
            // 会让主队列定时器饥饿。每 4 个类型显式让出一次很短的可运行窗口，
            // 让首屏心跳与交互有机会运行；不缩短等待、不改变顺序/重试/代次语义。
            if offset > 0, offset % 4 == 0 {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            if tokens[identifier] != nil {
                report.alreadyActive.append(identifier)
                continue
            }
            guard let token = backend.register(identifier: identifier, onUpdate: onUpdate) else {
                report.failures.append(Failure(identifier: identifier, message: "无法创建 observer"))
                continue
            }
            // 先放入 tokens，使 suspend 能在 enable 等待期间真正 stop 这个查询。
            tokens[identifier] = token
            backend.execute(token)
            let outcome = await backend.enableBackgroundDelivery(identifier: identifier)

            // enable 等待期间可能已经 suspend、切换模式或开始了更新一轮 reconcile。
            // 旧调用不得用旧 desired 标记 started，也不得重启/关闭更新订阅。
            guard generation == self.generation, !isSuspended else {
                await settleStaleEnable(identifier: identifier, token: token, completed: outcome.completed)
                continue
            }
            guard tokens[identifier] === token else {
                await settleStaleEnable(identifier: identifier, token: token, completed: outcome.completed)
                continue
            }
            if !outcome.completed {
                tokens.removeValue(forKey: identifier)
                backend.stop(token)
                await settleDeliveryAfterRemoval(identifier)
                report.failures.append(Failure(
                    identifier: identifier,
                    message: outcome.errorDescription ?? "enableBackgroundDelivery 失败",
                    errorCode: outcome.errorCode
                ))
                continue
            }
            report.started.append(identifier)
        }
        return report
    }

    /// 过期 enable 返回后的收尾。只有仍属于当前 token 且最新意图仍需要它时才保留；
    /// 若 token 已被更新一轮替换，绝不能 stop/disable 掉新订阅。
    private func settleStaleEnable(
        identifier: String,
        token: AnyObject,
        completed: Bool
    ) async {
        let current = tokens[identifier]
        let latestWants = !isSuspended && latestDesired.contains(identifier)

        if current === token {
            if latestWants && completed {
                // 更新一轮 reconcile 可能已把同一 token 视为 alreadyActive；这里既不能
                // 重复 report.started，也不能 stop 后留下“无 observer 但后台已开”。
                return
            }
            tokens.removeValue(forKey: identifier)
            backend.stop(token)
            await settleDeliveryAfterRemoval(identifier)
            return
        }

        // 旧 token 已被 suspend 或更新一轮 reconcile 移除/替换。若最新意图仍有
        // 新 token，旧 enable 迟到完成只是打开同一系统后台交付，与最新意图一致，
        // 不能在这里 disable 掉新订阅。
        if latestWants && current != nil {
            return
        }
        await settleDeliveryAfterRemoval(identifier)
    }

    /// 在已 stop/移除 token 后同步系统后台交付。
    /// disable 本身是 await：等待期间可能已有更新一轮 reconcile 注册并 enable 同一
    /// identifier。若此时最新意图仍需要且有 token，补一次 enable 修复重排，
    /// 避免旧的 disable 恰好落在新 enable 之后。
    private func settleDeliveryAfterRemoval(_ identifier: String) async {
        await backend.disableBackgroundDelivery(identifier: identifier)
        if !isSuspended, latestDesired.contains(identifier), tokens[identifier] != nil {
            _ = await backend.enableBackgroundDelivery(identifier: identifier)
        }
    }

    /// 模式切换/用户关闭时无条件停止全部查询与系统后台交付。
    /// generation 推进后，等待中的旧 reconcile enable 返回时会被判定为过期。
    @discardableResult
    func suspend() async -> [String] {
        isSuspended = true
        generation &+= 1
        latestDesired = []
        let identifiers = tokens.keys.sorted()
        for identifier in identifiers {
            if let token = tokens.removeValue(forKey: identifier) {
                backend.stop(token)
                await settleDeliveryAfterRemoval(identifier)
            }
        }
        return identifiers
    }
}
