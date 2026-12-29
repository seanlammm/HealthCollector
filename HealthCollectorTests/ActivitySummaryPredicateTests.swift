import XCTest
import HealthKit
@testable import HealthCollector

@MainActor
final class ActivitySummaryPredicateTests: XCTestCase {
    private func testCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }

    func testDateComponentsCarryCalendarAndTimeZone() throws {
        let calendar = testCalendar()
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 23, minute: 30)))
        let end = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 0, minute: 10)))

        let components = CollectionCoordinator.activitySummaryDateComponents(
            start: start,
            end: end,
            calendar: calendar
        )

        XCTAssertEqual(components.start.calendar, calendar)
        XCTAssertEqual(components.end.calendar, calendar)
        XCTAssertEqual(components.start.timeZone, calendar.timeZone)
        XCTAssertEqual(components.end.timeZone, calendar.timeZone)
        XCTAssertEqual(components.start.year, 2026)
        XCTAssertEqual(components.start.month, 11)
        XCTAssertEqual(components.start.day, 2)
        XCTAssertEqual(components.end.year, 2026)
        XCTAssertEqual(components.end.month, 12)
        XCTAssertEqual(components.end.day, 1)
    }

    func testActivitySummaryPredicateBuildsWithoutCalendarException() throws {
        let calendar = testCalendar()
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2014, month: 1, day: 1)))
        let end = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))

        let predicate = CollectionCoordinator.activitySummaryPredicate(
            start: start,
            end: end,
            calendar: calendar
        )

        XCTAssertFalse(predicate.predicateFormat.isEmpty)
    }
}
