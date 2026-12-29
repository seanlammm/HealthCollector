import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchDashboardStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func makeDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchDashboardStoreTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(
        directory: URL,
        reloadWidgets: @escaping () -> Void = {}
    ) -> WatchDashboardStore {
        WatchDashboardStore(
            stateFileURL: directory.appendingPathComponent("dashboard.json"),
            complicationFileURL: directory.appendingPathComponent("watch-complication.json"),
            now: { [now] in now },
            reloadWidgets: reloadWidgets
        )
    }

    private func makePage(
        samples: [WatchSampleDTO] = [],
        deletions: [WatchDeletionDTO] = []
    ) -> WatchCollectionPage {
        WatchCollectionPage(
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            samples: samples,
            deletions: deletions,
            rangeStart: now.addingTimeInterval(-86_400),
            rangeEnd: now,
            anchorBase64: nil
        )
    }

    private func sample(
        id: String,
        metric: BaselineMetric = .heartRate,
        start: Date,
        end: Date? = nil,
        observedAt: Date? = nil,
        value: Double?,
        unit: String? = nil,
        payloadStatus: String = "complete"
    ) -> WatchSampleDTO {
        let typeIdentifier = metric.typeIdentifier ?? "HKQuantityTypeIdentifierHeartRate"
        return WatchSampleDTO(
            id: id,
            typeIdentifier: typeIdentifier,
            family: "quantity",
            valueKind: "quantity",
            startDate: start,
            endDate: end ?? start,
            observedAt: observedAt ?? now,
            rawValue: value,
            rawUnit: unit ?? metric.canonicalUnit,
            payloadStatus: payloadStatus
        )
    }

    private func deletion(_ id: String, metric: BaselineMetric = .heartRate) -> WatchDeletionDTO {
        WatchDeletionDTO(id: id, typeIdentifier: metric.typeIdentifier ?? "HKQuantityTypeIdentifierHeartRate")
    }

    func testIngestMapsCompleteCandidatesAndWritesAbstentionSnapshot() {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        XCTAssertEqual(store.complicationContent(at: now), .notSynced)

        let samples = [
            sample(id: "hr", metric: .heartRate, start: now.addingTimeInterval(-120), value: 70),
            sample(id: "sdnn", metric: .hrvSDNN, start: now.addingTimeInterval(-300), value: 45, unit: "ms"),
            sample(id: "rr", metric: .respiratoryRate, start: now.addingTimeInterval(-60), value: 15),
            sample(id: "spo2", metric: .oxygenSaturation, start: now.addingTimeInterval(-45), value: 98, unit: "%"),
            sample(id: "bad-nil", metric: .heartRate, start: now.addingTimeInterval(-30), value: nil),
            sample(id: "bad-nan", metric: .heartRate, start: now.addingTimeInterval(-30), value: .nan),
            sample(id: "bad-unit", metric: .heartRate, start: now.addingTimeInterval(-30), value: 70, unit: "count/sec"),
            sample(id: "bad-partial", metric: .heartRate, start: now.addingTimeInterval(-30), value: 70, payloadStatus: "partial"),
            sample(id: "bad-range", metric: .heartRate, start: now.addingTimeInterval(-100), end: now.addingTimeInterval(-120), value: 70),
            sample(id: "bad-future-end", metric: .heartRate, start: now.addingTimeInterval(-30), end: now.addingTimeInterval(30), value: 70),
            sample(id: "bad-future-start", metric: .heartRate, start: now.addingTimeInterval(30), value: 70),
            sample(id: "bad-future-arrival", metric: .heartRate, start: now.addingTimeInterval(-30), observedAt: now.addingTimeInterval(1), value: 70)
        ]
        let unknown = WatchSampleDTO(
            id: "unknown",
            typeIdentifier: "HKQuantityTypeIdentifierStepCount",
            family: "quantity",
            valueKind: "quantity",
            startDate: now.addingTimeInterval(-30),
            endDate: now.addingTimeInterval(-30),
            observedAt: now,
            rawValue: 100,
            rawUnit: "count"
        )

        XCTAssertTrue(store.ingest(makePage(samples: samples + [unknown])))
        XCTAssertEqual(store.latestReadings.map(\.metric), [.heartRate, .hrvSDNN, .respiratoryRate, .oxygenSaturation])
        XCTAssertEqual(store.reading(for: .heartRate)?.value, 70)
        XCTAssertEqual(store.reading(for: .heartRate)?.unit, "count/min")
        XCTAssertEqual(store.reading(for: .hrvSDNN)?.value, 45)
        XCTAssertEqual(store.reading(for: .hrvSDNN)?.unit, "ms")
        XCTAssertEqual(store.latestHeartRate?.sampleID, "hr")
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(store.state.updatedAt, now)
        // 011f-1：本机采集与基线样本不能伪造手机权威结论。
        XCTAssertNil(store.complicationSnapshot)
        XCTAssertNil(store.statusRevision)
        XCTAssertEqual(store.complicationContent(at: now), .notSynced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("watch-complication.json").path))
    }

    func testDedupeAndDeletionRestoreThePreviousRemainingHeartRate() {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        let old = sample(id: "hr-a", start: now.addingTimeInterval(-300), value: 70)
        let new = sample(id: "hr-b", start: now.addingTimeInterval(-60), value: 82)

        XCTAssertTrue(store.ingest(makePage(samples: [old, new])))
        XCTAssertEqual(store.latestHeartRate?.sampleID, "hr-b")
        XCTAssertEqual(store.heartRatePoints.map(\.sampleID), ["hr-a", "hr-b"])
        let countAfterFirst = reloadCount

        XCTAssertFalse(store.ingest(makePage(samples: [old, new])))
        XCTAssertEqual(reloadCount, countAfterFirst)
        XCTAssertEqual(store.latestHeartRate?.sampleID, "hr-b")

        XCTAssertTrue(store.ingest(makePage(deletions: [deletion("hr-b")])))
        XCTAssertEqual(store.latestHeartRate?.sampleID, "hr-a")
        XCTAssertEqual(store.latestHeartRate?.value, 70)
        XCTAssertEqual(store.heartRatePoints.map(\.sampleID), ["hr-a"])
        XCTAssertNil(store.complicationSnapshot)

        XCTAssertTrue(store.ingest(makePage(deletions: [deletion("hr-a")])))
        XCTAssertNil(store.latestHeartRate)
        XCTAssertTrue(store.heartRatePoints.isEmpty)
        XCTAssertEqual(store.complicationContent(at: now), .notSynced)
        XCTAssertNil(store.lastError)
    }

    func testHeartRateHistoryPrunesThreeHoursCapsAt120AndSurvivesReopen() {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        var samples = [sample(id: "hr-old", start: now.addingTimeInterval(-3 * 3_600 - 1), value: 60)]
        for index in 0..<125 {
            let start = now.addingTimeInterval(Double(index - 125) * 60)
            samples.append(sample(id: String(format: "hr-%03d", index), start: start, value: Double(60 + index % 30)))
        }

        XCTAssertTrue(store.ingest(makePage(samples: samples)))
        XCTAssertEqual(store.heartRatePoints.count, WatchDashboardStore.heartRateHistoryLimit)
        XCTAssertEqual(store.heartRatePoints.first?.sampleID, "hr-005")
        XCTAssertEqual(store.heartRatePoints.last?.sampleID, "hr-124")
        XCTAssertFalse(store.heartRatePoints.contains { $0.sampleID == "hr-old" })
        XCTAssertEqual(store.latestHeartRate?.sampleID, "hr-124")
        XCTAssertGreaterThanOrEqual(reloadCount, 1)

        let reopened = makeStore(directory: directory)
        XCTAssertEqual(reopened.heartRatePoints.count, 120)
        XCTAssertEqual(reopened.latestHeartRate?.sampleID, "hr-124")
        XCTAssertEqual(reopened.state.updatedAt, now)
        XCTAssertNil(reopened.lastError)

        let boundaryDirectory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: boundaryDirectory) }
        let boundaryStore = makeStore(directory: boundaryDirectory)
        let boundarySample = sample(id: "boundary", start: now.addingTimeInterval(-3 * 3_600), value: 66)
        XCTAssertTrue(boundaryStore.ingest(makePage(samples: [boundarySample])))
        XCTAssertEqual(boundaryStore.heartRatePoints.map(\.sampleID), ["boundary"])
    }

    func testPersistsAcrossReopenAndReloadsWidgetsOnlyWhenStateChanges() {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        XCTAssertEqual(reloadCount, 0)
        let sdnn = sample(id: "sdnn-1", metric: .hrvSDNN, start: now.addingTimeInterval(-30), value: 42, unit: "ms")

        XCTAssertTrue(store.ingest(makePage(samples: [sdnn])))
        XCTAssertEqual(reloadCount, 1)
        XCTAssertNil(store.latestHeartRate)
        XCTAssertEqual(store.complicationContent(at: now), .notSynced)
        XCTAssertNil(store.complicationSnapshot)

        var reopenedReloadCount = 0
        let reopened = makeStore(directory: directory) { reopenedReloadCount += 1 }
        XCTAssertEqual(reopenedReloadCount, 0)
        XCTAssertEqual(reopened.reading(for: .hrvSDNN)?.value, 42)
        XCTAssertFalse(reopened.ingest(makePage(samples: [sdnn])))
        XCTAssertEqual(reopenedReloadCount, 0)
        XCTAssertNil(reopened.lastError)
    }

    func testSelfRatingDoesNotTouchTheComplicationSnapshotOrReloadWidgets() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        let heartRate = sample(id: "hr", start: now.addingTimeInterval(-60), value: 68)
        XCTAssertTrue(store.ingest(makePage(samples: [heartRate])))
        let authority = WatchComplicationSnapshot(
            capturedAt: now,
            status: .obviousDeviation,
            band: .obviousHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-60)
        )
        XCTAssertTrue(store.receivePhoneWatchStatus(PhoneWatchStatusMessage(revision: 1, snapshot: authority)))
        let snapshotBefore = store.complicationSnapshot
        let reloadsBefore = reloadCount
        let fileURL = directory.appendingPathComponent("watch-complication.json")
        let bytesBefore = try Data(contentsOf: fileURL)

        let ratingStore = WatchSubjectiveRatingStore(fileURL: directory.appendingPathComponent("ratings.json"))
        XCTAssertNotNil(ratingStore.create(at: now, psychologicalStress: .high, sourceDeviceID: "watch-test"))
        XCTAssertEqual(ratingStore.records.count, 1)
        XCTAssertEqual(store.complicationSnapshot, snapshotBefore)
        XCTAssertEqual(store.statusRevision, 1)
        XCTAssertEqual(reloadCount, reloadsBefore)
        XCTAssertEqual(try Data(contentsOf: fileURL), bytesBefore)
        let text = String(data: bytesBefore, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("pending"))
        XCTAssertFalse(text.contains("待评"))
        XCTAssertFalse(text.contains("待办"))
        XCTAssertFalse(store.complicationContent(at: now).displayText.contains("待评"))
    }

    func testCorruptAndUnsupportedStateFilesFailClosedThenAcceptFreshSamples() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("dashboard.json")
        try Data("{not-json".utf8).write(to: stateURL)
        let store = makeStore(directory: directory)
        XCTAssertTrue(store.latestReadings.isEmpty)
        XCTAssertTrue(store.lastError?.contains("读取今日概览失败") == true)
        let heartRate = sample(id: "hr", start: now.addingTimeInterval(-60), value: 66)
        XCTAssertTrue(store.ingest(makePage(samples: [heartRate])))
        XCTAssertEqual(store.latestHeartRate?.value, 66)

        let unsupportedURL = directory.appendingPathComponent("dashboard-v99.json")
        let unsupportedData = try HealthSyncJSON.encode(WatchDashboardState(schemaVersion: 99))
        try unsupportedData.write(to: unsupportedURL)
        let unsupported = WatchDashboardStore(
            stateFileURL: unsupportedURL,
            complicationFileURL: directory.appendingPathComponent("watch-complication-v99.json"),
            now: { [now] in now },
            reloadWidgets: {}
        )
        XCTAssertTrue(unsupported.latestReadings.isEmpty)
        XCTAssertTrue(unsupported.lastError?.contains("版本不受支持") == true)
    }

    func testIngestNeverCreatesOrOverwritesPhoneAuthority() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        let message = PhoneWatchStatusMessage(revision: 5, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .mildDeviation,
            band: .mildHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-60)
        ))
        XCTAssertTrue(store.receivePhoneWatchStatus(message))
        XCTAssertEqual(reloadCount, 1)
        let fileURL = directory.appendingPathComponent("watch-complication.json")
        let bytesBefore = try Data(contentsOf: fileURL)
        let heartRate = sample(id: "local-hr", start: now.addingTimeInterval(-30), value: 66)
        XCTAssertTrue(store.ingest(makePage(samples: [heartRate])))
        XCTAssertEqual(store.latestHeartRate?.value, 66)
        XCTAssertEqual(store.complicationSnapshot, message.snapshot)
        XCTAssertEqual(store.statusRevision, 5)
        XCTAssertEqual(store.complicationContent(at: now), WatchComplicationContent(state: .mildDeviation, direction: .higher))
        XCTAssertEqual(try Data(contentsOf: fileURL), bytesBefore)

        XCTAssertTrue(store.ingest(makePage(deletions: [deletion("local-hr")])))
        XCTAssertNil(store.latestHeartRate)
        XCTAssertEqual(store.complicationSnapshot, message.snapshot)
        XCTAssertEqual(store.statusRevision, 5)
        XCTAssertEqual(try Data(contentsOf: fileURL), bytesBefore)
        XCTAssertEqual(reloadCount, 3)
    }

    func testAuthorityMessagePersistsMonotonicRevisionAndRejectsStaleOrInvalid() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        let first = PhoneWatchStatusMessage(revision: 3, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .mildDeviation,
            band: .mildLower,
            latestHeartRateSampledAt: now.addingTimeInterval(-60)
        ))
        XCTAssertTrue(store.receivePhoneWatchStatus(first))
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(store.statusRevision, 3)
        XCTAssertEqual(store.complicationContent(at: now), WatchComplicationContent(state: .mildDeviation, direction: .lower))
        let fileURL = directory.appendingPathComponent("watch-complication.json")
        let document = try XCTUnwrap(WatchComplicationFileStore.loadDocument(at: fileURL))
        XCTAssertEqual(document.schemaVersion, 2)
        XCTAssertEqual(document.sourceRevision, 3)
        XCTAssertEqual(document.snapshot, first.snapshot)
        let firstBytes = try Data(contentsOf: fileURL)

        XCTAssertFalse(store.receivePhoneWatchStatus(first))
        let stale = PhoneWatchStatusMessage(revision: 2, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .obviousDeviation,
            band: .obviousHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-20)
        ))
        XCTAssertFalse(store.receivePhoneWatchStatus(stale))
        XCTAssertFalse(store.receivePhoneWatchStatus(PhoneWatchStatusMessage(revision: 100, snapshot: stale.snapshot, schemaVersion: 2)))
        XCTAssertFalse(store.receivePhoneWatchStatus(PhoneWatchStatusMessage(revision: 0, snapshot: stale.snapshot)))
        XCTAssertFalse(store.receivePhoneWatchStatus(PhoneWatchStatusMessage(revision: -1, snapshot: stale.snapshot)))
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(store.statusRevision, 3)
        XCTAssertEqual(store.complicationSnapshot, first.snapshot)
        XCTAssertEqual(try Data(contentsOf: fileURL), firstBytes)

        // 同一快照的新 revision 也必须落盘，防止随后旧包重新被接受；内容未变不重载表盘。
        let sameContentNewer = PhoneWatchStatusMessage(revision: 4, snapshot: first.snapshot)
        XCTAssertTrue(store.receivePhoneWatchStatus(sameContentNewer))
        XCTAssertEqual(reloadCount, 1)
        XCTAssertEqual(store.statusRevision, 4)
        XCTAssertEqual(try XCTUnwrap(WatchComplicationFileStore.loadDocument(at: fileURL)).sourceRevision, 4)
        XCTAssertFalse(store.receivePhoneWatchStatus(first))

        let changed = PhoneWatchStatusMessage(revision: 5, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .obviousDeviation,
            band: .obviousHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-5)
        ))
        XCTAssertTrue(store.receivePhoneWatchStatus(changed))
        XCTAssertEqual(reloadCount, 2)
        XCTAssertEqual(store.statusRevision, 5)
        XCTAssertEqual(store.complicationContent(at: now), WatchComplicationContent(state: .obviousDeviation, direction: .higher))
        XCTAssertEqual(try XCTUnwrap(WatchComplicationFileStore.loadDocument(at: fileURL)).snapshot, changed.snapshot)
    }

    func testReopenRestoresAuthorityRevisionAndKeepsInclusiveFourHourExpiry() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let latest = now.addingTimeInterval(-100)
        let message = PhoneWatchStatusMessage(revision: 8, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .mildDeviation,
            band: .mildLower,
            latestHeartRateSampledAt: latest
        ))
        var firstReloads = 0
        let store = makeStore(directory: directory) { firstReloads += 1 }
        XCTAssertTrue(store.receivePhoneWatchStatus(message))
        XCTAssertEqual(firstReloads, 1)

        var reopenReloads = 0
        let reopened = makeStore(directory: directory) { reopenReloads += 1 }
        XCTAssertEqual(reopened.complicationSnapshot, message.snapshot)
        XCTAssertEqual(reopened.statusRevision, 8)
        XCTAssertEqual(reopenReloads, 0)
        XCTAssertFalse(reopened.receivePhoneWatchStatus(message))
        XCTAssertEqual(reopened.complicationContent(at: latest.addingTimeInterval(14_400)).state, .mildDeviation)
        XCTAssertEqual(reopened.complicationContent(at: latest.addingTimeInterval(14_400.001)).state, .dataExpired)

        let newer = PhoneWatchStatusMessage(revision: 9, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .obviousDeviation,
            band: .obviousHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-10)
        ))
        XCTAssertTrue(reopened.receivePhoneWatchStatus(newer))
        XCTAssertEqual(reopened.statusRevision, 9)
        XCTAssertEqual(reopenReloads, 1)
        XCTAssertFalse(reopened.receivePhoneWatchStatus(message))
        XCTAssertEqual(reopened.complicationSnapshot, newer.snapshot)
    }

    func testPersistenceFailureDoesNotReplacePreviousAuthorityInMemory() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var reloadCount = 0
        let store = makeStore(directory: directory) { reloadCount += 1 }
        let first = PhoneWatchStatusMessage(revision: 1, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .mildDeviation,
            band: .mildHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-60)
        ))
        XCTAssertTrue(store.receivePhoneWatchStatus(first))
        let fileURL = directory.appendingPathComponent("watch-complication.json")
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
        let second = PhoneWatchStatusMessage(revision: 2, snapshot: WatchComplicationSnapshot(
            capturedAt: now,
            status: .obviousDeviation,
            band: .obviousHigher,
            latestHeartRateSampledAt: now.addingTimeInterval(-1)
        ))
        XCTAssertFalse(store.receivePhoneWatchStatus(second))
        XCTAssertNotNil(store.lastError)
        XCTAssertEqual(store.statusRevision, 1)
        XCTAssertEqual(store.complicationSnapshot, first.snapshot)
        XCTAssertEqual(reloadCount, 1)
    }

    func testMissingLegacyOrUnsourcedSnapshotStartsNotSynced() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(directory: directory)
        XCTAssertEqual(store.complicationContent(at: now), .notSynced)
        XCTAssertEqual(store.complicationContent(at: now).displayText, "尚未同步")
        XCTAssertEqual(store.complicationContent(at: now).symbolName, "iphone")
        XCTAssertNil(store.statusRevision)
        let fileURL = directory.appendingPathComponent("watch-complication.json")
        let snapshot = WatchComplicationSnapshot(
            capturedAt: now,
            status: .similar,
            band: .similar,
            latestHeartRateSampledAt: now.addingTimeInterval(-60)
        )
        for document in [
            WatchComplicationFileStore.Document(snapshot: snapshot, schemaVersion: 1, sourceRevision: 1),
            WatchComplicationFileStore.Document(snapshot: snapshot, schemaVersion: 2, sourceRevision: nil)
        ] {
            try HealthSyncJSON.encode(document).write(to: fileURL)
            let reopened = makeStore(directory: directory)
            XCTAssertNil(reopened.complicationSnapshot)
            XCTAssertNil(reopened.statusRevision)
            XCTAssertEqual(reopened.complicationContent(at: now), .notSynced)
        }
    }
}
