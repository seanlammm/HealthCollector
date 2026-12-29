import XCTest
@testable import HealthSyncCore

final class SyncDiagnosticsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncDiagnosticsTests-" + UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAppendCreatesDirectoryAndReadsBackInOrder() throws {
        let first = SyncDiagnosticEvent(side: "iphone", kind: "ackSent", detail: "acked=1")
        let second = SyncDiagnosticEvent(side: "watch", kind: "ackReceived", detail: "acked=1")
        SyncDiagnostics.append(first, toDirectory: directory)
        SyncDiagnostics.append(second, toDirectory: directory)

        let events = SyncDiagnostics.events(atDirectory: directory)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].side, "iphone")
        XCTAssertEqual(events[0].kind, "ackSent")
        XCTAssertEqual(events[1].side, "watch")
        XCTAssertEqual(events[1].detail, "acked=1")
    }

    func testAppendKeepsOnlyRecentEventsWhenOverLimit() throws {
        for index in 0..<30 {
            SyncDiagnostics.append(
                SyncDiagnosticEvent(side: "watch", kind: "k\(index)"),
                toDirectory: directory,
                maxEvents: 10
            )
        }
        let events = SyncDiagnostics.events(atDirectory: directory)
        XCTAssertGreaterThan(events.count, 0)
        XCTAssertLessThanOrEqual(events.count, 10)
        XCTAssertEqual(events.last?.kind, "k29")
    }

    func testMissingDirectoryReadsEmptyWithoutCreatingIt() {
        let missing = directory.appendingPathComponent("nested")
        XCTAssertTrue(SyncDiagnostics.events(atDirectory: missing).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }
}
