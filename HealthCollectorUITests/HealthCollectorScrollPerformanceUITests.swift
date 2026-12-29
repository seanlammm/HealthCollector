import XCTest

/// 011q-20 / T-011-31：三页纵向滚动的 L2 交互回归（仅模拟器，不代表真机性能结论）。
final class HealthCollectorScrollPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func element(identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func launchDemoApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestForceDemo", "-UITestIsolatedDefaults",
            "-UITestStatusFixture", "-UITestStatusRegressionProbe", "-UITest011pProbe",
        ]
        let banner = element(identifier: "mode.bannerText", in: app)
        for attempt in 0..<2 {
            app.launch()
            let hasDemoBanner = banner.waitForExistence(timeout: 20) && banner.label.hasPrefix("演示模式：")
            if hasDemoBanner && app.tabBars.firstMatch.waitForExistence(timeout: 20) { return app }
            if attempt == 0 { app.terminate() }
        }
        XCTFail("App 未以演示模式启动")
        return app
    }

    /// 避开状态页中央的时间线滑块与底部悬浮栏；从右侧留白垂直拖动。
    private func drag(_ app: XCUIApplication, upward: Bool, fast: Bool) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: upward ? 0.76 : 0.30))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: upward ? 0.30 : 0.76))
        if fast {
            start.press(forDuration: 0.02, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        } else {
            start.press(forDuration: 0.05, thenDragTo: end)
        }
    }

    private func exerciseScroll(_ app: XCUIApplication, anchor: XCUIElement, label: String) {
        for pass in 0..<3 {
            drag(app, upward: true, fast: false)
            XCTAssertTrue(anchor.exists, "\(label) 慢滑第 \(pass + 1) 轮向上后页面消失")
            drag(app, upward: false, fast: false)
            XCTAssertTrue(anchor.exists, "\(label) 慢滑第 \(pass + 1) 轮向下后页面消失")
            drag(app, upward: true, fast: true)
            drag(app, upward: false, fast: true)
            XCTAssertTrue(anchor.exists, "\(label) 快速往返第 \(pass + 1) 轮后页面消失")
        }
    }

    func test011q20ThreeTabScrollKeepsContentPresentAndStatusProbeStable() throws {
        let app = launchDemoApp()
        let statusTab = app.tabBars.buttons["状态"]
        let ratingTab = app.tabBars.buttons["自评"]
        let settingsTab = app.tabBars.buttons["设置"]
        XCTAssertTrue(statusTab.waitForExistence(timeout: 10))

        let home = element(identifier: "status.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 20), "状态页未加载")
        let probe = element(identifier: "status.regressionProbe", in: app)
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        let labelBeforeScroll = probe.label
        let valueBeforeScroll = probe.value as? String
        XCTAssertTrue(valueBeforeScroll?.contains("derives=") == true)
        exerciseScroll(app, anchor: home, label: "状态")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(probe.label, labelBeforeScroll, "仅滚动不得触发状态快照/派生重建")
        XCTAssertEqual(probe.value as? String, valueBeforeScroll, "仅滚动不得改变派生代次")

        ratingTab.tap()
        let ratingAnchor = element(identifier: "rating.active.open", in: app)
        XCTAssertTrue(ratingAnchor.waitForExistence(timeout: 10), "自评页未加载")
        XCTAssertTrue(ratingTab.isSelected)
        exerciseScroll(app, anchor: ratingAnchor, label: "自评")
        XCTAssertTrue(ratingTab.isSelected, "滚动不应切走自评页")

        settingsTab.tap()
        let settingsAnchor = app.navigationBars["设置与导出"]
        XCTAssertTrue(settingsAnchor.waitForExistence(timeout: 10), "设置页未加载")
        XCTAssertTrue(settingsTab.isSelected)
        exerciseScroll(app, anchor: settingsAnchor, label: "设置")
        XCTAssertTrue(settingsTab.isSelected, "滚动不应切走设置页")

        statusTab.tap()
        XCTAssertTrue(home.waitForExistence(timeout: 10), "返回状态页后内容消失")
        XCTAssertTrue(statusTab.isSelected)
    }
}
