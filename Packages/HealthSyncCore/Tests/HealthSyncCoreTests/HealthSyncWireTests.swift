import Foundation
import XCTest
@testable import HealthSyncCore

final class HealthSyncWireTests: XCTestCase {
    private let deviceID = "11111111-2222-3333-4444-555555555555"
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let end = Date(timeIntervalSince1970: 1_700_000_600)

    private func batch() throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: 1,
            createdAt: end,
            rangeStart: start,
            rangeEnd: end,
            samples: []
        )
    }

    func testBatchMetadataKeepsBatchIDAndDevice() throws {
        let metadata = HealthSyncWire.batchMetadata(for: try batch())
        XCTAssertEqual(metadata[HealthSyncWire.typeKey] as? String, HealthSyncWire.batchType)
        XCTAssertEqual(metadata[HealthSyncWire.deviceIDKey] as? String, deviceID)
        XCTAssertEqual(metadata[HealthSyncWire.contractVersionKey] as? Int, HealthSyncContract.version)
        XCTAssertNotNil(metadata[HealthSyncWire.batchIDKey] as? String)
    }

    func testStateEnvelopeRoundTrip() throws {
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            authorization: ["HKQuantityTypeIdentifierHeartRate": .requested],
            pendingBatchCount: 2,
            pendingSampleCount: 40,
            pendingBytes: 4096
        )
        let envelope = try HealthSyncWire.stateContext(for: state)
        XCTAssertEqual(envelope[HealthSyncWire.typeKey] as? String, HealthSyncWire.stateType)
        XCTAssertTrue(envelope[HealthSyncWire.payloadKey] is String)
        XCTAssertEqual(HealthSyncWire.decodeState(from: envelope), state)
    }

    func testAckEnvelopeRoundTrip() throws {
        let ack = SyncAck(
            deviceID: deviceID,
            serverTime: end,
            ackedBatchIDs: [HealthSyncContract.batchIDPrefix + String(repeating: "a", count: 64)]
        )
        let envelope = try HealthSyncWire.ackUserInfo(for: ack)
        XCTAssertEqual(HealthSyncWire.decodeAck(from: envelope), ack)
    }

    func testWrongTypeOrVersionIsRejected() throws {
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0"
        )
        var envelope = try HealthSyncWire.stateContext(for: state)
        XCTAssertNil(HealthSyncWire.decodeAck(from: envelope))

        envelope[HealthSyncWire.typeKey] = HealthSyncWire.ackType
        XCTAssertNil(HealthSyncWire.decodeAck(from: envelope))

        envelope[HealthSyncWire.typeKey] = HealthSyncWire.stateType
        envelope[HealthSyncWire.contractVersionKey] = HealthSyncContract.version + 1
        XCTAssertNil(HealthSyncWire.decodeState(from: envelope))
    }

    func testMalformedPayloadIsRejected() {
        let envelope: [String: Any] = [
            HealthSyncWire.typeKey: HealthSyncWire.stateType,
            HealthSyncWire.contractVersionKey: HealthSyncContract.version,
            HealthSyncWire.payloadKey: "{not-json"
        ]
        XCTAssertNil(HealthSyncWire.decodeState(from: envelope))
        XCTAssertNil(HealthSyncWire.payloadData(from: [:], expectedType: HealthSyncWire.stateType))
    }
}
