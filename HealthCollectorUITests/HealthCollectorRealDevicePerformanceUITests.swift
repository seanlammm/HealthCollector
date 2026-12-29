import XCTest

/// 011p 真机大库性能测量（只读业务数据，不改自评、不触发导出）。
/// 必须连接已授权且可用的本人 iPhone，并且已有一个真实模式快照或可由本次启动补算。
/// 只有传入 `-UITest011pProbe` 才会写 011p-performance.jsonl（不含健康数值）。
///
/// 命令：xcodebuild test -project HealthCollector.xcodeproj -scheme HealthCollector \
///   -destination 'id=YOUR_DEVICE_ID' \
///   -only-testing:HealthCollectorUITests/HealthCollectorRealDevicePerformanceUITests \
///   -derivedDataPath .build/011p-device/DerivedData \
///   DEVELOPMENT_TEAM=YOUR_TEAM_ID CODE_SIGN_STYLE=Automatic -allowProvisioningUpdates
final class HealthCollectorRealDevicePerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @discardableResult
    private func scrollToHittable(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 12) -> Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<maxSwipes {
            app.swipeUp()
            if element.exists && element.isHittable { return true }
        }
        return element.exists && element.isHittable
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func waitForSelections(_ button: XCUIElement, timeout: TimeInterval = 3) {
        let selection = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: button)
        let result = XCTWaiter.wait(for: [selection], timeout: timeout)
        XCTAssertEqual(result, .completed, "标签未变为选中态：\(button.label)")
    }

    func test011pWarmResumeAndLoadedTabSwitchMeasurements() {
        let app = XCUIApplication()
        app.launchArguments = ["-UITest011pProbe"]
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 90), "启动后 90 秒未出现标签栏")
        attachScreenshot(app, name: "011p-launch")

        // 011q-1：冷启动默认进入状态 → 生理状态，直接让状态首页走一遍
        // 「先读持久化快照 / 无缓存则补算」的真实路径。
        let home = element("status.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 300), "状态首页 300 秒内未出现（无缓存补算也应有反馈）")
        // 011q-7 将技术快照标记折叠；011q-9 起把新鲜度与判定时间直接展示在状态首页顶部。
        // 性能测试必须等待真正可见、可读的当前界面，不能滚到折叠里寻找已不常驻的旧 banner。
        let times = element("status.snapshot.times", in: app)
        XCTAssertTrue(times.waitForExistence(timeout: 10), "真实模式状态首页缺少可见的快照/判定时间")
        XCTAssertTrue(element("status.snapshot.state", in: app).exists, "真实模式状态首页缺少可见的新鲜度状态")
        XCTAssertFalse(element("status.snapshotPending", in: app).exists, "已有快照数据后不应仍显示待算")
        attachScreenshot(app, name: "011p-status-snapshot")

        // 011q-6：手机端只保留 状态、自评、设置 三栏；先预热各 1 次，再做 17 次已加载切换，连同预热共 20 次。
        let tabs: [(label: String, key: String)] = [
            ("自评", "rating"), ("状态", "status"), ("设置", "settings")
        ]
        for tab in tabs {
            app.tabBars.buttons[tab.label].tap()
            Thread.sleep(forTimeInterval: 1.5)
        }

        // 已加载切页测量：循环三栏 17 次（共 20 次，含 3 次预热）。
        for index in 0..<17 {
            let tab = tabs[index % tabs.count]
            let button = app.tabBars.buttons[tab.label]
            button.tap()
            waitForSelections(button)
            Thread.sleep(forTimeInterval: 0.6)
        }

        // 热恢复测量：真实后台 → 再激活，连续 3 次。
        for _ in 0..<3 {
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 2.0)
            app.activate()
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20), "再激活后未回到标签界面")
            Thread.sleep(forTimeInterval: 1.0)
        }

        // 再入后台用于落盘 foreground.summary（applicationWillResignActive）。
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1.5)
        app.terminate()
    }
}
