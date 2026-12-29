import XCTest
import HealthSyncCore
@testable import HealthCollector

@MainActor
final class ExportWatchSyncTests: XCTestCase {
    private let device = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func inbox(sequence: Int, samples: Int, bytes: Int, deviceID: String? = nil) -> WatchInboxBatchSummary {
        WatchInboxBatchSummary(
            batchID: "sha256:inbox-\(sequence)",
            deviceID: deviceID ?? device,
            sequence: sequence,
            sampleCount: samples,
            deletionCount: 0,
            byteCount: bytes,
            rangeStart: base,
            rangeEnd: base.addingTimeInterval(60),
            receivedAt: base.addingTimeInterval(Double(sequence))
        )
    }

    private func record(deviceID: String? = nil) -> WatchDeviceSyncRecord {
        WatchDeviceSyncRecord(
            deviceID: deviceID ?? device,
            deviceModel: "Watch7,1",
            watchOSVersion: "26.6.1",
            lastBatchID: "sha256:imported-1",
            lastSequence: 4,
            lastBatchAt: base.addingTimeInterval(120),
            firstSeenAt: base,
            mergedSamples: 120,
            mergedDeletions: 3,
            skippedTombstoned: 1,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            importedBatchCount: 4,
            lastError: nil,
            processedBatchIDs: ["sha256:imported-1"]
        )
    }

    private func state(pending: Int, gaps: Int = 0, rejected: Int = 0) -> WatchSyncState {
        WatchSyncState(
            deviceID: device,
            deviceModel: "Watch7,1",
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: pending,
            pendingSampleCount: pending * 10,
            pendingBytes: pending * 1_000,
            gapCount: gaps,
            rejectedBatchCount: rejected
        )
    }

    func testEmptySnapshotIsIdleWithoutReasons() {
        let snapshot = ExportWatchSyncSnapshot.make(inboxSummaries: [], records: [], states: [])
        XCTAssertEqual(snapshot, .empty)
        XCTAssertTrue(snapshot.isComplete)
        XCTAssertTrue(snapshot.statusReasons.isEmpty)
        XCTAssertTrue(snapshot.diagnostics.isEmpty)
    }

