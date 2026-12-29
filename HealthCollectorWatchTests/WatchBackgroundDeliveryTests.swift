import Foundation
import HealthKit
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchCatchUpCoordinatorTests: XCTestCase {
    func testConcurrentRequestsAreSerializedAndMergedIntoOneRerun() async {
        let coordinator = WatchCatchUpCoordinator()
        var runCount = 0
        var release: CheckedContinuation<Void, Never>?

        let operation: @MainActor () async -> Void = {
            runCount += 1
            if runCount == 1 {
                await withCheckedContinuation { continuation in
                    release = continuation
                }
            }
        }

        let first = Task { @MainActor in
            await coordinator.requestCatchUp(operation)
        }
        while runCount == 0 { await Task.yield() }
        XCTAssertTrue(coordinator.isRunning)

        let second = Task { @MainActor in
            await coordinator.requestCatchUp(operation)
        }
        let third = Task { @MainActor in
            await coordinator.requestCatchUp(operation)
        }
        await Task.yield()
        XCTAssertEqual(runCount, 1)

        release?.resume()
        await first.value
        await second.value
        await third.value

        XCTAssertEqual(runCount, 2)
        XCTAssertFalse(coordinator.isRunning)
    }

    func testSequentialRequestsEachRun() async {
        let coordinator = WatchCatchUpCoordinator()
        var runCount = 0
        await coordinator.requestCatchUp { runCount += 1 }
        await coordinator.requestCatchUp { runCount += 1 }
        XCTAssertEqual(runCount, 2)
    }
}

@MainActor
final class WatchBackgroundDeliveryTests: XCTestCase {
    private final class FakeObserverRegistrar: WatchObserverRegistering {
        var registeredTypes: [String] = []
        var frequencies: [String: HKUpdateFrequency] = [:]
        var enableCallCount = 0
        var stoppedTokens = 0
        var failingTypes: Set<String> = []
        var updateHandler: (@Sendable @MainActor () async -> Void)?

        func registerObserver(
            for type: HKSampleType,
            updateHandler: @escaping @Sendable @MainActor () async -> Void
        ) -> AnyObject {
            registeredTypes.append(type.identifier)
            self.updateHandler = updateHandler
            return NSObject()
        }

        func enableBackgroundDelivery(for type: HKSampleType, frequency: HKUpdateFrequency) async throws {
            enableCallCount += 1
            if failingTypes.contains(type.identifier) {
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "background delivery failed"])
            }
            frequencies[type.identifier] = frequency
        }

        func stopObserver(_ token: AnyObject) {
            stoppedTokens += 1
        }
    }

    private let heartRate = "HKQuantityTypeIdentifierHeartRate"
    private let stepCount = "HKQuantityTypeIdentifierStepCount"
    private let sleep = "HKCategoryTypeIdentifierSleepAnalysis"

    func testStartRegistersOnlyAuthorizedTypesAndIsIdempotent() async {
        let registrar = FakeObserverRegistrar()
        let delivery = WatchBackgroundDelivery(registrar: registrar)
        let authorization: [String: WatchAuthorizationStatus] = [
            heartRate: .requested,
            stepCount: .granted,
            sleep: .notDetermined
        ]

        await delivery.start(authorization: authorization)
        await delivery.start(authorization: authorization)

        XCTAssertEqual(Set(registrar.registeredTypes), Set([heartRate, stepCount]))
        XCTAssertEqual(registrar.registeredTypes.count, 2)
        XCTAssertEqual(registrar.frequencies[heartRate]?.rawValue, HKUpdateFrequency.immediate.rawValue)
        XCTAssertEqual(registrar.frequencies[stepCount]?.rawValue, HKUpdateFrequency.hourly.rawValue)
        XCTAssertEqual(Set(delivery.registeredIdentifiers), Set([heartRate, stepCount]))
        XCTAssertTrue(delivery.enableErrors.isEmpty)
    }

    func testEnableFailureIsRecordedWithoutBlockingOtherTypes() async {
        let registrar = FakeObserverRegistrar()
        registrar.failingTypes = [stepCount]
        let delivery = WatchBackgroundDelivery(registrar: registrar)
        let authorization: [String: WatchAuthorizationStatus] = [
            heartRate: .requested,
            stepCount: .requested
        ]

        await delivery.start(authorization: authorization)

        XCTAssertEqual(delivery.registeredIdentifiers, [heartRate])
        XCTAssertEqual(delivery.enableErrors.count, 1)
        XCTAssertNotNil(delivery.enableErrors[stepCount])
        XCTAssertNotNil(delivery.lastError)
    }

    func testStopAllStopsRegisteredObservers() async {
        let registrar = FakeObserverRegistrar()
        let delivery = WatchBackgroundDelivery(registrar: registrar)
        await delivery.start(authorization: [heartRate: .requested])
        delivery.stopAll()

        XCTAssertEqual(registrar.stoppedTokens, 1)
        XCTAssertTrue(delivery.registeredIdentifiers.isEmpty)
    }

    func testFrequencyPolicyUsesImmediateOnlyForHeartRate() {
        let delivery = WatchBackgroundDelivery(registrar: FakeObserverRegistrar())
        XCTAssertEqual(delivery.frequency(for: heartRate).rawValue, HKUpdateFrequency.immediate.rawValue)
        XCTAssertEqual(delivery.frequency(for: stepCount).rawValue, HKUpdateFrequency.hourly.rawValue)
        XCTAssertEqual(delivery.frequency(for: sleep).rawValue, HKUpdateFrequency.hourly.rawValue)
    }

    /// 夜间 observer 的 HealthKit completion 必须等异步采集/同步真正结束，不能先完成后丢工作。
    func testObserverCompletionWaitsForAsyncHandlerAndFinishesExactlyOnce() async {
        var handlerRuns = 0
        var completionCount = 0
        var release: CheckedContinuation<Void, Never>?
        let gate = WatchObserverUpdateGate {
            handlerRuns += 1
            await withCheckedContinuation { continuation in
                release = continuation
            }
        }
        gate.receive(error: nil) { completionCount += 1 }
        let deadline = Date().addingTimeInterval(5)
        while handlerRuns == 0 && Date() < deadline { await Task.yield() }
        XCTAssertEqual(handlerRuns, 1)
        XCTAssertEqual(completionCount, 0, "异步处理未完成前不得调用 completion")
        release?.resume()
        while completionCount == 0 && Date() < deadline { await Task.yield() }
        XCTAssertEqual(handlerRuns, 1)
        XCTAssertEqual(completionCount, 1)
    }

    func testObserverErrorCompletesImmediatelyWithoutRunningHandler() async {
        var handlerRuns = 0
        var completionCount = 0
        let gate = WatchObserverUpdateGate { handlerRuns += 1 }
        gate.receive(error: NSError(domain: "test", code: 2)) { completionCount += 1 }
        XCTAssertEqual(completionCount, 1)
        await Task.yield()
        XCTAssertEqual(handlerRuns, 0)
    }

    func testObserverCompletionOnceIgnoresDuplicateCompletion() {
        var calls = 0
        let once = WatchObserverCompletionOnce { calls += 1 }
        once.complete()
        once.complete()
        XCTAssertEqual(calls, 1)
    }

    func testRegisteredObserverRunsAsyncUpdateHandler() async {
        let registrar = FakeObserverRegistrar()
        var updates = 0
        let delivery = WatchBackgroundDelivery(registrar: registrar) { updates += 1 }
        await delivery.start(authorization: [heartRate: .requested])
        let handler = registrar.updateHandler
        XCTAssertNotNil(handler)
        await handler?()
        XCTAssertEqual(updates, 1)
    }
}
