import XCTest
@testable import HealthSyncCore

final class CapabilityProbeModelsTests: XCTestCase {
    func testTimingSummaryUsesNearestRankAndSeparatesNegativeOffsets() {
        let summary = CapabilityProbeTimingSummary(offsetsSeconds: [5, 1, 10, 40, 300, 900, 901, -1, 0])
        XCTAssertEqual(summary.count, 9)
        XCTAssertEqual(summary.usableCount, 8)
        XCTAssertEqual(summary.negativeCount, 1)
        XCTAssertEqual(summary.p50Seconds, 10)
        XCTAssertEqual(summary.p85Seconds, 900)
        XCTAssertEqual(summary.p90Seconds, 901)
        XCTAssertEqual(summary.p99Seconds, 901)
        XCTAssertEqual(summary.minSeconds, 0)
        XCTAssertEqual(summary.maxSeconds, 901)
        XCTAssertEqual(summary.meanSeconds ?? 0, 269.625, accuracy: 0.0001)
        XCTAssertEqual(summary.within5MinutesCount, 6)
        XCTAssertEqual(summary.within15MinutesCount, 7)
        XCTAssertEqual(summary.beyond15MinutesCount, 1)
    }

    func testTimingSummaryEmptyAndAllNegative() {
        let empty = CapabilityProbeTimingSummary()
        XCTAssertEqual(empty.count, 0)
        XCTAssertNil(empty.p50Seconds)
        XCTAssertNil(empty.maxSeconds)
        XCTAssertNil(empty.meanSeconds)
        XCTAssertEqual(empty.within5MinutesCount, 0)

        let negative = CapabilityProbeTimingSummary(offsetsSeconds: [-30, -1])
        XCTAssertEqual(negative.count, 2)
        XCTAssertEqual(negative.usableCount, 0)
        XCTAssertEqual(negative.negativeCount, 2)
        XCTAssertNil(negative.p50Seconds)
        XCTAssertEqual(negative.beyond15MinutesCount, 0)
    }

    func testBucketsAreSortedByCountThenIdentifier() {
        let buckets = CapabilityProbeAggregation.buckets(["HR", "HR", "RR", "HR", "RR", "SpO2"])
        XCTAssertEqual(buckets, [
            CapabilityProbeCountBucket(id: "HR", count: 3),
            CapabilityProbeCountBucket(id: "RR", count: 2),
            CapabilityProbeCountBucket(id: "SpO2", count: 1)
        ])
        XCTAssertTrue(CapabilityProbeAggregation.buckets([]).isEmpty)
    }

    func testStateModelsRoundTripThroughHealthSyncJSON() throws {
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        let fire = Date(timeIntervalSince1970: 1_700_000_030)
        var session = CapabilityProbeSession(
            id: "session-1",
            side: "iPhone",
            startedAt: started,
            plannedHours: 8,
            startBatteryPercent: 82,
            startBatteryState: "unplugged",
            deviceModel: "iPhone14,3",
            systemVersion: "27.2.1",
            appVersion: "0.1.0"
        )
        XCTAssertEqual(session.durationSeconds(endedAt: started.addingTimeInterval(3600)), 3600)

        var record = CapabilityProbeNotificationRecord(
            id: "0110-probe-1",
            sessionID: session.id,
            trigger: .simulated,
            scheduledAt: started,
            fireAt: fire
        )
        record.addedAt = started
        record.willPresentAt = fire
        record.responseAt = fire.addingTimeInterval(2)
        record.responseDefaultAction = true
        XCTAssertTrue(record.hasDeliveryEvidence)
        session.endedAt = started.addingTimeInterval(3600)

        let payload = CapabilityProbeEnvelope(
            session: session,
            notifications: [record],
            activation: CapabilityProbeActivationPoint(
                at: started,
                reason: "appLaunch",
                applicationState: "active",
                lowPowerMode: false
            ),
            permission: CapabilityProbePermissionSnapshot(
                capturedAt: started,
                authorizationStatus: "authorized",
                alertSetting: "enabled",
                soundSetting: "enabled",
                notificationCenterSetting: "enabled",
                timeSensitiveSetting: "disabled",
                scheduledDeliverySetting: "enabled"
            ),
            battery: CapabilityProbeBatteryPoint(
                at: started,
                percent: 82,
                state: "unplugged",
                lowPowerMode: false,
                context: "start"
            )
        )
        let data = try HealthSyncJSON.encode(payload)
        let decoded = try HealthSyncJSON.decode(CapabilityProbeEnvelope.self, from: data)
        XCTAssertEqual(decoded.session, session)
        XCTAssertEqual(decoded.notifications, [record])
        XCTAssertEqual(decoded.activation, payload.activation)
        XCTAssertEqual(decoded.permission, payload.permission)
        XCTAssertEqual(decoded.battery, payload.battery)
    }

    func testNotificationRecordWithNoSignalsHasNoDeliveryEvidence() {
        let record = CapabilityProbeNotificationRecord(
            id: "0110-probe-2", sessionID: "s", trigger: .simulated, fireAt: Date()
        )
        XCTAssertFalse(record.hasDeliveryEvidence)
        XCTAssertNil(record.pendingAtEnd)
    }
}

private struct CapabilityProbeEnvelope: Codable, Equatable {
    var session: CapabilityProbeSession
    var notifications: [CapabilityProbeNotificationRecord]
    var activation: CapabilityProbeActivationPoint
    var permission: CapabilityProbePermissionSnapshot
    var battery: CapabilityProbeBatteryPoint
}
