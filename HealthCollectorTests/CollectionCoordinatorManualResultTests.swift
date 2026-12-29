import SwiftData
import XCTest
@testable import HealthCollector

/// T-011-25：主动同步 `syncNow()` 的可等待结构化结果。
/// 用 `manualRunOverride` 替换真正的 HealthKit 采集执行体，避免测试依赖真实健康库授权。
@MainActor
final class CollectionCoordinatorManualResultTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "CollectionCoordinatorManualResultTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func makeCoordinator() throws -> CollectionCoordinator {
        let container = try makeContainer()
        return CollectionCoordinator(app: AppState(testRealContainer: container))
    }

    private func makeSummary(
        processed: Int = 2,
        total: Int = 2,
        fetched: Int = 3,
        sampleFetched: Int = 3,
        stored: Int = 2,
        deleted: Int = 0,
        failed: Int = 0,
        cancelled: Bool = false,
        probeFoundSample: Bool = false
    ) -> CollectionRunSummary {
        CollectionRunSummary(
            processed: processed,
            total: total,
            fetched: fetched,
            sampleFetched: sampleFetched,
            stored: stored,
            deleted: deleted,
            failed: failed,
            cancelled: cancelled,
            probeFoundSample: probeFoundSample
        )
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("等待条件超时", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - 不可执行 / 演示 / 导出锁

    func testSyncNowWithoutEnabledTypesReturnsImmediatelyNotExecutable() async throws {
        let coordinator = try makeCoordinator()
        coordinator.ensureTypeStates()
        let context = try XCTUnwrap(coordinator.realContext)
        let states = try context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false }
        ))
        XCTAssertFalse(states.isEmpty)
        for state in states { state.enabled = false }
        try context.save()

        var runStarts = 0
        coordinator.manualRunOverride = { _, _, _ in
            runStarts += 1
            return nil
        }
        let result = await coordinator.syncNow()

        XCTAssertEqual(result.status, .notExecutable)
        XCTAssertTrue(result.message.contains("没有已启用的类型"), result.message)
        XCTAssertEqual(result.message, coordinator.lastError)
        XCTAssertNil(result.summary)
        XCTAssertFalse(result.canRetry)
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.processed, 0)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(runStarts, 0)
        XCTAssertFalse(coordinator.isManualStartQueued)
        XCTAssertFalse(coordinator.isManualCollectionRunning)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)
    }

    func testSyncNowInDemoModeReturnsDemoResultWithoutStartingRun() async throws {
        let container = try makeContainer()
        let app = AppState(testRealContainer: container, mode: .demo, demoContainer: container)
        let coordinator = CollectionCoordinator(app: app)
        var runStarts = 0
        coordinator.manualRunOverride = { _, _, _ in
            runStarts += 1
            return nil
        }

        let result = await coordinator.syncNow()

        XCTAssertEqual(result.status, .demo)
        XCTAssertEqual(result.message, "演示模式使用内存合成数据，不调用 HealthKit。")
        XCTAssertNil(result.summary)
        XCTAssertFalse(result.canRetry)
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(runStarts, 0)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertFalse(coordinator.isManualStartQueued)
    }

    func testSyncNowWhileExportingSnapshotReturnsNotExecutableAndDoesNotQueue() async throws {
        let coordinator = try makeCoordinator()
        var runStarts = 0
        coordinator.manualRunOverride = { _, _, _ in
            runStarts += 1
            return nil
        }
        XCTAssertTrue(coordinator.beginExportSnapshot())

        let result = await coordinator.syncNow()

        XCTAssertEqual(result.status, .notExecutable)
        XCTAssertTrue(result.canRetry)
        XCTAssertTrue(result.message.contains("导出快照准备中"), result.message)
        XCTAssertNil(result.summary)
        XCTAssertEqual(runStarts, 0)
        XCTAssertFalse(coordinator.isManualStartQueued)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)
        coordinator.endExportSnapshot()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(runStarts, 0, "导出锁定时的 syncNow 不应留下排队意图")
        XCTAssertFalse(coordinator.isRunning)
    }

    // MARK: - 并发等待者共享同一轮

    func testConcurrentSyncNowWaitersShareSingleRunAndReceiveSameResult() async throws {
        let coordinator = try makeCoordinator()
        var runStarts = 0
        var runFinished = false
        var runEntryCount = 0
        coordinator.manualRunOverride = { entries, _, _ in
            runStarts += 1
            runEntryCount = entries.count
            while !runFinished {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return CollectionRunSummary(
                processed: entries.count,
                total: entries.count,
                fetched: 7,
                sampleFetched: 7,
                stored: 4,
                failed: 0,
                cancelled: false
            )
        }

        var firstResult: ManualSyncResult?
        let firstDone = expectation(description: "首个 syncNow 返回")
        let firstTask = Task { @MainActor in
            firstResult = await coordinator.syncNow()
            firstDone.fulfill()
        }
        // 启动的采集 Task 与测试任务都在 MainActor：等到执行体真正进入后再断言，避免抢跑。
        await waitUntil {
            coordinator.isManualCollectionRunning && coordinator.manualSyncWaiterCount == 1 && runStarts == 1
        }
        XCTAssertEqual(runStarts, 1)
        XCTAssertEqual(coordinator.activeJobSource, .manual)
        XCTAssertGreaterThan(runEntryCount, 0, "默认启用类型应让本轮手动采集真正开始")

        var secondResult: ManualSyncResult?
        let secondDone = expectation(description: "并发 syncNow 跟随同一轮返回")
        let secondTask = Task { @MainActor in
            secondResult = await coordinator.syncNow()
            secondDone.fulfill()
        }
        await waitUntil { coordinator.manualSyncWaiterCount == 2 }
        XCTAssertEqual(runStarts, 1, "并发 syncNow 不得启动第二轮")
        runFinished = true
        await fulfillment(of: [firstDone, secondDone], timeout: 3)

        let first = firstResult
        let second = secondResult
        XCTAssertEqual(runStarts, 1)
        XCTAssertEqual(first?.status, .succeeded)
        XCTAssertEqual(first, second, "两个等待者应收到同一轮运行的同一结果")
        XCTAssertEqual(first?.summary, coordinator.lastRunSummary)
        XCTAssertEqual(first?.message, coordinator.lastMessage)
        XCTAssertEqual(first?.total, runEntryCount)
        XCTAssertEqual(first?.processed, runEntryCount)
        XCTAssertEqual(first?.stored, 4)
        XCTAssertEqual(first?.failed, 0)
        XCTAssertEqual(first?.summary?.fetched, 7)
        XCTAssertEqual(first?.isSuccess, true)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertFalse(coordinator.isManualStartQueued)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)
        _ = (firstTask, secondTask)
    }

    // MARK: - 忙碌入队：附件占槽 -> endAttachmentLoad 后自动补跑

    func testSyncNowQueuedBehindAttachmentJoinsQueueAndRunsAfterEndAttachmentLoad() async throws {
        let coordinator = try makeCoordinator()
        var runStarts = 0
        coordinator.manualRunOverride = { entries, _, _ in
            runStarts += 1
            return CollectionRunSummary(
                processed: entries.count,
                total: entries.count,
                fetched: 2,
                sampleFetched: 2,
                stored: 1,
                failed: 0,
                cancelled: false
            )
        }
        XCTAssertNil(coordinator.beginAttachmentLoad())
        XCTAssertFalse(coordinator.isRunning)

        var firstResult: ManualSyncResult?
        let firstDone = expectation(description: "入队的手动同步在附件释放后返回")
        let firstTask = Task { @MainActor in
            firstResult = await coordinator.syncNow()
            firstDone.fulfill()
        }
        await waitUntil { coordinator.isManualStartQueued && coordinator.manualSyncWaiterCount == 1 }
        XCTAssertTrue(coordinator.isManualStartQueued)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertEqual(runStarts, 0, "附件占用槽位时不得启动手动采集")
        XCTAssertNil(firstResult)

        var secondResult: ManualSyncResult?
        let secondDone = expectation(description: "排队期间再次 syncNow 也加入同一轮")
        let secondTask = Task { @MainActor in
            secondResult = await coordinator.syncNow()
            secondDone.fulfill()
        }
        await waitUntil { coordinator.manualSyncWaiterCount == 2 }
        XCTAssertEqual(runStarts, 0)
        XCTAssertTrue(coordinator.isManualStartQueued)

        coordinator.endAttachmentLoad()
        await fulfillment(of: [firstDone, secondDone], timeout: 3)

        XCTAssertEqual(runStarts, 1, "附件释放后自动补跑且只启动一次")
        XCTAssertEqual(firstResult?.status, .succeeded)
        XCTAssertEqual(firstResult, secondResult)
        XCTAssertEqual(firstResult?.summary, coordinator.lastRunSummary)
        XCTAssertEqual(firstResult?.stored, 1)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)
        XCTAssertFalse(coordinator.isManualStartQueued)
        XCTAssertFalse(coordinator.isRunning)
        _ = (firstTask, secondTask)
    }

    // MARK: - 取消路径

    func testCancelResumesRunningManualSyncWaiterWithCancelledSummary() async throws {
        let coordinator = try makeCoordinator()
        var runStarts = 0
        coordinator.manualRunOverride = { entries, _, _ in
            runStarts += 1
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return CollectionRunSummary(
                processed: 0,
                total: entries.count,
                fetched: 0,
                sampleFetched: 0,
                stored: 0,
                failed: 0,
                cancelled: true
            )
        }

        var result: ManualSyncResult?
        let done = expectation(description: "取消正在运行的手动同步后等待者收到结果")
        let task = Task { @MainActor in
            result = await coordinator.syncNow()
            done.fulfill()
        }
        await waitUntil { coordinator.isManualCollectionRunning && coordinator.manualSyncWaiterCount == 1 }
        coordinator.cancel()
        await fulfillment(of: [done], timeout: 3)

        XCTAssertEqual(result?.status, .cancelled)
        XCTAssertEqual(result?.summary?.cancelled, true)
        XCTAssertEqual(result?.summary, coordinator.lastRunSummary)
        XCTAssertEqual(result?.message, coordinator.lastMessage)
        XCTAssertTrue(result?.message.contains("暂停或取消") ?? false, result?.message ?? "nil")
        XCTAssertEqual(result?.canRetry, true)
        XCTAssertEqual(result?.isSuccess, false)
        XCTAssertFalse(coordinator.isRunning)
        XCTAssertFalse(coordinator.isManualCollectionRunning)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)
        XCTAssertEqual(runStarts, 1)
        _ = task
    }

    func testCancelManualStartQueueResumesQueuedWaiterAndDoesNotStartOnRelease() async throws {
        let coordinator = try makeCoordinator()
        var runStarts = 0
        coordinator.manualRunOverride = { _, _, _ in
            runStarts += 1
            return nil
        }
        XCTAssertNil(coordinator.beginAttachmentLoad())

        var result: ManualSyncResult?
        let done = expectation(description: "取消排队后等待者收到取消结果")
        let task = Task { @MainActor in
            result = await coordinator.syncNow()
            done.fulfill()
        }
        await waitUntil { coordinator.isManualStartQueued && coordinator.manualSyncWaiterCount == 1 }
        coordinator.cancelManualStartQueue()
        await fulfillment(of: [done], timeout: 3)

        XCTAssertEqual(result?.status, .cancelled)
        XCTAssertNil(result?.summary)
        XCTAssertEqual(result?.canRetry, true)
        XCTAssertEqual(result?.isSuccess, false)
        XCTAssertFalse(coordinator.isManualStartQueued)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)

        coordinator.endAttachmentLoad()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(runStarts, 0, "取消排队后释放槽位不得自动开始手动采集")
        XCTAssertFalse(coordinator.isRunning)
        _ = task
    }

    func testCancelWhileQueuedBehindAttachmentResumesWaiterAndClearsQueue() async throws {
        let coordinator = try makeCoordinator()
        var runStarts = 0
        coordinator.manualRunOverride = { _, _, _ in
            runStarts += 1
            return nil
        }
        XCTAssertNil(coordinator.beginAttachmentLoad())

        var result: ManualSyncResult?
        let done = expectation(description: "cancel() 取消仅排队的手动同步并 resume")
        let task = Task { @MainActor in
            result = await coordinator.syncNow()
            done.fulfill()
        }
        await waitUntil { coordinator.isManualStartQueued && coordinator.manualSyncWaiterCount == 1 }
        coordinator.cancel()
        await fulfillment(of: [done], timeout: 3)

        XCTAssertEqual(result?.status, .cancelled)
        XCTAssertNil(result?.summary)
        XCTAssertEqual(result?.canRetry, true)
        XCTAssertFalse(coordinator.isManualStartQueued)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)

        coordinator.endAttachmentLoad()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(runStarts, 0)
        XCTAssertFalse(coordinator.isRunning)
        _ = task
    }

    // MARK: - 结果分类不改变原 summary 文案

    func testManualSyncResultClassifiesRunSummaryStatusesWithoutRewritingMessage() {
        let succeeded = makeSummary(processed: 5, total: 5, fetched: 8, sampleFetched: 8, stored: 6, failed: 0)
        let okResult = ManualSyncResult(summary: succeeded)
        XCTAssertEqual(okResult.status, .succeeded)
        XCTAssertEqual(okResult.isSuccess, true)
        XCTAssertEqual(okResult.canRetry, false)
        XCTAssertEqual(okResult.processed, 5)
        XCTAssertEqual(okResult.total, 5)
        XCTAssertEqual(okResult.stored, 6)
        XCTAssertEqual(okResult.failed, 0)
        XCTAssertEqual(okResult.message, succeeded.message)
        XCTAssertEqual(okResult.summary, succeeded)

        let partial = makeSummary(processed: 5, total: 5, fetched: 8, sampleFetched: 8, stored: 6, failed: 2)
        let partialResult = ManualSyncResult(summary: partial)
        XCTAssertEqual(partialResult.status, .partialFailure)
        XCTAssertEqual(partialResult.isSuccess, false)
        XCTAssertEqual(partialResult.canRetry, true)
        XCTAssertEqual(partialResult.failed, 2)
        XCTAssertEqual(partialResult.message, partial.message)

        let failed = makeSummary(processed: 5, total: 5, fetched: 0, sampleFetched: 0, stored: 0, failed: 5)
        let failedResult = ManualSyncResult(summary: failed)
        XCTAssertEqual(failedResult.status, .failed)
        XCTAssertEqual(failedResult.failed, 5)
        XCTAssertEqual(failedResult.canRetry, true)
        XCTAssertEqual(failedResult.message, failed.message)

        let noSamples = makeSummary(processed: 5, total: 5, fetched: 0, sampleFetched: 0, stored: 0, failed: 0)
        let nothing = ManualSyncResult(summary: noSamples)
        XCTAssertEqual(nothing.status, .noReadableSamples)
        XCTAssertEqual(nothing.isSuccess, false)
        XCTAssertTrue(nothing.message.contains("未读取到任何健康样本"), nothing.message)

        let probe = makeSummary(processed: 5, total: 5, fetched: 0, sampleFetched: 0, stored: 0, failed: 0, probeFoundSample: true)
        XCTAssertEqual(ManualSyncResult(summary: probe).status, .succeeded)

        let deleted = makeSummary(processed: 5, total: 5, fetched: 0, sampleFetched: 0, stored: 0, deleted: 2, failed: 0)
        XCTAssertEqual(ManualSyncResult(summary: deleted).status, .succeeded)

        let cancelled = makeSummary(processed: 2, total: 5, fetched: 1, sampleFetched: 1, stored: 1, failed: 3, cancelled: true)
        let cancelResult = ManualSyncResult(summary: cancelled)
        XCTAssertEqual(cancelResult.status, .cancelled)
        XCTAssertEqual(cancelResult.message, cancelled.message)
        XCTAssertEqual(cancelResult.failed, 3)

        let notExec = ManualSyncResult.notExecutable("没有已启用的类型。", canRetry: false)
        XCTAssertEqual(notExec.status, .notExecutable)
        XCTAssertNil(notExec.summary)
        XCTAssertEqual(notExec.processed, 0)
        XCTAssertEqual(notExec.total, 0)
        XCTAssertEqual(notExec.stored, 0)
        XCTAssertEqual(notExec.failed, 0)
        XCTAssertEqual(notExec.isSuccess, false)
    }

    // MARK: - 后台补拉不受影响

    func testSyncNowDuringExportLockDoesNotClearPendingCatchUp() async throws {
        let coordinator = try makeCoordinator()
        var manualRuns = 0
        coordinator.manualRunOverride = { _, _, _ in
            manualRuns += 1
            return nil
        }
        XCTAssertTrue(coordinator.beginExportSnapshot())
        let catchUpRan = await coordinator.catchUpInBackground()
        XCTAssertFalse(catchUpRan)
        XCTAssertTrue(coordinator.isCatchUpPending)

        let result = await coordinator.syncNow()
        XCTAssertEqual(result.status, .notExecutable)
        XCTAssertTrue(coordinator.isCatchUpPending, "syncNow 不可执行时不得丢掉已排队的后台补拉")
        XCTAssertEqual(manualRuns, 0)
        XCTAssertEqual(coordinator.manualSyncWaiterCount, 0)

        coordinator.endExportSnapshot()
        for _ in 0..<60 where coordinator.isCatchUpPending {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(coordinator.isCatchUpPending, "导出释放后后台补拉照常自动补跑")
        for _ in 0..<60 where coordinator.isRunning {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(manualRuns, 0, "后台补拉不得触发测试的手动采集替身")
        XCTAssertFalse(coordinator.isRunning)
    }
}
