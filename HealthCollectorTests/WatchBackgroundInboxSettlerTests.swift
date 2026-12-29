import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollector

/// 2026-12-08 真机：BGAppRefresh 拉起进程后，收件箱在约 5 ms 后才收到文件，
/// handler 若在导入前就结束，文件会一直挂着。这里覆盖 settle 轮询的三种形态。
@MainActor
final class BackgroundInboxSettlerTests: XCTestCase {
    func testSettlerDrainsFileDeliveredAfterFirstPoll() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        var pending = 0
        var drainCount = 0
        var delivered = false
        let deliveredAt = start.addingTimeInterval(0.5)

        let remaining = await BackgroundInboxSettler.run(
            configuration: .init(settle: 5, pollInterval: 0.3, maxStalledPolls: 2),
            now: { clock },
            sleep: { nanoseconds in
                clock = clock.addingTimeInterval(Double(nanoseconds) / 1_000_000_000)
            },
            pendingCount: {
                if clock >= deliveredAt, !delivered {
                    delivered = true
                    pending = 2
                }
                return pending
            },
            drain: {
                drainCount += 1
                pending = 0
            }
        )

        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(drainCount, 1)
    }

    func testSettlerStopsWhenInboxDoesNotDrain() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        var drainCount = 0

        let remaining = await BackgroundInboxSettler.run(
            configuration: .init(settle: 30, pollInterval: 0.3, maxStalledPolls: 2),
            now: { clock },
            sleep: { nanoseconds in
                clock = clock.addingTimeInterval(Double(nanoseconds) / 1_000_000_000)
            },
            pendingCount: { 2 },
            drain: { drainCount += 1 }
        )

        XCTAssertEqual(remaining, 2)
        XCTAssertEqual(drainCount, 3, "导入了但没有进展时应在 maxStalledPolls 轮后提前退出")
    }

    func testSettlerReturnsZeroWhenNothingArrives() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        var drainCount = 0

        let remaining = await BackgroundInboxSettler.run(
            configuration: .init(settle: 1, pollInterval: 0.3, maxStalledPolls: 2),
            now: { clock },
            sleep: { nanoseconds in
                clock = clock.addingTimeInterval(Double(nanoseconds) / 1_000_000_000)
            },
            pendingCount: { 0 },
            drain: { drainCount += 1 }
        )

        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(drainCount, 0)
    }
}

/// 过期设备状态不应再触发回执补发（2026-12-08 真机旧设备 pending=175 反复补发）。
@MainActor
final class WatchSyncStatusStoreFreshnessTests: XCTestCase {
    func testRecentStatesSkipsStaleDeviceFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchSyncStatusStoreTests-" + UUID().uuidString, isDirectory: true)
        let store = try WatchSyncStatusStore(directory: directory)
        let fresh = WatchSyncState(
            deviceID: "11111111-2222-3333-4444-555555555555",
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 2
        )
        let stale = WatchSyncState(
            deviceID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 175
        )
        try await store.save(fresh)
        try await store.save(stale)

        let staleURL = directory.appendingPathComponent(stale.deviceID + ".json")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3600)],
            ofItemAtPath: staleURL.path
        )

        let recent = await store.recentStates(within: 30 * 60)
        XCTAssertEqual(recent.map(\.deviceID), [fresh.deviceID])

        let all = await store.allStates()
        XCTAssertEqual(Set(all.map(\.deviceID)), Set([fresh.deviceID, stale.deviceID]))
    }
}
