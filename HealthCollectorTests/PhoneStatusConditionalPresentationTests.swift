import XCTest
@testable import HealthCollector

final class PhoneStatusConditionalPresentationTests: XCTestCase {
    /// 011q-7：进行中的偏离事件与未处理待评是两个独立的显示开关。
    func testConditionalSlotsAreDerivedIndependently() {
        let both = PhoneStatusConditionalPresentation(hasActiveEpisode: true, hasUnresolvedPendingPrompt: true)
        XCTAssertTrue(both.showsActiveEpisode)
        XCTAssertTrue(both.showsPendingEntry)
        XCTAssertTrue(both.hasAnyConditionalModule)

        let activeOnly = PhoneStatusConditionalPresentation(hasActiveEpisode: true, hasUnresolvedPendingPrompt: false)
        XCTAssertTrue(activeOnly.showsActiveEpisode)
        XCTAssertFalse(activeOnly.showsPendingEntry)
        XCTAssertTrue(activeOnly.hasAnyConditionalModule)

        let pendingOnly = PhoneStatusConditionalPresentation(hasActiveEpisode: false, hasUnresolvedPendingPrompt: true)
        XCTAssertFalse(pendingOnly.showsActiveEpisode)
        XCTAssertTrue(pendingOnly.showsPendingEntry)
        XCTAssertTrue(pendingOnly.hasAnyConditionalModule)

        let neither = PhoneStatusConditionalPresentation(hasActiveEpisode: false, hasUnresolvedPendingPrompt: false)
        XCTAssertFalse(neither.showsActiveEpisode)
        XCTAssertFalse(neither.showsPendingEntry)
        XCTAssertFalse(neither.hasAnyConditionalModule)
    }
}