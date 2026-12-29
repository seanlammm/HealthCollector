import Foundation
import XCTest
@testable import HealthSyncCore

final class WatchComplicationFileStoreTests: XCTestCase {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchComplicationFileStoreTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(WatchComplicationFileStore.fileName)
    }

    func testSnapshotFileRoundTripUsesAppGroupRelativeFilename() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("container-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let url = WatchComplicationFileStore.snapshotURL(containerURL: container)
        XCTAssertEqual(url.lastPathComponent, "watch-complication.json")
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, container.standardizedFileURL)

        let sampledAt = Date(timeIntervalSince1970: 1_900_000_000)
        let snapshot = WatchComplicationSnapshot(
            capturedAt: sampledAt,
            status: .obviousDeviation,
            band: .obviousHigher,
            abstentionReason: nil,
            latestHeartRateSampledAt: sampledAt
        )
        try WatchComplicationFileStore.save(snapshot, to: url, sourceRevision: 7)
        XCTAssertEqual(WatchComplicationFileStore.loadSnapshot(from: url), snapshot)
        let document = try XCTUnwrap(WatchComplicationFileStore.loadDocument(at: url))
        XCTAssertEqual(document.schemaVersion, 2)
        XCTAssertEqual(document.sourceRevision, 7)
    }

    func testMissingCorruptUnsupportedAndNilAreClosed() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))
        XCTAssertNil(WatchComplicationFileStore.loadDocument(at: url))

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))

        let future = WatchComplicationFileStore.Document(
            snapshot: WatchComplicationSnapshot(capturedAt: .distantPast, status: .abstained, band: nil, abstentionReason: .insufficientHeartRateBaseline, latestHeartRateSampledAt: nil),
            schemaVersion: 3
        )
        try HealthSyncJSON.encode(future).write(to: url)
        XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))
        // 旧版本地 fallback 不迁移：schema1 不被手机权威快照读取。
        let legacy = WatchComplicationFileStore.Document(snapshot: future.snapshot, schemaVersion: 1)
        try HealthSyncJSON.encode(legacy).write(to: url)
        XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))
        for invalidRevision in [0, -1] {
            let invalid = WatchComplicationFileStore.Document(snapshot: future.snapshot, schemaVersion: 2, sourceRevision: Int64(invalidRevision))
            try HealthSyncJSON.encode(invalid).write(to: url)
            XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))
        }
        // v2 快照必须证明来自正的手机 revision；无来源字段不能重新当权威结果。
        try WatchComplicationFileStore.save(future.snapshot, to: url)
        XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))

        try WatchComplicationFileStore.save(nil, to: url)
        XCTAssertNil(WatchComplicationFileStore.loadSnapshot(from: url))
        XCTAssertEqual(WatchComplicationFileStore.loadDocument(at: url)?.snapshot, nil)
    }
}
