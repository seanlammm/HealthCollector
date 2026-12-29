import HealthKit
import SwiftData
import XCTest
@testable import HealthCollector

/// 供后台队列测试从非主线程记录事件；所有访问加锁。
private final class ObserverTestEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ event: String) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// 跨线程读取的布尔盒，供队列回调测试确认 await 不会提前返回。
private final class ObserverTestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Bool) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

/// 在异步测试里等后台信号：阻塞的 semaphore.wait 放在非 async 的 GCD 闭包中，
/// 避免在 async 上下文直接 wait（Swift 6 语言模式会报错）。
private func waitForObserverTestSignal(_ semaphore: DispatchSemaphore) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async {
            semaphore.wait()
            continuation.resume()
        }
    }
}

@MainActor
final class BackgroundLifecycleTests: XCTestCase {
    private final class FakeToken {}

    @MainActor
    private final class FakeObserverBackend: BackgroundObserverBackend {
        var registerCounts: [String: Int] = [:]
        var executeCounts: [String: Int] = [:]
        var stopCounts: [String: Int] = [:]
        var disableCounts: [String: Int] = [:]
        var enableCounts: [String: Int] = [:]
        var enabled: Set<String> = []
        var handlers: [String: BackgroundObserverUpdateHandler] = [:]
        /// 测试可要求某个 identifier 的 enable 阻塞，真实地制造 register/execute 已完成、
        /// 但系统 enable 尚未返回的交错窗口。
        var holdEnableFor: Set<String> = []
        var failEnableFor: Set<String> = []
        var enableErrorCode: Int? = nil
        var onEnableStarted: ((String) -> Void)?
        var onRegister: (() -> Void)?
        private var enableWaiters: [String: CheckedContinuation<Void, Never>] = [:]
        private var tokenIdentifiers: [ObjectIdentifier: String] = [:]
        /// 调用顺序证据：register → execute → enableStart → enableEnd/Fail →（失败/停用）stop → disable。
        var events: [String] = []

        func register(
            identifier: String,
            onUpdate: @escaping BackgroundObserverUpdateHandler
        ) -> AnyObject? {
            registerCounts[identifier, default: 0] += 1
            events.append("register:\(identifier)")
            handlers[identifier] = onUpdate
            let token = FakeToken()
            tokenIdentifiers[ObjectIdentifier(token)] = identifier
            onRegister?()
            return token
        }

        func execute(_ token: AnyObject) {
            guard let identifier = tokenIdentifiers[ObjectIdentifier(token)] else { return }
            executeCounts[identifier, default: 0] += 1
            events.append("execute:\(identifier)")
        }

        func stop(_ token: AnyObject) {
            guard let identifier = tokenIdentifiers[ObjectIdentifier(token)] else { return }
            stopCounts[identifier, default: 0] += 1
            events.append("stop:\(identifier)")
        }

        func enableBackgroundDelivery(identifier: String) async -> AuthorizationOutcome {
            enableCounts[identifier, default: 0] += 1
            events.append("enableStart:\(identifier)")
            if failEnableFor.contains(identifier) {
                events.append("enableFail:\(identifier)")
                return AuthorizationOutcome(
                    requestedCount: 1,
                    completed: false,
                    errorDescription: "protected health data inaccessible",
                    errorCode: enableErrorCode
                )
            }
            if holdEnableFor.remove(identifier) != nil {
                await withCheckedContinuation { continuation in
                    // 先登记 waiter 再通知测试，避免测试 release 时 continuation 尚未保存。
                    enableWaiters[identifier] = continuation
                    onEnableStarted?(identifier)
                }
            }
            enabled.insert(identifier)
            events.append("enableEnd:\(identifier)")
            return AuthorizationOutcome(requestedCount: 1, completed: true, errorDescription: nil)
        }

        func releaseHeldEnable(_ identifier: String) {
            enableWaiters.removeValue(forKey: identifier)?.resume()
        }

        func disableBackgroundDelivery(identifier: String) async {
            disableCounts[identifier, default: 0] += 1
            enabled.remove(identifier)
            events.append("disable:\(identifier)")
        }
    }

