import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

final class WatchPendingQueueTests: XCTestCase {
    private let deviceID = UUID().uuidString
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchPendingQueueTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeLargeBatch(sequence: Int) throws -> WatchSyncBatch {
        let sample = WatchSampleDTO(
            id: UUID().uuidString,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            valueKind: "quantity",
            startDate: baseDate,
            endDate: baseDate.addingTimeInterval(60),
            observedAt: baseDate,
            rawValue: 60,
            rawUnit: "count/min",
            metadataJSON: String(repeating: "x", count: 900_000)
        )
        return try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: baseDate,
            rangeStart: baseDate,
            rangeEnd: baseDate.addingTimeInterval(3_600),
            samples: [sample]
        )
    }

    private func makeBatch(sequence: Int, sampleCount: Int = 1) throws -> WatchSyncBatch {
        let samples = (0..<sampleCount).map { index in
            WatchSampleDTO(
                id: UUID().uuidString,
                typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
                family: "quantity",
                valueKind: "quantity",
                startDate: baseDate.addingTimeInterval(Double(index)),
                endDate: baseDate.addingTimeInterval(Double(index) + 60),
                observedAt: baseDate,
                rawValue: 60,
                rawUnit: "count/min"
            )
        }
        return try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: baseDate,
            rangeStart: baseDate,
            rangeEnd: baseDate.addingTimeInterval(3_600),
            samples: samples
        )
    }

    func testEnqueuePersistsBatchesAndStatsSurviveRelaunch() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(directory: directory)
        let first = try makeBatch(sequence: 1, sampleCount: 2)
        let second = try makeBatch(sequence: 2, sampleCount: 3)
        try await queue.enqueue(first)
        try await queue.enqueue(second)

        let stats = await queue.stats()
        XCTAssertEqual(stats.batchCount, 2)
        XCTAssertEqual(stats.sampleCount, 5)
        XCTAssertEqual(stats.gapCount, 0)

        let reopened = try WatchPendingQueue(directory: directory)
        let statsAfterRelaunch = await reopened.stats()
        XCTAssertEqual(statsAfterRelaunch.batchCount, 2)
        let loaded = try await reopened.loadBatch(batchID: second.batchID)
        XCTAssertEqual(loaded, second)
    }

    func testAcknowledgeRemovesFileAndKeepsRecentBatchID() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(directory: directory)
        let first = try makeBatch(sequence: 1)
        let second = try makeBatch(sequence: 2)
        try await queue.enqueue(first)
        try await queue.enqueue(second)

        let removed = try await queue.acknowledge(batchIDs: [first.batchID])
        XCTAssertEqual(removed, 1)
        let pending = await queue.pendingBatchIDs()
        XCTAssertEqual(pending, [second.batchID])
        let stats = await queue.stats()
        XCTAssertEqual(stats.acknowledgedBatchIDCount, 1)
        let file = directory.appendingPathComponent(WatchPendingQueue.fileName(for: first.batchID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let reopened = try WatchPendingQueue(directory: directory)
        let reopenedStats = await reopened.stats()
        XCTAssertEqual(reopenedStats.batchCount, 1)
        XCTAssertEqual(reopenedStats.acknowledgedBatchIDCount, 1)
    }

    func testBatchLimitEvictsOldestAndRecordsExplainableGap() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(
            directory: directory,
            limits: WatchQueueLimits(maxBytes: 8 * 1024 * 1024, maxSamples: 20_000, maxBatches: 2, recentAckLimit: 500)
        )
        let first = try makeBatch(sequence: 1, sampleCount: 4)
        let second = try makeBatch(sequence: 2)
        let third = try makeBatch(sequence: 3)
        try await queue.enqueue(first)
        try await queue.enqueue(second)
        let gaps = try await queue.enqueue(third)

        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps.first?.sampleCount, 4)
        XCTAssertEqual(gaps.first?.droppedBatchCount, 1)
        XCTAssertEqual(gaps.first?.reason, "queueLimit")
        let pending = await queue.pendingBatchIDs()
        XCTAssertEqual(pending, [second.batchID, third.batchID])
        let firstFile = directory.appendingPathComponent(WatchPendingQueue.fileName(for: first.batchID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFile.path))
    }

    func testSampleLimitEvictsOldestBatch() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(
            directory: directory,
            limits: WatchQueueLimits(maxBytes: 8 * 1024 * 1024, maxSamples: 5, maxBatches: 200, recentAckLimit: 500)
        )
        let first = try makeBatch(sequence: 1, sampleCount: 3)
        let second = try makeBatch(sequence: 2, sampleCount: 3)
        try await queue.enqueue(first)
        let gaps = try await queue.enqueue(second)

        XCTAssertEqual(gaps.count, 1)
        let stats = await queue.stats()
        XCTAssertEqual(stats.batchCount, 1)
        XCTAssertEqual(stats.sampleCount, 3)
        let drained = try await queue.drainGaps()
        XCTAssertEqual(drained.count, 1)
        let emptied = try await queue.drainGaps()
        XCTAssertTrue(emptied.isEmpty)
    }

    func testAckRetentionIsCapped() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(
            directory: directory,
            limits: WatchQueueLimits(maxBytes: 8 * 1024 * 1024, maxSamples: 20_000, maxBatches: 200, recentAckLimit: 2)
        )
        try await queue.acknowledge(batchIDs: ["a", "b", "c"])
        let stats = await queue.stats()
        XCTAssertEqual(stats.acknowledgedBatchIDCount, 2)
    }

    func testRecoveryAdoptsOrphanBatchAndDropsCorruptFile() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(directory: directory)
        let known = try makeBatch(sequence: 1)
        try await queue.enqueue(known)

        // 模拟「批次文件已原子落盘、manifest 尚未更新」的崩溃窗口。
        let orphan = try makeBatch(sequence: 2)
        let orphanData = try HealthSyncJSON.encode(orphan)
        try orphanData.write(to: directory.appendingPathComponent(WatchPendingQueue.fileName(for: orphan.batchID)))

        // 残片必须被清理，不能进队列。
        try Data("not a batch".utf8).write(to: directory.appendingPathComponent("broken.json"))

        let reopened = try WatchPendingQueue(directory: directory)
        let pending = await reopened.pendingBatchIDs()
        XCTAssertEqual(Set(pending), Set([known.batchID, orphan.batchID]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("broken.json").path))
    }

    func testRecoveryRebuildsManifestWhenItIsMissing() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(directory: directory)
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)
        try FileManager.default.removeItem(
            at: directory.appendingPathComponent(WatchPendingQueue.manifestFileName)
        )

        let reopened = try WatchPendingQueue(directory: directory)
        let pending = await reopened.pendingBatchIDs()
        XCTAssertEqual(pending, [batch.batchID])
    }

    /// 真机首启 30 天回填约 26 MB（66 批）时，旧默认上限 8 MB 淘汰了 31 批并产生 gap。
    /// 默认上限必须能容纳远超 8 MB 的积压，且不产生 gap。
    func testSentMarkPersistsAcrossRelaunchAndCanBeCleared() async throws {
        let directory = makeDirectory()
        let queue = try WatchPendingQueue(directory: directory)
        let first = try makeBatch(sequence: 1)
        let second = try makeBatch(sequence: 2)
        try await queue.enqueue(first)
        try await queue.enqueue(second)

        let sentAt = baseDate.addingTimeInterval(30)
        let marked = try await queue.markSent(batchIDs: [first.batchID], at: sentAt)
        XCTAssertEqual(marked, 1)

        let relaunched = try WatchPendingQueue(directory: directory)
        let entries = await relaunched.pendingEntries()
        XCTAssertEqual(entries.first(where: { $0.batchID == first.batchID })?.lastSentAt, sentAt)
        XCTAssertNil(entries.first(where: { $0.batchID == second.batchID })?.lastSentAt)

        let cleared = try await relaunched.clearSent(batchIDs: [first.batchID])
        XCTAssertEqual(cleared, 1)
        let afterClear = await relaunched.pendingEntries()
        XCTAssertNil(afterClear.first(where: { $0.batchID == first.batchID })?.lastSentAt)
    }

    func testStandardLimitsFitBackfillBeyondOldEightMegabyteCap() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(directory: directory)

        var gaps: [WatchGapDTO] = []
        for sequence in 1...10 {
            gaps += try await queue.enqueue(try makeLargeBatch(sequence: sequence))
        }

        let stats = await queue.stats()
        XCTAssertEqual(stats.batchCount, 10)
        XCTAssertGreaterThan(stats.byteCount, 8 * 1024 * 1024)
        XCTAssertTrue(gaps.isEmpty)
        XCTAssertEqual(stats.gapCount, 0)
    }

    /// 发送尝试次数要持久化（指数退避依赖它），且旧 manifest 缺该字段时按 0 处理而不是解码失败。
    func testSendAttemptsPersistAndLegacyManifestWithoutFieldStillLoads() async throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try WatchPendingQueue(directory: directory)
        let batch = try makeBatch(sequence: 1)
        try await queue.enqueue(batch)

        let sentAt = baseDate.addingTimeInterval(60)
        _ = try await queue.markSent(batchIDs: [batch.batchID], at: sentAt)
        _ = try await queue.markSent(batchIDs: [batch.batchID], at: sentAt.addingTimeInterval(60))

        let relaunched = try WatchPendingQueue(directory: directory)
        let entries = await relaunched.pendingEntries()
        XCTAssertEqual(entries.first?.attemptCount, 2)
        XCTAssertEqual(entries.first?.lastSentAt, sentAt.addingTimeInterval(60))

        // 模拟 2026-12-07 之前写入的旧 manifest：去掉 sendAttempts 字段后仍必须能加载。
        let manifestURL = directory.appendingPathComponent(WatchPendingQueue.manifestFileName)
        var text = try String(contentsOf: manifestURL, encoding: .utf8)
        text = text.replacingOccurrences(
            of: #""sendAttempts":\d+,"#,
            with: "",
            options: .regularExpression
        )
        XCTAssertFalse(text.contains("sendAttempts"))
        try Data(text.utf8).write(to: manifestURL)

        let legacy = try WatchPendingQueue(directory: directory)
        let legacyEntries = await legacy.pendingEntries()
        XCTAssertEqual(legacyEntries.count, 1)
        XCTAssertEqual(legacyEntries.first?.attemptCount, 0, "旧 manifest 缺 sendAttempts 时应按 0 处理")
        XCTAssertEqual(legacyEntries.first?.lastSentAt, sentAt.addingTimeInterval(60))
    }
}
