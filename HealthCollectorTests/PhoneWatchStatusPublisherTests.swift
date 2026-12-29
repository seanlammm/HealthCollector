import XCTest
import SwiftData
import HealthSyncCore
@testable import HealthCollector

/// 011f-1 / T-011-28：手机是当前状态的唯一来源，每次发布递增 revision，重启后续号，重发不改号。
@MainActor
final class PhoneWatchStatusPublisherTests: XCTestCase {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "PhoneWatchStatusPublisherTests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func storedSnapshot(at date: Date) throws -> PhoneStatusStoredSnapshot {
        let container = try ModelContainer(for: AppSchema.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let data = PhoneStatusDataBuilder.fixture(asOf: date)
        // 直接保存 fixture（带已算评分）；使用临时库，不触碰应用或测试设备的真实快照。
        return try PhoneStatusSnapshotStore.save(data, context: container.mainContext, isDemo: false, generatedAt: date, inputStamp: "publisher-fixture")
    }

    func testPublishIncrementsPersistsAcrossRelaunchAndResendUsesSameRevision() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "phone-watch-publisher-test-\(UUID().uuidString)"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try storedSnapshot(at: now)
        let snapshot = WatchComplicationSnapshot(assessment: stored.data.assessment)
        var delivered: [PhoneWatchStatusMessage] = []
        let publisher = PhoneWatchStatusPublisher(defaults: defaults, revisionKey: key) { delivered.append($0) }

        XCTAssertNil(publisher.latestMessage)
        publisher.resendLatest()
        XCTAssertTrue(delivered.isEmpty, "尚未保存过状态时不发送无来源的占位消息")

        let first = publisher.publish(stored: stored)
        XCTAssertEqual(first.revision, 1)
        XCTAssertEqual(first.snapshot, snapshot)
        XCTAssertEqual(defaults.object(forKey: key) as? NSNumber, NSNumber(value: Int64(1)))
        XCTAssertEqual(delivered, [first])
        XCTAssertEqual(publisher.latestMessage, first)

        let second = publisher.publish(snapshot: snapshot)
        XCTAssertEqual(second.revision, 2)
        XCTAssertEqual(delivered.map(\.revision), [1, 2])
        XCTAssertEqual(defaults.object(forKey: key) as? NSNumber, NSNumber(value: Int64(2)))

        publisher.resendLatest()
        XCTAssertEqual(delivered.count, 3)
        XCTAssertEqual(delivered.last, second, "恢复连接重发最新消息，不增加 revision")
        XCTAssertEqual(defaults.object(forKey: key) as? NSNumber, NSNumber(value: Int64(2)))

        var relaunchedDelivered: [PhoneWatchStatusMessage] = []
        let relaunched = PhoneWatchStatusPublisher(defaults: defaults, revisionKey: key) { relaunchedDelivered.append($0) }
        XCTAssertNil(relaunched.latestMessage)
        relaunched.resendLatest()
        XCTAssertTrue(relaunchedDelivered.isEmpty, "新进程先持久发布当前状态，不误重发前一进程的旧快照")
        let resumed = relaunched.publish(stored: stored)
        XCTAssertEqual(resumed.revision, 3)
        XCTAssertEqual(relaunchedDelivered, [resumed])
        XCTAssertEqual(defaults.object(forKey: key) as? NSNumber, NSNumber(value: Int64(3)))
    }

    func testInvalidPersistedValueStartsAtOneAndMaximumWrapsInsteadOfOverflowing() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "phone-watch-publisher-test-\(UUID().uuidString)"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = WatchComplicationSnapshot(
            capturedAt: now, status: .similar, band: .similar, abstentionReason: nil,
            latestHeartRateSampledAt: now, latestEvidenceSampledAt: now
        )
        defaults.set("stale-string", forKey: key)
        var delivered: [PhoneWatchStatusMessage] = []
        let publisher = PhoneWatchStatusPublisher(defaults: defaults, revisionKey: key) { delivered.append($0) }
        XCTAssertEqual(publisher.publish(snapshot: snapshot).revision, 1)
        defaults.set(NSNumber(value: Int64.max), forKey: key)
        let wrapped = publisher.publish(snapshot: snapshot)
        XCTAssertEqual(wrapped.revision, 1, "达到 Int64.max 后回到 1，避免加法溢出")
        XCTAssertEqual(defaults.object(forKey: key) as? NSNumber, NSNumber(value: Int64(1)))
        XCTAssertEqual(delivered.map(\.revision), [1, 1])
    }
}
