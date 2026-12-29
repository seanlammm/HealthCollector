import XCTest
@testable import HealthCollector

final class BackgroundObserverEventLogTests: XCTestCase {
    private let suiteName = "BackgroundObserverEventLogTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testAppendPersistsNewestFirst() {
        let log = BackgroundObserverEventLog(defaults: defaults)
        let first = event(identifier: "first", at: Date(timeIntervalSince1970: 100))
        let second = event(identifier: "second", at: Date(timeIntervalSince1970: 200))

        log.append(first)
        log.append(second)

        let reloaded = BackgroundObserverEventLog(defaults: defaults)
        XCTAssertEqual(reloaded.load(), [second, first])
    }

    func testLogCapsAtMaximumCount() {
        let log = BackgroundObserverEventLog(defaults: defaults)
        for index in 0..<(BackgroundObserverEventLog.maximumCount + 10) {
            log.append(event(identifier: "type-\(index)"))
        }

        let events = log.load()
        XCTAssertEqual(events.count, BackgroundObserverEventLog.maximumCount)
        XCTAssertEqual(events.first?.identifier, "type-\(BackgroundObserverEventLog.maximumCount + 9)")
        XCTAssertEqual(events.last?.identifier, "type-10")
    }

    func testUpdateKeepsOriginalTimestampAndReplacesOutcome() {
        let log = BackgroundObserverEventLog(defaults: defaults)
        let original = event(identifier: "heart-rate", at: Date(timeIntervalSince1970: 123))
        log.append(original)

        let updated = log.update(id: original.id, outcome: "已交付", isError: false)
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated.first?.id, original.id)
        XCTAssertEqual(updated.first?.at, original.at)
        XCTAssertEqual(updated.first?.outcome, "已交付")

        let reloaded = BackgroundObserverEventLog(defaults: defaults)
        XCTAssertEqual(reloaded.load().first?.outcome, "已交付")
    }

    func testCorruptPayloadLoadsAsEmpty() {
        defaults.set(Data("not-json".utf8), forKey: BackgroundObserverEventLog.defaultsKey)
        let log = BackgroundObserverEventLog(defaults: defaults)

        XCTAssertTrue(log.load().isEmpty)
    }

    func testClearRemovesRecords() {
        let log = BackgroundObserverEventLog(defaults: defaults)
        log.append(event(identifier: "heart-rate"))
        log.clear()

        XCTAssertTrue(log.load().isEmpty)
        XCTAssertNil(defaults.data(forKey: BackgroundObserverEventLog.defaultsKey))
    }

    private func event(identifier: String, at: Date = Date(timeIntervalSince1970: 0)) -> BackgroundObserverEvent {
        BackgroundObserverEvent(
            at: at,
            identifier: identifier,
            displayName: identifier,
            appState: "后台",
            outcome: "已交付",
            isError: false
        )
    }
}
