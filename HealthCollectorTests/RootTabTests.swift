import XCTest
@testable import HealthCollector

final class RootTabTests: XCTestCase {
    /// 011q-6：手机端只保留三个压力监测入口，顺序固定为状态、自评、设置。
    func testAllCasesOrderIsStatusRatingSettings() {
        XCTAssertEqual(RootTab.allCases, [.status, .rating, .settings])
        XCTAssertEqual(RootTab.allCases.map(\.rawValue), ["status", "rating", "settings"])
    }

    /// 011q-6：旧「睡眠」或被存储值损坏时只能回退状态，不能传给没有对应 tag 的 TabView。
    func testResolvedSelectionFallsBackToStatusForLegacySleepAndUnknownValues() {
        XCTAssertEqual(RootTab.resolvedSelection("sleep"), .status)
        XCTAssertEqual(RootTab.resolvedSelection("unknown"), .status)
        XCTAssertEqual(RootTab.resolvedSelection(""), .status)
    }

    func testResolvedSelectionPreservesTheThreeCurrentTabs() {
        XCTAssertEqual(RootTab.resolvedSelection("status"), .status)
        XCTAssertEqual(RootTab.resolvedSelection("rating"), .rating)
        XCTAssertEqual(RootTab.resolvedSelection("settings"), .settings)
    }
}