    private func noopUpdate(
        _ identifier: String,
        _ error: Error?,
        _ completion: @escaping () -> Void
    ) {
        _ = identifier
        _ = error
        completion()
    }

    func testRestartRestoreRegistersEachIdentifierOnceAndDropsDisabled() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)

        let first = await scheduler.reconcile(
            desiredIdentifiers: ["HKQuantityTypeIdentifierHeartRate", "HKQuantityTypeIdentifierStepCount"],
            onUpdate: noopUpdate
        )
        XCTAssertEqual(first.started, [
            "HKQuantityTypeIdentifierHeartRate",
            "HKQuantityTypeIdentifierStepCount",
        ])
        XCTAssertEqual(backend.registerCounts["HKQuantityTypeIdentifierHeartRate"], 1)
        XCTAssertEqual(backend.registerCounts["HKQuantityTypeIdentifierStepCount"], 1)

        // 启动后 scenePhase/active 再恢复一次：已存在的不能重复 execute/register。
        let second = await scheduler.reconcile(
            desiredIdentifiers: ["HKQuantityTypeIdentifierHeartRate", "HKQuantityTypeIdentifierStepCount"],
            onUpdate: noopUpdate
        )
        XCTAssertTrue(second.started.isEmpty)
        XCTAssertEqual(second.alreadyActive, [
            "HKQuantityTypeIdentifierHeartRate",
            "HKQuantityTypeIdentifierStepCount",
        ])
        XCTAssertEqual(backend.registerCounts["HKQuantityTypeIdentifierHeartRate"], 1)
        XCTAssertEqual(backend.registerCounts["HKQuantityTypeIdentifierStepCount"], 1)
        XCTAssertEqual(backend.executeCounts["HKQuantityTypeIdentifierHeartRate"], 1)
        XCTAssertEqual(backend.executeCounts["HKQuantityTypeIdentifierStepCount"], 1)

        // 用户停用步数：只移除步数 observer，不再保留旧回调。
        let third = await scheduler.reconcile(
            desiredIdentifiers: ["HKQuantityTypeIdentifierHeartRate"],
            onUpdate: noopUpdate
        )
        XCTAssertEqual(third.stopped, ["HKQuantityTypeIdentifierStepCount"])
        XCTAssertEqual(backend.stopCounts["HKQuantityTypeIdentifierStepCount"], 1)
        XCTAssertEqual(backend.disableCounts["HKQuantityTypeIdentifierStepCount"], 1)
        XCTAssertEqual(scheduler.activeIdentifiers, ["HKQuantityTypeIdentifierHeartRate"])
    }

    /// 200+ 类型的启动恢复不能把所有工作挤在同一个主 actor 轮次里；
    /// 即使 enable 立即返回，其他主队列任务也要能在批次之间运行。
    func testLargeReconcileYieldsToOtherMainActorWorkWithoutChangingOrder() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let desired = (1...9).map { String(format: "type.%02d", $0) }
        var observerRuns = 0
        var observedYield = false
        let probe = Task { @MainActor in observerRuns += 1 }
        backend.onRegister = {
            if observerRuns > 0 { observedYield = true }
        }
        let report = await scheduler.reconcile(desiredIdentifiers: desired, onUpdate: noopUpdate)
        await probe.value
        XCTAssertTrue(observedYield, "大批量恢复期间其他主 actor 任务应有一次运行机会")
        XCTAssertEqual(report.started, desired.sorted())
        XCTAssertEqual(backend.events.filter { $0.hasPrefix("register:") }.map { String($0.dropFirst("register:".count)) }, desired.sorted())
        XCTAssertEqual(backend.events.filter { $0.hasPrefix("enableEnd:") }.count, desired.count)
    }

    func testDemoModeSuspendStopsAllAndBlocksRegistrationUntilResume() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        _ = await scheduler.reconcile(
            desiredIdentifiers: ["a", "b"],
            onUpdate: noopUpdate
        )
        XCTAssertEqual(scheduler.activeCount, 2)

        // 切演示模式：必须真的 stop/disable，而不是只改 UI 开关。
        let stopped = await scheduler.suspend()
        XCTAssertEqual(stopped, ["a", "b"])
        XCTAssertEqual(scheduler.activeCount, 0)
        XCTAssertEqual(backend.stopCounts["a"], 1)
        XCTAssertEqual(backend.stopCounts["b"], 1)
        XCTAssertEqual(backend.disableCounts["a"], 1)
        XCTAssertEqual(backend.disableCounts["b"], 1)

        // 演示模式期间即使 scenePhase 触发恢复，也不能注册真实 observer。
        let blocked = await scheduler.reconcile(desiredIdentifiers: ["a"], onUpdate: noopUpdate)
        XCTAssertEqual(blocked, BackgroundObserverScheduler.Report())
        XCTAssertEqual(backend.registerCounts["a"], 1)

        // 切回真实：只按原期望集合恢复一次。
        scheduler.resume()
        let resumed = await scheduler.reconcile(desiredIdentifiers: ["a"], onUpdate: noopUpdate)
        XCTAssertEqual(resumed.started, ["a"])
        XCTAssertEqual(backend.registerCounts["a"], 2)
    }

    func testLockedEnableFailureCarriesErrorCodeAndCanRetry() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let heartRate = "HKQuantityTypeIdentifierHeartRate"

        // 锁屏时 enableBackgroundDelivery 失败必须保留 HKError 原始码，
        // 供上层标成“暂不可用”并在解锁/回前台重试，而不是永久 enableFailed。
        backend.failEnableFor = [heartRate]
        backend.enableErrorCode = HKError.Code.errorDatabaseInaccessible.rawValue
        let locked = await scheduler.reconcile(desiredIdentifiers: [heartRate], onUpdate: noopUpdate)
        XCTAssertEqual(locked.failures.count, 1)
        XCTAssertEqual(locked.failures.first?.errorCode, HKError.Code.errorDatabaseInaccessible.rawValue)
        XCTAssertEqual(scheduler.activeCount, 0)

        backend.failEnableFor = []
        let retried = await scheduler.reconcile(desiredIdentifiers: [heartRate], onUpdate: noopUpdate)
        XCTAssertEqual(retried.started, [heartRate])
        XCTAssertEqual(scheduler.activeIdentifiers, [heartRate])
    }

    func testStaleEnableAfterSuspendAndNewConfigDoesNotRestartOldIdentifier() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let heartRate = "HKQuantityTypeIdentifierHeartRate"
        let stepCount = "HKQuantityTypeIdentifierStepCount"

        backend.holdEnableFor = [heartRate]
        let enableStarted = expectation(description: "旧 enable 已进入等待")
        backend.onEnableStarted = { identifier in
            if identifier == heartRate { enableStarted.fulfill() }
        }

        let staleTask = Task {
            await scheduler.reconcile(desiredIdentifiers: [heartRate], onUpdate: noopUpdate)
        }
        // 此刻 token/execute 已完成，但系统 enable 尚未返回。
        await fulfillment(of: [enableStarted], timeout: 2)

        // 停用/切 demo：真实 stop + disable 旧 token，然后恢复到另一配置。
        let stopped = await scheduler.suspend()
        XCTAssertEqual(stopped, [heartRate])
        XCTAssertFalse(backend.enabled.contains(heartRate))
        scheduler.resume()
        let latest = await scheduler.reconcile(
            desiredIdentifiers: [stepCount],
            onUpdate: noopUpdate
        )
        XCTAssertEqual(latest.started, [stepCount])
        XCTAssertEqual(scheduler.activeIdentifiers, [stepCount])

        // 释放旧 enable：它必须识别自己已过期，不能 report.started、不能留下孤儿后台交付。
        backend.releaseHeldEnable(heartRate)
        let staleReport = await staleTask.value

        XCTAssertEqual(staleReport, BackgroundObserverScheduler.Report())
        XCTAssertEqual(scheduler.activeIdentifiers, [stepCount])
        XCTAssertEqual(backend.enabled, [stepCount])
        XCTAssertEqual(backend.stopCounts[heartRate], 1)
        XCTAssertNil(backend.stopCounts[stepCount], "更新一轮的新订阅不能被旧调用 stop")
        XCTAssertGreaterThanOrEqual(backend.disableCounts[heartRate] ?? 0, 2)
        XCTAssertNil(backend.disableCounts[stepCount], "更新一轮的新订阅不能被旧调用 disable")
        XCTAssertEqual(backend.enableCounts[stepCount], 1)
    }

    func testStaleEnableDoesNotDisableNewSubscriptionForSameIdentifier() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let heartRate = "HKQuantityTypeIdentifierHeartRate"

        backend.holdEnableFor = [heartRate]
        let enableStarted = expectation(description: "旧 enable 已进入等待")
        backend.onEnableStarted = { identifier in
            if identifier == heartRate { enableStarted.fulfill() }
        }

        let staleTask = Task {
            await scheduler.reconcile(desiredIdentifiers: [heartRate], onUpdate: noopUpdate)
        }
        await fulfillment(of: [enableStarted], timeout: 2)

        _ = await scheduler.suspend()
        scheduler.resume()
        // 更新一轮重新订阅同一 identifier：旧 enable 返回时不能把它关掉。
        let latest = await scheduler.reconcile(
            desiredIdentifiers: [heartRate],
            onUpdate: noopUpdate
        )
        XCTAssertEqual(latest.started, [heartRate])
        let stopsAfterLatest = backend.stopCounts[heartRate]
        let disablesAfterLatest = backend.disableCounts[heartRate]

        backend.releaseHeldEnable(heartRate)
        let staleReport = await staleTask.value

        XCTAssertEqual(staleReport, BackgroundObserverScheduler.Report())
        XCTAssertEqual(scheduler.activeIdentifiers, [heartRate])
        XCTAssertEqual(backend.enabled, [heartRate])
        XCTAssertEqual(backend.stopCounts[heartRate], stopsAfterLatest, "不得 stop 更新一轮 token")
        XCTAssertEqual(backend.disableCounts[heartRate], disablesAfterLatest, "不得 disable 更新一轮订阅")
        XCTAssertEqual(backend.enableCounts[heartRate], 2)
    }

    func testTwoObserversAndManualRequestShareOneCollectionSlot() {
        let gate = CollectionJobGate()
        XCTAssertTrue(gate.acquire(.manual))

        // 手动运行时，两个 observer 都只能得到 busy，不能进入同一 context。
        XCTAssertEqual(
            CollectionStrategy.backgroundAdmission(
                isDemo: false,
                stateEnabled: true,
                typeSupported: true,
                busy: gate.isBusy
            ),
            .busy
        )
        XCTAssertFalse(gate.acquire(.background))
        XCTAssertFalse(gate.acquire(.catchUp))

        XCTAssertTrue(gate.release(.manual))
        XCTAssertTrue(gate.acquire(.background))
        XCTAssertFalse(gate.acquire(.payloadRetry))
        XCTAssertTrue(gate.release(.background))
        XCTAssertTrue(gate.acquire(.payloadRetry))
        XCTAssertTrue(gate.release(.payloadRetry))
        XCTAssertNil(gate.active)
    }

    func testDisabledTypeIsRejectedBeforeAnyRead() {
        XCTAssertEqual(
            CollectionStrategy.backgroundAdmission(
                isDemo: false,
                stateEnabled: false,
                typeSupported: true,
                busy: false
            ),
            .disabled
        )
        XCTAssertEqual(
            CollectionStrategy.backgroundAdmission(
                isDemo: false,
                stateEnabled: nil,
                typeSupported: true,
                busy: false
            ),
            .disabled
        )
        XCTAssertEqual(
            CollectionStrategy.backgroundAdmission(
                isDemo: true,
                stateEnabled: true,
                typeSupported: true,
                busy: false
            ),
            .demo
        )
    }

    func testBackgroundCompletionGateCallsSystemCompletionExactlyOnce() {
        var calls = 0
        let gate = BackgroundCompletionGate { calls += 1 }
        gate.complete()
        gate.complete()
        gate.complete()
        XCTAssertEqual(calls, 1)
    }

    func testRetryPolicyIsFiniteAndBounded() {
        XCTAssertFalse(BackgroundRetryPolicy.shouldRetry(attempt: 0))
        XCTAssertTrue(BackgroundRetryPolicy.shouldRetry(attempt: 1))
        XCTAssertTrue(BackgroundRetryPolicy.shouldRetry(attempt: 3))
        XCTAssertFalse(BackgroundRetryPolicy.shouldRetry(attempt: 4))
        XCTAssertEqual(BackgroundRetryPolicy.delay(attempt: 1), 30)
        XCTAssertEqual(BackgroundRetryPolicy.delay(attempt: 2), 60)
        XCTAssertEqual(BackgroundRetryPolicy.delay(attempt: 3), 120)
        XCTAssertLessThanOrEqual(BackgroundRetryPolicy.delay(attempt: 99), 300)
    }

    func testRetryPolicyDelayGrowsAndStopsAtLimit() {
        let delays = (1...3).map { BackgroundRetryPolicy.delay(attempt: $0) }
        XCTAssertEqual(delays, delays.sorted())
        XCTAssertEqual(Set(delays).count, 3)
        XCTAssertFalse(BackgroundRetryPolicy.shouldRetry(attempt: BackgroundRetryPolicy.limit + 1))
    }

    // MARK: - DEF-011-005 观察者 HK 调用离主线程后的顺序 / 去重 / 失败 / 停用测试

    func testObserverWorkQueueRunsOffMainThreadAndPreservesSubmissionOrder() async {
        let queue = BackgroundObserverWorkQueue(label: "test.observerWorkQueue.fifo")
        let recorder = ObserverTestEventRecorder()
        let executeStarted = DispatchSemaphore(value: 0)
        let releaseExecute = DispatchSemaphore(value: 0)

        queue.enqueue {
            recorder.append("execute:start:main=\(Thread.isMainThread)")
            executeStarted.signal()
            releaseExecute.wait()
            recorder.append("execute:end")
        }
        await waitForObserverTestSignal(executeStarted)
        XCTAssertEqual(recorder.events, ["execute:start:main=false"])

        // execute 仍占着串行队列时提交 enable：必须排在 execute 之后，不能插队。
        let enableTask = Task {
            await queue.run { (finish: @Sendable (String) -> Void) in
                recorder.append("enable:main=\(Thread.isMainThread)")
                finish("enabled")
            }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(recorder.events, ["execute:start:main=false"])

        releaseExecute.signal()
        let result = await enableTask.value
        XCTAssertEqual(result, "enabled")
        XCTAssertEqual(recorder.events, [
            "execute:start:main=false",
            "execute:end",
            "enable:main=false",
        ])
    }

    func testObserverWorkQueueRunAwaitsCallbackWithoutBlockingMainActor() async {
        let queue = BackgroundObserverWorkQueue(label: "test.observerWorkQueue.callback")
        let callbackStarted = DispatchSemaphore(value: 0)
        let releaseCallback = DispatchSemaphore(value: 0)
        let recorder = ObserverTestEventRecorder()
        let completed = ObserverTestBox()

        let runTask = Task {
            await queue.run { (finish: @Sendable (String) -> Void) in
                recorder.append("started:main=\(Thread.isMainThread)")
                callbackStarted.signal()
                releaseCallback.wait()
                finish("ok")
            }
        }
        await waitForObserverTestSignal(callbackStarted)
        // 回调被阻塞期间，主线程仍能执行到这里；run 不得提前返回。
        XCTAssertFalse(completed.value)
        XCTAssertEqual(recorder.events, ["started:main=false"])

        releaseCallback.signal()
        let result = await runTask.value
        XCTAssertEqual(result, "ok")
        completed.set(true)
        XCTAssertTrue(completed.value)
    }

    func testDuplicateDesiredIdentifiersRegisterExecuteAndEnableOnceInOrder() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let report = await scheduler.reconcile(
            desiredIdentifiers: ["b", "a", "a", "b", "a"],
            onUpdate: noopUpdate
        )
        XCTAssertEqual(report.started, ["a", "b"])
        XCTAssertTrue(report.alreadyActive.isEmpty)
        XCTAssertTrue(report.failures.isEmpty)
        for identifier in ["a", "b"] {
            XCTAssertEqual(backend.registerCounts[identifier], 1)
            XCTAssertEqual(backend.executeCounts[identifier], 1)
            XCTAssertEqual(backend.enableCounts[identifier], 1)
        }
        XCTAssertEqual(scheduler.activeIdentifiers, ["a", "b"])
        XCTAssertEqual(backend.events, [
            "register:a", "execute:a", "enableStart:a", "enableEnd:a",
            "register:b", "execute:b", "enableStart:b", "enableEnd:b",
        ])
    }

    func testEnableFailureStopsAndDisablesAfterFailedEnableAndReportsFailure() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let heartRate = "HKQuantityTypeIdentifierHeartRate"
        backend.failEnableFor = [heartRate]
        backend.enableErrorCode = HKError.Code.errorDatabaseInaccessible.rawValue

        let report = await scheduler.reconcile(desiredIdentifiers: [heartRate], onUpdate: noopUpdate)
        XCTAssertTrue(report.started.isEmpty)
        XCTAssertEqual(report.failures.map(\.identifier), [heartRate])
        XCTAssertEqual(report.failures.first?.errorCode, HKError.Code.errorDatabaseInaccessible.rawValue)
        XCTAssertEqual(report.failures.first?.message, "protected health data inaccessible")
        XCTAssertEqual(scheduler.activeIdentifiers, [])
        XCTAssertEqual(backend.enabled, [])
        XCTAssertEqual(backend.events, [
            "register:\(heartRate)", "execute:\(heartRate)",
            "enableStart:\(heartRate)", "enableFail:\(heartRate)",
            "stop:\(heartRate)", "disable:\(heartRate)",
        ])
    }

    func testSuspendDuringEnableStopsThenDisablesAndRepairsLateEnable() async {
        let backend = FakeObserverBackend()
        let scheduler = BackgroundObserverScheduler(backend: backend)
        let heartRate = "HKQuantityTypeIdentifierHeartRate"
        backend.holdEnableFor = [heartRate]
        let enableStarted = expectation(description: "enable 已发起并等待")
        backend.onEnableStarted = { identifier in
            if identifier == heartRate { enableStarted.fulfill() }
        }
        let reconcileTask = Task {
            await scheduler.reconcile(desiredIdentifiers: [heartRate], onUpdate: noopUpdate)
        }
        await fulfillment(of: [enableStarted], timeout: 2)
        XCTAssertEqual(backend.events, [
            "register:\(heartRate)", "execute:\(heartRate)", "enableStart:\(heartRate)",
        ])

        let stopped = await scheduler.suspend()
        XCTAssertEqual(stopped, [heartRate])
        XCTAssertEqual(scheduler.activeCount, 0)
        XCTAssertFalse(backend.enabled.contains(heartRate))
        XCTAssertEqual(backend.events, [
            "register:\(heartRate)", "execute:\(heartRate)", "enableStart:\(heartRate)",
            "stop:\(heartRate)", "disable:\(heartRate)",
        ])

        // 旧 enable 迟到完成：必须再补一次 disable，不能留下孤儿后台交付。
        backend.releaseHeldEnable(heartRate)
        let staleReport = await reconcileTask.value
        XCTAssertEqual(staleReport, BackgroundObserverScheduler.Report())
        XCTAssertFalse(backend.enabled.contains(heartRate))
        XCTAssertEqual(scheduler.activeIdentifiers, [])
        XCTAssertEqual(backend.events, [
            "register:\(heartRate)", "execute:\(heartRate)", "enableStart:\(heartRate)",
            "stop:\(heartRate)", "disable:\(heartRate)",
            "enableEnd:\(heartRate)", "disable:\(heartRate)",
        ])
    }
}
