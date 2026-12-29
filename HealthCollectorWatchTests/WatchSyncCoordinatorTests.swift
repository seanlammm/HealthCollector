import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchSyncCoordinatorTests: XCTestCase {
    private let deviceID = "11111111-2222-3333-4444-555555555555"
    private let otherDeviceID = "99999999-8888-7777-6666-555555555555"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class FakeWatchSession: WatchSessionTransport {
        var activationState: WatchSessionActivationState = .activated
        var outstandingFileCount = 0
        var onAck: ((SyncAck) -> Void)?
        var onFileTransferFinished: ((String, String?) -> Void)?
        var onPhoneStatus: ((PhoneWatchStatusMessage) -> Void)?
        var onDeviceNotification: ((DeviceNotificationSyncMessage) -> Void)?
        var onReachabilityChanged: (() -> Void)?
        var onActivated: (() -> Void)?
        var activateCallCount = 0
        var transferred: [(url: URL, metadata: [String: Any])] = []
        var contexts: [[String: Any]] = []
        var transferError: Error?

        func activate() {
            activateCallCount += 1
        }

        func updateApplicationContext(_ context: [String: Any]) throws {
            contexts.append(context)
        }

        func transferFile(at url: URL, metadata: [String: Any]) throws {
            if let transferError { throw transferError }
            transferred.append((url, metadata))
        }
    }

    private func makeQueue() throws -> WatchPendingQueue {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchSyncCoordinatorTests-" + UUID().uuidString, isDirectory: true)
        return try WatchPendingQueue(directory: directory)
    }

    private func makeBatch(sequence: Int) throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: start.addingTimeInterval(Double(sequence)),
            rangeStart: start,
            rangeEnd: start.addingTimeInterval(Double(sequence)),
            samples: []
        )
    }

    private func makeState() -> WatchSyncState {
        WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0"
        )
    }

    private func makeCoordinator(
        queue: WatchPendingQueue,
        session: FakeWatchSession,
        maxBatchesPerFlush: Int = 4,
        sendRetryInterval: TimeInterval = 300,
        maxRetryInterval: TimeInterval = 2 * 60 * 60
    ) -> WatchSyncCoordinator {
        WatchSyncCoordinator(
            deviceID: deviceID,
            queue: queue,
            session: session,
            maxBatchesPerFlush: maxBatchesPerFlush,
            sendRetryInterval: sendRetryInterval,
            maxRetryInterval: maxRetryInterval,
            statusProvider: { self.makeState() }
        )
    }

    func testFlushTransfersPendingBatchesAndSendsState() async throws {
        let queue = try makeQueue()
        let first = try makeBatch(sequence: 1)
        let second = try makeBatch(sequence: 2)
        try await queue.enqueue(first)
        try await queue.enqueue(second)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.flush()

        XCTAssertEqual(session.transferred.count, 2)
        XCTAssertEqual(session.transferred.map { $0.metadata[HealthSyncWire.batchIDKey] as? String }, [first.batchID, second.batchID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.transferred[0].url.path))
        XCTAssertEqual(session.contexts.count, 1)
        XCTAssertEqual(HealthSyncWire.decodeState(from: session.contexts[0])?.deviceID, deviceID)
        XCTAssertNil(coordinator.lastError)
    }

    /// 真机回归：WCSession outstanding 计数卡住时旧逻辑会永久停止发送；
    /// 现在按最近发送时间节流，同一批在重试窗口内不重发。
    func testFlushDoesNotResendBatchBeforeRetryInterval() async throws {
        let queue = try makeQueue()
        for sequence in 1...3 {
            try await queue.enqueue(try makeBatch(sequence: sequence))
        }
        let session = FakeWatchSession()
        session.outstandingFileCount = 5
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 3)

        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 3, "重试窗口内不应重复发送")
        let remaining = await queue.pendingEntries()
        XCTAssertEqual(remaining.count, 3)
    }

    func testFlushRetriesBatchesAfterRetryInterval() async throws {
        let queue = try makeQueue()
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session, sendRetryInterval: 60)

        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 1)

        _ = try await queue.markSent(batchIDs: [batch.batchID], at: Date().addingTimeInterval(-120))
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 2, "超过重试窗口应重发同一批")
    }

    /// 2026-12-08 真机回归：iPhone 锁屏 8 小时收不到回执时，旧 in-flight 窗口会把
    /// 队列永久卡住（16 批新数据从未发送）。现在窗口必须滑动：未回执不影响新批次发出。
    func testFlushKeepsSendingNewBatchesWhenAcksAreMissing() async throws {
        let queue = try makeQueue()
        for sequence in 1...8 {
            try await queue.enqueue(try makeBatch(sequence: sequence))
        }
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session, maxBatchesPerFlush: 4)

        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 4)
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 8, "未回执批次不应占住窗口，新批次要能继续发出")
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 8, "全部发完后不再重复发送")
        let remaining = await queue.pendingEntries()
        XCTAssertEqual(remaining.count, 8)
    }

    /// 同一批重试按指数退避：第 1 次发送后等 60s，之后每次翻倍（120s、240s…）。
    func testFlushAppliesExponentialBackoffToRepeatedRetries() async throws {
        let queue = try makeQueue()
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session, sendRetryInterval: 60)

        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 1)

        // 已发 1 次 → 下一次重试要等 120s；61s 不足，不重发。
        _ = try await queue.markSent(batchIDs: [batch.batchID], at: Date().addingTimeInterval(-61))
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 1, "退避窗口内不得重发")

        // 已发 2 次 → 下一次重试要等 240s；这次 240s 已到，应重发。
        _ = try await queue.markSent(batchIDs: [batch.batchID], at: Date().addingTimeInterval(-240))
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 2, "到达退避窗口后应重发")
    }

    func testInactiveSessionLeavesQueueUntouched() async throws {
        let queue = try makeQueue()
        try await queue.enqueue(try makeBatch(sequence: 1))
        let session = FakeWatchSession()
        session.activationState = .notActivated
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.flush()

        XCTAssertTrue(session.transferred.isEmpty)
        XCTAssertEqual(coordinator.lastError, "sessionNotActivated")
        let remaining = await queue.pendingEntries()
        XCTAssertEqual(remaining.count, 1)
    }

    func testActivationFlushesWhenAlreadyActivated() async throws {
        let queue = try makeQueue()
        try await queue.enqueue(try makeBatch(sequence: 1))
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.activate()

        XCTAssertEqual(session.activateCallCount, 1)
        XCTAssertEqual(session.transferred.count, 1)
    }

    func testAckRemovesBatchesForThisDevice() async throws {
        let queue = try makeQueue()
        let first = try makeBatch(sequence: 1)
        let second = try makeBatch(sequence: 2)
        try await queue.enqueue(first)
        try await queue.enqueue(second)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.handleAck(SyncAck(deviceID: deviceID, ackedBatchIDs: [first.batchID]))

        let entries = await queue.pendingEntries()
        XCTAssertEqual(entries.map(\.batchID), [second.batchID])
        let stats = await queue.stats()
        XCTAssertEqual(stats.acknowledgedBatchIDCount, 1)
        XCTAssertNotNil(coordinator.lastAckAt)
    }

    func testAckForOtherDeviceIsIgnored() async throws {
        let queue = try makeQueue()
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.handleAck(SyncAck(deviceID: otherDeviceID, ackedBatchIDs: [batch.batchID]))

        XCTAssertEqual(coordinator.lastError, "ackDeviceMismatch")
        let remaining = await queue.pendingEntries()
        XCTAssertEqual(remaining.count, 1)
    }

    func testRejectedBatchesAreDiscardedWithoutCountingAsAcknowledged() async throws {
        let queue = try makeQueue()
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.handleAck(SyncAck(
            deviceID: deviceID,
            rejected: [SyncRejectedBatch(batchID: batch.batchID, reason: .invalidPayload)]
        ))

        let remaining = await queue.pendingEntries()
        XCTAssertTrue(remaining.isEmpty)
        let stats = await queue.stats()
        XCTAssertEqual(stats.acknowledgedBatchIDCount, 0)
        XCTAssertEqual(coordinator.lastError, "batchRejected:1")
    }

    func testAckWithMismatchedPayloadIsIgnored() async throws {
        let queue = try makeQueue()
        try await queue.enqueue(try makeBatch(sequence: 1))
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.handleAck(SyncAck(
            deviceID: deviceID,
            ackedBatchIDs: ["not-a-batch-id"]
        ))

        XCTAssertNotNil(coordinator.lastError)
        let remaining = await queue.pendingEntries()
        XCTAssertEqual(remaining.count, 1)
    }

    func testTransferFailureKeepsQueueAndRecordsError() async throws {
        let queue = try makeQueue()
        try await queue.enqueue(try makeBatch(sequence: 1))
        let session = FakeWatchSession()
        session.transferError = NSError(domain: "test", code: 1)
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.flush()

        let remaining = await queue.pendingEntries()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertNotNil(coordinator.lastError)
        XCTAssertTrue(coordinator.lastError?.hasPrefix("transferFileFailed") == true)
    }

    func testFailedFileTransferClearsSentMarkForImmediateRetry() async throws {
        let queue = try makeQueue()
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)
        let session = FakeWatchSession()
        let coordinator = makeCoordinator(queue: queue, session: session)

        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 1)
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 1)

        await coordinator.handleFileTransferFinished(batchID: batch.batchID, errorDescription: "boom")
        await coordinator.flush()
        XCTAssertEqual(session.transferred.count, 2, "传输失败应清除发送标记，下一轮立即重试")
    }
}
