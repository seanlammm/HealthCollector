import XCTest
@testable import HealthCollector

@MainActor
final class WatchAckChannelHealthTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "WatchAckChannelHealthTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testNoteStaleKeepsFirstTimestamp() {
        let defaults = makeDefaults()
        XCTAssertNil(WatchAckChannelHealth.staleSince(defaults: defaults))
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        WatchAckChannelHealth.noteStale(at: first, defaults: defaults)
        WatchAckChannelHealth.noteStale(at: first.addingTimeInterval(3600), defaults: defaults)
        XCTAssertEqual(WatchAckChannelHealth.staleSince(defaults: defaults), first)
    }

    func testNoteHealthyClearsNotice() {
        let defaults = makeDefaults()
        WatchAckChannelHealth.noteStale(at: Date(timeIntervalSince1970: 1_800_000_000), defaults: defaults)
        WatchAckChannelHealth.noteHealthy(defaults: defaults)
        XCTAssertNil(WatchAckChannelHealth.staleSince(defaults: defaults))
    }

    func testNoticeTextExplainsDataIsSafeAndRecovery() {
        let text = WatchAckChannelHealth.noticeText(since: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(text.contains("不影响采集与入库"))
        XCTAssertTrue(text.contains("重装手表 App"))
    }
}
