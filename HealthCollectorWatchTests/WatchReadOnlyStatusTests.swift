import Foundation
import HealthSyncCore
import SwiftUI
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchReadOnlyStatusTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(at sampled: Date, captured: Date? = nil) -> WatchComplicationSnapshot {
        WatchComplicationSnapshot(
            capturedAt: captured ?? now,
            status: .mildDeviation,
            band: .mildHigher,
            latestHeartRateSampledAt: sampled,
            latestEvidenceSampledAt: sampled
        )
    }

    func testFreshnessTextShowsOnlyPhoneVerdictAgeAndKeepsMissingDistinct() {
        XCTAssertEqual(
            WatchStatusPresentation.freshnessText(snapshot: nil, content: .notSynced, now: now),
            "尚未同步"
        )
        let fourHours = now.addingTimeInterval(-WatchComplicationResolver.freshnessWindowSeconds)
        let boundary = snapshot(at: fourHours)
        let boundaryContent = WatchComplicationResolver.content(snapshot: boundary, now: now)
        XCTAssertTrue(boundaryContent.isThreeTier)
        XCTAssertEqual(
            WatchStatusPresentation.freshnessText(snapshot: boundary, content: boundaryContent, now: now),
            "4 小时窗口内有效"
        )

        let expired = snapshot(at: fourHours.addingTimeInterval(-1))
        let expiredContent = WatchComplicationResolver.content(snapshot: expired, now: now)
        XCTAssertEqual(expiredContent.state, .dataExpired)
        XCTAssertEqual(
            WatchStatusPresentation.freshnessText(snapshot: expired, content: expiredContent, now: now),
            "数据过期（超过 4 小时）"
        )
        XCTAssertTrue(expiredContent.displayText.contains("数据过期"))

        let insufficient = WatchComplicationSnapshot(
            capturedAt: now,
            status: .abstained,
            band: nil,
            abstentionReason: .insufficientHeartRateBaseline,
            latestHeartRateSampledAt: now,
            latestEvidenceSampledAt: now
        )
        let insufficientContent = WatchComplicationResolver.content(snapshot: insufficient, now: now)
        XCTAssertEqual(insufficientContent.state, .baselineInsufficient)
        XCTAssertEqual(
            WatchStatusPresentation.freshnessText(snapshot: insufficient, content: insufficientContent, now: now),
            "不判定（基线不足）"
        )

        let future = snapshot(at: now.addingTimeInterval(60))
        let futureContent = WatchComplicationResolver.content(snapshot: future, now: now)
        XCTAssertEqual(futureContent.state, .noValue)
        XCTAssertEqual(
            WatchStatusPresentation.freshnessText(snapshot: future, content: futureContent, now: now),
            "不判定（样本时间晚于当前）"
        )
    }

    func testOnlyTwoReadOnlyPagesAndOldLaunchArgumentsFallBackToStatus() {
        XCTAssertEqual(WatchPage.allCases, [.statusOverview, .diagnostics])
        XCTAssertEqual(WatchPage.allCases.map(\.displayName), ["状态", "Debug"])
        let status = WatchPage.statusOverview.rawValue
        let debug = WatchPage.diagnostics.rawValue
        XCTAssertEqual(ContentView.resolvedInitialTab(arguments: []), status)
        for old in ["-watchTabRating", "-watchTabMetrics", "-watchTabToday"] {
            XCTAssertEqual(ContentView.resolvedInitialTab(arguments: [old]), status)
        }
        XCTAssertEqual(ContentView.resolvedInitialTab(arguments: ["-watchTabDiagnostics"]), debug)
        XCTAssertEqual(ContentView.resolvedInitialTab(arguments: ["-watchTabAuth"]), debug)
    }

    func testReturningFromBackgroundOrNotificationAlwaysSelectsReadOnlyStatus() {
        let status = WatchPage.statusOverview.rawValue
        let debug = WatchPage.diagnostics.rawValue
        // watchOS 的后台返回是 background → inactive → active，active 回调的 oldValue 是 inactive。
        var returning = WatchNavigationState(initialSelection: debug)
        for phase in [ScenePhase.background, .inactive, .active] {
            returning.scenePhaseChanged(to: phase)
            XCTAssertEqual(returning.selection, phase == .active ? status : debug)
        }
        XCTAssertEqual(returning.selection, status, "后台实例经真实三段相位回前台必须回状态页")

        // 仅系统权限面板造成的 inactive→active 不应打断 Debug。
        var sheet = WatchNavigationState(initialSelection: debug)
        sheet.scenePhaseChanged(to: .inactive)
        sheet.scenePhaseChanged(to: .active)
        XCTAssertEqual(sheet.selection, debug)

        // 单次通知请求消费一次；随后在 Debug 关闭系统权限面板时不能被旧请求粘住。
        sheet.handleStatusOpenRequest(1)
        XCTAssertEqual(sheet.selection, status)
        XCTAssertEqual(sheet.handledStatusOpenRequest, 1)
        sheet.selection = debug
        sheet.scenePhaseChanged(to: .inactive)
        sheet.scenePhaseChanged(to: .active)
        XCTAssertEqual(sheet.selection, debug, "已经消费的通知请求不得永久锁定页面")
        sheet.handleStatusOpenRequest(1)
        XCTAssertEqual(sheet.selection, debug, "同一请求再次通知不重复路由")
        sheet.handleStatusOpenRequest(2)
        XCTAssertEqual(sheet.selection, status, "新的通知请求仍须路由到状态页")
    }

    func testFreshnessBoundaryHasItsOwnRefreshInsteadOfWaitingForPeriodicTick() {
        let boundarySnapshot = snapshot(at: now.addingTimeInterval(
            -WatchComplicationResolver.freshnessWindowSeconds
        ))
        let refresh = WatchStatusPresentation.freshnessRefreshDate(snapshot: boundarySnapshot)
        XCTAssertNotNil(refresh)
        guard let refresh else { return }
        XCTAssertEqual(refresh.timeIntervalSince(now), 0.05, accuracy: 0.000_001)
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: boundarySnapshot, now: refresh), .dataExpired)
        XCTAssertNil(WatchStatusPresentation.freshnessRefreshDate(snapshot: nil))
    }
}
