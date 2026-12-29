import XCTest
import HealthSyncCore
@testable import HealthCollector

/// DEF-011-005：只有同一输入快照、同一范围且已有派生结果才复用后台显示数据。
@MainActor
final class PhoneStatusDisplayReuseTests: XCTestCase {
    func testReusesOnlyForEqualInputSameRangeAndRenderedResult() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let next = PhoneStatusDataBuilder.fixture(asOf: now)
        let changed = PhoneStatusDataBuilder.fixture(asOf: now.addingTimeInterval(60))
        let reuse = { (previous: PhoneStatusScreenData?, new: PhoneStatusScreenData, rendered: Bool, asOf: Date?, range: PhoneCurveRange?, requested: PhoneCurveRange) in
            PhoneStatusHomeView.canReuseDerivedDisplay(
                previousData: previous, next: new, hasRenderedData: rendered,
                renderedAsOf: asOf, renderedRange: range, range: requested
            )
        }
        XCTAssertTrue(reuse(next, next, true, next.asOf, .sixHours, .sixHours))
        XCTAssertFalse(reuse(nil, next, true, next.asOf, .sixHours, .sixHours))
        XCTAssertFalse(reuse(next, next, false, next.asOf, .sixHours, .sixHours))
        XCTAssertFalse(reuse(next, changed, true, changed.asOf, .sixHours, .sixHours))
        XCTAssertFalse(reuse(next, next, true, next.asOf, .allDay, .sixHours))
        XCTAssertFalse(reuse(next, next, true, next.asOf, nil, .sixHours))
        XCTAssertFalse(reuse(next, next, true, nil, .sixHours, .sixHours))
        XCTAssertFalse(reuse(next, next, true, next.asOf.addingTimeInterval(-1), .sixHours, .sixHours))
    }

    func testReusesOnlyWhenRenderedHistoryRangeMatchesIndependentRequestedRange() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let data = PhoneStatusDataBuilder.fixture(asOf: now)
        func reuse(rendered: PhoneCurveRange?, requested: PhoneCurveRange?) -> Bool {
            PhoneStatusHomeView.canReuseDerivedDisplay(
                previousData: data, next: data, hasRenderedData: true,
                renderedAsOf: data.asOf, renderedRange: .sixHours, range: .sixHours,
                renderedHistoryRange: rendered, historyRange: requested
            )
        }
        XCTAssertTrue(reuse(rendered: .allDay, requested: .allDay))
        XCTAssertFalse(reuse(rendered: .sixHours, requested: .allDay))
        XCTAssertFalse(reuse(rendered: .allDay, requested: .sixHours))
        XCTAssertTrue(reuse(rendered: nil, requested: nil))
    }
}
