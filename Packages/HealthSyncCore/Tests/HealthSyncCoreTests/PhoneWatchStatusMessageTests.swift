import Foundation
import XCTest
@testable import HealthSyncCore

final class PhoneWatchStatusMessageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func snapshot(
        status: DeviationStatus = .mildDeviation,
        band: BaselineBand? = .mildHigher
    ) -> WatchComplicationSnapshot {
        WatchComplicationSnapshot(
            capturedAt: now,
            status: status,
            band: band,
            abstentionReason: band == nil ? .noFreshHeartRate : nil,
            latestHeartRateSampledAt: now.addingTimeInterval(-60)
        )
    }

    func testValidMessageRoundTripsAllThreeTierDirectionsAndRevisionWithoutHealthValues() throws {
        let cases: [(DeviationStatus, BaselineBand, WatchComplicationContent)] = [
            (.similar, .similar, WatchComplicationContent(state: .similar, direction: .within)),
            (.mildDeviation, .mildLower, WatchComplicationContent(state: .mildDeviation, direction: .lower)),
            (.obviousDeviation, .obviousHigher, WatchComplicationContent(state: .obviousDeviation, direction: .higher))
        ]
        for (offset, item) in cases.enumerated() {
            let message = PhoneWatchStatusMessage(revision: Int64(offset + 1), snapshot: snapshot(status: item.0, band: item.1))
            XCTAssertTrue(message.isValid)
            let envelope = try HealthSyncWire.phoneStatusUserInfo(for: message)
            XCTAssertEqual(envelope[HealthSyncWire.typeKey] as? String, HealthSyncWire.phoneStatusType)
            XCTAssertEqual(envelope[HealthSyncWire.contractVersionKey] as? Int, HealthSyncContract.version)
            XCTAssertEqual(HealthSyncWire.decodePhoneStatus(from: envelope), message)
            XCTAssertEqual(WatchComplicationResolver.content(snapshot: message.snapshot, now: now), item.2)
        }
        let data = try HealthSyncJSON.encode(PhoneWatchStatusMessage(revision: 1, snapshot: snapshot()))
        let json = String(decoding: data, as: UTF8.self).lowercased()
        for forbidden in ["value", "sampleid", "quantity", "pending", "todo", "待评"] {
            XCTAssertFalse(json.contains(forbidden), "unexpected field \(forbidden)")
        }
    }

    func testAbsentBaselineAndExpiredSnapshotsRemainDistinctOverTheWire() throws {
        let notSynced = WatchComplicationSnapshot(capturedAt: now, status: .abstained, band: nil, abstentionReason: nil, latestHeartRateSampledAt: nil)
        let missingBaseline = snapshot(status: .abstained, band: nil)
        let expired = WatchComplicationSnapshot(
            capturedAt: now,
            status: .similar,
            band: .similar,
            latestHeartRateSampledAt: now.addingTimeInterval(-14_401)
        )
        for (revision, snapshot, state) in [
            (Int64(1), notSynced, WatchComplicationState.noValue),
            (Int64(2), missingBaseline, .noValue),
            (Int64(3), expired, .dataExpired)
        ] {
            let message = PhoneWatchStatusMessage(revision: revision, snapshot: snapshot)
            let envelope = try HealthSyncWire.phoneStatusUserInfo(for: message)
            XCTAssertEqual(HealthSyncWire.decodePhoneStatus(from: envelope)?.snapshot, snapshot)
            XCTAssertEqual(WatchComplicationResolver.content(snapshot: snapshot, now: now).state, state)
        }
        let nilSnapshot = WatchComplicationResolver.content(snapshot: nil, now: now)
        XCTAssertEqual(nilSnapshot.state, .notSynced)
        let insufficient = WatchComplicationSnapshot(capturedAt: now, status: .abstained, band: nil, abstentionReason: .insufficientHeartRateBaseline, latestHeartRateSampledAt: nil)
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: insufficient, now: now).state, .baselineInsufficient)
    }

    func testInvalidSchemaAndRevisionAreRejected() throws {
        XCTAssertFalse(PhoneWatchStatusMessage(revision: 1, snapshot: snapshot(), schemaVersion: 2).isValid)
        XCTAssertFalse(PhoneWatchStatusMessage(revision: 0, snapshot: snapshot()).isValid)
        XCTAssertFalse(PhoneWatchStatusMessage(revision: -1, snapshot: snapshot()).isValid)
        let invalid = PhoneWatchStatusMessage(revision: 1, snapshot: snapshot(), schemaVersion: 2)
        let envelope = try HealthSyncWire.phoneStatusUserInfo(for: invalid)
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: envelope))
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: [:
        ]))
    }

    func testWrongEnvelopeTypeContractOrMalformedPayloadIsRejected() throws {
        let message = PhoneWatchStatusMessage(revision: 3, snapshot: snapshot())
        var envelope = try HealthSyncWire.phoneStatusUserInfo(for: message)
        envelope[HealthSyncWire.typeKey] = HealthSyncWire.ackType
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: envelope))
        envelope = try HealthSyncWire.phoneStatusUserInfo(for: message)
        envelope[HealthSyncWire.contractVersionKey] = HealthSyncContract.version + 1
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: envelope))
        envelope = try HealthSyncWire.phoneStatusUserInfo(for: message)
        envelope[HealthSyncWire.payloadKey] = "{not-json"
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: envelope))
        let stateEnvelope = try HealthSyncWire.stateContext(for: WatchSyncState(deviceID: UUID().uuidString, watchOSVersion: "26.0", appVersion: "0.1.0"))
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: stateEnvelope))
    }
}
