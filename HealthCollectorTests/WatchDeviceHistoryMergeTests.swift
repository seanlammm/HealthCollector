import XCTest
import HealthSyncCore
@testable import HealthCollector

final class WatchDeviceHistoryMergeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let primary = "28914F66-1111-2222-3333-444444444444"
    private let retiredA = "2C3FA21E-AAAA-BBBB-CCCC-DDDDDDDDDDDD"
    private let retiredB = "3B66D8A0-AAAA-BBBB-CCCC-DDDDDDDDDDDD"

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func record(
        deviceID: String,
        imported: Int,
        samples: Int,
        deletions: Int = 0,
        gapCount: Int = 0,
        gapSamples: Int = 0,
        lastSequence: Int,
        processedIDs: [String],
        mergedDeviceIDs: [String]? = nil,
        legacyGapCount: Int? = nil,
        legacyGapSamples: Int? = nil
    ) -> WatchDeviceSyncRecord {
        WatchDeviceSyncRecord(
            deviceID: deviceID,
            deviceModel: "Watch7,1",
            watchOSVersion: "26.6.1",
            lastBatchID: processedIDs.last,
            lastSequence: lastSequence,
            lastBatchAt: now.addingTimeInterval(Double(lastSequence)),
            firstSeenAt: now.addingTimeInterval(-Double(lastSequence) * 3600),
            mergedSamples: samples,
            mergedDeletions: deletions,
            skippedTombstoned: 0,
            gapCount: gapCount,
            gapSamples: gapSamples,
            rejectedBatchCount: 0,
            importedBatchCount: imported,
            lastError: nil,
            processedBatchIDs: processedIDs,
            mergedDeviceIDs: mergedDeviceIDs,
            legacyGapCount: legacyGapCount,
            legacyGapSamples: legacyGapSamples
        )
    }

    private func setModified(_ date: Date, for url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func ledgerFile(_ deviceID: String, in directory: URL) -> URL {
        directory.appendingPathComponent(deviceID + ".json")
    }

    func testMergeAccumulatesHistoricDevicesAndArchivesFiles() async throws {
        let directory = try makeDirectory()
        let ledger = try WatchDeviceSyncStore(directory: directory)
        try await ledger.save(record(
            deviceID: primary,
            imported: 58,
            samples: 2_210,
            deletions: 14,
            lastSequence: 58,
            processedIDs: ["sha256:p1", "sha256:p2"]
        ))
        try await ledger.save(record(
            deviceID: retiredA,
            imported: 175,
            samples: 22_942,
            deletions: 20,
            lastSequence: 175,
            processedIDs: ["sha256:a1", "sha256:a2"]
        ))
        try await ledger.save(record(
            deviceID: retiredB,
            imported: 39,
            samples: 15_446,
            gapCount: 31,
            gapSamples: 500,
            lastSequence: 39,
            processedIDs: ["sha256:b1"],
            mergedDeviceIDs: ["11111111-OLD"]
        ))
        try setModified(now.addingTimeInterval(-2 * 24 * 3600), for: ledgerFile(retiredA, in: directory))
        try setModified(now.addingTimeInterval(-3 * 24 * 3600), for: ledgerFile(retiredB, in: directory))

        let merge = try await ledger.mergeHistoricalRecords(into: primary, now: now)

        XCTAssertTrue(merge.didMerge)
        XCTAssertEqual(Set(merge.mergedDeviceIDs), [retiredA, retiredB, "11111111-OLD"])
        XCTAssertEqual(merge.legacyGapCount, 31)
        XCTAssertEqual(merge.legacyGapSamples, 500)

        let primaryRecord = await ledger.record(deviceID: primary)
        let merged = try XCTUnwrap(primaryRecord)
        XCTAssertEqual(merged.importedBatchCount, 58 + 175 + 39)
        XCTAssertEqual(merged.mergedSamples, 2_210 + 22_942 + 15_446)
        XCTAssertEqual(merged.mergedDeletions, 14 + 20)
        XCTAssertEqual(merged.lastSequence, 175)
        XCTAssertEqual(merged.legacyGapCount, 31)
        XCTAssertEqual(merged.legacyGapSamples, 500)
        // 旧实例的缺口不能污染当前设备的实时缺口计数。
        XCTAssertEqual(merged.gapCount, 0)
        XCTAssertEqual(merged.firstSeenAt, now.addingTimeInterval(-175 * 3600))
        XCTAssertEqual(Set(merged.processedBatchIDs), ["sha256:p1", "sha256:p2", "sha256:a1", "sha256:a2", "sha256:b1"])

        // 只有当前设备的台账留在扫描目录里；旧文件进 merged/ 归档。
        let remaining = await ledger.allRecords().map(\.deviceID)
        XCTAssertEqual(remaining, [primary])
        let archive = directory.appendingPathComponent("merged", isDirectory: true)
        let archived = try FileManager.default.contentsOfDirectory(atPath: archive.path)
        XCTAssertEqual(archived.filter { $0.hasPrefix(retiredA) }.count, 1)
        XCTAssertEqual(archived.filter { $0.hasPrefix(retiredB) }.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerFile(retiredA, in: directory).path))
    }

    func testMergeIsIdempotent() async throws {
        let directory = try makeDirectory()
        let ledger = try WatchDeviceSyncStore(directory: directory)
        try await ledger.save(record(deviceID: primary, imported: 1, samples: 10, lastSequence: 1, processedIDs: ["sha256:p"]))
        try await ledger.save(record(deviceID: retiredA, imported: 2, samples: 20, lastSequence: 2, processedIDs: ["sha256:a"]))
        try setModified(now.addingTimeInterval(-2 * 24 * 3600), for: ledgerFile(retiredA, in: directory))

        let first = try await ledger.mergeHistoricalRecords(into: primary, now: now)
        XCTAssertTrue(first.didMerge)
        let second = try await ledger.mergeHistoricalRecords(into: primary, now: now)
        XCTAssertFalse(second.didMerge)

        let primaryRecord = await ledger.record(deviceID: primary)
        let merged = try XCTUnwrap(primaryRecord)
        XCTAssertEqual(merged.importedBatchCount, 3)
        XCTAssertEqual(merged.mergedSamples, 30)
        XCTAssertEqual(merged.mergedDeviceIDs, [retiredA])
    }

    func testMergeSkipsFreshRecordsAndMissingPrimary() async throws {
        let directory = try makeDirectory()
        let ledger = try WatchDeviceSyncStore(directory: directory)
        try await ledger.save(record(deviceID: primary, imported: 1, samples: 10, lastSequence: 1, processedIDs: ["sha256:p"]))
        // 仍在服役的另一台手表：1 小时前刚更新，不能被并。
        try await ledger.save(record(deviceID: retiredA, imported: 2, samples: 20, lastSequence: 2, processedIDs: ["sha256:a"]))
        try setModified(now.addingTimeInterval(-3600), for: ledgerFile(retiredA, in: directory))

        let merge = try await ledger.mergeHistoricalRecords(into: primary, now: now)
        XCTAssertFalse(merge.didMerge)
        let retiredRecord = await ledger.record(deviceID: retiredA)
        let untouched = try XCTUnwrap(retiredRecord)
        XCTAssertEqual(untouched.importedBatchCount, 2)

        let missing = try await ledger.mergeHistoricalRecords(into: "NO-SUCH-DEVICE", now: now)
        XCTAssertFalse(missing.didMerge)
        XCTAssertEqual(missing.mergedDeviceIDs, [])
    }

    func testRecordLegacyGapsBackfillsOnceAndRequiresMergedHistory() async throws {
        let directory = try makeDirectory()
        let ledger = try WatchDeviceSyncStore(directory: directory)
        try await ledger.save(record(deviceID: primary, imported: 1, samples: 10, lastSequence: 1, processedIDs: ["sha256:p"]))
        // 还没有归并历史：不允许凭空空写 legacyGap。
        let none = try await ledger.recordLegacyGaps(deviceID: primary, gapCount: 31, gapSamples: 500)
        XCTAssertNil(none)

        try await ledger.save(record(deviceID: retiredA, imported: 2, samples: 20, lastSequence: 2, processedIDs: ["sha256:a"]))
        try setModified(now.addingTimeInterval(-2 * 24 * 3600), for: ledgerFile(retiredA, in: directory))
        _ = try await ledger.mergeHistoricalRecords(into: primary, now: now)

        let first = try await ledger.recordLegacyGaps(deviceID: primary, gapCount: 31, gapSamples: 500)
        XCTAssertEqual(first?.legacyGapCount, 31)
        XCTAssertEqual(first?.legacyGapSamples, 500)
        // 只增不减：更小的值不会覆盖，重复调用保持 31。
        _ = try await ledger.recordLegacyGaps(deviceID: primary, gapCount: 5, gapSamples: 50)
        let recordValue = await ledger.record(deviceID: primary)
        let stored = try XCTUnwrap(recordValue)
        XCTAssertEqual(stored.legacyGapCount, 31)
        XCTAssertEqual(stored.legacyGapSamples, 500)
    }

    func testArchiveStatesMovesOnlyExistingFiles() async throws {
        let directory = try makeDirectory()
        let store = try WatchSyncStatusStore(directory: directory)
        try await store.save(WatchSyncState(
            deviceID: primary,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 0
        ))
        try await store.save(WatchSyncState(
            deviceID: retiredA,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 1,
            gapCount: 31
        ))
        let archived = try await store.archiveStates(deviceIDs: [retiredA, "NO-SUCH-DEVICE"])
        XCTAssertEqual(archived, [retiredA])
        // 归档后仍能从 archived/ 还原旧实例缺口，用于台账补记。
        let totals = await store.archivedGapTotals(deviceIDs: [retiredA, primary])
        XCTAssertEqual(totals, 31)
        let remaining = await store.allStates().map(\.deviceID)
        XCTAssertEqual(remaining, [primary])
        let archiveDir = directory.appendingPathComponent("archived", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: archiveDir.path)
        XCTAssertTrue(files.contains { $0.hasPrefix(retiredA) })
    }
}