    func testPendingInboxBatchesMakeSnapshotPending() {
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [inbox(sequence: 5, samples: 20, bytes: 4_000), inbox(sequence: 6, samples: 30, bytes: 5_000)],
            records: [record()],
            states: [state(pending: 2)]
        )
        XCTAssertEqual(snapshot.status, ExportWatchSyncDeviceStatus.pending)
        XCTAssertFalse(snapshot.isComplete)
        XCTAssertEqual(snapshot.pendingBatchCount, 2)
        XCTAssertEqual(snapshot.pendingSampleCount, 50)
        XCTAssertEqual(snapshot.pendingBytes, 9_000)
        XCTAssertEqual(snapshot.devices.count, 1)
        XCTAssertEqual(snapshot.devices.first?.mergedSamples, 120)
        XCTAssertEqual(snapshot.devices.first?.mergedDeletions, 3)
        XCTAssertEqual(snapshot.statusReasons.count, 1)
        XCTAssertEqual(snapshot.diagnostics.map(\.code), ["watchSyncPendingBatches"])
        XCTAssertEqual(snapshot.diagnostics.first?.identifier, device)
    }

    func testWatchReportedPendingLargerThanInboxWins() {
        // ack 未达或传输中断时，手表自报待发数可能大于 iPhone 收件箱；导出不能声称完整。
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [inbox(sequence: 7, samples: 10, bytes: 1_000)],
            records: [record()],
            states: [state(pending: 3)]
        )
        XCTAssertEqual(snapshot.pendingBatchCount, 3)
        XCTAssertEqual(snapshot.status, ExportWatchSyncDeviceStatus.pending)
    }

    func testStatusPrefersRejectedThenGapsThenPending() {
        let rejected = ExportWatchSyncSnapshot.make(
            inboxSummaries: [inbox(sequence: 1, samples: 1, bytes: 1)],
            records: [record()],
            states: [WatchSyncState(deviceID: device, watchOSVersion: "26.6.1", appVersion: "0.1.0", pendingBatchCount: 2, gapCount: 1, rejectedBatchCount: 2)]
        )
        XCTAssertEqual(rejected.status, ExportWatchSyncDeviceStatus.rejected)
        XCTAssertEqual(rejected.statusReasons.count, 3)

        let gaps = ExportWatchSyncSnapshot.make(
            inboxSummaries: [],
            records: [record()],
            states: [WatchSyncState(deviceID: device, watchOSVersion: "26.6.1", appVersion: "0.1.0", pendingBatchCount: 1, gapCount: 2)]
        )
        XCTAssertEqual(gaps.status, ExportWatchSyncDeviceStatus.gaps)
        XCTAssertEqual(gaps.statusReasons.count, 2)
        XCTAssertTrue(gaps.statusReasons[0].contains("缺口"))
        XCTAssertTrue(gaps.statusReasons[1].contains("未同步批次"))
    }

    func testLedgerAndStateCountsUseMaximumAndKeepDeviceMetadata() {
        var older = record()
        older.lastBatchAt = base.addingTimeInterval(60)
        older.firstSeenAt = base.addingTimeInterval(-600)
        var newer = record()
        newer.lastBatchAt = base.addingTimeInterval(300)
        newer.firstSeenAt = base
        newer.gapCount = 2
        newer.gapSamples = 7
        newer.rejectedBatchCount = 1
        newer.mergedSamples = 200
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [],
            records: [older, newer],
            states: [state(pending: 0, gaps: 1, rejected: 0)]
        )
        XCTAssertEqual(snapshot.gapCount, 2)
        XCTAssertEqual(snapshot.gapSamples, 7)
        XCTAssertEqual(snapshot.rejectedBatchCount, 1)
        let deviceRecord = try? XCTUnwrap(snapshot.devices.first)
        XCTAssertEqual(deviceRecord?.mergedSamples, 200)
        XCTAssertEqual(deviceRecord?.lastBatchAt, base.addingTimeInterval(300))
        XCTAssertEqual(deviceRecord?.firstSeenAt, base.addingTimeInterval(-600))
        XCTAssertEqual(deviceRecord?.status, ExportWatchSyncDeviceStatus.rejected)
    }

    func testBoundaryStatusKeepsTypeReasonFirstAndDeduplicates() {
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [inbox(sequence: 1, samples: 1, bytes: 1)],
            records: [],
            states: []
        )
        let resolution = ExportBoundaryStatus.resolve(
            collectionComplete: false,
            watchSync: snapshot,
            payloadReasons: ["载荷缺失", "载荷缺失"]
        )
        XCTAssertEqual(resolution.status, .partial)
        XCTAssertEqual(resolution.reasons.count, 3)
        XCTAssertTrue(resolution.reasons[0].contains("已启用类型"))
        XCTAssertEqual(resolution.reasons[1], "载荷缺失")
        XCTAssertTrue(resolution.reasons[2].contains("未同步批次"))
    }

    func testBoundaryStatusCompleteOnlyWhenEverythingIsComplete() {
        let complete = ExportBoundaryStatus.resolve(
            collectionComplete: true,
            watchSync: .empty,
            payloadReasons: []
        )
        XCTAssertEqual(complete.status, .completeForSelectedScope)
        XCTAssertTrue(complete.reasons.isEmpty)

        let watchPending = ExportBoundaryStatus.resolve(
            collectionComplete: true,
            watchSync: ExportWatchSyncSnapshot.make(
                inboxSummaries: [inbox(sequence: 2, samples: 1, bytes: 1)],
                records: [],
                states: []
            ),
            payloadReasons: []
        )
        XCTAssertEqual(watchPending.status, .partial)
        XCTAssertEqual(watchPending.reasons.count, 1)
    }

    func testRetiredDeviceGapDoesNotBlockExport() {
        // 2026-12-09 真机残留：已卸载旧实例 3B66D8A0 的状态文件里 gapCount=31，
        // 该实例永远不会再上报；它不能让此后每次导出都保持 partial。
        let retiredID = "11111111-2222-3333-4444-555555555555"
        let now = base.addingTimeInterval(10 * 24 * 3600)
        let retiredState = WatchSyncState(
            deviceID: retiredID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 1,
            gapCount: 31
        )
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [],
            records: [],
            states: [state(pending: 0), retiredState],
            stateModifiedAt: [
                device: now,
                retiredID: now.addingTimeInterval(-48 * 3600)
            ],
            now: now
        )
        XCTAssertEqual(snapshot.status, ExportWatchSyncDeviceStatus.idle)
        XCTAssertEqual(snapshot.gapCount, 0)
        XCTAssertEqual(snapshot.pendingBatchCount, 0)
        XCTAssertEqual(snapshot.devices.first { $0.deviceID == retiredID }?.status, ExportWatchSyncDeviceStatus.retired)
        XCTAssertEqual(snapshot.diagnostics.map(\.code), ["watchSyncRetiredDevice"])
        XCTAssertEqual(snapshot.diagnostics.first?.severity, "info")
        let resolution = ExportBoundaryStatus.resolve(
            collectionComplete: true,
            watchSync: snapshot,
            payloadReasons: []
        )
        XCTAssertEqual(resolution.status, .completeForSelectedScope)
        XCTAssertTrue(resolution.reasons.isEmpty)
    }

    func testActiveDeviceGapStillBlocksExport() {
        // 仍在服役的设备（状态刚更新过）出现缺口，必须继续阻止 completeForSelectedScope。
        let now = base.addingTimeInterval(10 * 24 * 3600)
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [],
            records: [],
            states: [state(pending: 0, gaps: 2)],
            stateModifiedAt: [device: now.addingTimeInterval(-60)],
            now: now
        )
        XCTAssertEqual(snapshot.status, ExportWatchSyncDeviceStatus.gaps)
        XCTAssertEqual(snapshot.gapCount, 2)
        XCTAssertEqual(snapshot.devices.first?.status, ExportWatchSyncDeviceStatus.gaps)
        XCTAssertEqual(ExportBoundaryStatus.resolve(
            collectionComplete: true,
            watchSync: snapshot,
            payloadReasons: []
        ).status, .partial)
    }

    func testMergedHistoryLegacyGapIsRecordedButDoesNotBlockExport() {
        // 归并后的当前设备：旧实例 31 个缺口只作历史记录，不能再让导出保持 partial。
        var merged = record()
        merged.mergedDeviceIDs = ["2C3FA21E-AAAA-BBBB-CCCC-DDDDDDDDDDDD"]
        merged.legacyGapCount = 31
        merged.legacyGapSamples = 500
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [],
            records: [merged],
            states: [state(pending: 0)]
        )
        XCTAssertEqual(snapshot.status, ExportWatchSyncDeviceStatus.idle)
        XCTAssertEqual(snapshot.gapCount, 0)
        XCTAssertTrue(snapshot.statusReasons.isEmpty)
        let deviceRecord = snapshot.devices.first
        XCTAssertEqual(deviceRecord?.mergedDeviceIDs, ["2C3FA21E-AAAA-BBBB-CCCC-DDDDDDDDDDDD"])
        XCTAssertEqual(deviceRecord?.legacyGapCount, 31)
        XCTAssertEqual(deviceRecord?.legacyGapSamples, 500)
        XCTAssertEqual(snapshot.diagnostics.map(\.code).filter { $0 == "watchSyncMergedHistory" }.count, 1)
        let mergedDiagnostic = snapshot.diagnostics.first { $0.code == "watchSyncMergedHistory" }
        XCTAssertEqual(mergedDiagnostic?.severity, "info")
        XCTAssertTrue(mergedDiagnostic?.message.contains("历史缺口 31") == true)
        XCTAssertEqual(ExportBoundaryStatus.resolve(
            collectionComplete: true,
            watchSync: snapshot,
            payloadReasons: []
        ).status, .completeForSelectedScope)
    }

    func testBoundaryStatusNamesSamplePayloadIncompleteSeparately() {
        // 4B72F0D2 的 partial 来自 29 条样本载荷不完整，与类型检查点无关；文案要分开。
        let resolution = ExportBoundaryStatus.resolve(
            collectionComplete: true,
            watchSync: .empty,
            payloadReasons: [],
            samplePayloadIncompleteCount: 29
        )
        XCTAssertEqual(resolution.status, .partial)
        XCTAssertEqual(resolution.reasons.count, 1)
        XCTAssertTrue(resolution.reasons[0].contains("29 条记录"))
        XCTAssertFalse(resolution.reasons[0].contains("已启用类型"))

        // 两者同时存在时两条原因都要给，先类型后样本。
        let both = ExportBoundaryStatus.resolve(
            collectionComplete: false,
            watchSync: .empty,
            payloadReasons: [],
            samplePayloadIncompleteCount: 2
        )
        XCTAssertEqual(both.status, .partial)
        XCTAssertEqual(both.reasons.count, 2)
        XCTAssertTrue(both.reasons[0].contains("已启用类型"))
        XCTAssertTrue(both.reasons[1].contains("2 条记录"))
    }

    func testSnapshotRoundTripsThroughJSON() throws {
        let snapshot = ExportWatchSyncSnapshot.make(
            inboxSummaries: [inbox(sequence: 1, samples: 2, bytes: 3)],
            records: [record()],
            states: [state(pending: 1)]
        )
        let data = try ExportJSON.encoder.encode(snapshot)
        let decoded = try ExportJSON.decoder.decode(ExportWatchSyncSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
    }
}
