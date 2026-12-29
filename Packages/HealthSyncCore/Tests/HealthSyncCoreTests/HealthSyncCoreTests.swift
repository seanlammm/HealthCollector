import Foundation
import XCTest
@testable import HealthSyncCore

final class HealthSyncCoreTests: XCTestCase {
    private let deviceID = "11111111-2222-3333-4444-555555555555"
    private let sampleID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
    private let secondSampleID = "11111111-AAAA-BBBB-CCCC-222222222222"
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let end = Date(timeIntervalSince1970: 1_700_000_600)
    private let createdAt = Date(timeIntervalSince1970: 1_700_000_700)

    private func sample(
        id: String? = nil,
        rawValue: Double = 72,
        metadataJSON: String? = nil
    ) -> WatchSampleDTO {
        WatchSampleDTO(
            id: id ?? sampleID,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            valueKind: "quantity",
            startDate: start,
            endDate: end,
            observedAt: end,
            rawValue: rawValue,
            rawUnit: "count/min",
            metadataJSON: metadataJSON,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            deviceName: "Apple Watch",
            deviceModel: "Watch",
            payloadStatus: "complete"
        )
    }

    private func makeBatch(
        samples: [WatchSampleDTO]? = nil,
        deletions: [WatchDeletionDTO] = [],
        gaps: [WatchGapDTO] = [],
        sequence: Int = 1,
        createdAt: Date? = nil
    ) throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            deviceModel: "Watch7,1",
            deviceLocalizedName: "Apple Watch",
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: createdAt ?? self.createdAt,
            rangeStart: start,
            rangeEnd: end,
            samples: samples ?? [sample()],
            deletions: deletions,
            gaps: gaps
        )
    }

    func testBatchRoundTripAndContentAddressedID() throws {
        let deletion = WatchDeletionDTO(
            id: "99999999-8888-7777-6666-555555555555",
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            deletedAt: end
        )
        let gap = WatchGapDTO(
            rangeStart: start,
            rangeEnd: end,
            sampleCount: 12,
            droppedBatchCount: 2,
            reason: "queueOverflow"
        )
        let batch = try makeBatch(deletions: [deletion], gaps: [gap])
        XCTAssertTrue(batch.batchID.hasPrefix("sha256:"))
        XCTAssertEqual(batch.batchID.count, "sha256:".count + 64)

        let data = try HealthSyncCodec.encodeBatch(batch)
        let decoded = try HealthSyncCodec.decodeBatch(from: data)
        XCTAssertEqual(decoded, batch)
        XCTAssertEqual(decoded.batchID, batch.batchID)
        XCTAssertEqual(decoded.deletions, [deletion])
        XCTAssertEqual(decoded.gaps, [gap])

        let again = try HealthSyncJSON.encode(batch)
        XCTAssertEqual(again, data)
        let third = try makeBatch(deletions: [deletion], gaps: [gap])
        XCTAssertEqual(third.batchID, batch.batchID)
    }

    func testDateStringIsStableAcrossEncodeDecode() {
        let values: [TimeInterval] = [
            1_700_000_000.123456,
            1_700_000_000.456789,
            1_700_000_000.4559999,
            1_700_000_000.0005,
            1_700_000_000.9994,
        ]
        for value in values {
            let string = HealthSyncDate.string(from: Date(timeIntervalSince1970: value))
            guard let decoded = HealthSyncDate.date(from: string) else {
                XCTFail("无法解析日期字符串：\(string)")
                continue
            }
            XCTAssertEqual(HealthSyncDate.string(from: decoded), string, "日期编码不幂等：\(value)")
        }
    }

    func testBatchIDStaysStableWhenDatesCarrySubMillisecondPrecision() throws {
        // 真机上 Date.now 带亚毫秒精度，而契约日期只编码到毫秒。
        // 内容寻址必须先归一化，否则落盘再解码会被误判为 batchIDMismatch。
        let preciseStart = Date(timeIntervalSince1970: 1_700_000_000.123456)
        let preciseEnd = preciseStart.addingTimeInterval(5.000789)
        let preciseSample = WatchSampleDTO(
            id: sampleID,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            valueKind: "quantity",
            startDate: preciseStart,
            endDate: preciseEnd,
            observedAt: Date(timeIntervalSince1970: 1_700_000_321.987654),
            rawValue: 72,
            rawUnit: "count/min",
            payloadStatus: "complete"
        )
        let batch = try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: 1,
            createdAt: Date(timeIntervalSince1970: 1_700_000_700.456789),
            rangeStart: preciseStart,
            rangeEnd: preciseEnd,
            samples: [preciseSample]
        )

        let data = try HealthSyncCodec.encodeBatch(batch)
        let decoded = try HealthSyncCodec.decodeBatch(from: data)
        XCTAssertEqual(decoded.batchID, batch.batchID)
        XCTAssertEqual(try decoded.computedBatchID(), batch.batchID)
        XCTAssertEqual(try HealthSyncCodec.decodeBatch(from: data).batchID, batch.batchID)
    }

    func testChangingSampleContentChangesBatchID() throws {
        let first = try makeBatch(samples: [sample(rawValue: 72)])
        let second = try makeBatch(samples: [sample(rawValue: 73)])
        XCTAssertNotEqual(first.batchID, second.batchID)
    }

    func testUnknownFieldsAreIgnored() throws {
        let batch = try makeBatch()
        let data = try HealthSyncCodec.encodeBatch(batch)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["futureField"] = ["nested": 42]
        let extended = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let decoded = try HealthSyncCodec.decodeBatch(from: extended)
        XCTAssertEqual(decoded.batchID, batch.batchID)
    }

    func testUnsupportedContractVersionRejected() throws {
        var batch = try makeBatch()
        batch.contractVersion = 2
        XCTAssertThrowsError(try batch.validate()) { error in
            XCTAssertEqual(error as? HealthSyncValidationError, .unsupportedContractVersion(2))
        }
    }

    func testTooManySamplesRejected() throws {
        let samples = (0..<(HealthSyncContract.maxSamplesPerBatch + 1)).map { index in
            sample(id: UUID().uuidString, rawValue: Double(index))
        }
        XCTAssertThrowsError(try makeBatch(samples: samples)) { error in
            XCTAssertEqual(
                error as? HealthSyncValidationError,
                .tooManySamples(HealthSyncContract.maxSamplesPerBatch + 1)
            )
        }
    }

    func testPayloadTooLargeRejected() throws {
        let bigMetadata = String(repeating: "x", count: 200_000)
        let samples = (0..<20).map { index in
            sample(id: UUID().uuidString, rawValue: Double(index), metadataJSON: bigMetadata)
        }
        XCTAssertThrowsError(try makeBatch(samples: samples)) { error in
            guard case .payloadTooLarge(let bytes) = error as? HealthSyncValidationError else {
                return XCTFail("期望 payloadTooLarge，实际为 \(error)")
            }
            XCTAssertGreaterThan(bytes, HealthSyncContract.maxBatchBytes)
        }
    }

    func testDuplicateSampleIDsRejected() throws {
        let samples = [sample(), sample()]
        XCTAssertThrowsError(try makeBatch(samples: samples)) { error in
            XCTAssertEqual(error as? HealthSyncValidationError, .duplicateSampleID(self.sampleID))
        }
    }

    func testTamperedBatchIDRejected() throws {
        let batch = try makeBatch()
        let data = try HealthSyncCodec.encodeBatch(batch)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["batchID"] = "sha256:" + String(repeating: "0", count: 64)
        let tampered = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertThrowsError(try HealthSyncCodec.decodeBatch(from: tampered)) { error in
            guard case .batchIDMismatch = error as? HealthSyncValidationError else {
                return XCTFail("期望 batchIDMismatch，实际为 \(error)")
            }
        }
    }

    func testStateAndAckRoundTrip() throws {
        let state = WatchSyncState(
            deviceID: deviceID,
            deviceModel: "Watch7,1",
            deviceLocalizedName: "Apple Watch",
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            authorization: [
                "HKQuantityTypeIdentifierHeartRate": .granted,
                "HKQuantityTypeIdentifierOxygenSaturation": .denied,
                "HKWorkoutTypeIdentifier": .notDetermined,
                "HKQuantityTypeIdentifierBloodGlucose": .unsupported,
                "HKQuantityTypeIdentifierRespiratoryRate": .requested,
            ],
            pendingBatchCount: 3,
            pendingSampleCount: 900,
            pendingBytes: 1_234_567,
            lastCollectionAt: end,
            lastFlushAttemptAt: start,
            lastBatchByType: [
                "HKQuantityTypeIdentifierHeartRate": WatchLastBatch(batchID: "sha256:abc", rangeEnd: end)
            ],
            gapCount: 1,
            rejectedBatchCount: 2,
            lastErrorCode: "queueOverflow"
        )
        let stateData = try HealthSyncCodec.encodeState(state)
        XCTAssertEqual(try HealthSyncCodec.decodeState(from: stateData), state)

        let ack = SyncAck(
            deviceID: deviceID,
            serverTime: end,
            ackedBatchIDs: ["sha256:" + String(repeating: "a", count: 64)],
            rejected: [
                SyncRejectedBatch(
                    batchID: "sha256:" + String(repeating: "b", count: 64),
                    reason: .mappingFailed
                )
            ]
        )
        let ackData = try HealthSyncCodec.encodeAck(ack)
        XCTAssertEqual(try HealthSyncCodec.decodeAck(from: ackData), ack)
    }

    func testAckWithBadBatchIDRejected() throws {
        let ack = SyncAck(deviceID: deviceID, ackedBatchIDs: ["not-a-batch-id"])
        XCTAssertThrowsError(try ack.validate()) { error in
            XCTAssertEqual(error as? HealthSyncValidationError, .invalidBatchID("not-a-batch-id"))
        }
    }

    func testStateRoundTripKeepsPendingBatchIDs() throws {
        let ids = [
            "sha256:" + String(repeating: "a", count: 64),
            "sha256:" + String(repeating: "b", count: 64),
        ]
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: ids.count,
            pendingBatchIDs: ids,
            lastCollectionAt: end
        )
        let data = try HealthSyncCodec.encodeState(state)
        XCTAssertEqual(try HealthSyncCodec.decodeState(from: data).pendingBatchIDs, ids)
    }

    func testLegacyStateWithoutPendingBatchIDsDecodesAsNil() throws {
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 1,
            pendingBatchIDs: ["sha256:" + String(repeating: "c", count: 64)]
        )
        let data = try HealthSyncCodec.encodeState(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "pendingBatchIDs")
        let legacy = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertNil(try HealthSyncCodec.decodeState(from: legacy).pendingBatchIDs)
    }

    func testStateRejectsDuplicatePendingBatchIDs() throws {
        let id = "sha256:" + String(repeating: "d", count: 64)
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchIDs: [id, id]
        )
        XCTAssertThrowsError(try HealthSyncCodec.encodeState(state)) { error in
            XCTAssertEqual(error as? HealthSyncValidationError, .invalidPendingBatchIDs)
        }
    }

    func testStateRejectsTooManyPendingBatchIDs() throws {
        let ids = (0..<65).map { "sha256:" + String(format: "%064d", $0) }
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchIDs: ids
        )
        XCTAssertThrowsError(try HealthSyncCodec.encodeState(state)) { error in
            XCTAssertEqual(error as? HealthSyncValidationError, .invalidPendingBatchIDs)
        }
    }

    func testEmptyBatchIsAllowedWhenRangeValid() throws {
        let batch = try makeBatch(samples: [])
        XCTAssertTrue(batch.samples.isEmpty)
        XCTAssertEqual(batch.batchID, try batch.computedBatchID())
    }
}
