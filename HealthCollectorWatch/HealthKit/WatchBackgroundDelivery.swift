import Foundation
import HealthKit
import HealthSyncCore

/// 屏蔽 HKObserverQuery 的注册细节，便于单测验证频率与幂等。
@MainActor
protocol WatchObserverRegistering: AnyObject {
    func registerObserver(
        for type: HKSampleType,
        updateHandler: @escaping @Sendable @MainActor () async -> Void
    ) -> AnyObject
    func enableBackgroundDelivery(for type: HKSampleType, frequency: HKUpdateFrequency) async throws
    func stopObserver(_ token: AnyObject)
}

/// 一次 observer 回调只能调用一次 HealthKit completion，并且要等工作真正完成。
final class WatchObserverCompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let completion: () -> Void

    init(_ completion: @escaping () -> Void) {
        self.completion = completion
    }

    func complete() {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        completion()
    }
}

/// 将 HealthKit 的同步 completion 延后到主线程上的异步采集/同步完成之后。
final class WatchObserverUpdateGate: @unchecked Sendable {
    private let handler: @Sendable @MainActor () async -> Void

    init(handler: @escaping @Sendable @MainActor () async -> Void) {
        self.handler = handler
    }

    func receive(error: Error?, completion: @escaping () -> Void) {
        let once = WatchObserverCompletionOnce(completion)
        guard error == nil else {
            once.complete()
            return
        }
        Task { @MainActor in
            await handler()
            once.complete()
        }
    }
}

@MainActor
final class WatchHealthKitObserverRegistrar: WatchObserverRegistering {
    private let store: HKHealthStore

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    func registerObserver(
        for type: HKSampleType,
        updateHandler: @escaping @Sendable @MainActor () async -> Void
    ) -> AnyObject {
        let gate = WatchObserverUpdateGate(handler: updateHandler)
        let query = HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
            gate.receive(error: error, completion: completion)
        }
        store.execute(query)
        return query
    }

    func enableBackgroundDelivery(for type: HKSampleType, frequency: HKUpdateFrequency) async throws {
        try await store.enableBackgroundDelivery(for: type, frequency: frequency)
    }

    func stopObserver(_ token: AnyObject) {
        guard let query = token as? HKObserverQuery else { return }
        store.stop(query)
    }
}

struct WatchBackgroundRegistration: Equatable, Sendable {
    var identifier: String
    var displayName: String
    var frequency: HKUpdateFrequency

    static func == (lhs: WatchBackgroundRegistration, rhs: WatchBackgroundRegistration) -> Bool {
        lhs.identifier == rhs.identifier
            && lhs.displayName == rhs.displayName
            && lhs.frequency.rawValue == rhs.frequency.rawValue
    }
}

/// 手表后台 observer 注册与后台交付频率。
///
/// 每次启动（含后台唤醒）都重新调用 start：已注册的类型幂等跳过注册，
/// 但会再次确认 enableBackgroundDelivery 生效。心率用 immediate，其余 hourly。
@MainActor
final class WatchBackgroundDelivery {
    private let registrar: WatchObserverRegistering
    private let requirements: [WatchTypeRequirement]
    private let onUpdate: @MainActor () async -> Void
    private var tokens: [String: AnyObject] = [:]
    private var registered: Set<String> = []
    private(set) var enableErrors: [String: String] = [:]
    private(set) var lastError: String?

    init(
        registrar: WatchObserverRegistering? = nil,
        requirements: [WatchTypeRequirement] = WatchTypeSubset.requirements,
        onUpdate: @escaping @MainActor () async -> Void = {}
    ) {
        self.registrar = registrar ?? WatchHealthKitObserverRegistrar()
        self.requirements = requirements
        self.onUpdate = onUpdate
    }

    var registeredIdentifiers: [String] { registered.sorted() }

    func frequency(for identifier: String) -> HKUpdateFrequency {
        identifier == "HKQuantityTypeIdentifierHeartRate" ? .immediate : .hourly
    }

    @discardableResult
    func start(authorization: [String: WatchAuthorizationStatus]) async -> [String: String] {
        enableErrors = [:]
        lastError = nil
        for requirement in requirements {
            let status = authorization[requirement.identifier]
            guard status == .requested || status == .granted else { continue }
            guard let sampleType = WatchSampleTypeFactory.sampleType(for: requirement) else { continue }

            if tokens[requirement.identifier] == nil {
                tokens[requirement.identifier] = registrar.registerObserver(for: sampleType) { [weak self] in
                    await self?.handleUpdate()
                }
            }

            do {
                try await registrar.enableBackgroundDelivery(
                    for: sampleType,
                    frequency: frequency(for: requirement.identifier)
                )
                registered.insert(requirement.identifier)
            } catch {
                registered.remove(requirement.identifier)
                enableErrors[requirement.identifier] = error.localizedDescription
                lastError = error.localizedDescription
            }
        }
        return enableErrors
    }

    func stopAll() {
        for token in tokens.values {
            registrar.stopObserver(token)
        }
        tokens.removeAll()
        registered.removeAll()
    }

    private func handleUpdate() async {
        await onUpdate()
    }
}
