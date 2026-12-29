import XCTest

/// 独立 UI 烟测：只在 Debug 通过 launchArgument 强制内存演示模式，
/// 不访问真实健康库；使用必要 accessibilityIdentifier 稳定选择目录/详情/导出入口。
/// 不引入网络或第三方库。
final class HealthCollectorSmokeUITests: XCTestCase {
    override func setUpWithError() throws {
        // 同一条测试内一旦断言失败立即停止，避免继续操作已经不存在的元素而产生连锁噪音。
        continueAfterFailure = false
    }

    private func launchDemoApp(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // 011r-5：既有状态页烟测保留冻结的 011r-4 样例回归；新双基线/短期变化用例显式声明当前规则样例。
        let usesLegacyStatusPolicy = extraArguments.contains("-UITestStatusFixture")
            && !extraArguments.contains("-UITestStatusCurrentPolicyFixture")
        app.launchArguments = [
            "-UITestForceDemo",
            "-UITestIsolatedDefaults",
        ] + extraArguments + (usesLegacyStatusPolicy ? ["-UITestStatusLegacyR4Fixture"] : [])
        // 011j-3：test-without-building 偶尔在首个用例已经启动后仍由 installcoordinationd 完成
        // 安装。安装会结束当前进程，系统随后以无参数方式恢复它，-UITestForceDemo 因此丢失，
        // 界面进入真实模式。先核对演示横幅；不对就用原参数再启动一次（此时安装已结束）。
        let banner = element(identifier: "mode.bannerText", in: app)
        for attempt in 0..<2 {
            app.launch()
            let hasDemoBanner = banner.waitForExistence(timeout: 20) && banner.label.hasPrefix("演示模式：")
            if hasDemoBanner && app.tabBars.firstMatch.waitForExistence(timeout: 20) { return app }
            if attempt == 0 { app.terminate() }
        }
        XCTFail("App 未以演示模式启动；启动参数可能被安装后的系统重启丢失")
        return app
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    /// 011h-2 回归：app.swipeUp() 从屏幕中心起手；状态页顶部居中正好是主时间线滑块，
    /// 连续滑会变成拖滑块，页面完全不滚动。向上默认从左侧留白拖，避开右侧覆盖控件与滚动条。
    /// 向下回顶部保留系统 swipeDown：自评详情页从右侧留白向下拖曾出现滚动反复跳层，
    /// 而系统下滑是 011j-3 既有全程通过的原路径。
    private func scrollContent(_ app: XCUIApplication, swipingUp: Bool, useSystemSwipe: Bool = false, useLeftMargin: Bool = false) {
        if useSystemSwipe {
            // 睡眠页无用状态页那样的主时间线滑块，沿用 app.swipeUp 的居中系统手势；
            // 011h-2 的固定右侧拖在单夜确认后重进并滚到 DisclosureGroup 附近时，
            // 会出现滚动位置回落顶部，重试 10 次仍到不了手动补记入口。
            if swipingUp { app.swipeUp() } else { app.swipeDown() }
            return
        }
        if swipingUp {
            let dx: CGFloat = useLeftMargin ? 0.05 : 0.95
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.76))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.30))
            start.press(forDuration: 0.05, thenDragTo: end)
        } else {
            app.swipeDown()
        }
    }

    /// 有限次数滚动，直到元素真正可点击。`exists` 对 List 中离屏元素也可能为真，
    /// 因此这里必须检查 isHittable，避免“元素存在但 tap 落在屏外”。
    @discardableResult
    private func scrollToHittable(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 6,
        swipingUp: Bool = true,
        useSystemSwipe: Bool = false,
        useLeftMargin: Bool = true,
        requireFullViewport: Bool = false,
        above bottomOverlay: XCUIElement? = nil
    ) -> Bool {
        func reachesTarget() -> Bool {
            guard element.exists && element.isHittable else { return false }
            if requireFullViewport {
                // isHittable 对紧贴导航栏下沿、被裁掉一部分的 Menu 仍会返回 true。
                // 此时 tap 不会打开菜单；必须完整位于导航栏与标签栏之间。
                let navBar = app.navigationBars.firstMatch
                let tabBar = app.tabBars.firstMatch
                guard navBar.exists, tabBar.exists else { return false }
                let frame = element.frame
                guard frame.minY >= navBar.frame.maxY, frame.maxY <= tabBar.frame.minY else { return false }
            }
            guard let bottomOverlay else { return true }
            // 011j-3：编辑页底部 safeAreaInset「确认退出」会盖住内容，而 isHittable 对
            // 遮住的控件仍可能为 true，tap 会被确认条接管。要求整个控件在其上方。
            guard bottomOverlay.exists else { return false }
            return element.frame.maxY <= bottomOverlay.frame.minY - 8
        }
        if reachesTarget() { return true }
        for _ in 0..<maxSwipes {
            scrollContent(app, swipingUp: swipingUp, useSystemSwipe: useSystemSwipe, useLeftMargin: useLeftMargin)
            // 011q-7：长展开页连续右侧拖滚时，XCUITest 在上一滚未完全静止就起下一拖，
            // 偶发整页回到顶部。留短暂 settle 给滚动惯性收尾，再判定是否可点；仅测试等待，不改 App。
            Thread.sleep(forTimeInterval: 0.4)
            if reachesTarget() { return true }
        }
        // 011f-1：新增历史补算段改变页面高度，假设的滚动方向可能已过冲至另一端。
        // 只按实际可达性兜底反向扫一次，不降低 isHittable 或断言标准。
        for _ in 0..<maxSwipes {
            scrollContent(app, swipingUp: !swipingUp, useSystemSwipe: useSystemSwipe, useLeftMargin: useLeftMargin)
            Thread.sleep(forTimeInterval: 0.4)
            if reachesTarget() { return true }
        }
        return reachesTarget()
    }

    /// 011q-2 回归发现：滚动到“元素存在”时，Slider 可能压在 TabBar 的玻璃区域下方，
    /// `isHittable` 仍可能为 true，`adjust` 就会把触摸落在设置 tab 上。调整前必须用
    /// 真实 frame 确认整个 slider 位于导航栏下沿与标签栏上沿之间。
    private func scrollSliderIntoSafeBand(_ slider: XCUIElement, in app: XCUIApplication) -> Bool {
        let tabBarTop = app.tabBars.firstMatch.frame.minY
        let navBottom = app.navigationBars.firstMatch.frame.maxY
        for _ in 0..<4 {
            if slider.exists {
                let frame = slider.frame
                if frame.minY >= navBottom, frame.maxY <= tabBarTop, slider.isHittable { return true }
                // 滚动方向必须按当前 frame 决定：滑块被底栏遮住时向下滑只会更糟。
                if frame.maxY > tabBarTop {
                    app.swipeUp(velocity: .slow)
                } else if frame.minY < navBottom {
                    app.swipeDown(velocity: .slow)
                } else {
                    app.swipeUp(velocity: .slow)
                }
                continue
            }
            app.swipeDown(velocity: .slow)
        }
        guard slider.exists else { return false }
        let frame = slider.frame
        return frame.minY >= navBottom && frame.maxY <= tabBarTop && slider.isHittable
    }

    /// 011q-3：滑块进入安全区时，较高的历史图顶部仍可能被导航栏裁掉。
    /// 用短拖拽把内容向下回移少量，直到完整历史图与紧邻的历史滑块同屏；
    /// 不整屏 swipeDown，否则滑块会再次离开安全区。
    private func scrollHistoryChartAndSliderIntoSameScreen(
        chart: XCUIElement, slider: XCUIElement, in app: XCUIApplication
    ) -> Bool {
        guard scrollSliderIntoSafeBand(slider, in: app) else { return false }
        func framesFit() -> Bool {
            guard chart.exists, slider.exists else { return false }
            let navBottom = app.navigationBars.firstMatch.frame.maxY
            let tabTop = app.tabBars.firstMatch.frame.minY
            let chartFrame = chart.frame
            let sliderFrame = slider.frame
            return chartFrame.minY >= navBottom && chartFrame.maxY <= sliderFrame.minY
                && sliderFrame.maxY <= tabTop && slider.isHittable
        }
        if framesFit() { return true }
        for _ in 0..<3 {
            if !chart.exists || !slider.exists { break }
            // 靠右侧留白拖动，避开滑块本身和可点击控件。
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.40))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.50))
            start.press(forDuration: 0.05, thenDragTo: end)
            if framesFit() { return true }
        }
        return framesFit()
    }

    /// 只读计数标签可能不是可点击元素；滚动到它进入无障碍树即可，不要求 isHittable。
    @discardableResult
    private func scrollUntilExists(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int = 6,
        swipingUp: Bool = true,
        useSystemSwipe: Bool = false
    ) -> Bool {
        if element.exists { return true }
        for _ in 0..<maxSwipes {
            scrollContent(app, swipingUp: swipingUp, useSystemSwipe: useSystemSwipe)
            if element.exists { return true }
        }
        return element.exists
    }

    /// 011q-17：范围切换会重建显示状态，期间主内容暂时从无障碍树隐藏。
    /// 用存在性守卫轮询目标标签，避免把重建瞬间的缺失误读成旧窗。
    @discardableResult
    private func waitForLabel(
        _ element: XCUIElement,
        timeout: TimeInterval = 15,
        where predicate: (String) -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists, predicate(element.label) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return element.exists && predicate(element.label)
    }

    /// 011q-17：同一屏有上下两组 6 小时/全天，必须按选择器 identifier 定位选项。
    private func rangeOption(_ title: String, picker identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.segmentedControls.matching(identifier: identifier).firstMatch.buttons[title]
    }

    /// 011q-7：固定样例启动时只在状态首页显示待评入口，不自动打开待评编辑页。
    /// 若首页存在待评入口，先点「去待评」，再按既有五档→确认退出流程处理。
    private func resolvePendingFixtureIfPresent(
        _ app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let pendingLevel = element(identifier: "status.pending.level.3", in: app)
        if !pendingLevel.waitForExistence(timeout: 3) {
            let entry = element(identifier: "status.pending.enter", in: app)
            guard entry.waitForExistence(timeout: 15) else { return }
            XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 8), "状态首页待评入口不可点击", file: file, line: line)
            entry.tap()
        }
        XCTAssertTrue(pendingLevel.waitForExistence(timeout: 10), "点选待评入口后未显示五档编辑页", file: file, line: line)
        XCTAssertTrue(scrollToHittable(pendingLevel, in: app), "固定样例待评缺少可点击五档宫格", file: file, line: line)
        pendingLevel.tap()
        let pendingConfirm = element(identifier: "status.pending.confirmExit", in: app)
        XCTAssertTrue(pendingConfirm.waitForExistence(timeout: 5), "选档后缺少确认退出", file: file, line: line)
        XCTAssertTrue(pendingConfirm.isEnabled, "选档后确认退出应可用", file: file, line: line)
        pendingConfirm.tap()
        XCTAssertTrue(pendingConfirm.waitForNonExistence(timeout: 10), "确认退出后应离开待评编辑页", file: file, line: line)
        XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 15), "处理待评后未回到状态首页", file: file, line: line)
    }

    /// 横幅是 TabView 的兄弟节点：它应与子 NavigationStack 的导航栏及按钮完全分离。
    /// 用实际 frame 判断，而不是依赖标题文字或固定 padding。
    private func assertBannerClearsNavigationBar(
        _ app: XCUIApplication,
        title: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let banner = element(identifier: "mode.bannerText", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "缺少模式横幅", file: file, line: line)
        let navBar = app.navigationBars[title]
        XCTAssertTrue(navBar.waitForExistence(timeout: 10), "未找到导航栏：\(title)", file: file, line: line)

        let bannerFrame = banner.frame
        let navBarFrame = navBar.frame
        XCTAssertFalse(
            bannerFrame.intersects(navBarFrame),
            "模式横幅与 \(title) 导航栏重叠：banner=\(bannerFrame), nav=\(navBarFrame)",
            file: file,
            line: line
        )
        for button in navBar.buttons.allElementsBoundByIndex where button.exists {
            XCTAssertFalse(
                bannerFrame.intersects(button.frame),
                "模式横幅与导航按钮重叠：\(button.label)",
                file: file,
                line: line
            )
        }
    }

    /// 读取计数标签的 accessibilityLabel。已加载/总数写成 "已加载记录 168/168"，
    /// 台账写成 "台账已存样本 168"；这里取第一个整数，不依赖本地化整句。
    private static func integer(from element: XCUIElement) -> Int? {
        let candidates: [String?] = [element.value as? String, element.label]
        for raw in candidates.compactMap({ $0 }) {
            let first = raw.split(separator: "/").first.map(String.init) ?? raw
            let digits = first.filter(\.isNumber)
            if let value = Int(digits) { return value }
        }
        return nil
    }

    /// 等待异步详情查询把计数刷新到满足条件，避免只读到切换瞬间的旧值。
    private func waitForCount(
        identifier: String,
        in app: XCUIApplication,
        timeout: TimeInterval = 20,
        where predicate: @escaping (Int) -> Bool
    ) -> Int? {
        let countElement = element(identifier: identifier, in: app)
        guard countElement.waitForExistence(timeout: 10) else { return nil }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let countElement = object as? XCUIElement,
                      let value = Self.integer(from: countElement) else { return false }
                return predicate(value)
            },
            object: countElement
        )
        _ = XCTWaiter.wait(for: [expectation], timeout: timeout)
        return Self.integer(from: countElement)
    }

    /// 不假设目录一进入就有 SearchField：iOS 26/27 可能折叠搜索入口。
    /// 优先直接查找；其次尝试工具栏搜索按钮；最后在列表顶部下拉展开
    /// `.navigationBarDrawer`。所有等待都有上限。
    private func revealCatalogSearch(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.navigationBars["全量类型目录"].waitForExistence(timeout: 10), "未进入类型目录")
        assertBannerClearsNavigationBar(app, title: "全量类型目录")
        let search = app.searchFields.firstMatch
        if search.waitForExistence(timeout: 2) { return search }

        let searchButtons = [
            app.navigationBars.buttons["搜索"],
            app.navigationBars.buttons["Search"],
            app.buttons["搜索"],
            app.buttons["Search"],
        ]
        for button in searchButtons where button.exists && button.isHittable {
            button.tap()
            if search.waitForExistence(timeout: 2) { return search }
        }

        for _ in 0..<3 {
            app.swipeDown()
            if search.waitForExistence(timeout: 2) { return search }
        }

        XCTAssertTrue(search.waitForExistence(timeout: 5), "目录已显示但无法展开搜索框")
        return search
    }

    private func chooseRange(_ app: XCUIApplication, identifier: String, label: String) {
        let menu = app.buttons["detail.range.menu"]
        let byIdentifier = app.buttons[identifier]
        let byLabel = app.buttons["切换到\(label)"]
        // SwiftUI Menu 在滚动刚停下时偶发吞掉第一次 tap；此时 menu 仍 isHittable，选项却没有弹出。
        // 只在选项尚未出现时重试菜单点击（最多 3 次），成功路径不增加等待。
        for attempt in 0..<3 {
            if byIdentifier.exists {
                byIdentifier.tap()
                return
            }
            if byLabel.exists {
                byLabel.tap()
                return
            }
            XCTAssertTrue(menu.waitForExistence(timeout: 5), "找不到浏览范围菜单")
            XCTAssertTrue(menu.isHittable, "浏览范围菜单存在但不可点击")
            menu.tap()
            if byIdentifier.waitForExistence(timeout: 2) {
                byIdentifier.tap()
                return
            }
            if byLabel.exists {
                byLabel.tap()
                return
            }
            if attempt < 2 {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        XCTFail("找不到范围选项：\(label)")
    }

    private func openCatalogFromSettings(_ app: XCUIApplication) {
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置与导出"].waitForExistence(timeout: 10), "未进入设置")
        let entry = element(identifier: "settings.typeCatalog", in: app)
        if !scrollToHittable(entry, in: app, maxSwipes: 30) {
            XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 30, swipingUp: false), "设置中找不到类型目录入口")
        }
        entry.tap()
        XCTAssertTrue(app.navigationBars["全量类型目录"].waitForExistence(timeout: 10), "未进入类型目录")
    }

    private func openHeartRateDetail(_ app: XCUIApplication) {
        openCatalogFromSettings(app)
        let search = revealCatalogSearch(app)
        XCTAssertTrue(search.isHittable, "目录搜索框存在但不可点击")
        search.tap()
        search.typeText("HeartRate")
        if (search.value as? String) != "HeartRate" {
            // 真机可能正在用第三方输入法，typeText 会停在候选/未提交态。
            // 只有搜索框确实没接受输入时，才切到 Next keyboard（通常是 English US）后重试。
            let nextKeyboard = app.buttons["Next keyboard"].firstMatch
            if nextKeyboard.waitForExistence(timeout: 3) {
                nextKeyboard.tap()
                search.tap()
                search.typeText("HeartRate")
            }
        }
        XCTAssertEqual(search.value as? String, "HeartRate", "搜索框未接受 HeartRate（设备输入法可能仍未提交）")

        let row = element(identifier: "catalog.row.HKQuantityTypeIdentifierHeartRate", in: app)
        if row.waitForExistence(timeout: 5) {
            if !row.isHittable {
                scrollToHittable(row, in: app, maxSwipes: 2)
            }
            XCTAssertTrue(row.isHittable, "搜索后心率目录项不可点击")
            row.tap()
        } else {
            // 不同 iOS 版本可能把 NavigationLink 暴露为 cell；点击行内“心率”文本。
            let label = app.staticTexts["心率"].firstMatch
            XCTAssertTrue(label.waitForExistence(timeout: 5), "搜索 HeartRate 后找不到心率目录项")
            if !label.isHittable {
                scrollToHittable(label, in: app, maxSwipes: 2)
            }
            XCTAssertTrue(label.isHittable, "搜索后心率文本不可点击")
            label.tap()
        }
        XCTAssertTrue(app.navigationBars["心率"].waitForExistence(timeout: 10), "未进入心率详情")
    }

    func testDemoCatalogHeartRateDetailAndRangeSwitching() {
        let app = launchDemoApp()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10))
        assertBannerClearsNavigationBar(app, title: "状态")
        attachScreenshot(app, name: "overview-demo")

        openHeartRateDetail(app)
        assertBannerClearsNavigationBar(app, title: "心率")
        let banner = element(identifier: "mode.bannerText", in: app)
        let filter = element(identifier: "detail.filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 5), "找不到详情筛选按钮")
        XCTAssertFalse(banner.frame.intersects(filter.frame), "横幅覆盖详情筛选按钮")
        attachScreenshot(app, name: "detail-heart-rate-initial")

        // 选择全部范围后，等待详情页真实分页查询返回非零记录，而不是只验证菜单文字。
        chooseRange(app, identifier: "detail.range.all", label: "全部")

        let ledger = element(identifier: "detail.ledgerStored", in: app)
        XCTAssertTrue(scrollUntilExists(ledger, in: app, maxSwipes: 3), "未能滚动到台账已存样本")
        let ledgerCount = Self.integer(from: ledger)
        XCTAssertEqual(ledgerCount, 168, "演示台账应显示实际 168 条合成心率")

        let chartHeader = element(identifier: "detail.chartHeader", in: app)
        XCTAssertTrue(scrollToHittable(chartHeader, in: app, maxSwipes: 6), "未能滚动到数值图")
        attachScreenshot(app, name: "detail-heart-rate-chart")

        let loadedElement = element(identifier: "detail.loadedRecords", in: app)
        XCTAssertTrue(scrollUntilExists(loadedElement, in: app, maxSwipes: 8), "未能滚动到已加载记录")
        let loaded = waitForCount(identifier: "detail.loadedRecords", in: app, where: { $0 > 0 })
        XCTAssertNotNil(loaded, "详情查询未返回已加载记录")
        XCTAssertGreaterThan(loaded ?? 0, 0, "详情查询未返回非零合成记录")
        XCTAssertEqual(loaded, ledgerCount, "详情实际查询数量应与演示台账一致")

        let rawHeader = element(identifier: "detail.rawHeader", in: app)
        XCTAssertTrue(scrollToHittable(rawHeader, in: app, maxSwipes: 6), "未能滚动到原始明细")
        attachScreenshot(app, name: "detail-heart-rate-data")

        // 小时/月切换仍用真实查询结果辅助判断：小时窗口不应包含 14 天前的合成心率。
        let rangeMenu = app.buttons["detail.range.menu"]
        XCTAssertTrue(scrollToHittable(rangeMenu, in: app, maxSwipes: 10, swipingUp: false, requireFullViewport: true), "无法回到完整可见的浏览范围菜单")
        chooseRange(app, identifier: "detail.range.hour", label: "1 小时")
        XCTAssertTrue(app.buttons["detail.range.menu"].label.contains("1 小时"))

        let filtered = element(identifier: "detail.filteredCount", in: app)
        XCTAssertTrue(scrollUntilExists(filtered, in: app, maxSwipes: 2), "未能滚动到当前筛选计数")
        let hourCount = waitForCount(identifier: "detail.filteredCount", in: app, where: { $0 == 0 })
        XCTAssertEqual(hourCount, 0, "最近 1 小时不应包含历史合成心率")

        XCTAssertTrue(scrollToHittable(rangeMenu, in: app, maxSwipes: 10, swipingUp: false, requireFullViewport: true), "无法回到完整可见的浏览范围菜单")
        chooseRange(app, identifier: "detail.range.month", label: "1 月")
        XCTAssertTrue(app.buttons["detail.range.menu"].label.contains("1 月"))
        XCTAssertTrue(scrollUntilExists(filtered, in: app, maxSwipes: 2), "未能滚动到当前筛选计数")
        let monthCount = waitForCount(identifier: "detail.filteredCount", in: app, where: { $0 > 0 })
        XCTAssertGreaterThan(monthCount ?? 0, 0, "1 月范围应返回合成心率")
        attachScreenshot(app, name: "detail-heart-rate-month")
    }

    /// 011q-6：旧「睡眠」标签选择值回退到状态；无睡眠数据的固定样例仍可查看压力结果与自评，
    /// 待评不被回退吞掉，也不出现独立睡眠入口。演示数据只证明导航/呈现，不代替真机结论。
    func testDemoThreeTabLegacySleepSelectionFallsBackWithoutSleepData() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestLegacySleepTab"])

        let pendingEntry = element(identifier: "status.pending.enter", in: app)
        XCTAssertTrue(pendingEntry.waitForExistence(timeout: 10), "旧睡眠选择回退不应吞掉待评入口")
        XCTAssertFalse(app.tabBars.buttons["睡眠"].exists, "旧睡眠选择不得恢复已移除的睡眠标签")
        XCTAssertFalse(app.navigationBars["睡眠"].exists, "旧睡眠选择回退后不得出现睡眠页")
        XCTAssertTrue(scrollToHittable(pendingEntry, in: app, maxSwipes: 8), "旧睡眠选择回退后的待评入口不可点击")
        pendingEntry.tap()
        let pendingLevel = element(identifier: "status.pending.level.3", in: app)
        XCTAssertTrue(pendingLevel.waitForExistence(timeout: 10), "旧睡眠选择回退不应吞掉待评")
        resolvePendingFixtureIfPresent(app)

        XCTAssertEqual(
            app.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["状态", "自评", "设置"],
            "旧睡眠选择回退后应只有本版三栏"
        )
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "旧睡眠选择未回退到状态页")
        let home = element(identifier: "status.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 10), "旧睡眠选择回退后状态页为空")
        let current = element(identifier: "status.current.value", in: app)
        XCTAssertTrue(current.waitForExistence(timeout: 5), "无睡眠数据的固定样例仍应有压力结果")
        XCTAssertTrue(current.label.contains("明显偏离"), "固定样例的压力结果应正常呈现：\(current.label)")
        XCTAssertTrue(element(identifier: "status.current.compositeScore", in: app).exists, "无睡眠数据不应丢掉综合偏离分")
        let sleepEntries = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "sleep.")
        )
        XCTAssertEqual(sleepEntries.count, 0, "无睡眠数据的压力状态页不应出现独立睡眠页入口")
        attachScreenshot(app, name: "three-tabs-legacy-fallback-no-sleep-pressure")

        // 无睡眠数据时自评入口仍可达并能进入新建页；五档保存/不计入评分的完整链路沿用现有的自评与固定样例回归。
        app.tabBars.buttons["自评"].tap()
        XCTAssertTrue(app.navigationBars["自评"].waitForExistence(timeout: 10), "无睡眠数据时仍应能进入自评")
        let active = element(identifier: "rating.active.open", in: app)
        XCTAssertTrue(active.waitForExistence(timeout: 5), "无睡眠数据时仍应显示主动自评入口")
        XCTAssertTrue(scrollToHittable(active, in: app), "无睡眠数据时主动自评入口应可点击")
        active.tap()
        XCTAssertTrue(app.navigationBars["主动自评"].waitForExistence(timeout: 10), "无睡眠数据时未能打开主动自评新建页")
        XCTAssertTrue(element(identifier: "rating.active.level.3", in: app).waitForExistence(timeout: 5), "主动自评新建页缺少五档")
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["主动自评"].waitForNonExistence(timeout: 10), "取消应关闭主动自评新建页")
        app.tabBars.buttons["状态"].tap()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "从自评返回状态失败")
        XCTAssertTrue(current.waitForExistence(timeout: 5), "返回状态后压力结果应仍保留")
    }

    func testDemoSettingsAndExportAreExplicitlyBlocked() {
        let app = launchDemoApp()

        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置与导出"].waitForExistence(timeout: 10))
        assertBannerClearsNavigationBar(app, title: "设置与导出")
        let demoNotice = element(identifier: "settings.demoNotice", in: app)
        XCTAssertTrue(scrollUntilExists(demoNotice, in: app, maxSwipes: 30), "设置中找不到演示模式说明")
        attachScreenshot(app, name: "settings-demo")

        // 导出入口在设置页靠下，必须先滚动到可点击位置；不能用离屏元素的 exists 直接 tap。
        let exportCenter = element(identifier: "settings.exportCenter", in: app)
        if scrollToHittable(exportCenter, in: app, maxSwipes: 50) {
            exportCenter.tap()
        } else {
            let byLabel = app.buttons["导出中心"].firstMatch
            XCTAssertTrue(scrollToHittable(byLabel, in: app, maxSwipes: 50), "滚动后仍找不到导出中心入口")
            byLabel.tap()
        }

        XCTAssertTrue(app.navigationBars["导出中心"].waitForExistence(timeout: 10))
        assertBannerClearsNavigationBar(app, title: "导出中心")
        XCTAssertTrue(app.descendants(matching: .any)["export.demoNotice"].waitForExistence(timeout: 5))
        let generate = app.buttons["export.generate"]
        XCTAssertTrue(generate.waitForExistence(timeout: 5), "找不到生成导出按钮")
        XCTAssertFalse(generate.isEnabled, "演示模式不得允许真实导出")
        attachScreenshot(app, name: "export-demo-blocked")
    }

    /// 011j-3 手机自评统一留页确认：主动自评选档即存并留页，确认退出后回列表；已有记录回显、改档、补填、撤销、撤回与恢复。
    /// 演示模式的数据容器是内存的，因此进程重启后的持久化由磁盘容器单测覆盖，不在此冒充。
    func testSubjectiveRatingQuickSaveOptionalUndoWithdrawRestore() {
        let app = launchDemoApp()
        app.tabBars.buttons["自评"].tap()
        XCTAssertTrue(app.navigationBars["自评"].waitForExistence(timeout: 10), "未进入自评页")

        let openActive = element(identifier: "rating.active.open", in: app)
        XCTAssertTrue(scrollToHittable(openActive, in: app), "主动自评入口不可点击")
        openActive.tap()
        XCTAssertTrue(app.navigationBars["主动自评"].waitForExistence(timeout: 10), "主动自评未打开统一编辑页")

        let quick = element(identifier: "rating.active.level.3", in: app)
        XCTAssertTrue(scrollToHittable(quick, in: app), "自评五档宫格不可点击")
        quick.tap()
        XCTAssertTrue(quick.isSelected, "点选后的压力档未选中")
        XCTAssertTrue(app.navigationBars["主动自评"].exists, "点选五档后不应自动进入详情")
        let activeNotice = element(identifier: "rating.active.notice", in: app)
        XCTAssertTrue(activeNotice.waitForExistence(timeout: 5), "选档保存后缺少留页提示")
        XCTAssertEqual(activeNotice.label, "心理压力已保存", "选档后应提示心理压力已保存")
        XCTAssertTrue(element(identifier: "rating.active.detailsTitle", in: app).exists, "选档后应留在编辑页并显示详细自评")
        attachScreenshot(app, name: "rating-active-editor-after-level-save")

        let physical = element(identifier: "rating.active.physical.4", in: app)
        XCTAssertTrue(scrollToHittable(physical, in: app, maxSwipes: 10), "找不到身体疲劳选填档")
        physical.tap()
        XCTAssertTrue(physical.isSelected, "身体疲劳档未选中")

        let mental = element(identifier: "rating.active.mental.2", in: app)
        XCTAssertTrue(scrollToHittable(mental, in: app, maxSwipes: 10), "找不到精神疲劳选填档")
        mental.tap()
        XCTAssertTrue(mental.isSelected, "精神疲劳档未选中")

        let factor = element(identifier: "rating.active.factor.sleepDeprivation", in: app)
        XCTAssertTrue(scrollToHittable(factor, in: app, maxSwipes: 12), "找不到默认常用因素")
        factor.tap()
        XCTAssertTrue(factor.isSelected, "因素未选中")
        XCTAssertTrue(app.staticTexts["时间未知"].firstMatch.waitForExistence(timeout: 5), "新选因素应显示时间未知")
        attachScreenshot(app, name: "rating-active-editor-factor-unknown-time")

        // 011j-3：选填项即时写入同一条记录；确认退出关闭编辑页并回到列表。
        let activeConfirm = element(identifier: "rating.active.confirmExit", in: app)
        XCTAssertTrue(activeConfirm.isEnabled, "已选档并保存后确认退出应可用")
        XCTAssertTrue(activeConfirm.isHittable, "确认退出应固定在底部可直接点击")
        activeConfirm.tap()
        XCTAssertTrue(app.navigationBars["主动自评"].waitForNonExistence(timeout: 10), "确认退出后编辑页应关闭")
        XCTAssertTrue(app.navigationBars["自评"].waitForExistence(timeout: 10), "未能返回自评列表")
        XCTAssertTrue(app.staticTexts["身体疲劳：压力较大"].firstMatch.waitForExistence(timeout: 5), "退出详情后身体疲劳丢失")
        XCTAssertTrue(app.staticTexts["精神疲劳：轻微压力"].firstMatch.exists, "退出详情后精神疲劳丢失")
        XCTAssertTrue(app.staticTexts["因素：睡眠不足"].firstMatch.exists, "退出详情后因素丢失")

        let row = element(identifier: "rating.history.row", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5), "返回后找不到刚保存的自评")
        row.tap()
        XCTAssertTrue(app.navigationBars["自评详情"].waitForExistence(timeout: 10), "无法重新进入自评详情")

        let stress4 = element(identifier: "rating.detail.stress.4", in: app)
        XCTAssertTrue(scrollToHittable(stress4, in: app, maxSwipes: 12, swipingUp: false), "重新进入后找不到压力四档")
        stress4.tap()
        XCTAssertTrue(stress4.isSelected, "修改压力档后未选中")
        XCTAssertTrue(app.staticTexts["记录版本 5 · 5 条变更历史"].firstMatch.exists, "修改应追加变更关系，而不是覆盖历史")

        let undo = element(identifier: "rating.detail.undo", in: app)
        XCTAssertTrue(scrollToHittable(undo, in: app, maxSwipes: 14), "找不到撤销上次修改按钮")
        undo.tap()
        let stressAfterUndo = element(identifier: "rating.detail.stress.3", in: app)
        XCTAssertTrue(scrollToHittable(stressAfterUndo, in: app, maxSwipes: 20, swipingUp: false), "撤销后未找到原压力档")
        XCTAssertTrue(stressAfterUndo.isSelected, "撤销未恢复上一档压力")
        XCTAssertTrue(scrollToHittable(undo, in: app, maxSwipes: 14), "撤销后找不到撤销按钮")
        XCTAssertFalse(undo.isEnabled, "连续撤销应以一次修改为限")

        let withdraw = element(identifier: "rating.detail.withdraw", in: app)
        XCTAssertTrue(scrollToHittable(withdraw, in: app, maxSwipes: 14), "找不到撤回按钮")
        withdraw.tap()
        XCTAssertTrue(app.staticTexts["撤回这条自评？"].waitForExistence(timeout: 5), "撤回确认未出现")
        app.buttons["撤回"].firstMatch.tap()
        let withdrawnNote = app.staticTexts["已撤回：记录和变更历史仍保留；可点底部恢复。"].firstMatch
        XCTAssertTrue(scrollUntilExists(withdrawnNote, in: app, maxSwipes: 20, swipingUp: false), "撤回后未显示保留历史提示")
        attachScreenshot(app, name: "rating-detail-withdrawn")
        let restore = element(identifier: "rating.detail.restore", in: app)
        XCTAssertTrue(scrollToHittable(restore, in: app, maxSwipes: 20), "撤回后未出现恢复按钮")
        restore.tap()
        XCTAssertTrue(withdraw.waitForExistence(timeout: 5), "恢复后未回到可编辑的撤回状态")
        let restoredStress = element(identifier: "rating.detail.stress.3", in: app)
        // 011h-2 回归：此页恢复后从右侧留白向下拖会让滚动位置在恢复后的两级内容之间来回跳动。
        // 保持既有自评页行为：向下回顶部用系统 swipeDown（此前 011j-3 全程由此通过）。
        if !(restoredStress.exists && restoredStress.isHittable) {
            for _ in 0..<20 {
                app.swipeDown()
                if restoredStress.exists && restoredStress.isHittable { break }
            }
        }
        XCTAssertTrue(restoredStress.exists && restoredStress.isHittable, "恢复后无法滚回顶部")
        XCTAssertFalse(withdrawnNote.exists, "恢复后仍显示已撤回")

        // 011u：演示模式启动后状态页已有当天已记录判断；候选不得自动关联，点选后才写，且可解除。
        let linkHeading = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "关联当时的状态判断")).firstMatch
        XCTAssertTrue(scrollUntilExists(linkHeading, in: app, maxSwipes: 20), "自评详情缺少可选的状态判断关联一节")
        XCTAssertFalse(element(identifier: "rating.detail.judgment.linked", in: app).exists, "未点选前不应自动写关联")
        let detailConfirm = element(identifier: "rating.detail.confirmExit", in: app)
        let candidate = element(identifier: "rating.detail.judgment.candidate.0", in: app)
        XCTAssertTrue(scrollToHittable(candidate, in: app, maxSwipes: 12, above: detailConfirm), "已有当天已记录判断时应显示需主动点选的候选")
        attachScreenshot(app, name: "rating-detail-judgment-link-candidate")
        candidate.tap()
        let linked = element(identifier: "rating.detail.judgment.linked", in: app)
        XCTAssertTrue(scrollUntilExists(linked, in: app, maxSwipes: 6, swipingUp: false), "点选候选后未显示已关联")
        attachScreenshot(app, name: "rating-detail-judgment-link-linked")
        let unlink = element(identifier: "rating.detail.judgment.unlink", in: app)
        XCTAssertTrue(scrollToHittable(unlink, in: app, maxSwipes: 8, above: detailConfirm), "已关联后缺少解除关联按钮")
        unlink.tap()
        XCTAssertTrue(element(identifier: "rating.detail.judgment.candidate.0", in: app).waitForExistence(timeout: 5), "解除关联后应重新显示可选候选")
        XCTAssertFalse(element(identifier: "rating.detail.judgment.linked", in: app).exists, "解除后仍显示已关联")
        attachScreenshot(app, name: "rating-detail-judgment-link-unlinked")
    }

    /// 011r-4：HRV 超过 4 小时仍按实际采样龄计权；仅过期时紧邻当前状态显示原采样时刻，新鲜样例不提示。
    func testPhoneStatusWarnsOnlyWhenStaleHRVStillParticipates() {
        let freshApp = launchDemoApp(extraArguments: ["-UITestStatusFixture"])
        XCTAssertTrue(element(identifier: "status.current.value", in: freshApp).waitForExistence(timeout: 20), "新鲜 HRV 固定样例未加载当前状态")
        XCTAssertFalse(element(identifier: "status.current.hrvStaleWarning", in: freshApp).exists, "新鲜 HRV 不应显示过期提示")
        freshApp.terminate()

        let staleApp = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusStaleHRVFixture"])
        // 接在长烟测后再冷启动固定样例时，状态页加载可能晚于 TabBar 超过 20 秒。
        // 先等当前状态本身出现，避免把应用尚未加载完误判成缺少过期提示。
        let staleCurrent = element(identifier: "status.current.value", in: staleApp)
        XCTAssertTrue(staleCurrent.waitForExistence(timeout: 30), "过期 HRV 固定样例未加载当前状态")
        let warning = element(identifier: "status.current.hrvStaleWarning", in: staleApp)
        XCTAssertTrue(warning.waitForExistence(timeout: 10), "HRV 超过 4 小时仍计权时，当前状态旁应有过期提示")
        XCTAssertEqual(warning.label, "HRV 数据已过期，仍参与计算", "011r-4 过期但参与计算的提示文案不符")
        let detail = element(identifier: "status.current.hrvStaleWarningDetail", in: staleApp)
        XCTAssertTrue(detail.exists, "011r-4 过期提示应同时显示原始 HRV 采样时间与实际采样龄")
        XCTAssertTrue(detail.label.contains("原 HRV 采样时间：") && detail.label.contains("10:29") && detail.label.contains("采样龄 24 小时") && detail.label.contains("按实际采样龄平滑计权"), "011r-4 过期提示未显示原始采样时刻或实际采样龄：" + detail.label)
        XCTAssertTrue(staleCurrent.exists, "HRV 过期仍参与计算时，不应把当前状态误写为数据不足")
        attachScreenshot(staleApp, name: "phone-status-stale-hrv-still-weighted")
    }

    /// 011g 手机状态首页：待评先于详情、保存后七模块可见、一条共享时间轴、周期切换与分母/断线文案。
    func testPhoneStatusHomePendingFirstSevenModulesTimelineAndPeriods() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusRegressionProbe"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "未进入手机状态首页")
        XCTAssertFalse(app.segmentedControls.buttons["生理状态"].exists, "011h-2 已取消状态页独立每日回顾：不应再有生理状态分段")
        XCTAssertFalse(app.segmentedControls.buttons["每日回顾"].exists, "011h-2 已取消状态页独立每日回顾分段")
        XCTAssertFalse(element(identifier: "status.segment", in: app).exists, "011h-2 状态页不应保留旧分段控件")

        let initialHome = element(identifier: "status.home", in: app)
        XCTAssertTrue(initialHome.waitForExistence(timeout: 20), "固定样例的状态首页未加载")
        let initialCurrent = element(identifier: "status.current.value", in: app)
        XCTAssertTrue(initialCurrent.waitForExistence(timeout: 10), "011q-7 状态首页应先显示当前生理状态")
        XCTAssertTrue(initialCurrent.label.contains("明显偏离"), "011q-7 状态首页当前生理状态不符：\(initialCurrent.label)")
        let physiologyScope = element(identifier: "status.current.scope", in: app)
        XCTAssertTrue(physiologyScope.exists, "011q-7 应明确区分生理偏离与心理压力自评")
        XCTAssertTrue(physiologyScope.label.contains("生理偏离") && physiologyScope.label.contains("不是心理压力分数") && physiologyScope.label.contains("五档自评"), "生理偏离与心理压力说明不完整：\(physiologyScope.label)")
        XCTAssertTrue(element(identifier: "status.current.compositeScore", in: app).exists, "011q-7 首屏仍应保留综合偏离分")
        let topComparisonRow = element(identifier: "status.comparison.row.heartRate.7", in: app)
        XCTAssertTrue(topComparisonRow.exists, "011q-7 首屏仍应保留心率 7 天方向评分条")
        XCTAssertLessThan(initialCurrent.frame.minY, topComparisonRow.frame.minY, "011q-7 当前生理状态和综合偏离分必须显示在方向评分条之前")
        let pendingEntry = element(identifier: "status.pending.enter", in: app)
        XCTAssertTrue(pendingEntry.waitForExistence(timeout: 5), "011q-7 首页应有未处理待评入口")
        XCTAssertEqual(element(identifier: "status.pending.title", in: app).label, "待评提醒")
        let activeEpisode = element(identifier: "status.activeEpisode.title", in: app)
        XCTAssertTrue(activeEpisode.exists, "011q-7 首页应有当前偏离事件入口")
        let pendingLevel = element(identifier: "status.pending.level.3", in: app)
        XCTAssertFalse(pendingLevel.exists, "011q-7 未点入口前不得自动打开待评编辑页")
        attachScreenshot(app, name: "phone-status-conditional-home")
        XCTAssertTrue(scrollToHittable(pendingEntry, in: app, maxSwipes: 8), "011q-7 首页待评入口不可点击")
        pendingEntry.tap()
        XCTAssertTrue(pendingLevel.waitForExistence(timeout: 10), "点选待评入口后应显示五档编辑页")
        attachScreenshot(app, name: "phone-status-pending-first")
        XCTAssertTrue(scrollToHittable(pendingLevel, in: app), "待评界面缺少可点击的五档宫格")
        pendingLevel.tap()
        let pendingConfirm = element(identifier: "status.pending.confirmExit", in: app)
        XCTAssertTrue(pendingConfirm.waitForExistence(timeout: 5), "选档后缺少固定确认退出")
        XCTAssertTrue(pendingConfirm.isEnabled, "选档保存后确认退出应可用")
        pendingConfirm.tap()
        XCTAssertTrue(pendingConfirm.waitForNonExistence(timeout: 10), "确认退出后应离开待评编辑页")

        let home = element(identifier: "status.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 10), "点选一档保存后未进入七模块详情")
        let current = element(identifier: "status.current.value", in: app)
        XCTAssertTrue(current.waitForExistence(timeout: 5), "保存后缺少当前状态")
        XCTAssertTrue(current.label.contains("明显偏离"), "固定样例当前状态应为明显偏离：\(current.label)")
        XCTAssertTrue(current.label.contains("偏高"), "固定样例应有偏高方向：\(current.label)")
        XCTAssertTrue(element(identifier: "status.fixtureBanner", in: app).exists, "固定样例应明确标注合成数据")
        let topStatusBeforeSlider = current.label
        let derivationProbe = element(identifier: "status.regressionProbe", in: app)
        XCTAssertTrue(derivationProbe.exists, "011q-2 回归探针应显示派生代次")
        let derivationsBeforeInteraction = derivationProbe.value as? String
        XCTAssertTrue((derivationsBeforeInteraction ?? "").contains("derives="), "派生代次应在既有探针的 value 中暴露")
        let gapCaption = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "有断线")).firstMatch
        XCTAssertTrue(scrollUntilExists(gapCaption, in: app, maxSwipes: 3), "心率曲线应注明有断线且不补零")
        attachScreenshot(app, name: "phone-status-home-current")

        let curveCaption = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "心率曲线 · 次/分")).firstMatch
        XCTAssertTrue(curveCaption.exists, "缺少心率曲线范围与图例说明")
        XCTAssertTrue(curveCaption.label.contains("超过 15 分钟无新样本即断线"), "011q-4 图说明应保留断线阈值并缩短：" + curveCaption.label)
        XCTAssertFalse(curveCaption.label.contains("浅蓝底＝"), "011q-4 图例应改用独立图例而非长句：" + curveCaption.label)
        XCTAssertFalse(curveCaption.label.contains("P10") || curveCaption.label.contains("P90"), "011q-4 图卡不应再出现百分位代号：" + curveCaption.label)

        // 011q-5：同一快照分心率与 SDNN 两组，各三周期一行，共用 −100 / 0 / +100 方向刻度；顶部另列综合偏离分。
        let comparisonTitle = element(identifier: "status.comparison.title", in: app)
        XCTAssertTrue(comparisonTitle.exists, "当前对比缺少独立标题")
        XCTAssertEqual(comparisonTitle.label, "当前对比")
        let comparisonSnapshot = element(identifier: "status.comparison.snapshot", in: app)
        XCTAssertTrue(comparisonSnapshot.exists, "当前对比标题应带快照时间")
        XCTAssertTrue(comparisonSnapshot.label.hasPrefix("快照 ") && comparisonSnapshot.label.contains("10:30"), "当前对比快照时间不符：" + comparisonSnapshot.label)
        let originalComposite = element(identifier: "status.current.compositeScore", in: app)
        XCTAssertTrue(originalComposite.exists, "011q-5 顶部应另列综合偏离分")
        XCTAssertEqual(originalComposite.label, "综合偏离分 93.1 分", "综合偏离分应无符号且保留一位小数")
        let axisHint = element(identifier: "status.comparison.axisHint", in: app)
        XCTAssertTrue(axisHint.exists, "011q-5 缺少双指标共用方向刻度说明")
        XCTAssertTrue(axisHint.label.contains("共用方向刻度 −100 / 0 / +100"), "方向刻度说明不完整：" + axisHint.label)
        XCTAssertTrue(axisHint.label.contains("SDNN 不反转，异向不抵消"), "方向条应说明 SDNN 不反转：" + axisHint.label)
        let axis = element(identifier: "status.comparison.axis", in: app)
        XCTAssertEqual(axis.label, "共用方向评分刻度：−100、0、+100，零点居中", "双指标应共用一条居中的正负方向轴")
        for (identifier, title) in [("status.comparison.group.heartRate", "心率"), ("status.comparison.group.hrvSDNN", "心率变异性 SDNN")] {
            let group = element(identifier: identifier, in: app)
            XCTAssertTrue(group.exists, "011q-5 当前对比缺少指标分组：" + title)
            XCTAssertEqual(group.label, title, "011q-5 指标分组标题不符：" + group.label)
        }
        let heartGroupHeader = element(identifier: "status.comparison.groupHeader.heartRate", in: app)
        XCTAssertTrue(heartGroupHeader.exists, "011q-5 心率组缺少原读数、单位与采样时间")
        XCTAssertTrue(heartGroupHeader.label.hasPrefix("最新读数 96 次/分 · 采样 ") && heartGroupHeader.label.contains("10:29") && heartGroupHeader.label.hasSuffix(" · 当前可用"), "011q-5 心率组头不符：" + heartGroupHeader.label)
        let sdnnGroupHeader = element(identifier: "status.comparison.groupHeader.hrvSDNN", in: app)
        XCTAssertTrue(sdnnGroupHeader.exists, "011q-5 SDNN 组缺少原读数、单位与采样时间")
        XCTAssertTrue(sdnnGroupHeader.label.hasPrefix("最新读数 67.5 毫秒 · 采样 ") && sdnnGroupHeader.label.contains("10:29") && sdnnGroupHeader.label.hasSuffix(" · 当前可用"), "011q-5 SDNN 组头不符：" + sdnnGroupHeader.label)
        let expectedComparison: [(String, String, String, String, String)] = [
            ("status.comparison.row.heartRate.7", "心率", "7 天", "+92.5 分", "92.5%"),
            ("status.comparison.row.heartRate.30", "心率", "30 天", "+92.5 分", "92.5%"),
            ("status.comparison.row.heartRate.90", "心率", "90 天", "+92.5 分", "92.5%"),
            ("status.comparison.row.hrvSDNN.7", "心率变异性 SDNN", "7 天", "+93.1 分", "93.1%"),
            ("status.comparison.row.hrvSDNN.30", "心率变异性 SDNN", "30 天", "+93.7 分", "93.7%"),
            ("status.comparison.row.hrvSDNN.90", "心率变异性 SDNN", "90 天", "+93.7 分", "93.7%"),
        ]
        for (identifier, title, lookback, signed, percent) in expectedComparison {
            let row = element(identifier: identifier, in: app)
            XCTAssertTrue(row.exists, "011q-5 当前对比缺少 " + title + " · " + lookback + " 行")
            let expectedLabel = title + " · " + lookback + "：明显偏离（偏高） · " + signed
                + "。方向评分条：偏高，" + signed + "，从零点向右，条长占半轴 " + percent
                + "；共用刻度 −100 到 +100，零点居中。"
            XCTAssertEqual(row.label, expectedLabel, "011q-5 周期分、方向符号或条形说明不符：" + row.label)
        }
        let legacyComparisonRow = element(identifier: "status.comparison.row.30", in: app)
        XCTAssertFalse(legacyComparisonRow.exists, "011q-5 不应继续显示旧版只有心率的对比行")
        let overallSummary = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "心率与 SDNN 的综合评分出现明显偏离")).firstMatch
        XCTAssertTrue(overallSummary.exists, "当前结论应说明为心率与 SDNN 的综合评分")

        let slider = element(identifier: "status.timeline.slider", in: app)
        XCTAssertTrue(scrollToHittable(slider, in: app, maxSwipes: 4, swipingUp: false) || scrollToHittable(slider, in: app, maxSwipes: 4), "当前状态卡缺少同一范围的时间轴滑块")
        let selected = element(identifier: "status.timeline.selected", in: app)
        XCTAssertTrue(selected.exists, "时间轴缺少所选时刻文字")
        let textBefore = selected.label

        // 011q：不再把当前状态说成候选/待评估。011q-3：历史图改用独立滑块和所选时间；
        // 移动指标滑块不再改变历史选点，顶部当前判定始终固定。
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "待评估")).firstMatch.exists, "011q 已取消待评估")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "候选状态")).firstMatch.exists, "011q 已取消候选状态")
        let historyModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(historyModule, in: app, maxSwipes: 3), "011q 缺少历史状态趋势图模块")
        let historyChart = element(identifier: "status.history.chart", in: app)
        XCTAssertTrue(historyChart.waitForExistence(timeout: 5), "缺少历史状态趋势图")
        XCTAssertTrue(historyChart.label.contains("21 个有效状态点"), "固定样例默认 6 小时窗应含 21 个有效状态点（实时与补算合并）：" + historyChart.label)
        XCTAssertTrue(historyChart.label.contains("实时与只读补算合并") && historyChart.label.contains("按终点状态着色"), "历史图应声明合并来源与终点着色：" + historyChart.label)
        XCTAssertTrue(historyChart.label.contains("不画灰点灰线、不插值") && historyChart.label.contains("另有 2 个证据不足时点，仅断线不显示"), "历史图应声明证据不足断线规则：" + historyChart.label)
        XCTAssertTrue(historyChart.label.contains("最新 明显偏离 10:30"), "默认游标应在最新有效时点 10:30：" + historyChart.label)
        let historySelected = element(identifier: "status.history.selected", in: app)
        XCTAssertTrue(historySelected.exists, "历史状态趋势图缺少所选时点记录")
        XCTAssertTrue(historySelected.label.contains("所选时点已记录：明显偏离"), "默认应显示已记录的明显偏离：" + historySelected.label)
        XCTAssertTrue(historySelected.label.contains("来源 实时") && historySelected.label.contains("记录时间") && historySelected.label.contains("10:30"), "历史应显示来源与记录时间：" + historySelected.label)
        XCTAssertFalse(historySelected.label.contains("计算时间"), "实时点不能显示成补算")
        let historySlider = element(identifier: "status.history.slider", in: app)
        let historySelectedTime = element(identifier: "status.history.selectedTime", in: app)
        XCTAssertTrue(historySlider.waitForExistence(timeout: 5), "011q-3 历史图下方应有独立滑块")
        XCTAssertTrue(historySelectedTime.exists, "011q-3 历史图下方应紧邻所选时间")
        XCTAssertTrue(historySelectedTime.label.contains("10:30"), "历史滑块默认选最新 10:30：\(historySelectedTime.label)")
        XCTAssertTrue((historySlider.value as? String ?? "").contains("10:30"), "历史滑块默认值也应为最新 10:30")
        let historySelectedBeforeMainSlider = historySelected.label
        let historyTimeBeforeMainSlider = historySelectedTime.label
        let historySliderValueBeforeMain = historySlider.value as? String
        attachScreenshot(app, name: "phone-status-011q-history-trend")

        // v1.2：不开任何折叠也能直接看到三个指标行；呼吸频率只采集，不作为在线判定行。
        // DisclosureGroup 会把标签合成一个无障碍按钮（子 Text 的 identifier 不单独可见），
        // 所以直接读取折叠按钮的组合 label：它包含名称、值、单位和新鲜度。
        // 展开后 DisclosureGroup 会把子内容的 identifier 都覆盖为外层值，Any.firstMatch 会变成
        // 图表/静态文字而不是可点的标题 Button；这里固定限定 buttons，折叠时才能点回头部。
        let heartValue = app.buttons.matching(identifier: "status.metricDisclosure.heartRate").firstMatch
        let sdnnValue = app.buttons.matching(identifier: "status.metricDisclosure.hrvSDNN").firstMatch
        let rmssdValue = app.buttons.matching(identifier: "status.metricDisclosure.hrvRMSSD").firstMatch
        // v1.2 的三行自身就紧贴滑块下方：XCUI 的可访问性树在滚到滑块后已包含它们，
        // 不必先把滑块滚出屏幕再去找；否则滑块虽然仍在树里，合成拖动可能落空。
        XCTAssertTrue(heartValue.exists, "滑块下方应直接显示心率行")
        XCTAssertTrue(sdnnValue.exists, "滑块下方应直接显示 SDNN 行")
        XCTAssertTrue(rmssdValue.exists, "滑块下方应直接显示 RMSSD 行")
        XCTAssertTrue(heartValue.label.contains("次/分"), "心率行应有值及单位：\(heartValue.label)")
        XCTAssertTrue(sdnnValue.label.contains("毫秒") && rmssdValue.label.contains("毫秒"), "HRV 两行应有值及单位")
        XCTAssertFalse(element(identifier: "status.metricRow.respiratoryRate", in: app).exists, "呼吸频率不应进入在线判定行")
        let heartBeforeSlider = heartValue.label
        let sliderValueBefore = slider.value as? String
        // DEF-011-003 默认六小时窗：0.9 可能落在 09:20（最早样本 09:30 之前，心率行显示无读数）。
        // 先调 0.9 验证选点随滑块变化；若该时刻无样本，再试靠后的位置，直到心率行真正有采样时间。
        XCTAssertTrue(scrollSliderIntoSafeBand(slider, in: app),
                      "调整前滑块须完整位于导航栏与标签栏之间，不能被标签栏遮住：\(slider.frame)，标签栏上沿 \(app.tabBars.firstMatch.frame.minY)")
        slider.adjust(toNormalizedSliderPosition: 0.9)
        XCTAssertNotEqual(slider.value as? String, sliderValueBefore, "调整后滑块位置应变化")
        let selectedChanged = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", textBefore),
            object: selected
        )
        XCTAssertEqual(XCTWaiter.wait(for: [selectedChanged], timeout: 3), .completed, "调整趋势图滑块后选中时刻应变化：当前 \(selected.label)，滑块 \(String(describing: slider.value))")
        let heartChanged = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", heartBeforeSlider),
            object: heartValue
        )
        XCTAssertEqual(XCTWaiter.wait(for: [heartChanged], timeout: 3), .completed, "调整滑块后心率行数值应跟着所选时点变化：\(heartValue.label)")
        XCTAssertEqual(current.label, topStatusBeforeSlider, "顶部现在判定不应随滑块改变")
        XCTAssertEqual(historySelected.label, historySelectedBeforeMainSlider, "011q-3：移动指标滑块不得改历史所选记录")
        XCTAssertEqual(historySelectedTime.label, historyTimeBeforeMainSlider, "011q-3：移动指标滑块不得改历史所选时间")
        XCTAssertEqual(historySlider.value as? String, historySliderValueBeforeMain, "011q-3：移动指标滑块不得改历史滑块位置")
        if !heartValue.label.contains("采样时间") || heartValue.label == heartBeforeSlider {
            var sampledPosition: CGFloat? = nil
            for candidate in [0.94, 0.93, 0.92, 0.91] as [CGFloat] {
                let selectedBeforeAttempt = selected.label
                slider.adjust(toNormalizedSliderPosition: candidate)
                let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", selectedBeforeAttempt), object: selected)
                guard XCTWaiter.wait(for: [moved], timeout: 3) == .completed else { continue }
                let heartBeforeAttempt = heartValue.label
                let heartMoved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", heartBeforeAttempt), object: heartValue)
                _ = XCTWaiter.wait(for: [heartMoved], timeout: 3)
                if heartValue.label.contains("采样时间") && heartValue.label != heartBeforeSlider {
                    sampledPosition = candidate
                    break
                }
            }
            XCTAssertNotNil(sampledPosition, "六小时窗口内应能选到有采样的心率时点：\(heartValue.label)")
        }

        // 展开一行即可看到整条曲线；竖线游标与同一个滑块联动。
        XCTAssertTrue(scrollToHittable(heartValue, in: app, maxSwipes: 4), "找不到心率行展开入口")
        heartValue.tap()
        // DisclosureGroup 展开后的 Canvas 标识没有作为独立 XCUI 元素暴露；
        // 它的 accessibilityLabel 含“游标 HH:mm”，按其可见语义断言同一张图。
        let heartChart = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "游标", "心率曲线")).firstMatch
        XCTAssertTrue(scrollUntilExists(heartChart, in: app, maxSwipes: 2), "展开心率行后未出现带竖线游标的整条趋势图")
        let chartBefore = heartChart.label
        XCTAssertTrue(chartBefore.contains("游标"), "展开图应有竖线游标语义：\(chartBefore)")
        // 011q-4：图例改为「采样」「所选时间」「前 4 小时」与「个人常见范围」，不再显示 P 代号。
        for legend in ["采样", "所选时间", "前 4 小时"] {
            let item = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", legend)).firstMatch
            XCTAssertTrue(scrollUntilExists(item, in: app, maxSwipes: 2), "011q-4 展开图缺少图例「\(legend)」")
        }
        let bandLegend = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "个人常见范围：")).firstMatch
        XCTAssertFalse(bandLegend.exists, "011r-1 已停用 011s 百分位个人带，不应再显示个人常见范围图例")

        let sampledCaption = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "采样时间")).firstMatch
        XCTAssertTrue(scrollUntilExists(sampledCaption, in: app, maxSwipes: 2), "展开心率行后应显示所选时间、采样时间与有效期状态")
        XCTAssertTrue(sampledCaption.label.contains("所选时间") && sampledCaption.label.contains("采样时间"), "011q-4 选点应同时标出所选时间与采样时间：\(sampledCaption.label)")
        XCTAssertTrue(sampledCaption.label.contains("有效") || sampledCaption.label.contains("已过期") || sampledCaption.label.contains("无读数"), "011q-4 有效期只标有效、已过期或无读数：\(sampledCaption.label)")
        XCTAssertFalse(sampledCaption.label.contains("按采样时间计龄"), "011q-4 图卡不应再显示长段计龄说明：\(sampledCaption.label)")
        // 展开后只用 isHittable 会误判：滑块中心压到 TabBar 时 adjust 会把触摸落到 tab。
        // 改用实际 frame 确认滑块完整位于导航栏与标签栏之间，再记录“调整前”的选中文字。
        XCTAssertTrue(scrollSliderIntoSafeBand(slider, in: app),
                      "滚动后滑块应完整露出并被允许操作：\(slider.frame)，标签栏上沿 \(app.tabBars.firstMatch.frame.minY)")
        let selectedBeforeCursorMove = selected.label
        let sliderBeforeCursorMove = slider.value as? String
        // 默认六小时窗的 .5 落在 07:15，当日还没有样本，三周期基线只会显示无合格窗。
        // 用靠右的另一位置验证竖线跟着移动，同时保留有样本和可计算基线的时段。
        // XCUITest 的归一化位置在六小时窗右端有取整与边界吸附，同一次 .92 在不同运行里
        // 可能落在 09:20 或 10:30（初始时刻）。逐个候选尝试，直到所选时刻不同于初始值，
        // 且滚动回图后仍有三周期基线；不降低「第二次拖动要改变所选时刻」的断言。
        let initialClock = textBefore.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        XCTAssertFalse(initialClock.isEmpty, "初始时刻标签应含 HH:mm：\(textBefore)")
        var movedToDistinctValidClock = false
        var sawSliderValueChange = false
        for candidate in [0.92, 0.91, 0.90, 0.94, 0.93, 0.89, 0.88, 0.87, 0.86] as [CGFloat] {
            if !scrollSliderIntoSafeBand(slider, in: app) { continue }
            let selectedBeforeAttempt = selected.label
            let sliderBeforeAttempt = slider.value as? String
            slider.adjust(toNormalizedSliderPosition: candidate)
            if (slider.value as? String) != sliderBeforeAttempt { sawSliderValueChange = true }
            let cursorSelectionChanged = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label != %@", selectedBeforeAttempt),
                object: selected
            )
            guard XCTWaiter.wait(for: [cursorSelectionChanged], timeout: 3) == .completed else { continue }
            let candidateClock = selected.label.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            if candidateClock.isEmpty || candidateClock == initialClock { continue }
            guard scrollUntilExists(heartChart, in: app, maxSwipes: 4) else { continue }
            if heartChart.label.components(separatedBy: "中位数：").count - 1 == 3 {
                movedToDistinctValidClock = true
                break
            }
        }
        XCTAssertTrue(sawSliderValueChange, "滚动回同一滑块后调整归一化位置应改变：\(String(describing: sliderBeforeCursorMove)) → \(String(describing: slider.value))")
        XCTAssertTrue(movedToDistinctValidClock, "两次拖动后所选时刻应不同于初始 \(initialClock) 且有三周期基线：\(selected.label)")
        // 上一步为了真正拖动滑块会向上滚回控件，展开的整条曲线可能已离开无障碍树。
        // 重新滚到曲线后再读取 label，不能拿滚走前早已失效的元素快照当断言对象。
        XCTAssertTrue(scrollUntilExists(heartChart, in: app, maxSwipes: 4), "移动滑块后无法滚回已展开的趋势图")
        XCTAssertNotEqual(heartChart.label, chartBefore, "移动同一个滑块后展开图的竖线游标应移动：\(heartChart.label)")
        XCTAssertTrue(heartChart.label.contains("游标"), "展开的图仍应带有竖线游标语义：\(heartChart.label)")
        XCTAssertEqual(current.label, topStatusBeforeSlider, "移动滑块后顶部现在判定仍不应改变")
        attachScreenshot(app, name: "phone-status-v12-metric-cursor")

        // 011q-12：每条动态基线独立成组，图例多行、公共所选时刻只出现一次；图下不再重复规则摘要。
        let dynamicRuleVersion = "011q8-timed-baseline-v1"
        let selectedClock = selected.label.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        XCTAssertFalse(selectedClock.isEmpty, "所选时刻标签应含 HH:mm：\(selected.label)")
        XCTAssertNotEqual(selectedClock, initialClock, "两次拖动后所选时刻应不同于初始时刻")

        func dynamicSection(_ label: String) -> String {
            guard let range = label.range(of: "所选时刻：") else { return "" }
            return String(label[range.lowerBound...])
        }
        func assertGroupedChartAccessibility(_ label: String, unit: String) {
            XCTAssertFalse(label.contains("当前快照基线"), "应移除旧整图快照基线说法：\(label)")
            XCTAssertFalse(label.contains("·"), "动态基线读屏应以独立语句分组，不用「·」串接：\(label)")
            XCTAssertEqual(label.components(separatedBy: "所选时刻：").count - 1, 1, "一张图只在基线开始处显示一次公共所选时刻：\(label)")
            XCTAssertTrue(label.contains(" \(selectedClock):"), "所选时刻到秒且随当前控件时刻更新：\(label)")
            let ordered = [("7", "实线"), ("30", "长虚线"), ("90", "点线")]
            var positions: [String.Index] = []
            for (lookback, style) in ordered {
                let marker = "\(lookback) 天基线，线型：\(style)"
                guard let range = label.range(of: marker) else {
                    XCTFail("动态基线应按周期与线型独立成组：缺少「\(marker)」；\(label)")
                    continue
                }
                positions.append(range.lowerBound)
            }
            XCTAssertEqual(positions, positions.sorted(), "读屏应按 7/30/90 天顺序逐条读取：\(label)")
            XCTAssertEqual(label.components(separatedBy: "线型：").count - 1, 3, "每条线型标记只归自己的周期：\(label)")
            XCTAssertEqual(label.components(separatedBy: "中位数：").count - 1, 3, "每个可用周期各有一个中位数：\(label)")
            XCTAssertTrue(label.contains(unit), "动态基线数值应保留对应单位：\(label)")
            for field in ["实际窗口：", "钟点带：±", "有效日：", "格数：", "覆盖："] {
                XCTAssertEqual(label.components(separatedBy: field).count - 1, 3, "每个周期都应说明自己的\(field)：\(label)")
            }
            for removed in ["规则 \(dynamicRuleVersion)", "网格预计算", "不填零", "不借用其他周期", "不改顶部当前结论", "基线只是历史参考"] {
                XCTAssertFalse(label.contains(removed), "图下重复规则/摘要不应再出现在读屏：\(removed)：\(label)")
            }
        }
        assertGroupedChartAccessibility(heartChart.label, unit: "次/分")

        func assertGroupedLegendVisible(unit: String) {
            for (lookback, style) in [("7", "实线"), ("30", "长虚线"), ("90", "点线")] {
                let title = app.staticTexts.matching(NSPredicate(format: "label == %@", "\(lookback) 天基线")).firstMatch
                XCTAssertTrue(scrollUntilExists(title, in: app, maxSwipes: 4), "缺少独立周期标题 \(lookback) 天基线")
                XCTAssertEqual(title.label, "\(lookback) 天基线")
                let styleText = app.staticTexts.matching(NSPredicate(format: "label == %@", "线型：\(style)")).firstMatch
                XCTAssertTrue(scrollUntilExists(styleText, in: app, maxSwipes: 4), "缺少独立线型说明 线型：\(style)")
                XCTAssertEqual(styleText.label, "线型：\(style)")
                XCTAssertFalse(styleText.label.contains("·"), "线型单独成行：\(styleText.label)")
            }
            let median = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "中位数：", unit)).firstMatch
            XCTAssertTrue(scrollUntilExists(median, in: app, maxSwipes: 4), "缺少独立的 \(unit) 中位数说明行")
            XCTAssertFalse(median.label.contains("·"), "中位数应单独成行：\(median.label)")
            for prefix in ["实际窗口：", "钟点带：±", "有效日：", "格数：", "覆盖："] {
                let item = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
                XCTAssertTrue(scrollUntilExists(item, in: app, maxSwipes: 4), "缺少独立的 \(prefix) 说明行")
                XCTAssertFalse(item.label.contains("·"), "每项说明应单独成行，不应再以「·」拼接：\(item.label)")
            }
        }
        assertGroupedLegendVisible(unit: "次/分")
        let heartBaselineSelected = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "所选时刻：")).firstMatch
        XCTAssertTrue(scrollUntilExists(heartBaselineSelected, in: app, maxSwipes: 3), "心率图下方缺少一行公共所选时刻")
        XCTAssertTrue(heartBaselineSelected.label.contains(" \(selectedClock):"), "公共所选时刻应到秒并跟随滑块：\(heartBaselineSelected.label)")
        XCTAssertFalse(heartBaselineSelected.label.contains(" \(initialClock):"), "拖动后公共所选时刻不得残留旧时间：\(heartBaselineSelected.label)")
        XCTAssertEqual(heartBaselineSelected.label.components(separatedBy: "所选时刻：").count - 1, 1)
        let dynamicBeforeRangeSwitch = dynamicSection(heartChart.label)
        XCTAssertFalse(dynamicBeforeRangeSwitch.isEmpty)
        let oldCaptionPrefix = "动态三周期基线：心率与 SDNN"
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", oldCaptionPrefix)).firstMatch.exists,
                       "011q-12 应移除图下整段动态三周期基线摘要和规则说明")
        for removed in ["当前快照基线", "规则 \(dynamicRuleVersion)", "15 分钟网格预计算", "不借用其他周期", "不改顶部当前结论"] {
            XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", removed)).firstMatch.exists,
                           "动态基线图下不应再出现重复信息：\(removed)")
        }
        let rangePicker = element(identifier: "status.rangePicker", in: app)
        XCTAssertTrue(scrollToHittable(rangePicker, in: app, maxSwipes: 10, swipingUp: false), "011r-1 找不到曲线范围选择器")
        let sixHours = rangeOption("6 小时", picker: "status.rangePicker", in: app)
        XCTAssertTrue(sixHours.waitForExistence(timeout: 5), "曲线范围选择器缺少 6 小时选项")
        XCTAssertTrue(sixHours.isSelected, "DEF-011-003 默认曲线范围应为 6 小时")
        XCTAssertFalse(app.segmentedControls.buttons["1 小时"].exists, "DEF-011-003 不应保留 1 小时曲线范围入口")
        XCTAssertFalse(app.segmentedControls.buttons["3 小时"].exists, "DEF-011-003 不应保留 3 小时曲线范围入口")
        // 011q-17：上卡选择器只改上卡曲线；下卡时间线有独立范围与游标，不受影响。
        let upperCaption = element(identifier: "status.curve.caption", in: app)
        XCTAssertTrue(upperCaption.exists, "011q-17 缺少上卡曲线范围说明")
        XCTAssertTrue(upperCaption.label.contains("04:30–10:30"), "DEF-011-003 默认 6 小时窗应为 04:30–10:30：\(upperCaption.label)")
        // 011q-19：下卡固定全天，不再有随上卡范围切换的下卡窗口。
        let derivationsBeforeRangeSwitch = derivationProbe.value as? String
        let allDay = rangeOption("全天", picker: "status.rangePicker", in: app)
        XCTAssertTrue(allDay.waitForExistence(timeout: 5), "011r-1 曲线范围选择器缺少全天选项")
        allDay.tap()
        XCTAssertTrue(waitForLabel(upperCaption) { $0.contains("00:00–10:30") },
                      "011q-17 上卡切到全天后曲线说明未更新：\(upperCaption.exists ? upperCaption.label : "缺失")")
        XCTAssertTrue(scrollUntilExists(heartChart, in: app, maxSwipes: 4), "011q-12 切到全天找不到心率图")
        XCTAssertEqual(dynamicSection(heartChart.label), dynamicBeforeRangeSwitch, "011q-12 切到全天同一 t 的分组基线读屏应保持一致")
        XCTAssertTrue(heartChart.label.contains(" \(selectedClock):") && heartChart.label.contains("中位数："), "011q-12 切到全天仍应按同一 t 显示逐条动态基线：\(heartChart.label)")
        assertGroupedChartAccessibility(heartChart.label, unit: "次/分")
        XCTAssertTrue(scrollToHittable(rangePicker, in: app, maxSwipes: 10, swipingUp: false), "011r-1 全天范围后找不到范围选择器")
        XCTAssertTrue(sixHours.waitForExistence(timeout: 5), "曲线范围选择器缺少 6 小时选项")
        sixHours.tap()
        XCTAssertTrue(waitForLabel(upperCaption) { $0.contains("04:30–10:30") },
                      "011q-17 上卡切回 6 小时后曲线说明未更新：\(upperCaption.exists ? upperCaption.label : "缺失")")
        XCTAssertTrue(heartChart.label.contains(" \(selectedClock):") && heartChart.label.contains("中位数："), "011q-12 切回 6 小时后读屏应按同一 t 显示动态基线：\(heartChart.label)")
        XCTAssertEqual(dynamicSection(heartChart.label), dynamicBeforeRangeSwitch, "011q-12 在 6 小时与全天范围同一 t 的分组基线应一致")
        XCTAssertTrue(scrollUntilExists(derivationProbe, in: app, maxSwipes: 3, swipingUp: false), "011r-1 范围往返后应能找到派生代次探针")
        let derivationsAfterBaselineRange = derivationProbe.value as? String
        XCTAssertNotEqual(derivationsAfterBaselineRange, derivationsBeforeRangeSwitch, "011r-1 切范围应重建派生状态但保留已展开的心率图")
        XCTAssertEqual(current.label, topStatusBeforeSlider, "切换曲线范围后顶部现在判定仍不应改变")

        XCTAssertTrue(scrollToHittable(sdnnValue, in: app, maxSwipes: 12), "011r-1 找不到 SDNN 展开入口")
        sdnnValue.tap()
        let sdnnChart = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "游标", "SDNN曲线")).firstMatch
        XCTAssertTrue(scrollUntilExists(sdnnChart, in: app, maxSwipes: 4), "011r-1 展开 SDNN 后未出现趋势图")
        XCTAssertTrue(scrollUntilExists(sdnnChart, in: app, maxSwipes: 4), "011q-12 展开 SDNN 后未出现趋势图")
        assertGroupedChartAccessibility(sdnnChart.label, unit: "毫秒")
        assertGroupedLegendVisible(unit: "毫秒")
        for (lookback, style) in [("7", "实线"), ("30", "长虚线"), ("90", "点线")] {
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "\(lookback) 天基线")).count, 2,
                           "心率与 SDNN 各应有一组独立的 \(lookback) 天基线标题")
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "线型：\(style)")).count, 2,
                           "心率与 SDNN 的每条 \(lookback) 天基线都应有自己对齐的 \(style) 标记")
        }
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "中位数：", "毫秒")).count, 3,
                       "SDNN 三个周期应各有一条独立的毫秒中位数说明")
        let sdnnBaselineSelected = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "所选时刻：")).firstMatch
        XCTAssertTrue(scrollUntilExists(sdnnBaselineSelected, in: app, maxSwipes: 3), "SDNN 图下方缺少公共所选时刻行")
        XCTAssertTrue(sdnnBaselineSelected.label.contains(" \(selectedClock):"), "SDNN 公共所选时刻应到秒且跟随当前滑块：\(sdnnBaselineSelected.label)")
        XCTAssertFalse(sdnnBaselineSelected.label.contains(" \(initialClock):"), "SDNN 公共所选时刻不得残留初始旧值：\(sdnnBaselineSelected.label)")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", oldCaptionPrefix)).firstMatch.exists,
                       "011q-12 SDNN 展开后也不应恢复旧的图下重复摘要")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "当前快照基线")).firstMatch.exists, "展开详情后界面不得残留旧快照基线文案")
        attachScreenshot(app, name: "phone-status-v12-dynamic-t-baselines")
        // 展开后 Button 的 frame 被整块图表撑大，tap 中心会落在图上而不是标题；
        // 用 Button 内的标题 StaticText 作为折叠点击点（它仍是该 Button 的子元素）。
        let sdnnHeader = sdnnValue.staticTexts.matching(NSPredicate(format: "label == %@", "心率变异性 SDNN")).firstMatch
        XCTAssertTrue(scrollToHittable(sdnnHeader, in: app, maxSwipes: 12, swipingUp: false), "011r-1 验证 SDNN 基线后找不到折叠入口")
        sdnnHeader.tap()
        XCTAssertTrue(sdnnChart.waitForNonExistence(timeout: 5), "011r-1 折叠 SDNN 后应隐藏趋势图")

        XCTAssertTrue(scrollToHittable(rmssdValue, in: app, maxSwipes: 8), "011r-1 找不到 RMSSD 展开入口")
        rmssdValue.tap()
        let rmssdChart = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "游标", "RMSSD曲线")).firstMatch
        XCTAssertTrue(scrollUntilExists(rmssdChart, in: app, maxSwipes: 4), "011r-1 展开 RMSSD 后应保留原数据趋势图")
        XCTAssertTrue(rmssdChart.label.contains("RMSSD 未建立三周期基线；保留原数据曲线，不套用 SDNN。"), "011r-1 RMSSD 图应注明未建立三周期基线：\(rmssdChart.label)")
        XCTAssertFalse(rmssdChart.label.contains("所选时刻：") || rmssdChart.label.contains("线型：") || rmssdChart.label.contains("中位数："), "011q-12 RMSSD 读屏不应套用三周期动态基线或共享所选时刻行：\(rmssdChart.label)")
        let rmssdUnavailableLabel = "RMSSD 未建立三周期基线；保留原数据曲线，不套用 SDNN。"
        let rmssdBaselineUnavailable = app.staticTexts.matching(NSPredicate(format: "label == %@", rmssdUnavailableLabel)).firstMatch
        XCTAssertTrue(scrollUntilExists(rmssdBaselineUnavailable, in: app, maxSwipes: 2), "011r-1 RMSSD 展开后缺少未建立三周期基线说明")
        XCTAssertEqual(rmssdBaselineUnavailable.label, rmssdUnavailableLabel)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "中位数：", "毫秒")).firstMatch.exists, "011q-12 RMSSD 不应增加 SDNN 的三周期动态基线明细")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "RMSSD 的动态三周期基线")).firstMatch.exists, "011r-1 RMSSD 不应出现动态三周期说明")
        let rmssdHeader = rmssdValue.staticTexts.matching(NSPredicate(format: "label == %@", "心率变异性 RMSSD")).firstMatch
        XCTAssertTrue(scrollToHittable(rmssdHeader, in: app, maxSwipes: 12, swipingUp: false), "011r-1 验证 RMSSD 说明后找不到折叠入口")
        rmssdHeader.tap()
        XCTAssertTrue(rmssdChart.waitForNonExistence(timeout: 5), "011r-1 折叠 RMSSD 后应隐藏趋势图")

        // 011r-1：判定过程默认折叠；展开后显示综合评分快照与六条动态基线，移动滑块不改它。
        let process = element(identifier: "status.judgmentProcess", in: app)
        XCTAssertTrue(scrollToHittable(process, in: app, maxSwipes: 16), "当前状态卡底部找不到查看判定过程")
        // DisclosureGroup 展开后，内容的 Text 可能合到容器的无障碍元素里，按可见文字片段查找。
        let snapshot = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "判定时点")).firstMatch
        XCTAssertFalse(snapshot.exists, "判定过程必须默认折叠")
        process.tap()
        XCTAssertTrue(snapshot.waitForExistence(timeout: 5), "展开后缺少 011r-1 判定快照")
        let snapshotBefore = snapshot.label
        XCTAssertTrue(snapshot.label.hasPrefix("判定时点 "), "展开后应先看到 011r-1 判定时点：" + snapshot.label)
        let ruleVersions = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "基线规则版本：")).firstMatch
        XCTAssertTrue(scrollUntilExists(ruleVersions, in: app, maxSwipes: 4), "011r-1 判定过程应显示基线与判定规则版本")
        XCTAssertTrue(ruleVersions.label.contains("011r1-six-window-baseline-v1"), "应显示实际六窗基线规则版本：" + ruleVersions.label)
        XCTAssertTrue(ruleVersions.label.contains("判定规则版本：011r4-smooth-hrv-weight-v1"), "应显示实际 011r-4 平滑权重规则版本：" + ruleVersions.label)
        XCTAssertFalse(ruleVersions.label.contains("011s-joint-hr-hrv-v1"), "新评分不应再显示旧 011s 判定规则版本")
        XCTAssertFalse(ruleVersions.label.contains("策略版本："), "不应重复展示同一个策略版本字段")
        let resultVersion = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "结果版本：")).firstMatch
        XCTAssertTrue(scrollUntilExists(resultVersion, in: app, maxSwipes: 3), "应显示由同一快照派生并可追溯的结果版本")
        XCTAssertTrue(resultVersion.label.hasPrefix("结果版本：deviation-score-v1-"), "011r-1 结果版本应由同一快照派生：" + resultVersion.label)
        let baselineDay = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "基线参考日 D：")).firstMatch
        XCTAssertTrue(scrollUntilExists(baselineDay, in: app, maxSwipes: 2), "应显示本地零点基准日 D")
        XCTAssertTrue(baselineDay.label.contains("基线窗口 [D−N 天, D)") && baselineDay.label.contains("不含评估日当天"), "应说明基线窗口区间与不含评估日当天：" + baselineDay.label)
        let freshnessWindow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "新鲜度窗口：")).firstMatch
        XCTAssertTrue(scrollUntilExists(freshnessWindow, in: app, maxSwipes: 2), "011r-1 应显示 4 小时新鲜度窗口端点")
        XCTAssertTrue(freshnessWindow.label.contains("4 小时含边界") && freshnessWindow.label.contains("按采样时间计龄"), "011r-1 新鲜度窗口应含边界与计龄口径：" + freshnessWindow.label)
        let heartSample = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "心率 96 次/分 · 采样 10:29 · 距判定 1 分钟 · 窗口内 8 个新鲜样本")).firstMatch
        XCTAssertTrue(scrollUntilExists(heartSample, in: app, maxSwipes: 3), "011r-1 评分快照缺心率实际新鲜样本")
        let sdnnSample = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "心率变异性 SDNN 67.5 毫秒 · 采样 10:29 · 距判定 1 分钟 · 窗口内 7 个新鲜样本")).firstMatch
        XCTAssertTrue(scrollUntilExists(sdnnSample, in: app, maxSwipes: 3), "011r-1 评分快照缺 SDNN 实际新鲜样本")
        let scopeNote = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "急性在线评分只使用心率与 SDNN")).firstMatch
        XCTAssertTrue(scrollUntilExists(scopeNote, in: app, maxSwipes: 3), "011r-1 应说明在线评分范围")
        for fragment in ["SDNN 不与 RMSSD 混算，RMSSD 不进入综合评分", "呼吸频率只采集，不参与评分", "已确认排除（运动、睡眠、生病）共命中 0 条观察"] {
            XCTAssertTrue(scopeNote.label.contains(fragment), "011r-1 评分快照缺少「" + fragment + "」：" + scopeNote.label)
        }
        XCTAssertFalse(element(identifier: "status.judgmentProcess.value.respiratoryRate", in: app).exists, "判定过程不应有呼吸频率评分结果")
        for fragment in ["实际评分规则", "5 分钟中位数", "1.4826 × MAD", "100 × Z² ÷ (1 + Z²)", "周期权重：最近 50% / 主要 30% / 长期 20%", "心率与 SDNN 的周期分都可用才可合成", "t = 评估时刻 − HRV 实际采样时刻", "HRV 权重 = 70% − 40% × u² × (3−2u)", "≤2小时 70%/30%", "4小时 50%/50%", "≥6小时 30%/70%", "HRV 超过 4 小时仍按实际采样龄继续参与", "心率仍须 ≤4 小时新鲜", "任一缺失、基线不足或心率过期则数据不足，不用单项兜底、不填 0。", "≥80 明显偏离；60–<80 轻微偏离；<60 与平时相近"] {
            let finding = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
            XCTAssertTrue(scrollUntilExists(finding, in: app, maxSwipes: 5), "011r-1 评分规则缺少「" + fragment + "」")
        }
        let confirmation = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "本次综合判定：明显偏离（偏高）")).firstMatch
        XCTAssertTrue(scrollUntilExists(confirmation, in: app, maxSwipes: 5), "判定过程缺少 011r-1 综合判定")
        XCTAssertTrue(confirmation.label.contains("综合 93.1 分"), "综合判定应显示实际综合分：" + confirmation.label)
        let scoreSummary = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "综合分 93.1 · 参与指标：心率、心率变异性 SDNN")).firstMatch
        XCTAssertTrue(scrollUntilExists(scoreSummary, in: app, maxSwipes: 3), "评分摘要应只列心率与 SDNN 和实际综合分")
        XCTAssertTrue(scoreSummary.label.contains("有效总权重 100%"), "评分摘要应显示实际有效总权重：" + scoreSummary.label)
        // 011t-1：DisclosureGroup 的 accessibilityIdentifier 会继承到内容 Text（全部是 status.judgmentProcess），
        // 因此仍按渲染后的完整 label 查找；两条相同的新鲜度文案对应心率和 SDNN。
        // fixture 的“今天”随自然日滚动（10:30 快照的昨天样本日期不能写死）。
        let freshnessPrefix = "新鲜度：采样 "
        let freshnessSuffix = " · 采样龄 1 分钟 · 新鲜门槛：采样龄 ≤4 小时（含边界） ✓ · 按实际采样龄平滑计权（超过 4 小时仍参与）"
        let freshnessTexts = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", freshnessPrefix, freshnessSuffix))
        XCTAssertEqual(freshnessTexts.count, 2, "011r-4 展开后应为心率与 SDNN 各显示一条采样时间、计龄、平滑计权与新鲜门槛")
        let heartFreshness = freshnessTexts.element(boundBy: 0)
        XCTAssertTrue(heartFreshness.label.hasPrefix(freshnessPrefix), "011t-1 心率新鲜度应从实际采样时间开始：" + heartFreshness.label)
        XCTAssertTrue(heartFreshness.label.contains(freshnessSuffix), "011r-4 心率新鲜度应显示实际采样龄、含边界门槛与平滑计权：" + heartFreshness.label)
        XCTAssertTrue(heartFreshness.label.contains("10:29"), "011t-1 心率新鲜度应显示采样时刻：" + heartFreshness.label)
        XCTAssertLessThan(heartFreshness.frame.minY, freshnessTexts.element(boundBy: 1).frame.minY, "心率与 SDNN 的新鲜度应按指标顺序显示")
        let explanationDetails: [(String, String, [String])] = [
            (
                "status.judgmentProcess.scorePeriod.heartRate.7",
                "7 天：92.5 分 · 明显偏离（偏高） · 已选候选 1（±60 分钟） · 周期权重 50% → 归一 50% · 贡献 46.2 分",
                [
                    "入选规则：按候选窗口由小到大，选第一个全部门槛通过的窗口。",
                    "候选 1 · ±60 分钟 · 已选（首个全部门槛通过）",
                    "实际窗口 [D−7 天,D)：",
                    "锚点采样",
                    "（本地钟点 10:29） · 最新值 96 次/分",
                    "门槛与实测：有效日 7/≥5 ✓；格数 42/≥40 ✓；覆盖率 100%（7÷7 天）/≥50% ✓；相对离散度 0.106/≤0.5 ✓；中位数 M 70.000≠0 ✓；MAD 5.000>0 ✓；数值有限 ✓",
                    "统计：M 70.000 · MAD 5.000 · Z 3.507 · 方向 偏高 · 分数 92.5（明显偏离（偏高））",
                    "所有失败原因：无",
                    "候选 2 · ±90 分钟 · 通过但未选（更小的候选已入选）",
                    "候选 3 · ±120 分钟 · 通过但未选（更小的候选已入选）",
                ]
            ),
            (
                "status.judgmentProcess.scorePeriod.heartRate.30",
                "30 天：92.5 分 · 明显偏离（偏高） · 已选候选 1（±60 分钟） · 周期权重 30% → 归一 30% · 贡献 27.7 分",
                [
                    "实际窗口 [D−30 天,D)：",
                    "门槛与实测：有效日 30/≥7 ✓；格数 180/≥40 ✓；覆盖率 100%（30÷30 天）/≥50% ✓；相对离散度 0.106/≤0.5 ✓；中位数 M 70.000≠0 ✓；MAD 5.000>0 ✓；数值有限 ✓",
                    "统计：M 70.000 · MAD 5.000 · Z 3.507 · 方向 偏高 · 分数 92.5（明显偏离（偏高））",
                    "所有失败原因：无",
                    "候选 2 · ±90 分钟 · 通过但未选（更小的候选已入选）",
                    "候选 3 · ±120 分钟 · 通过但未选（更小的候选已入选）",
                ]
            ),
            (
                "status.judgmentProcess.scorePeriod.heartRate.90",
                "90 天：92.5 分 · 明显偏离（偏高） · 已选候选 1（±60 分钟） · 周期权重 20% → 归一 20% · 贡献 18.5 分",
                [
                    "实际窗口 [D−90 天,D)：",
                    "门槛与实测：有效日 30/≥7 ✓；格数 180/≥60 ✓；覆盖率 100%（30÷30 天）/≥50% ✓；相对离散度 0.106/≤0.5 ✓；中位数 M 70.000≠0 ✓；MAD 5.000>0 ✓；数值有限 ✓",
                    "统计：M 70.000 · MAD 5.000 · Z 3.507 · 方向 偏高 · 分数 92.5（明显偏离（偏高））",
                    "所有失败原因：无",
                    "候选 2 · ±90 分钟 · 通过但未选（更小的候选已入选）",
                    "候选 3 · ±120 分钟 · 通过但未选（更小的候选已入选）",
                ]
            ),
            (
                "status.judgmentProcess.scorePeriod.hrvSDNN.7",
                "7 天：93.1 分 · 明显偏离（偏高） · 已选候选 1（±120 分钟） · 周期权重 50% → 归一 50% · 贡献 46.5 分",
                [
                    "候选 1 · ±120 分钟 · 已选（首个全部门槛通过）",
                    "实际窗口 [D−7 天,D)：",
                    "（本地钟点 10:29） · 最新值 67.500 毫秒",
                    "门槛与实测：有效日 7/≥4 ✓；格数 42/≥7 ✓；覆盖率 100%（7÷7 天）/≥50% ✓；相对离散度 0.107/≤0.5 ✓；中位数 M 48.500≠0 ✓；MAD 3.500>0 ✓；数值有限 ✓",
                    "统计：M 48.500 · MAD 3.500 · Z 3.662 · 方向 偏高 · 分数 93.1（明显偏离（偏高））",
                    "所有失败原因：无",
                    "候选 2 · ±150 分钟 · 通过但未选（更小的候选已入选）",
                    "候选 3 · ±180 分钟 · 通过但未选（更小的候选已入选）",
                ]
            ),
            (
                "status.judgmentProcess.scorePeriod.hrvSDNN.30",
                "30 天：93.7 分 · 明显偏离（偏高） · 已选候选 1（±90 分钟） · 周期权重 30% → 归一 30% · 贡献 28.1 分",
                [
                    "候选 1 · ±90 分钟 · 已选（首个全部门槛通过）",
                    "实际窗口 [D−30 天,D)：",
                    "门槛与实测：有效日 30/≥7 ✓；格数 180/≥20 ✓；覆盖率 100%（30÷30 天）/≥50% ✓；相对离散度 0.109/≤0.5 ✓；中位数 M 47.500≠0 ✓；MAD 3.500>0 ✓；数值有限 ✓",
                    "统计：M 47.500 · MAD 3.500 · Z 3.854 · 方向 偏高 · 分数 93.7（明显偏离（偏高））",
                    "所有失败原因：无",
                    "候选 2 · ±120 分钟 · 通过但未选（更小的候选已入选）",
                    "候选 3 · ±150 分钟 · 通过但未选（更小的候选已入选）",
                ]
            ),
            (
                "status.judgmentProcess.scorePeriod.hrvSDNN.90",
                "90 天：93.7 分 · 明显偏离（偏高） · 已选候选 1（±60 分钟） · 周期权重 20% → 归一 20% · 贡献 18.7 分",
                [
                    "候选 1 · ±60 分钟 · 已选（首个全部门槛通过）",
                    "实际窗口 [D−90 天,D)：",
                    "门槛与实测：有效日 30/≥7 ✓；格数 180/≥20 ✓；覆盖率 100%（30÷30 天）/≥50% ✓；相对离散度 0.109/≤0.5 ✓；中位数 M 47.500≠0 ✓；MAD 3.500>0 ✓；数值有限 ✓",
                    "统计：M 47.500 · MAD 3.500 · Z 3.854 · 方向 偏高 · 分数 93.7（明显偏离（偏高））",
                    "所有失败原因：无",
                    "候选 2 · ±90 分钟 · 通过但未选（更小的候选已入选）",
                    "候选 3 · ±120 分钟 · 通过但未选（更小的候选已入选）",
                ]
            ),
        ]
        let heartWeight = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "平滑权重 30% =")).firstMatch
        let sdnnWeight = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "平滑权重 70% =")).firstMatch
        for expected in explanationDetails {
            // 说明文字是展开区内的一条完整 StaticText：用摘要定位并核对实际窗口、门槛、统计与候选全部内容。
            let detail = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", expected.1)).firstMatch
            XCTAssertTrue(detail.exists, "011t-1 评分解释缺少 " + expected.1)
            XCTAssertTrue(detail.label.contains(expected.1), "011t-1 周期摘要应显示实际评分与选中的候选：" + detail.label)
            for fragment in expected.2 {
                XCTAssertTrue(detail.label.contains(fragment), "011t-1 评分解释 " + expected.1 + " 缺少「" + fragment + "」：" + detail.label)
            }
            if expected.0.hasSuffix("heartRate.90") {
                XCTAssertTrue(heartWeight.exists, "011r-4 心率应显示可用周期数、平滑权重与贡献")
                XCTAssertEqual(heartWeight.label, "可用周期 3/3 · 周期权重和 100% · 完整度 100% · 平滑权重 30% = 有效权重 30% · 归一权重 30% · 贡献 27.7 分", "011r-4 心率完整度、可用周期数或平滑权重不符")
            }
        }
        XCTAssertTrue(sdnnWeight.exists, "011r-4 SDNN 应显示可用周期数、平滑权重与贡献")
        XCTAssertEqual(sdnnWeight.label, "可用周期 3/3 · 周期权重和 100% · 完整度 100% · 平滑权重 70% = 有效权重 70% · 归一权重 70% · 贡献 65.4 分", "011r-4 SDNN 完整度、可用周期数或平滑权重不符")
        for obsolete in ["011s-joint-hr-hrv-v1", "三项独立基线", "7 天全天", "30 天同时段", "90 天长期", "不融合、不设权重", "不设权重", "不平均", "不做多点或持续确认", "联合判定：", "联合代入：", "置信度：", "P5 ", "P90 ", "ε"] {
            XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", obsolete)).firstMatch.exists, "011r-1 不应继续显示旧 011s 文案：" + obsolete)
        }
        attachScreenshot(app, name: "phone-status-v12-judgment-process")
        // 011t-1 解释比旧版长很多，先从解释末尾回到滑块，再检查滑块不改变固定快照。
        var returnSwipes = 0
        while !slider.isHittable && returnSwipes < 40 {
            app.swipeDown()
            returnSwipes += 1
        }
        // 展开判定过程后同样用 frame 确认滑块真正露出，不能只信 isHittable。
        XCTAssertTrue(scrollSliderIntoSafeBand(slider, in: app),
                      "判定过程与滑块不在同一卡时应滚回完整露出的滑块：\(slider.frame)，标签栏上沿 \(app.tabBars.firstMatch.frame.minY)")
        let selectedBeforeSnapshotCheck = selected.label
        slider.adjust(toNormalizedSliderPosition: 0.7)
        let selectedChangedAgain = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", selectedBeforeSnapshotCheck),
            object: selected
        )
        XCTAssertEqual(XCTWaiter.wait(for: [selectedChangedAgain], timeout: 3), .completed, "第二次移动滑块后选中时刻应变化")
        let sliderValueBeforeRoundTrip = slider.value as? String
        let selectedBeforeRoundTrip = selected.label
        XCTAssertTrue(scrollUntilExists(snapshot, in: app, maxSwipes: 14), "移动滑块后仍能找到已展开的判定快照")
        XCTAssertEqual(snapshot.label, snapshotBefore, "移动滑块不应改变顶部固定快照的判定过程")
        XCTAssertEqual(current.label, topStatusBeforeSlider, "移动滑块后顶部当前状态应保持不变")
        attachScreenshot(app, name: "phone-status-v12-judgment-snapshot-unchanged")

        // 011t-1 验证完同一快照与滑块后收起很长的解释，后续时间线/回顾往返沿用原页面滚动预算。
        // 011q-7：滑块检查后的截图位置停在判定过程标题上方，标题常被标签栏半遮住；
        // 先向页面下方滚动把入口露出，避免旧版先向下打滑 30 次到页首再往回扫。
        var collapseSwipes = 0
        while !process.isHittable && collapseSwipes < 12 {
            scrollContent(app, swipingUp: true)
            collapseSwipes += 1
        }
        if !process.isHittable {
            collapseSwipes = 0
            while !process.isHittable && collapseSwipes < 30 {
                scrollContent(app, swipingUp: false)
                collapseSwipes += 1
            }
        }
        XCTAssertTrue(process.isHittable, "滑块快照检查后应能滚回判定过程入口")
        process.tap()
        XCTAssertTrue(snapshot.waitForNonExistence(timeout: 5), "收起判定过程后应隐藏长解释")

        XCTAssertFalse(element(identifier: "status.module.timeline", in: app).exists, "011q-7 共同时间线已并入历史状态与自评区域，不能重复卡片")
        let timelineModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(timelineModule, in: app, maxSwipes: 8), "011q-7 缺少合并后的历史状态与自评区域")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "status.module.history").count, 1, "011q-7 历史状态与自评只能出现一块合并区域")
        XCTAssertFalse(element(identifier: "status.timeline.metricsToggle", in: app).exists, "011q-19 旧共同时间线不应残留指标明细入口")
        // 011q-19：下卡取消时段切换与旧底部时间轴，只保留全天总览、单一滑块与同步两小时放大。
        let overviewRange = element(identifier: "status.history.overviewRange", in: app)
        XCTAssertTrue(overviewRange.exists, "011q-19 缺少固定全天总览说明")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 下卡应固定本地自然日全天")
        let zoomRange = element(identifier: "status.history.zoomRange", in: app)
        XCTAssertTrue(zoomRange.exists, "011q-19 缺少两小时局部放大说明")
        XCTAssertTrue(zoomRange.label.contains("09:30–11:30") && zoomRange.label.contains("所选时点前后各 1 小时"), "011q-19 默认放大窗应围绕10:30前后各一小时：\(zoomRange.label)")
        XCTAssertTrue(historyChart.label.contains("历史状态全天总览") && historyChart.label.contains("共有 21 个有效状态点"), "011q-19 全天总览应展示合并后的21个有效点：\(historyChart.label)")
        XCTAssertTrue(historyChart.label.contains("游标 10:30"), "011q-19 全天总览应标出默认游标10:30：\(historyChart.label)")
        XCTAssertTrue(historyChart.label.contains("与下方两小时放大图共用同一批合并历史、图例和断线规则"), "011q-19 全天总览缺少与放大图共用数据的说明：\(historyChart.label)")
        let zoomChart = element(identifier: "status.history.zoomChart", in: app)
        XCTAssertTrue(zoomChart.exists, "011q-19 缺少两小时局部放大图")
        XCTAssertTrue(zoomChart.label.contains("历史状态两小时放大图") && zoomChart.label.contains("横轴固定为 09:30–11:30"), "011q-19 放大图默认横轴应为09:30–11:30：\(zoomChart.label)")
        XCTAssertTrue(zoomChart.label.contains("游标 10:30"), "011q-19 放大图应标出同一默认游标10:30：\(zoomChart.label)")
        XCTAssertTrue(zoomChart.label.contains("与上方全天总览共用同一批合并历史、图例和断线规则"), "011q-19 放大图缺少与全天总览共用数据的说明：\(zoomChart.label)")
        let historyLegend = element(identifier: "status.history.legend", in: app)
        XCTAssertTrue(historyLegend.exists, "011q-19 缺少历史趋势共用图例")
        for lane in ["明显偏离", "轻微偏离", "与平时相近"] {
            XCTAssertTrue(app.staticTexts[lane].firstMatch.exists, "011q-19 历史图例缺少状态 \(lane)")
        }
        for word in ["证据不足", "缺测", "只读历史补算", "主动自评不画入趋势图"] {
            XCTAssertTrue(historyLegend.label.contains(word), "011q-19 历史图例缺少 \(word)：\(historyLegend.label)")
        }
        XCTAssertFalse(historyLegend.label.contains("瞬时") || historyLegend.label.contains("未计算"), "011q-19 新图例不应残留旧时间轴瞬时/未计算图例")
        for removedIdentifier in ["status.timeline.metricsToggle", "status.timeline.window", "status.timeline.legend", "status.timeline.chart", "status.timeline.selected.rating", "status.timeline.selected.coverage", "status.timeline.selected.deviation", "status.timeline.selectedSummary", "status.history.rangePicker"] {
            XCTAssertFalse(element(identifier: removedIdentifier, in: app).exists, "011q-19/011q-18 应移除旧下卡时间轴或时段入口：\(removedIdentifier)")
        }
        for removedPrefix in ["status.timeline.ratingPoint.", "status.timeline.deviationPoint."] {
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", removedPrefix)).count, 0, "011q-18 应移除旧下卡时间轴可点元素：\(removedPrefix)")
        }
        XCTAssertEqual(app.sliders.matching(identifier: "status.history.slider").count, 1, "011q-19 历史模块只保留一个同步游标滑块")
        XCTAssertFalse(element(identifier: "dailyReview.timeline", in: app).exists, "011h-2 已用合并历史趋势取代旧每日回顾时间线")

        XCTAssertFalse(element(identifier: "status.module.pending", in: app).exists, "011q-7 已处理待评不应留下无内容占位卡")
        XCTAssertFalse(element(identifier: "status.pending.enter", in: app).exists, "处理待评后首页入口应消失")
        XCTAssertTrue(activeEpisode.waitForExistence(timeout: 5), "处理待评不应移除独立的当前偏离事件入口")
        for identifier in ["status.module.today", "status.module.background", "status.module.trend", "status.module.baseline"] {
            XCTAssertFalse(element(identifier: identifier, in: app).exists, "011q-7 统计与反馈默认折叠时不应常驻展示 \(identifier)")
        }
        XCTAssertFalse(element(identifier: "status.snapshotBanner", in: app).exists, "011q-7 快照与规则技术信息不得常驻首页")

        // 011h-2：已取消状态分段；统计与反馈默认折叠在同一状态页，展开后仍保留旧汇总与独立导出。
        let reloadProbe = element(identifier: "status.regressionProbe", in: app)
        XCTAssertTrue(scrollUntilExists(reloadProbe, in: app, maxSwipes: 20, swipingUp: false), "011q-1 回归探针应显示 reload 代次")
        let reloadsBeforeRoundTrip = reloadProbe.label
        XCTAssertEqual(derivationProbe.value as? String, derivationsAfterBaselineRange,
                       "011q-5 已做范围往返后，移动滑块/展开收起不应继续重建曲线与时间线派生缓存")
        let reviewToggle = element(identifier: "status.reviewDetails.toggle", in: app)
        XCTAssertTrue(scrollToHittable(reviewToggle, in: app, maxSwipes: 30, swipingUp: false), "011h-2 找不到默认折叠的统计与反馈入口")
        XCTAssertEqual(reviewToggle.value as? String, "collapsed", "011h-2 统计与反馈必须默认收起")
        let reviewHome = element(identifier: "dailyReview.home", in: app)
        XCTAssertFalse(reviewHome.exists, "折叠时不应加载每日回顾汇总")
        reviewToggle.tap()
        XCTAssertTrue(reviewHome.waitForExistence(timeout: 10), "011h-2 展开统计与反馈后未加载汇总")
        XCTAssertEqual(reviewToggle.value as? String, "expanded", "011h-2 展开后折叠项状态应更新")
        XCTAssertTrue(reviewHome.label.contains("每日回顾汇总"), "011h-2 折叠区应保留每日回顾汇总")
        XCTAssertTrue(app.navigationBars["状态"].exists, "011h-2 统计与反馈应内嵌状态页，不得导航到独立每日回顾")
        XCTAssertFalse(app.navigationBars["每日回顾"].exists, "011h-2 不应再出现独立每日回顾导航栏")
        XCTAssertTrue(element(identifier: "dailyReview.coverage", in: app).waitForExistence(timeout: 10), "011h-2 折叠区应保留覆盖汇总")

        XCTAssertTrue(scrollUntilExists(element(identifier: "status.module.today", in: app), in: app, maxSwipes: 6), "展开统计与反馈后缺少今日概览模块")
        let periodWindow = element(identifier: "status.period.window", in: app)
        XCTAssertTrue(scrollUntilExists(periodWindow, in: app, maxSwipes: 3), "展开后缺少统计周期窗口")
        let sevenDays = app.buttons["7 天"].firstMatch
        // 物理 iPhone 14 Pro Max 的屏高与模拟器不同；滚到模块标题后，周期选项可能仍在底栏下方，
        // 三次滑动不足，允许更多滚动但不改变断言。
        XCTAssertTrue(scrollToHittable(sevenDays, in: app, maxSwipes: 6), "展开后缺少 7 天周期选项")
        sevenDays.tap()
        let changedWindow = element(identifier: "status.period.window", in: app)
        XCTAssertTrue(changedWindow.label.hasPrefix("7 天 ·"), "切换后统计窗口未变为 7 天：\(changedWindow.label)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "分母是有效监测秒数")).firstMatch.exists, "应明确比例分母口径")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "明显偏离：0.01%")).firstMatch.exists, "2 位小数应保留 60 秒/7 天的小占比，不四舍五入显示成 0%")
        attachScreenshot(app, name: "phone-status-seven-day-statistics")
        for identifier in ["status.module.today", "status.module.background", "status.module.trend", "status.module.baseline"] {
            let block = element(identifier: identifier, in: app)
            XCTAssertTrue(scrollUntilExists(block, in: app, maxSwipes: 8), "展开统计与反馈后按顺序缺少模块 \(identifier)")
            XCTAssertEqual(app.descendants(matching: .any).matching(identifier: identifier).count, 1, "011q-7 展开详情中 \(identifier) 不应重复出现")
        }
        attachScreenshot(app, name: "phone-status-bottom-baseline-quality")
        XCTAssertEqual(slider.value as? String, sliderValueBeforeRoundTrip, "展开统计反馈后共用滑块选点应保持")
        XCTAssertEqual(selected.label, selectedBeforeRoundTrip, "展开统计反馈后所选时点文字应保持")
        XCTAssertEqual(current.label, topStatusBeforeSlider, "展开统计反馈后顶部当前状态应保持不变")
        XCTAssertEqual(reloadProbe.label, reloadsBeforeRoundTrip, "展开统计反馈不应重新触发首页读取或重算")
        XCTAssertEqual(derivationProbe.value as? String, derivationsAfterBaselineRange, "展开统计反馈不应重建状态页派生缓存")
        XCTAssertTrue(scrollToHittable(reviewToggle, in: app, maxSwipes: 30, swipingUp: false), "展开后找不到统计与反馈折叠入口")
        reviewToggle.tap()
        XCTAssertTrue(reviewHome.waitForNonExistence(timeout: 10), "收起后不应保留每日回顾汇总视图")
        XCTAssertEqual(slider.value as? String, sliderValueBeforeRoundTrip, "折叠往返后共用滑块选点应保持")
        XCTAssertEqual(selected.label, selectedBeforeRoundTrip, "折叠往返后所选时点文字应保持")
        XCTAssertEqual(current.label, topStatusBeforeSlider, "折叠往返后顶部当前状态应保持不变")
        XCTAssertEqual(reloadProbe.label, reloadsBeforeRoundTrip, "折叠往返不应重新触发读取或重算")
        XCTAssertEqual(derivationProbe.value as? String, derivationsAfterBaselineRange, "折叠往返不应重建状态页派生缓存")
        XCTAssertFalse(element(identifier: "status.pending.level.3", in: app).exists, "已保存的待评不应在展开/折叠后重新出现")
        XCTAssertFalse(element(identifier: "status.pending.enter", in: app).exists, "已处理待评入口不应在折叠往返后重新出现")
        XCTAssertFalse(element(identifier: "status.module.today", in: app).exists, "折叠后统计与反馈四卡应重新隐藏")
        attachScreenshot(app, name: "phone-status-after-reviewed-details-collapse")
    }

    /// 011q-2 复审回归：换曲线范围会重建派生快照，但不得把主 ScrollView 从树上移除。
    /// 旧实现先把 displayState 置 nil，结果已展开的心率图折叠、滚动位置回顶。
    func testPhoneStatusRangeSwitchKeepsExpandedDetailWithoutReplacingView() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusRegressionProbe"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "未进入手机状态首页")
        resolvePendingFixtureIfPresent(app)
        let disclosure = element(identifier: "status.metricDisclosure.heartRate", in: app)
        XCTAssertTrue(scrollToHittable(disclosure, in: app, maxSwipes: 8), "找不到心率指标展开入口")
        disclosure.tap()
        let heartChart = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "游标", "心率曲线")).firstMatch
        XCTAssertTrue(scrollUntilExists(heartChart, in: app, maxSwipes: 2), "展开心率后未出现趋势图")
        let probe = element(identifier: "status.regressionProbe", in: app)
        XCTAssertTrue(probe.exists, "缺少 011q-2 派生代次探针")
        let derivesBefore = probe.value as? String
        let rangePicker = element(identifier: "status.rangePicker", in: app)
        XCTAssertTrue(scrollToHittable(rangePicker, in: app, maxSwipes: 12, swipingUp: false), "找不到曲线范围选择器")
        XCTAssertFalse(app.segmentedControls.buttons["1 小时"].exists, "DEF-011-003 不应保留 1 小时曲线范围入口")
        XCTAssertFalse(app.segmentedControls.buttons["3 小时"].exists, "DEF-011-003 不应保留 3 小时曲线范围入口")
        let allDay = rangeOption("全天", picker: "status.rangePicker", in: app)
        XCTAssertTrue(allDay.waitForExistence(timeout: 5), "曲线范围选择器缺少全天选项")
        let upperCaption = element(identifier: "status.curve.caption", in: app)
        XCTAssertTrue(upperCaption.exists, "缺少上卡曲线范围说明")
        let captionBefore = upperCaption.label
        XCTAssertTrue(captionBefore.contains("04:30–10:30"), "上卡默认范围应为 6 小时：\(captionBefore)")
        let overviewRange = element(identifier: "status.history.overviewRange", in: app)
        XCTAssertTrue(overviewRange.exists, "011q-19 缺少固定全天总览说明")
        let historyChart = element(identifier: "status.history.chart", in: app)
        XCTAssertTrue(historyChart.exists, "011q-19 缺少全天总览图")
        let overviewBefore = overviewRange.label
        let historyChartBefore = historyChart.label
        XCTAssertEqual(overviewBefore, "全天总览 · 00:00–24:00", "011q-19 下卡固定整日，不随上卡范围切换")
        XCTAssertFalse(element(identifier: "status.history.rangePicker", in: app).exists, "011q-19 下卡不得保留时段选择器")
        allDay.tap()
        XCTAssertTrue(waitForLabel(upperCaption) { $0.contains("00:00–10:30") },
                      "011q-19 上卡切换全天后曲线说明未更新：\(upperCaption.exists ? upperCaption.label : "缺失")")
        XCTAssertNotEqual(upperCaption.label, captionBefore, "上卡曲线说明应反映新范围")
        XCTAssertEqual(overviewRange.label, overviewBefore, "011q-19 上卡切到全天不得改变下卡固定全天总览")
        XCTAssertEqual(historyChart.label, historyChartBefore, "011q-19 上卡切到全天不得重绘下卡固定全天总览")
        XCTAssertTrue(heartChart.exists, "换曲线范围重建派生快照后不应折叠已展开的心率曲线")
        XCTAssertTrue(rangePicker.isHittable, "换曲线范围后不应把滚动位置重置回顶部")
        XCTAssertNotEqual(probe.value as? String, derivesBefore, "换范围应重建派生快照但保留视图子树")
        attachScreenshot(app, name: "phone-status-range-switch-state-retained")
    }

    /// 011q-13：选点精确值返回只更新图例、读屏与游标；固定网格曲线和纵轴不随选点改变。
    func testPhoneMetricPlotAndAxisStayFixedWhileExactSelectionChanges() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusRegressionProbe"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "未进入手机状态首页")
        resolvePendingFixtureIfPresent(app)
        let topStatus = element(identifier: "status.current.value", in: app)
        let topBefore = topStatus.label
        let rangeNames = ["6 小时", "全天"]
        for (metric, label) in [("heartRate", "心率"), ("hrvSDNN", "心率变异性 SDNN")] {
            let disclosure = element(identifier: "status.metricDisclosure.\(metric)", in: app)
            XCTAssertTrue(scrollToHittable(disclosure, in: app, maxSwipes: 15), "找不到\(label)展开入口")
            disclosure.tap()
            // SwiftUI DisclosureGroup 把自身 identifier 传播给展开内容，不能用子元素的 identifier 定位；
            // 改按实际读屏 label 查询，仍核对同一个画布和精确值文案。
            let chart = app.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "\(label)曲线，", "游标")
            ).firstMatch
            XCTAssertTrue(chart.waitForExistence(timeout: 8), "展开\(label)后缺少趋势图")
            let selectedLine = app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", "所选时刻：")
            ).firstMatch
            let loading = app.staticTexts.matching(
                NSPredicate(format: "label BEGINSWITH %@", "所选实际时刻的动态基线正在精确计算")
            ).firstMatch
            let upperCaption = element(identifier: "status.curve.caption", in: app)
            let rangePicker = element(identifier: "status.rangePicker", in: app)
            let slider = element(identifier: "status.timeline.slider", in: app)
            for rangeName in rangeNames {
                XCTAssertTrue(scrollToHittable(rangePicker, in: app, maxSwipes: 15, swipingUp: false), "找不到\(label)范围选择器")
                let button = rangeOption(rangeName, picker: "status.rangePicker", in: app)
                XCTAssertTrue(button.waitForExistence(timeout: 5), "缺少范围：\(rangeName)")
                if !button.isSelected {
                    let previousCaption = upperCaption.label
                    button.tap()
                    let expectedWindow = rangeName == "全天" ? "00:00–10:30" : "04:30–10:30"
                    XCTAssertTrue(waitForLabel(upperCaption) { $0.contains(expectedWindow) && $0 != previousCaption },
                                  "\(label)切换\(rangeName)后上卡曲线范围未更新：\(upperCaption.exists ? upperCaption.label : "缺失")")
                }
                XCTAssertTrue(selectedLine.waitForExistence(timeout: 6), "\(label)缺少所选时刻说明")
                XCTAssertTrue(chart.value != nil, "\(label)缺少固定图域读屏值")
                let fixedPlot = chart.value as? String
                XCTAssertTrue(fixedPlot?.hasPrefix("固定网格 ") == true, "缺少固定图域描述：\(fixedPlot ?? "nil")")
                XCTAssertTrue(scrollSliderIntoSafeBand(slider, in: app), "\(label) \(rangeName) 主滑块不在安全区")
                let fixedLabel = chart.label
                var previousSelection = selectedLine.label
                var selectedNonGridSecond = false
                var attemptedPositions: [CGFloat] = []
                // XCUITest 滑块拖动偶尔不产生 AX 值变化；不立即判失败，换位置重试。
                // 最终仍要求选到网格外真实秒，且图域与顶部状态保持不变。
                for position in [0.37, 0.29, 0.53, 0.41, 0.61] {
                    attemptedPositions.append(position)
                    let selectionBeforeAttempt = selectedLine.label
                    slider.adjust(toNormalizedSliderPosition: position)
                    guard waitForLabel(selectedLine, timeout: 8, where: { $0 != selectionBeforeAttempt }) else {
                        continue
                    }
                    Thread.sleep(forTimeInterval: 0.6)
                    let selection = selectedLine.label
                    previousSelection = selection
                    // 精确评估完成前会显示 loading；等待其结束，再核对图域与读屏精确值。
                    let loadingEnded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: loading)
                    _ = XCTWaiter.wait(for: [loadingEnded], timeout: 4)
                    XCTAssertFalse(loading.exists, "\(label) \(rangeName) 精确评估未结束")
                    if let seconds = selection.split(separator: ":").last, seconds != "00" {
                        selectedNonGridSecond = true
                        break
                    }
                }
                XCTAssertTrue(selectedNonGridSecond, "\(label) \(rangeName) 未选到网格外的真实秒：\(previousSelection)；尝试位置 \(attemptedPositions)")
                XCTAssertEqual(chart.value as? String, fixedPlot, "\(label) \(rangeName) 选点后固定网格或纵轴变化")
                XCTAssertNotEqual(chart.label, fixedLabel, "\(label) \(rangeName) 精确返回后读屏值应随选点更新")
                XCTAssertEqual(topStatus.label, topBefore, "\(label) \(rangeName) 拖动不得改变顶部当前状态")
                attachScreenshot(app, name: "phone-status-011q13-\(metric)-\(rangeName)")
            }
            // 只验证首个指标收起后不残留图表，继续测第二个指标；最后一个指标无需再滚动找折叠入口（展开后 SwiftUI 将同一 identifier 传播给子元素）。
            if metric == "heartRate" {
                XCTAssertTrue(scrollToHittable(disclosure, in: app, maxSwipes: 18, swipingUp: false), "找不到\(label)折叠入口")
                disclosure.tap()
                let collapsed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: chart)
                _ = XCTWaiter.wait(for: [collapsed], timeout: 4)
            }
        }
    }


    /// 011q-3：历史图独立滑块与主指标滑块互不改选点；缺口不吸附；换范围越界回到最新记录。
    func testPhoneHistoryDedicatedSliderIsIndependentAndReconcilesAcrossRanges() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusRegressionProbe"])
        resolvePendingFixtureIfPresent(app)
        let current = element(identifier: "status.current.value", in: app)
        let topStatusBefore = current.label

        let mainSlider = element(identifier: "status.timeline.slider", in: app)
        let mainSelected = element(identifier: "status.timeline.selected", in: app)
        XCTAssertTrue(mainSlider.waitForExistence(timeout: 5), "缺少既有指标时间滑块")
        let mainSelectedBefore = mainSelected.label
        let mainSliderValueBefore = mainSlider.value as? String

        let historyModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(historyModule, in: app, maxSwipes: 12), "缺少历史状态趋势图模块")
        let historyChart = element(identifier: "status.history.chart", in: app)
        let zoomChart = element(identifier: "status.history.zoomChart", in: app)
        let overviewRange = element(identifier: "status.history.overviewRange", in: app)
        let zoomRange = element(identifier: "status.history.zoomRange", in: app)
        let historyLegend = element(identifier: "status.history.legend", in: app)
        XCTAssertTrue(historyChart.waitForExistence(timeout: 5), "缺少历史状态全天总览")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 下卡应固定本地日全天")
        XCTAssertTrue(zoomRange.label.contains("09:30–11:30"), "011q-19 默认放大窗应为09:30–11:30：\(zoomRange.label)")
        XCTAssertTrue(zoomChart.exists, "011q-19 缺少两小时局部放大图")
        XCTAssertTrue(zoomChart.label.contains("横轴固定为 09:30–11:30"), "011q-19 放大图初始横轴应为09:30–11:30：\(zoomChart.label)")
        XCTAssertFalse(element(identifier: "status.history.rangePicker", in: app).exists, "011q-19 下卡不得保留时段切换")
        // 011q-19：新增整日总览 + 同步两小时放大共用图例的一条可读说明，旧底部时间轴已删除。
        XCTAssertTrue(historyLegend.exists, "缺少历史趋势图例")
        for lane in ["明显偏离", "轻微偏离", "与平时相近"] {
            XCTAssertTrue(app.staticTexts[lane].firstMatch.exists, "011q-19 历史图例缺少状态 \(lane)")
        }
        for word in ["证据不足", "缺测", "只读历史补算", "主动自评不画入趋势图"] {
            XCTAssertTrue(historyLegend.label.contains(word), "011q-19 历史图例缺少 \(word)：\(historyLegend.label)")
        }
        let historySelected = element(identifier: "status.history.selected", in: app)
        let historySelectedTime = element(identifier: "status.history.selectedTime", in: app)
        let historySlider = element(identifier: "status.history.slider", in: app)
        XCTAssertTrue(historySelectedTime.exists, "历史图下缺少所选时间")
        XCTAssertTrue(historySlider.exists && historySlider.isEnabled, "历史图下缺少可用滑块")
        XCTAssertTrue(historySelected.exists, "历史图初始应显示 10:30 已记录状态")
        XCTAssertEqual(app.sliders.matching(identifier: "status.history.slider").count, 1, "011q-19 历史区域仅有一个同步滑块")
        let defaultTime = historySelectedTime.label
        XCTAssertTrue(defaultTime.contains("10:30"), "默认应选择最新 10:30：\(defaultTime)")
        XCTAssertTrue(historySelected.label.contains("明显偏离"), "默认选中应为已记录的明显偏离：\(historySelected.label)")
        let defaultOverview = historyChart.label
        let defaultZoom = zoomChart.label
        let defaultRange = zoomRange.label
        XCTAssertTrue(defaultOverview.contains("游标 10:30"), "全天总览初始游标应在最新 10:30：\(defaultOverview)")
        XCTAssertTrue(defaultZoom.contains("游标 10:30"), "放大图初始游标应在最新 10:30：\(defaultZoom)")

        XCTAssertTrue(scrollHistoryChartAndSliderIntoSameScreen(chart: historyChart, slider: historySlider, in: app),
                      "常规字号下完整历史图与滑块应同屏：chart=" + String(describing: historyChart.frame) + " slider=" + String(describing: historySlider.frame) + " navBottom=" + String(describing: app.navigationBars.firstMatch.frame.maxY) + " tabTop=" + String(describing: app.tabBars.firstMatch.frame.minY))
        let navBottom = app.navigationBars.firstMatch.frame.maxY
        let tabTop = app.tabBars.firstMatch.frame.minY
        XCTAssertTrue(historyChart.exists && historyChart.frame.minY >= navBottom,
                      "常规字号下历史图与滑块应同屏：" + String(describing: historyChart.frame))
        XCTAssertLessThanOrEqual(historyChart.frame.maxY, historySlider.frame.minY,
                                 "历史滑块应紧邻图的下方：" + String(describing: historyChart.frame) + " / " + String(describing: historySlider.frame))
        XCTAssertLessThanOrEqual(historySlider.frame.maxY, tabTop)
        attachScreenshot(app, name: "phone-status-011q19-history-full-day-zoom")

        historySlider.adjust(toNormalizedSliderPosition: 0.75)
        let timeChanged = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", defaultTime),
            object: historySelectedTime
        )
        XCTAssertEqual(XCTWaiter.wait(for: [timeChanged], timeout: 3), .completed, "历史滑块移动后所选时间应变化")
        let gapTime = historySelectedTime.label
        let gapSelected = historySelected.label
        let gapOverview = historyChart.label
        let gapZoom = zoomChart.label
        let gapRange = zoomRange.label
        XCTAssertTrue(gapSelected.contains("没有已记录判定"), "全天总览的中段缺口不能吸附邻点：" + gapSelected)
        let gapDateText = gapTime.replacingOccurrences(of: "所选时间：", with: "")
        let gapHM = String(gapDateText.suffix(5))
        XCTAssertTrue(gapOverview.contains("游标 " + gapHM), "全天总览游标应跟随唯一历史滑块：" + gapOverview)
        XCTAssertTrue(gapZoom.contains("游标 " + gapHM), "两小时放大图游标应与全天总览一致：" + gapZoom)
        XCTAssertNotEqual(gapRange, defaultRange, "011q-19 放大窗应随所选时点平移一小时")
        XCTAssertTrue(gapRange.contains("所选时点前后各 1 小时"), "011q-19 放大窗须保持所选时点前后各一小时：\(gapRange)")
        XCTAssertNotEqual(gapZoom, defaultZoom, "011q-19 放大图内容与横轴应随游标一起变化")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 全天总览横轴不得随游标改变")
        XCTAssertEqual(historySlider.value as? String, gapDateText, "历史滑块值应与所选时间相同")
        XCTAssertEqual(current.label, topStatusBefore, "移动历史滑块不应改变顶部当前状态")
        XCTAssertEqual(mainSelected.label, mainSelectedBefore, "移动历史滑块不应改指标选点")
        XCTAssertEqual(mainSlider.value as? String, mainSliderValueBefore, "移动历史滑块不应改指标滑块位置")
        attachScreenshot(app, name: "phone-status-011q19-history-gap-independent")

        // 上卡指标滑块仍独立：移动它不改全天总览、放大图或历史选点。
        XCTAssertTrue(scrollSliderIntoSafeBand(mainSlider, in: app), "主指标滑块应能滚回安全区")
        mainSlider.adjust(toNormalizedSliderPosition: 0.7)
        XCTAssertTrue(waitForLabel(mainSelected) { $0 != mainSelectedBefore }, "移动主指标滑块后指标选点应变化")
        let mainValueAfterMove = mainSlider.value as? String
        let mainSelectedAfterMove = mainSelected.label
        XCTAssertEqual(current.label, topStatusBefore, "移动主指标滑块后顶部当前状态应保持")
        XCTAssertEqual(historySelectedTime.label, gapTime, "011q-19 上卡滑块不得改历史滑块选点")
        XCTAssertEqual(historySelected.label, gapSelected, "011q-19 上卡滑块不得改历史选点详情")
        XCTAssertEqual(historyChart.label, gapOverview, "011q-19 上卡滑块不得改全天总览")
        XCTAssertEqual(zoomChart.label, gapZoom, "011q-19 上卡滑块不得改两小时放大图")
        XCTAssertEqual(zoomRange.label, gapRange, "011q-19 上卡滑块不得改放大窗")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00")

        XCTAssertTrue(scrollSliderIntoSafeBand(historySlider, in: app), "历史滑块应能滚回可调区")
        historySlider.adjust(toNormalizedSliderPosition: 0.0)
        // XCUITest 的连续滑块调到 0 后可能停在轨道起点前数分钟；以滑块回报的精确游标核验同步，域边界00:00由选择逻辑单测精确覆盖。
        XCTAssertTrue(waitForLabel(historySelectedTime, timeout: 5) { $0 != gapTime && $0.contains("00:0") },
                      "011q-19 全天总览滑块拖到最左应选择本地 00:0x：\(historySelectedTime.label)")
        let midnightTime = historySelectedTime.label
        let midnightSliderValue = (historySlider.value as? String) ?? ""
        let midnightCursor = String(midnightSliderValue.suffix(5))
        let midnightCursorMinutes = Int(midnightCursor.suffix(2)) ?? -1
        XCTAssertTrue(midnightCursor == "00:00" || midnightCursor == "00:01" || midnightCursor == "00:02" || midnightCursor == "00:03", "011q-19 拖到最左的游标应在00:0x：" + midnightSliderValue)
        XCTAssertEqual(midnightSliderValue, midnightTime.replacingOccurrences(of: "所选时间：", with: ""), "拖到起点后滑块值应等于所选时间")
        let midnightSelected = historySelected.label
        let midnightOverview = historyChart.label
        let midnightZoom = zoomChart.label
        let midnightRange = zoomRange.label
        XCTAssertTrue(midnightSelected.contains("没有已记录判定"), "00:0x 缺口不应吸附邻点：\(midnightSelected)")
        let expectedZoomStart = String(format: "23:%02d", midnightCursorMinutes)
        let expectedZoomEnd = String(format: "01:%02d", midnightCursorMinutes)
        XCTAssertTrue(midnightRange.contains("\(expectedZoomStart)–\(expectedZoomEnd)"), "011q-19 移到00:0x的两小时放大窗应跨日为\(expectedZoomStart)–\(expectedZoomEnd)：\(midnightRange)")
        XCTAssertTrue(midnightZoom.contains("横轴固定为 \(expectedZoomStart)–\(expectedZoomEnd)"), "011q-19 放大图横轴应以所选00:0x为中心：\(midnightZoom)")
        XCTAssertTrue(midnightOverview.contains("游标 \(midnightCursor)"), "011q-19 总览游标应同步到00:0x：\(midnightOverview)")
        let midnightCursorText = midnightTime.replacingOccurrences(of: "所选时间：", with: "")
        XCTAssertTrue(midnightZoom.contains("游标 \(midnightCursorText)"), "011q-19 放大图游标应同步到所选时间\(midnightCursorText)：\(midnightZoom)")
        XCTAssertEqual(mainSelected.label, mainSelectedAfterMove, "移动历史滑块不应改上卡指标选点")
        XCTAssertEqual(current.label, topStatusBefore, "历史滑块移动不应改顶部当前状态")
        XCTAssertEqual(mainSlider.value as? String, mainValueAfterMove, "011q-19 移动历史滑块不得改上卡指标滑块")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 移到 00:00 后全天总览仍是整日")
        attachScreenshot(app, name: "phone-status-011q19-history-midnight-zoom")
    }
    func testHistoryRangeSelectionIsIndependentFromCurrentStatusCard() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "未进入状态页")
        resolvePendingFixtureIfPresent(app)

        let top = element(identifier: "status.current.value", in: app)
        XCTAssertTrue(top.waitForExistence(timeout: 5), "处理后缺少顶部当前结论")
        let topBefore = top.label
        let upperCaption = element(identifier: "status.curve.caption", in: app)
        let upperPicker = element(identifier: "status.rangePicker", in: app)
        let mainSelected = element(identifier: "status.timeline.selected", in: app)
        let mainSlider = element(identifier: "status.timeline.slider", in: app)
        XCTAssertTrue(upperCaption.waitForExistence(timeout: 5), "上卡缺少可区分范围的曲线说明")
        XCTAssertTrue(upperCaption.label.contains("04:30–10:30"), "上卡默认 6 小时说明应含 04:30–10:30：\(upperCaption.label)")
        let upperSix = rangeOption("6 小时", picker: "status.rangePicker", in: app)
        let upperAllDay = rangeOption("全天", picker: "status.rangePicker", in: app)
        XCTAssertTrue(upperSix.isSelected, "上卡默认仍应为 6 小时")
        let initialMainSelected = mainSelected.label
        let initialMainSliderValue = mainSlider.value as? String

        let historyModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(historyModule, in: app, maxSwipes: 12), "缺少历史状态趋势图模块")
        let overviewRange = element(identifier: "status.history.overviewRange", in: app)
        let zoomRange = element(identifier: "status.history.zoomRange", in: app)
        let historyChart = element(identifier: "status.history.chart", in: app)
        let zoomChart = element(identifier: "status.history.zoomChart", in: app)
        let historyTime = element(identifier: "status.history.selectedTime", in: app)
        let historySelected = element(identifier: "status.history.selected", in: app)
        let historySlider = element(identifier: "status.history.slider", in: app)
        XCTAssertTrue(historyChart.waitForExistence(timeout: 5), "011q-19 缺少全天总览趋势图")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 下卡应固定本地日全天")
        XCTAssertTrue(zoomRange.label.contains("09:30–11:30"), "011q-19 默认放大窗应为09:30–11:30：\(zoomRange.label)")
        XCTAssertFalse(element(identifier: "status.history.rangePicker", in: app).exists, "011q-19 下卡不得保留时段切换")
        XCTAssertEqual(app.segmentedControls.matching(identifier: "status.history.rangePicker").count, 0, "011q-19 不应留下下卡时段选择器")
        XCTAssertEqual(app.sliders.matching(identifier: "status.history.slider").count, 1, "011q-19 历史区域仅有一个同步滑块")
        XCTAssertTrue(historySlider.isEnabled, "011q-19 固定全天历史滑块应可用")
        XCTAssertTrue(historyTime.label.contains("10:30"), "默认历史趋势选点应为当前时刻10:30：\(historyTime.label)")
        XCTAssertTrue(historySelected.label.contains("明显偏离"), "默认10:30应显示已记录状态：\(historySelected.label)")
        let initialHistoryTime = historyTime.label
        let initialHistorySelected = historySelected.label
        let initialOverviewLabel = historyChart.label
        let initialZoomLabel = zoomChart.label
        let initialZoomRange = zoomRange.label

        // 上卡 6 小时 -> 全天：下卡仍是固定全天总览，单一滑块、放大窗和选点都不变。
        XCTAssertTrue(scrollToHittable(upperPicker, in: app, maxSwipes: 20, swipingUp: false), "无法滚回上卡范围选择器")
        XCTAssertTrue(upperAllDay.waitForExistence(timeout: 5), "上卡范围选择器缺少全天选项")
        upperAllDay.tap()
        XCTAssertTrue(waitForLabel(upperCaption) { $0.contains("00:00–10:30") }, "上卡切全天后曲线范围说明未更新：\(upperCaption.exists ? upperCaption.label : "缺失")")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 上卡切全天不得改下卡固定全天总览")
        XCTAssertEqual(historyTime.label, initialHistoryTime, "011q-19 上卡切全天不得改下卡历史选点")
        XCTAssertEqual(historySelected.label, initialHistorySelected, "011q-19 上卡切全天不得改下卡历史详情")
        XCTAssertEqual(historyChart.label, initialOverviewLabel, "011q-19 上卡切全天不得改下卡全天总览")
        XCTAssertEqual(zoomChart.label, initialZoomLabel, "011q-19 上卡切全天不得改下卡两小时放大图")
        XCTAssertEqual(zoomRange.label, initialZoomRange, "011q-19 上卡切全天不得改下卡放大窗")
        XCTAssertEqual(mainSelected.label, initialMainSelected, "上卡全天仍含 10:30，原上卡选点应保留")
        XCTAssertEqual(top.label, topBefore, "换范围不得改写顶部当前结论")
        attachScreenshot(app, name: "phone-status-011q19-upper-allday-lower-fixed-day")

        // 移动唯一历史滑块：两图同步，上卡范围/选点/滑块和顶部结论保持不变。
        XCTAssertTrue(scrollToHittable(historySlider, in: app, maxSwipes: 20), "无法滚到下卡历史滑块")
        XCTAssertTrue(scrollSliderIntoSafeBand(historySlider, in: app), "下卡历史滑块未位于安全可调区")
        historySlider.adjust(toNormalizedSliderPosition: 0.0)
        // XCUITest 的连续滑块调到 0 后可能停在轨道起点前数分钟；以滑块回报的精确游标核验两图同步，域边界的精确00:00由选择逻辑单测覆盖。
        XCTAssertTrue(waitForLabel(historyTime, timeout: 5) { $0 != initialHistoryTime && $0.contains("00:0") },
                      "011q-19 历史滑块拖到最左后所选时间应靠近00:00：\(historyTime.label)")
        let midnightTime = historyTime.label
        let midnightSliderValue = (historySlider.value as? String) ?? ""
        let midnightCursor = String(midnightSliderValue.suffix(5))
        let midnightCursorMinutes = Int(midnightCursor.suffix(2)) ?? -1
        XCTAssertTrue(midnightCursor == "00:00" || midnightCursor == "00:01" || midnightCursor == "00:02" || midnightCursor == "00:03", "011q-19 拖到最左的游标应在00:0x：" + midnightSliderValue)
        XCTAssertEqual(midnightSliderValue, midnightTime.replacingOccurrences(of: "所选时间：", with: ""), "拖到最左后滑块值应等于所选时间")
        let midnightSelected = historySelected.label
        let midnightOverview = historyChart.label
        let midnightZoom = zoomChart.label
        let midnightRange = zoomRange.label
        XCTAssertTrue(midnightSelected.contains("没有已记录判定"), "00:0x 没有记录时必须显示无记录，不吸附邻点：\(midnightSelected)")
        let expectedZoomStart = String(format: "23:%02d", midnightCursorMinutes)
        let expectedZoomEnd = String(format: "01:%02d", midnightCursorMinutes)
        XCTAssertTrue(midnightRange.contains("\(expectedZoomStart)–\(expectedZoomEnd)"), "011q-19 移到00:0x的两小时放大窗应跨日为\(expectedZoomStart)–\(expectedZoomEnd)：\(midnightRange)")
        XCTAssertTrue(midnightZoom.contains("横轴固定为 \(expectedZoomStart)–\(expectedZoomEnd)"), "011q-19 放大图横轴应随游标改为\(expectedZoomStart)–\(expectedZoomEnd)：\(midnightZoom)")
        let midnightCursorText = midnightTime.replacingOccurrences(of: "所选时间：", with: "")
        XCTAssertTrue(midnightOverview.contains("游标 \(midnightCursor)"), "011q-19 全天总览游标应同步到滑块回报的\(midnightCursor)：\(midnightOverview)")
        // 放大窗从昨天23:00起，跨到当天的00:0x游标带日期前缀；此处允许该可访问性文案格式。
        XCTAssertTrue(midnightZoom.contains("游标 \(midnightCursorText)"), "011q-19 放大图游标应同步到所选时间\(midnightCursorText)：\(midnightZoom)")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 移到00:0x后全天总览仍保持整日")
        XCTAssertEqual(mainSelected.label, initialMainSelected, "011q-19 下卡历史滑块不得改上卡选点")
        XCTAssertEqual(mainSlider.value as? String, initialMainSliderValue, "011q-19 下卡历史滑块不得改上卡指标滑块")
        XCTAssertEqual(top.label, topBefore, "011q-19 下卡历史滑块不得改顶部当前结论")
        attachScreenshot(app, name: "phone-status-011q19-history-midnight")

        // 上卡切回 6 小时：下卡仍是同一整日视图，保留已选历史时刻和两图同步结果。
        XCTAssertTrue(scrollToHittable(upperPicker, in: app, maxSwipes: 20, swipingUp: false), "无法滚回上卡范围选择器")
        XCTAssertTrue(upperSix.waitForExistence(timeout: 5), "上卡范围选择器缺少 6 小时选项")
        upperSix.tap()
        XCTAssertTrue(waitForLabel(upperCaption) { $0.contains("04:30–10:30") }, "上卡切回 6 小时后曲线说明未更新")
        XCTAssertEqual(historyTime.label, midnightTime, "011q-19 上卡范围往返不得改下卡历史选点")
        XCTAssertEqual(historySelected.label, midnightSelected, "011q-19 上卡范围往返不得改下卡历史详情")
        XCTAssertEqual(historyChart.label, midnightOverview, "011q-19 上卡范围往返不得改下卡全天总览")
        XCTAssertEqual(zoomChart.label, midnightZoom, "011q-19 上卡范围往返不得改下卡放大图")
        XCTAssertEqual(zoomRange.label, midnightRange, "011q-19 上卡范围往返不得改下卡放大窗")
        XCTAssertEqual(mainSelected.label, initialMainSelected, "上卡回到六小时后原选点应保留")
        XCTAssertEqual(top.label, topBefore, "上卡范围往返不得改顶部当前结论")

        // 上卡自身仍可用独立指标滑块；移动上卡滑块亦不得改下卡历史进度。
        XCTAssertTrue(scrollSliderIntoSafeBand(mainSlider, in: app), "上卡指标滑块应位于安全可调区")
        mainSlider.adjust(toNormalizedSliderPosition: 0.2)
        XCTAssertTrue(waitForLabel(mainSelected) { $0 != initialMainSelected }, "移动上卡滑块后上卡选点应变化")
        XCTAssertTrue(upperCaption.label.contains("04:30–10:30"), "上卡滑块应在当前6小时范围移动：\(upperCaption.label)")
        XCTAssertEqual(historyTime.label, midnightTime, "011q-19 上卡滑块不得改下卡历史选点")
        XCTAssertEqual(historySelected.label, midnightSelected, "011q-19 上卡滑块不得改下卡历史详情")
        XCTAssertEqual(historyChart.label, midnightOverview, "011q-19 上卡滑块不得改下卡全天总览")
        XCTAssertEqual(zoomChart.label, midnightZoom, "011q-19 上卡滑块不得改下卡放大图")
        XCTAssertEqual(zoomRange.label, midnightRange, "011q-19 上卡滑块不得改下卡放大窗")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00")
        XCTAssertEqual(top.label, topBefore, "上卡滑块不得改顶部当前结论")
        attachScreenshot(app, name: "phone-status-011q19-upper-independent-after-history")
    }
    /// 011q-19：空日也固定展示全天总览、两小时放大和可用的唯一历史滑块，不再转为旧空窗或切范围入口。
    func testPhoneHistoryEmptyDayKeepsActiveSliderWithZeroPoints() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusEmptyHistory"])
        resolvePendingFixtureIfPresent(app)
        let top = element(identifier: "status.current.value", in: app)
        let topBefore = top.label
        let historyModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(historyModule, in: app, maxSwipes: 12), "缺少历史状态趋势图模块")
        let empty = element(identifier: "status.history.empty", in: app)
        XCTAssertTrue(empty.waitForExistence(timeout: 5), "所选日期没有历史点时缺少空态说明")
        XCTAssertTrue(empty.label.contains("已记录的状态"), "空态应说明所选日期没有已记录的状态：" + empty.label)
        let overviewRange = element(identifier: "status.history.overviewRange", in: app)
        let zoomRange = element(identifier: "status.history.zoomRange", in: app)
        let historyChart = element(identifier: "status.history.chart", in: app)
        let zoomChart = element(identifier: "status.history.zoomChart", in: app)
        XCTAssertTrue(historyChart.exists && zoomChart.exists, "011q-19 空日仍应固定展示全天总览与两小时放大骨架")
        XCTAssertTrue(historyChart.label.contains("共有 0 个有效状态点"), "011q-19 无点总览必须明确0个有效点，不捏造趋势：" + historyChart.label)
        XCTAssertTrue(zoomChart.label.contains("共有 0 个有效状态点"), "011q-19 无点放大图必须明确0个有效点：" + zoomChart.label)
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 空日也应固定全天总览")
        XCTAssertTrue(zoomRange.label.contains("09:30–11:30"), "011q-19 空日放大轴仍按默认所选时点居中：\(zoomRange.label)")
        XCTAssertFalse(element(identifier: "status.history.rangePicker", in: app).exists, "011q-19 空日也不得恢复下卡时段切换器")
        let historySlider = element(identifier: "status.history.slider", in: app)
        let historySelectedTime = element(identifier: "status.history.selectedTime", in: app)
        let historySelected = element(identifier: "status.history.selected", in: app)
        XCTAssertTrue(historySlider.exists && historySlider.isEnabled, "011q-19 空日仍须保留可拖动查看无记录时点的唯一滑块")
        XCTAssertEqual(app.sliders.matching(identifier: "status.history.slider").count, 1, "011q-19 历史区域只保留一个同步滑块")
        XCTAssertTrue(historySelectedTime.label.contains("10:30") && historySelectedTime.label != "所选时间：—", "011q-19 空日仍显示默认所选时刻，不再以横线空态代替：" + historySelectedTime.label)
        XCTAssertTrue(historySelected.exists && historySelected.label.contains("该时点无记录"), "011q-19 空日所选时点应显示无记录详情：" + historySelected.label)
        XCTAssertEqual(historySlider.value as? String, historySelectedTime.label.replacingOccurrences(of: "所选时间：", with: ""), "空日所选时间与滑块浮点值应一致")
        XCTAssertEqual(top.label, topBefore, "空日不改变顶部当前结论")

        let initialEmptyTime = historySelectedTime.label
        XCTAssertTrue(scrollSliderIntoSafeBand(historySlider, in: app), "空日历史滑块应可滚到安全可调区")
        historySlider.adjust(toNormalizedSliderPosition: 0.0)
        // 连续滑块在 XCUITest 下可能停在00:0x；核验滑块回报的实际游标和两图同步，精确00:00由选择逻辑单测覆盖。
        XCTAssertTrue(waitForLabel(historySelectedTime, timeout: 5) { $0 != initialEmptyTime && $0.contains("00:0") }, "011q-19 空日滑块拖到最左应显示00:0x：\(historySelectedTime.label)")
        let emptySliderValue = (historySlider.value as? String) ?? ""
        let emptyCursor = String(emptySliderValue.suffix(5))
        let emptyCursorMinutes = Int(emptyCursor.suffix(2)) ?? -1
        XCTAssertTrue(emptyCursor == "00:00" || emptyCursor == "00:01" || emptyCursor == "00:02" || emptyCursor == "00:03", "011q-19 空日拖到最左的游标应在00:0x：" + emptySliderValue)
        XCTAssertEqual(emptySliderValue, historySelectedTime.label.replacingOccurrences(of: "所选时间：", with: ""), "空日拖到起点后滑块值应等于所选时间")
        XCTAssertTrue(historySelected.label.contains("该时点无记录"), "空日00:0x仍应为无记录，不吸附、不插值：" + historySelected.label)
        XCTAssertTrue(historyChart.label.contains("游标 \(emptyCursor)"), "011q-19 空日总览游标也应随唯一滑块移动：" + historyChart.label)
        let emptyZoomStart = String(format: "23:%02d", emptyCursorMinutes)
        let emptyZoomEnd = String(format: "01:%02d", emptyCursorMinutes)
        XCTAssertTrue(zoomRange.label.contains("\(emptyZoomStart)–\(emptyZoomEnd)"), "011q-19 空日移到00:0x后放大窗也应跨日同步：\(zoomRange.label)")
        XCTAssertTrue(zoomChart.label.contains("横轴固定为 \(emptyZoomStart)–\(emptyZoomEnd)"), "011q-19 空日放大图横轴应锁定跨日两小时窗：" + zoomChart.label)
        let emptyCursorText = historySelectedTime.label.replacingOccurrences(of: "所选时间：", with: "")
        XCTAssertTrue(zoomChart.label.contains("游标 \(emptyCursorText)"), "011q-19 空日放大图游标应同步到所选时间：" + zoomChart.label)
        XCTAssertTrue(empty.exists, "拖动滑块后空日说明仍应保留")
        XCTAssertEqual(top.label, topBefore, "空日移动历史滑块不得改顶部结论")
        attachScreenshot(app, name: "phone-status-011q19-history-empty-active-slider")
    }
    /// 011q-19：旧点在全天范围内，固定整日总览应直接显示；默认今天仍选当前时刻，不吸附，拖回00:00保持无记录。
    func testPhoneHistoryOutOfRangeRecordIsVisibleInFullDayView() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusOutOfRangeHistory"])
        resolvePendingFixtureIfPresent(app)
        let historyModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(historyModule, in: app, maxSwipes: 12), "缺少历史状态趋势图模块")
        XCTAssertFalse(element(identifier: "status.history.empty", in: app).exists, "011q-19 全天总览已有旧点，不能再显示范围空态")
        let historyChart = element(identifier: "status.history.chart", in: app)
        let zoomChart = element(identifier: "status.history.zoomChart", in: app)
        XCTAssertTrue(historyChart.waitForExistence(timeout: 5), "011q-19 全天总览应直接显示在旧 00:30 范围内的记录")
        XCTAssertTrue(historyChart.label.contains("共有 1 个有效状态点"), "011q-19 固定全天视图应只计入这条旧记录：" + historyChart.label)
        XCTAssertTrue(historyChart.label.contains("最新 与平时相近 00:30"), "011q-19 全天总览应可直接看到00:30的旧点：" + historyChart.label)
        XCTAssertTrue(zoomChart.exists, "011q-19 固定放大图也必须存在")
        XCTAssertEqual(element(identifier: "status.history.overviewRange", in: app).label, "全天总览 · 00:00–24:00", "011q-19 不得退回被剥夺全天入口的旧窗口")
        XCTAssertFalse(element(identifier: "status.history.rangePicker", in: app).exists, "011q-19 下卡不可再要求切全天")
        let historySlider = element(identifier: "status.history.slider", in: app)
        let historySelectedTime = element(identifier: "status.history.selectedTime", in: app)
        let historySelected = element(identifier: "status.history.selected", in: app)
        XCTAssertTrue(historySlider.exists && historySlider.isEnabled, "011q-19 全天已有历史点，滑块应可用")
        let defaultTime = historySelectedTime.label
        XCTAssertTrue(defaultTime.contains("10:30"), "今天默认初始仍为当前时刻10:30，不能自动吸附到旧点：" + defaultTime)
        XCTAssertTrue(historySelected.exists && historySelected.label.contains("没有已记录判定"), "011q-19 默认10:30没有记录时不得吸附00:30：" + historySelected.label)
        XCTAssertEqual(app.sliders.matching(identifier: "status.history.slider").count, 1, "011q-19 历史区域只保留一个同步滑块")
        attachScreenshot(app, name: "phone-status-011q19-history-out-of-range-visible")

        XCTAssertTrue(scrollToHittable(historySlider, in: app, maxSwipes: 12), "011q-19 找不到全天总览历史滑块")
        XCTAssertTrue(scrollSliderIntoSafeBand(historySlider, in: app), "011q-19 历史滑块未位于安全可调区")
        historySlider.adjust(toNormalizedSliderPosition: 0.0)
        // XCUITest 的连续滑块调到 0 后可能停在轨道起点前数分钟；以滑块回报的精确游标核验两图同步，域边界的精确00:00由选择逻辑单测覆盖。
        XCTAssertTrue(waitForLabel(historySelectedTime, timeout: 5) { $0 != defaultTime && $0.contains("00:0") },
                      "011q-19 拖到最左应进入自然日00:0x起点附近：" + historySelectedTime.label)
        let sliderValue = (historySlider.value as? String) ?? ""
        let cursor = String(sliderValue.suffix(5))
        let cursorMinutes = Int(cursor.suffix(2)) ?? -1
        XCTAssertTrue(cursor == "00:00" || cursor == "00:01" || cursor == "00:02" || cursor == "00:03", "011q-19 拖到最左的游标应靠近00:00：" + sliderValue)
        XCTAssertTrue(historySelected.label.contains("没有已记录判定"), "00:0x 不是00:30旧点，不得就近吸附：" + historySelected.label)
        XCTAssertTrue(historyChart.label.contains("游标 \(cursor)"), "011q-19 拖到起点附近后总览游标应与滑块相同：" + historyChart.label)
        let expectedLeft = String(format: "23:%02d", cursorMinutes)
        let expectedRight = String(format: "01:%02d", cursorMinutes)
        XCTAssertTrue(zoomChart.label.contains("横轴固定为 \(expectedLeft)–\(expectedRight)"), "011q-19 移到00:0x后放大窗应跨日为\(expectedLeft)–\(expectedRight)：" + zoomChart.label)
        attachScreenshot(app, name: "phone-status-011q19-history-out-of-range-midnight")
    }
    func testDemoDailyReviewExportIsBlockedWithoutFixture() {
        let app = launchDemoApp()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "冷启动未进入状态页")
        let reviewToggle = element(identifier: "status.reviewDetails.toggle", in: app)
        XCTAssertTrue(scrollToHittable(reviewToggle, in: app, maxSwipes: 30), "011h-2 普通演示缺少统计与反馈折叠入口")
        reviewToggle.tap()
        XCTAssertTrue(element(identifier: "dailyReview.home", in: app).waitForExistence(timeout: 20), "展开统计与反馈后未加载每日回顾主体")
        XCTAssertFalse(app.navigationBars["每日回顾"].exists, "011h-2 统计与反馈应内嵌状态页，不再进入独立每日回顾")
        XCTAssertFalse(element(identifier: "dailyReview.fixtureBanner", in: app).exists, "普通演示不应带固定样例横幅")

        // 普通演示只向过去的日期写合成记录，今天没有记录：应显示空日，不能借用前一天或显示零有效。
        let emptyDay = element(identifier: "dailyReview.emptyDay", in: app)
        XCTAssertTrue(scrollUntilExists(emptyDay, in: app, maxSwipes: 30), "普通演示今天没有记录时应显示空日")
        XCTAssertTrue(emptyDay.label.contains("当天暂无记录"), "空日应明确显示当天暂无记录：\(emptyDay.label)")
        XCTAssertFalse(element(identifier: "dailyReview.coverage", in: app).exists, "空日不得显示上一日或零有效内容")
        XCTAssertFalse(element(identifier: "dailyReview.metrics", in: app).exists, "空日不得显示上一日的指标内容")
        let previousDay = element(identifier: "dailyReview.day.previous", in: app)
        let nextDay = element(identifier: "dailyReview.day.next", in: app)
        let todayButton = element(identifier: "dailyReview.day.today", in: app)
        XCTAssertTrue(previousDay.exists, "每日回顾缺少前一天入口")
        XCTAssertTrue(nextDay.exists, "每日回顾缺少后一天入口")
        XCTAssertTrue(todayButton.exists, "每日回顾缺少返回今天入口")
        XCTAssertTrue(previousDay.isEnabled, "存在过去记录时应可切到前一天")
        XCTAssertFalse(nextDay.isEnabled, "今天已是可选上限，后一天必须禁用")
        XCTAssertFalse(todayButton.isEnabled, "当前已是今天，返回今天必须禁用")
        let dateButton = element(identifier: "dailyReview.date", in: app)
        XCTAssertTrue(scrollToHittable(dateButton, in: app, maxSwipes: 10, swipingUp: false), "找不到日期选择入口")
        dateButton.tap()
        let dayPicker = element(identifier: "dailyReview.dayPicker", in: app)
        XCTAssertTrue(dayPicker.waitForExistence(timeout: 5), "点日期后未打开日期选择器")
        let pickerCancel = element(identifier: "dailyReview.dayPicker.cancel", in: app)
        XCTAssertTrue(pickerCancel.waitForExistence(timeout: 5), "日期选择器缺少取消入口")
        pickerCancel.tap()
        XCTAssertTrue(pickerCancel.waitForNonExistence(timeout: 5), "取消后未关闭日期选择器")
        XCTAssertTrue(scrollUntilExists(previousDay, in: app, maxSwipes: 10, swipingUp: false), "关闭日期选择器后找不到前一天")
        previousDay.tap()
        XCTAssertTrue(emptyDay.waitForNonExistence(timeout: 20), "切到有记录的前一天后应离开空日")
        let coverage = element(identifier: "dailyReview.coverage", in: app)
        XCTAssertTrue(scrollUntilExists(coverage, in: app, maxSwipes: 30), "前一天有记录时未加载每日回顾摘要")

        let blocked = element(identifier: "dailyReview.export.demoBlocked", in: app)
        XCTAssertTrue(scrollToHittable(blocked, in: app, maxSwipes: 30), "普通演示缺少导出阻断说明")
        XCTAssertTrue(blocked.label.contains("演示模式") && blocked.label.contains("合成数据"), "阻断说明应写明演示合成数据：\(blocked.label)")
        let generate = element(identifier: "dailyReview.export.generate", in: app)
        XCTAssertTrue(scrollToHittable(generate, in: app, maxSwipes: 15), "找不到独立导出入口")
        XCTAssertFalse(generate.isEnabled, "普通演示合成数据不得生成独立导出副本")
        XCTAssertFalse(element(identifier: "dailyReview.export.status", in: app).exists, "演示模式不应出现「导出状态：完整/不完整」结果")
        XCTAssertFalse(element(identifier: "dailyReview.export.share", in: app).exists, "演示模式不应提供合成导出分享")
        attachScreenshot(app, name: "daily-review-demo-export-blocked")
    }

    /// 011h 每日回顾：汇总模块、反馈落盘、独立导出及 fixture 必须标为不完整。
    func testDailyReviewShowsSummaryFeedbackAndIndependentExport() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "冷启动未进入状态页")
        resolvePendingFixtureIfPresent(app)
        let reviewToggle = element(identifier: "status.reviewDetails.toggle", in: app)
        XCTAssertTrue(scrollToHittable(reviewToggle, in: app, maxSwipes: 30), "011h-2 缺少统计与反馈折叠入口")
        reviewToggle.tap()
        let home = element(identifier: "dailyReview.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 10), "展开统计与反馈后每日回顾主体未加载")
        XCTAssertTrue(app.navigationBars["状态"].exists, "011h-2 统计与反馈应内嵌在状态页")
        XCTAssertFalse(app.navigationBars["每日回顾"].exists, "011h-2 不应再进入独立每日回顾页")
        XCTAssertTrue(element(identifier: "dailyReview.fixtureBanner", in: app).waitForExistence(timeout: 5), "固定样例应明确标注合成数据")
        attachScreenshot(app, name: "daily-review-top")

        for identifier in [
            "dailyReview.coverage", "dailyReview.deviation", "dailyReview.subjective",
            "dailyReview.factors", "dailyReview.unfinished",
            "dailyReview.feedback", "dailyReview.selfRating", "dailyReview.export"
        ] {
            XCTAssertTrue(scrollUntilExists(element(identifier: identifier, in: app), in: app, maxSwipes: 8), "每日回顾缺少模块 \(identifier)")
        }

        XCTAssertFalse(element(identifier: "dailyReview.timeline", in: app).exists, "011h-2 已取消旧独立每日回顾时间线，双行共同时间线在状态页")
        XCTAssertFalse(element(identifier: "dailyReview.timeline.toggle", in: app).exists, "011h-2 不应保留旧时间线折叠入口")

        let helpful = element(identifier: "dailyReview.feedback.veryHelpful", in: app)
        XCTAssertTrue(scrollToHittable(helpful, in: app, maxSwipes: 12), "找不到选填的回顾反馈选项")
        helpful.tap()
        let saved = element(identifier: "dailyReview.feedback.saved", in: app)
        XCTAssertTrue(saved.waitForExistence(timeout: 5), "选择反馈后未显示已保存文案")
        XCTAssertTrue(saved.label.contains("很有帮助"), "反馈未保存为所选值：\(saved.label)")
        attachScreenshot(app, name: "daily-review-feedback-saved")

        let bedtime = element(identifier: "dailyReview.bedtime.rate", in: app)
        XCTAssertTrue(scrollToHittable(bedtime, in: app, maxSwipes: 4), "缺少睡前自评入口")
        XCTAssertTrue(element(identifier: "dailyReview.dailyReview.rate", in: app).exists, "缺少每日回顾自评入口")

        let generate = element(identifier: "dailyReview.export.generate", in: app)
        XCTAssertTrue(scrollToHittable(generate, in: app, maxSwipes: 8), "缺少独立导出副本入口")
        generate.tap()
        let exportStatus = element(identifier: "dailyReview.export.status", in: app)
        XCTAssertTrue(exportStatus.waitForExistence(timeout: 20), "生成导出副本后未显示导出状态")
        XCTAssertTrue(exportStatus.label.contains("不完整"), "固定样例不得声称为完整导出：\(exportStatus.label)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "固定样例数据")).firstMatch.exists, "不完整原因应写明固定样例数据")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "daily_reviews.json")).firstMatch.exists, "导出结果应列出数据文件大小与 SHA-256")
        XCTAssertTrue(element(identifier: "dailyReview.export.share", in: app).exists, "导出后应出现分享入口")
        attachScreenshot(app, name: "daily-review-export-partial")
    }

    /// 011h-1 每日回顾：全天重建后的三档合计、可算指标、偏离事件，以及顶部页签切回后按新查看时刻重建。
    func testDailyReviewDayReconstructionCoverageMetricsAndReload() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusReconstructionFixture"])
        resolvePendingFixtureIfPresent(app)
        let reviewToggle = element(identifier: "status.reviewDetails.toggle", in: app)
        // 状态首页的右侧留白拖滚在本机长补算段页面曾多次回到顶部；左侧留白避开滑块和滚动条。
        XCTAssertTrue(scrollToHittable(reviewToggle, in: app, maxSwipes: 30, useLeftMargin: true), "011h-2 重建样例缺少统计与反馈折叠入口")
        reviewToggle.tap()
        let home = element(identifier: "dailyReview.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 20), "展开统计与反馈后，重建样例的每日回顾主体未加载")
        XCTAssertTrue(app.navigationBars["状态"].exists, "011h-2 统计与反馈应内嵌状态页")
        XCTAssertFalse(app.navigationBars["每日回顾"].exists, "011h-2 不应再出现独立每日回顾导航")
        let tiers = element(identifier: "dailyReview.coverage.tiers", in: app)
        XCTAssertTrue(scrollUntilExists(tiers, in: app, maxSwipes: 8), "缺少三档合计说明")
        XCTAssertTrue(tiers.label.contains("三档合计") && tiers.label.contains("有效监测"), "三档合计应对平有效监测：\(tiers.label)")
        XCTAssertTrue(tiers.label.contains("分母是有效监测秒数"), "三档占比的分母应是有效监测秒数：\(tiers.label)")
        XCTAssertFalse(tiers.label.contains("分母是全天窗口"), "三档占比的分母不得写成全天窗口：\(tiers.label)")
        for suffix in ["similar", "mildDeviation", "obviousDeviation"] {
            let tier = element(identifier: "dailyReview.coverage.tier.\(suffix)", in: app)
            XCTAssertTrue(tier.exists, "缺少三档中的 \(suffix)")
            XCTAssertTrue(tier.label.contains("%"), "有效监测大于 0 时三档仍应显示占比：\(tier.label)")
        }
        let uncomputed = element(identifier: "dailyReview.coverage.uncomputed", in: app)
        XCTAssertTrue(uncomputed.exists && uncomputed.label.contains("尚未计算 0 秒"), "完整重建不应有尚未计算时长：\(uncomputed.label)")
        XCTAssertFalse(element(identifier: "dailyReview.coverage.incomplete", in: app).exists, "完整重建不应显示尚未算全提示")
        let metrics = element(identifier: "dailyReview.metrics", in: app)
        XCTAssertTrue(scrollUntilExists(metrics, in: app, maxSwipes: 8), "缺少今日三项指标摘要")
        let heart = element(identifier: "dailyReview.metrics.heartRate", in: app)
        XCTAssertTrue(heart.exists && heart.label.contains("心率：") && heart.label.contains("次/分"), "今日心率摘要缺少样本与单位：\(heart.label)")
        XCTAssertTrue(element(identifier: "dailyReview.metrics.hrvSDNN", in: app).exists, "缺少今日 SDNN 摘要")
        XCTAssertTrue(element(identifier: "dailyReview.metrics.hrvRMSSD", in: app).exists, "缺少今日 RMSSD 摘要")
        let eventSummary = element(identifier: "dailyReview.deviation.events.summary", in: app)
        XCTAssertTrue(scrollUntilExists(eventSummary, in: app, maxSwipes: 8), "缺少当日新开/跨日延续事件摘要")
        XCTAssertTrue(eventSummary.label.contains("当日新开") && eventSummary.label.contains("跨日延续") && eventSummary.label.contains("窗口内跨度"), "事件摘要应区分新开与跨日延续：\(eventSummary.label)")
        XCTAssertTrue(scrollUntilExists(element(identifier: "dailyReview.deviation.event.note", in: app), in: app, maxSwipes: 8), "缺少事件跨度与三档时长分开统计的说明")
        attachScreenshot(app, name: "daily-review-011h1-reconstruction")
        let reviewDate = element(identifier: "dailyReview.date", in: app)
        guard let initialGeneration = reviewDate.value as? String, initialGeneration.hasPrefix("reloadGeneration=") else {
            XCTFail("每日回顾缺少刷新代次的可访问值")
            return
        }
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置与导出"].waitForExistence(timeout: 10), "未能切到设置页签")
        app.tabBars.buttons["状态"].tap()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "切回状态页签后未回到状态页")
        XCTAssertTrue(reviewDate.waitForExistence(timeout: 10), "切回状态页签后应保留已展开的统计与反馈")
        XCTAssertFalse(app.navigationBars["每日回顾"].exists, "011h-2 不应再进入独立每日回顾页")
        expectation(for: NSPredicate(format: "value != %@", initialGeneration), evaluatedWith: reviewDate)
        waitForExpectations(timeout: 20)
        attachScreenshot(app, name: "daily-review-011h1-after-tab-switch")
    }

    /// 011i 诊断与回放：覆盖/延迟/耗电/基线/判定/同步、实验参数可恢复、回放无副作用、脱敏摘要导出。
    func testDiagnosticsReplayExperimentAndSanitizedExport() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture"])
        app.tabBars.buttons["设置"].tap()
        let entry = element(identifier: "settings.diagnosticsReplay", in: app)
        XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 50), "设置中找不到诊断与回放入口")
        entry.tap()
        XCTAssertTrue(app.navigationBars["诊断与回放"].waitForExistence(timeout: 10), "未进入诊断与回放")
        let home = element(identifier: "diagnostics.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 20), "诊断页主体未加载")
        XCTAssertTrue(element(identifier: "diagnostics.fixtureBanner", in: app).waitForExistence(timeout: 5), "固定样例应明确标注合成数据")
        XCTAssertTrue(element(identifier: "diagnostics.coverage.summary", in: app).waitForExistence(timeout: 5), "缺少覆盖与间隔摘要")
        attachScreenshot(app, name: "diagnostics-replay-top")

        for identifier in [
            "diagnostics.coverage.summary", "diagnostics.latency", "diagnostics.energy",
            "diagnostics.baselines", "diagnostics.reconciliation", "diagnostics.judgment", "diagnostics.sync",
            "diagnostics.experiment.save", "diagnostics.replay.run", "diagnostics.export.generate"
        ] {
            XCTAssertTrue(scrollUntilExists(element(identifier: identifier, in: app), in: app, maxSwipes: 20), "诊断页缺少模块 \(identifier)")
            if identifier == "diagnostics.reconciliation" {
                let summary = element(identifier: "diagnostics.reconciliation.summary", in: app)
                XCTAssertTrue(summary.waitForExistence(timeout: 5), "缺少六条动态基线对账汇总")
                XCTAssertTrue(summary.label.contains("六条动态基线") && summary.label.contains("7/30/90") && summary.label.contains("候选窗"), "对账汇总未说明 011r-1 六窗：\(summary.label)")
                for metric in ["heartRate", "hrvSDNN"] {
                    for lookback in ["7", "30", "90"] {
                        let baselineRow = element(identifier: "diagnostics.reconciliation.row.\(metric).\(lookback)", in: app)
                        XCTAssertTrue(scrollUntilExists(baselineRow, in: app, maxSwipes: 6), "缺少 \(metric) \(lookback) 天动态基线对账行")
                        XCTAssertTrue(baselineRow.label.contains("动态基线") && baselineRow.label.contains("有效日") && baselineRow.label.contains("格") && baselineRow.label.contains("覆盖率"), "动态基线行缺窗口/有效日/格数/覆盖率：\(baselineRow.label)")
                        XCTAssertTrue(baselineRow.label.contains("中位 M") && baselineRow.label.contains("MAD") && baselineRow.label.contains("Z") && baselineRow.label.contains("分数"), "动态基线行缺 M/MAD/Z/分数：\(baselineRow.label)")
                    }
                    let metricLine = element(identifier: "diagnostics.reconciliation.metric.\(metric)", in: app)
                    XCTAssertTrue(metricLine.exists, "缺少 \(metric) 评分权重行")
                    XCTAssertTrue(metricLine.label.contains("新鲜样本") && metricLine.label.contains("平滑权重") && metricLine.label.contains("有效权重") && metricLine.label.contains("贡献"), "评分权重行缺新鲜样本、平滑权重、有效权重或贡献：\(metricLine.label)")
                }
                attachScreenshot(app, name: "diagnostics-reconciliation")
            }
        }

        let save = element(identifier: "diagnostics.experiment.save", in: app)
        XCTAssertTrue(scrollToHittable(save, in: app, maxSwipes: 20), "实验参数保存按钮不可点击")
        save.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "已保存实验参数")).firstMatch.waitForExistence(timeout: 5), "保存实验参数后没有提示")
        let reset = element(identifier: "diagnostics.experiment.reset", in: app)
        XCTAssertTrue(scrollToHittable(reset, in: app, maxSwipes: 5), "实验参数恢复默认按钮不可点击")
        reset.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "已恢复候选默认值")).firstMatch.waitForExistence(timeout: 5), "恢复默认后没有提示")

        let run = element(identifier: "diagnostics.replay.run", in: app)
        XCTAssertTrue(scrollToHittable(run, in: app, maxSwipes: 10), "开始回放按钮不可点击")
        run.tap()
        let result = element(identifier: "diagnostics.replay.result", in: app)
        XCTAssertTrue(result.waitForExistence(timeout: 10), "回放完成后没有结果")
        XCTAssertTrue(result.label.contains("回放点"), "回放结果缺少点数：\(result.label)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "副作用：通知 0")).firstMatch.exists, "回放结果应注明没有通知等副作用")
        attachScreenshot(app, name: "diagnostics-replay-result")

        // DEF-011-007：首轮回放不在主线程同步完成；结果必须带首屏/完成耗时。
        let timing = element(identifier: "diagnostics.replay.timing", in: app)
        XCTAssertTrue(timing.waitForExistence(timeout: 5), "异步回放完成后应显示首屏/完成耗时")
        XCTAssertTrue(timing.label.contains("首屏数据就绪") && timing.label.contains("本次回放完成") && timing.label.contains("自打开至完成"), "缺少首屏或回放耗时：\(timing.label)")
        XCTAssertTrue(timing.label.contains("结果范围 最近 90 天"), "结果应标注本次范围：\(timing.label)")
        let firstScreen = element(identifier: "diagnostics.replay.firstScreen", in: app)
        XCTAssertTrue(firstScreen.exists, "缺少首屏数据就绪时间")
        XCTAssertTrue(timing.label.contains("秒"), "耗时应为可见秒数：\(timing.label)")
        let recentLabel = result.label

        let coverageText = element(identifier: "diagnostics.replay.validation.coverage", in: app)
        XCTAssertTrue(scrollUntilExists(coverageText, in: app, maxSwipes: 8), "011w 回放结果缺少覆盖率")
        XCTAssertTrue(coverageText.label.contains("事件覆盖") && coverageText.label.contains("分钟覆盖") && coverageText.label.contains("时点留存"), "011w 事件级与分钟级覆盖应分开：\(coverageText.label)")
        XCTAssertFalse(coverageText.label.contains("nan"), "覆盖率分母为 0 时不得输出 nan：\(coverageText.label)")
        let staleText = element(identifier: "diagnostics.replay.validation.stale", in: app)
        XCTAssertTrue(scrollUntilExists(staleText, in: app, maxSwipes: 4), "011w 回放结果缺少陈旧误判")
        XCTAssertTrue(staleText.label.contains("陈旧误判") && staleText.label.contains("边界值") && staleText.label.contains("有效期 14400 秒"), "011w 陈旧误判应固定四小时边界：\(staleText.label)")
        XCTAssertTrue(staleText.label.contains("最大证据年龄"), "011w 陈旧误判应给出最大证据年龄：\(staleText.label)")
        let rulesText = element(identifier: "diagnostics.replay.validation.rules", in: app)
        XCTAssertTrue(scrollUntilExists(rulesText, in: app, maxSwipes: 4), "011w 回放结果缺少规则冻结")
        XCTAssertTrue(rulesText.label.contains("规则冻结 是") && rulesText.label.contains("规则指纹 replay-rules-v1-"), "011w 规则应冻结并带指纹：\(rulesText.label)")
        let versionsText = element(identifier: "diagnostics.replay.validation.versions", in: app)
        XCTAssertTrue(scrollUntilExists(versionsText, in: app, maxSwipes: 4), "011w 回放结果缺少输入/结果版本")
        XCTAssertTrue(versionsText.label.contains("输入版本 replay-input-v1-") && versionsText.label.contains("结果版本 replay-result-v1-"), "011w 回放应保留输入版本与结果版本：\(versionsText.label)")
        let inputText = element(identifier: "diagnostics.replay.validation.input", in: app)
        XCTAssertTrue(scrollUntilExists(inputText, in: app, maxSwipes: 4), "011w 回放结果缺少输入清单")
        XCTAssertTrue(inputText.label.contains("输入清单") && inputText.label.contains("到达时间记录") && inputText.label.contains("基线历史输入"), "011w 输入清单应可对账：\(inputText.label)")
        attachScreenshot(app, name: "diagnostics-replay-validation")

        // 切换范围自动重启回放；全部历史也要完成并记录耗时。快速切回时旧结果不得覆盖新范围。
        let allScope = app.buttons["全部历史"].firstMatch
        XCTAssertTrue(scrollToHittable(allScope, in: app, maxSwipes: 25, swipingUp: false), "找不到全部历史范围按钮")
        allScope.tap()
        let allHistoryDeadline = Date().addingTimeInterval(20)
        while Date() < allHistoryDeadline && !(result.exists && result.label.contains("范围 全部历史")) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(result.exists && result.label.contains("范围 全部历史"), "切换后全部历史回放未完成：\(result.label)")
        XCTAssertTrue(timing.label.contains("结果范围 全部历史"), "全部历史完成耗时未更新：\(timing.label)")
        XCTAssertTrue(result.label.contains("回放点"), "全部历史缺少回放点数：\(result.label)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "副作用：通知 0")).firstMatch.exists, "全部历史回放仍应零副作用")
        let recentScope = app.buttons["最近 90 天"].firstMatch
        XCTAssertTrue(scrollToHittable(recentScope, in: app, maxSwipes: 5), "找不到最近 90 天范围按钮")
        allScope.tap()
        recentScope.tap()
        let recentDeadline = Date().addingTimeInterval(20)
        while Date() < recentDeadline && !(result.exists && result.label.contains("范围 最近 90 天")) {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(result.exists && result.label.contains("范围 最近 90 天"), "快速切回最近 90 天后旧结果覆盖了当前范围：\(result.label)")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(result.exists && result.label.contains("范围 最近 90 天"), "旧范围结果在切回后迟到覆盖：\(result.label)")
        XCTAssertEqual(result.label, recentLabel, "同范围回放结果应一致：\(result.label) vs \(recentLabel)")

        let generate = element(identifier: "diagnostics.export.generate", in: app)
        XCTAssertTrue(scrollToHittable(generate, in: app, maxSwipes: 25), "缺少生成脱敏诊断摘要按钮")
        generate.tap()
        let status = element(identifier: "diagnostics.export.status", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 20), "生成后未显示脱敏摘要状态")
        XCTAssertTrue(status.label.contains("已生成脱敏摘要"), "导出状态文案不对：\(status.label)")
        XCTAssertTrue(element(identifier: "diagnostics.export.share", in: app).exists, "导出后应出现分享入口")
        attachScreenshot(app, name: "diagnostics-export-sanitized")
    }

    /// 011j-1：待评提醒可选择「我正在睡觉」，只保存原提醒时刻的独立回答；不得生成五档压力分。
    func testSleepingAtPendingReminderStaysSeparateFromFiveLevelRatings() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture"])
        let pendingEntry = element(identifier: "status.pending.enter", in: app)
        XCTAssertTrue(scrollToHittable(pendingEntry, in: app, maxSwipes: 8), "固定样例应显示待评入口")
        pendingEntry.tap()
        let pending = element(identifier: "status.pending.level.3", in: app)
        XCTAssertTrue(pending.waitForExistence(timeout: 10), "进入待评后应显示可睡眠回答的五档编辑页")
        let reminder = element(identifier: "status.pending.reminderAt", in: app)
        XCTAssertTrue(reminder.waitForExistence(timeout: 5), "待评缺少原提醒时间")
        XCTAssertTrue(reminder.label.hasPrefix("原提醒 ") && reminder.label.count > "原提醒 ".count, "待评原提醒时间不应为空")

        let sleep = element(identifier: "status.pending.sleep", in: app)
        XCTAssertTrue(scrollToHittable(sleep, in: app), "待评旁缺少「我正在睡觉」")
        XCTAssertTrue(sleep.label.contains("我正在睡觉"), "睡眠回答按钮文案不对：\(sleep.label)")
        sleep.tap()
        XCTAssertTrue(pending.waitForNonExistence(timeout: 10), "睡眠回答后这条待评不应再次出现")
        let notice = element(identifier: "status.notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "保存睡眠回答后缺少确认提示")
        XCTAssertTrue(notice.label.contains("当时正在睡觉"), "睡眠确认未明确回答内容：\(notice.label)")
        XCTAssertTrue(notice.label.contains("没有生成压力评分"), "睡眠确认不得暗示生成了压力评分：\(notice.label)")
        attachScreenshot(app, name: "sleep-answer-saved")

        app.tabBars.buttons["自评"].tap()
        XCTAssertTrue(app.navigationBars["自评"].waitForExistence(timeout: 10), "保存睡眠回答后无法进入自评列表")
        let sleepHeader = app.staticTexts["睡眠回答（1）"].firstMatch
        XCTAssertTrue(scrollUntilExists(sleepHeader, in: app, maxSwipes: 20), "自评列表应单列一条睡眠回答")
        let sleepRow = element(identifier: "rating.sleepAnswer.row", in: app)
        XCTAssertTrue(scrollUntilExists(sleepRow, in: app, maxSwipes: 20), "睡眠回答缺少独立列表行")
        XCTAssertTrue(app.staticTexts["正在睡觉"].firstMatch.exists, "睡眠回答行应显示回答内容")
        // SwiftUI 可能把带 identifier 的 VStack 的 label 拆给子 Text；直接检查本页真实呈现的文本。
        // 固定样例的日历固定为 UTC，而自评列表按设备本地时区格式化同一时刻；这里验证原提醒与回答同时可见，
        // 精确的 reminderAt 留存由 SubjectiveSleepAnswerTests 与导出测试核对。
        let allStaticLabels = app.staticTexts.allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(allStaticLabels.contains(where: { $0.contains("原提醒") && $0.contains("回答") }), "睡眠回答没有同时显示原提醒时间和回答时间：\(allStaticLabels)")
        XCTAssertTrue(allStaticLabels.contains(where: { $0.contains("定时自评") }), "睡眠回答应保留提醒情境：\(allStaticLabels)")
        XCTAssertTrue(allStaticLabels.contains(where: { $0.contains("不生成压力评分") }), "睡眠行缺少不生成压力评分的说明：\(allStaticLabels)")
        XCTAssertTrue(allStaticLabels.contains(where: { $0.contains("单列保留；不计入五档分布，也不计入可评分完成率的分母") }), "睡眠回答说明应排除五档分布和可评分分母")
        XCTAssertFalse(element(identifier: "rating.history.row", in: app).exists, "睡眠回答不得生成五档压力评分记录")
        attachScreenshot(app, name: "rating-sleep-answer-separate")

        app.tabBars.buttons["状态"].tap()
        XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 10), "睡眠回答后应能查看完整状态页")
        XCTAssertFalse(element(identifier: "status.pending.level.3", in: app).exists, "切回状态页后已答待评不应重新出现")
        app.tabBars.buttons["自评"].tap()
        XCTAssertTrue(element(identifier: "rating.sleepAnswer.row", in: app).waitForExistence(timeout: 5), "切回后睡眠回答应从列表保留")
    }

    /// 011j-2：从偏离通知进入后选档立即保存并留页；选填更新同一条记录，底部确认退出始终固定。
    func testDeviationNotificationDetailEditorSavesAndStaysUntilConfirmExit() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UITestForceDemo",
            "-UITestIsolatedDefaults",
            "-UITestNotificationRatingFixture",
            "-UITestLegacySleepTab",
        ]
        app.launch()
        // 偏离自评页不再给整页/ScrollView 设 identifier：那会继承到 safeAreaInset
        // 的确认退出和重试控件，覆盖它们各自的 identifier。用「待记录」标记判断在页。
        let screen = element(identifier: "status.notification.pending", in: app)
        XCTAssertTrue(screen.waitForExistence(timeout: 20), "偏离通知入口应显示独立自评页")
        let reminder = element(identifier: "status.notification.reminderAt", in: app)
        XCTAssertTrue(reminder.waitForExistence(timeout: 5), "独立自评页缺少原提醒时间")
        XCTAssertTrue(reminder.label.hasPrefix("原提醒 ") && reminder.label.count > "原提醒 ".count)
        let sleep = element(identifier: "status.notification.sleep", in: app)
        let skip = element(identifier: "status.notification.skip", in: app)
        XCTAssertTrue(sleep.exists, "选择前应保留我正在睡觉的独立路径")
        XCTAssertTrue(skip.exists, "选择前应保留跳过这条提醒的路径")
        let confirm = element(identifier: "status.notification.confirmExit", in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "自评页缺少固定的确认退出")
        XCTAssertFalse(confirm.isEnabled, "选择前确认退出必须不可用")
        XCTAssertTrue(element(identifier: "status.notification.detailsTitle", in: app).exists, "选档前也应始终显示详细自评（选填）")

        let level3 = element(identifier: "status.notification.level.3", in: app)
        XCTAssertTrue(level3.waitForExistence(timeout: 10), "五星自评页缺少心理压力档")
        level3.tap()
        let notice = element(identifier: "status.notification.notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "选档保存后缺少留页提示")
        let savedNotice = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "心理压力已保存"),
            object: notice
        )
        XCTAssertEqual(XCTWaiter.wait(for: [savedNotice], timeout: 8), .completed, "选档后应留在原页并提示心理压力已保存")
        XCTAssertTrue(level3.isSelected, "选档后应高亮当前档")
        XCTAssertTrue(screen.exists, "保存后应留在自评页直到确认退出")
        XCTAssertTrue(confirm.isEnabled, "保存一档后确认退出应可用")
        XCTAssertTrue(sleep.waitForNonExistence(timeout: 5), "选档后不得再提供睡觉回答")
        XCTAssertTrue(skip.waitForNonExistence(timeout: 5), "选档后不得再提供跳过")
        XCTAssertTrue(element(identifier: "status.notification.detailsTitle", in: app).exists, "五档下方应有详细自评（选填）")
        attachScreenshot(app, name: "deviation-notification-saved-level")

        let detailTitle = element(identifier: "status.notification.detailsTitle", in: app)
        XCTAssertTrue(scrollToHittable(detailTitle, in: app, maxSwipes: 6), "无法滚动到详细自评")
        let physical = element(identifier: "status.notification.physical.2", in: app)
        XCTAssertTrue(scrollToHittable(physical, in: app, maxSwipes: 10), "偏离自评页缺少身体疲劳选填档")
        physical.tap()
        XCTAssertTrue(physical.isSelected, "身体疲劳选填档未高亮")
        let mental = element(identifier: "status.notification.mental.4", in: app)
        // 011q-11：首次作答时间行保留后，选填档下移；与确认退出同用遮挡判定，确保整个控件滚到固定条上方。
        XCTAssertTrue(scrollToHittable(mental, in: app, maxSwipes: 10, above: confirm), "偏离自评页缺少可点精神疲劳选填档")
        mental.tap()
        XCTAssertTrue(mental.isSelected, "精神疲劳选填档未高亮")
        let expand = element(identifier: "status.notification.factor.expand", in: app)
        XCTAssertTrue(scrollToHittable(expand, in: app, maxSwipes: 20), "缺少展开全部因素入口")
        expand.tap()
        let work = element(identifier: "status.notification.factor.work", in: app)
        XCTAssertTrue(scrollToHittable(work, in: app, maxSwipes: 20), "展开后缺少工作因素")
        work.tap()
        XCTAssertTrue(work.isSelected, "因素未高亮")
        let note = element(identifier: "status.notification.note", in: app)
        XCTAssertTrue(scrollToHittable(note, in: app, maxSwipes: 25, above: confirm), "偏离自评页缺少备注或被固定确认退出遮挡")
        note.tap()
        note.typeText("note011j2")
        XCTAssertTrue(confirm.isHittable, "键盘弹出后固定确认退出仍应可直接点，不应被遮挡")
        attachScreenshot(app, name: "deviation-notification-keyboard-confirm")
        confirm.tap()
        XCTAssertTrue(screen.waitForNonExistence(timeout: 10), "确认退出后应关闭自评页")
        XCTAssertTrue(app.tabBars.buttons["自评"].waitForExistence(timeout: 15), "确认退出后应恢复标签栏")
        XCTAssertEqual(
            app.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["状态", "自评", "设置"],
            "带旧睡眠选择值时通知退出后仍应为三栏"
        )
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "旧睡眠选择值不得抢走通知退出后的状态页")
        app.tabBars.buttons["自评"].tap()
        XCTAssertTrue(app.navigationBars["自评"].waitForExistence(timeout: 10), "确认退出后无法进入自评列表")

        let row = element(identifier: "rating.history.row", in: app)
        XCTAssertTrue(scrollToHittable(row, in: app, maxSwipes: 20), "退出后自评列表应保留刚保存的记录")
        XCTAssertTrue(app.staticTexts["😐 中等压力"].firstMatch.waitForExistence(timeout: 5), "退出后压力档未保留为中等压力")
        XCTAssertTrue(app.staticTexts["身体疲劳：轻微压力"].firstMatch.exists, "退出后身体疲劳未保留")
        XCTAssertTrue(app.staticTexts["精神疲劳：压力较大"].firstMatch.exists, "退出后精神疲劳未保留")
        XCTAssertTrue(app.staticTexts["因素：工作"].firstMatch.exists, "退出后因素未保留")
        attachScreenshot(app, name: "deviation-notification-rating-row")

        row.tap()
        XCTAssertTrue(app.navigationBars["自评详情"].waitForExistence(timeout: 10), "无法重新进入自评详情")
        XCTAssertTrue(element(identifier: "rating.detail.stress.3", in: app).waitForExistence(timeout: 5), "自评详情应保留中等压力档")
        XCTAssertTrue(element(identifier: "rating.detail.stress.3", in: app).isSelected)
        let detailNote = element(identifier: "rating.detail.note", in: app)
        XCTAssertTrue(scrollToHittable(detailNote, in: app, maxSwipes: 25), "自评详情缺少备注")
        XCTAssertEqual(detailNote.value as? String, "note011j2", "确认退出前保存的备注未保留")
    }

    /// 011j 设置入口可见；真机已有真实状态时，演示模式仍只读且不得启用真实偏离通知或写持续事件。
    func testLiveIntegrationSettingsIsDefaultOffAndRespectsDemoMode() {
        let app = launchDemoApp()
        app.tabBars.buttons["设置"].tap()
        let entry = element(identifier: "settings.liveStatus", in: app)
        XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 50), "设置中找不到 011j 实时偏离提醒入口")
        entry.tap()
        XCTAssertTrue(app.navigationBars["实时偏离提醒"].waitForExistence(timeout: 10), "未进入实时偏离提醒设置")
        let toggle = element(identifier: "live.integration.enabled", in: app)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), "缺少实时偏离提醒开关")
        XCTAssertFalse(toggle.isEnabled, "演示模式必须禁用 011j 实时偏离提醒")
        let storedValue = toggle.value as? String
        XCTAssertTrue(storedValue == "0" || storedValue == "1", "实时偏离提醒开关状态异常：\(String(describing: storedValue))")
        let expectedNote = storedValue == "1" ? "此开关显示真实模式已启用的设置" : "请切回真实模式再启用"
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", expectedNote)).firstMatch.exists, "演示模式缺少与已存状态一致的只读说明")
        let permission = element(identifier: "live.integration.requestPermission", in: app)
        XCTAssertTrue(app.staticTexts["011j 实时偏离提醒"].exists, "设置页缺少实时偏离提醒标题")
        XCTAssertTrue(scrollUntilExists(permission, in: app, maxSwipes: 12), "设置页缺少通知授权入口")
        XCTAssertFalse(permission.isEnabled, "演示模式不得请求真实通知权限")
        let pausedNote = element(identifier: "live.schedule.paused", in: app)
        XCTAssertTrue(scrollUntilExists(pausedNote, in: app, maxSwipes: 16), "设置页缺少每日定时自评暂停说明")
        XCTAssertTrue(pausedNote.label.contains("已暂停"), "暂停说明应明确标记已暂停")
        XCTAssertTrue(pausedNote.label.contains("不会因到点"), "暂停说明应承诺不因到点提醒")
        for retired in ["live.schedule.note", "live.schedule.wake", "live.schedule.bedtime", "live.schedule.next", "live.schedule.submittedCount"] {
            XCTAssertFalse(element(identifier: retired, in: app).exists, "011q-15 暂停后不应再显示定时设置或下一次：\(retired)")
        }
        attachScreenshot(app, name: "live-integration-schedule-paused-demo")
    }

    /// 011q-6：三栏顺序与默认状态、设置顶部汇总、类型目录往返；旧睡眠入口不再显示。
    func testThreeTabNavigationDefaultStateAndSettingsCatalogRoundTrip() {
        let app = launchDemoApp()

        XCTAssertEqual(
            app.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["状态", "自评", "设置"],
            "底栏应仅保留状态、自评、设置三项（011q-6 暂时移除独立睡眠页）"
        )
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "冷启动应默认进入状态页（双行共同时间线）")
        XCTAssertFalse(app.segmentedControls.buttons["生理状态"].exists, "011h-2 已取消状态页独立每日回顾分段：不应有生理状态分段")
        XCTAssertFalse(app.segmentedControls.buttons["每日回顾"].exists, "011h-2 状态页顶部不应再有每日回顾分段")

        XCTAssertFalse(app.tabBars.buttons["睡眠"].exists, "011q-6 手机端不应再显示独立睡眠标签")
        for (tab, title) in [("自评", "自评"), ("设置", "设置与导出")] {
            app.tabBars.buttons[tab].tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "未进入 \(title)")
            XCTAssertFalse(app.navigationBars["睡眠"].exists, "切到 \(title) 后不应出现旧睡眠页")
        }
        XCTAssertTrue(app.staticTexts["采集概览"].firstMatch.waitForExistence(timeout: 5), "设置顶部缺少采集概览")
        XCTAssertEqual(
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "sleep.")).count,
            0,
            "011q-6 睡眠入口不得改放到设置"
        )
        for label in ["已启用类型", "检查点完成", "本地样本", "特殊载荷"] {
            XCTAssertTrue(scrollUntilExists(app.staticTexts[label].firstMatch, in: app, maxSwipes: 20), "设置顶部缺少 \(label)")
        }
        let requestAuthorization = app.buttons["请求读取权限"].firstMatch
        XCTAssertTrue(scrollUntilExists(requestAuthorization, in: app, maxSwipes: 16), "采集概览缺少请求读取权限")
        let authorizationButtons = app.buttons.matching(NSPredicate(format: "label == %@", "请求读取权限"))
        XCTAssertEqual(authorizationButtons.count, 1, "请求读取权限操作应去重为唯一一处")
        XCTAssertFalse(app.tabBars.buttons["总览"].exists, "底栏不再单列总览")
        XCTAssertFalse(app.tabBars.buttons["类型目录"].exists, "底栏不再单列类型目录")

        app.tabBars.buttons["状态"].tap()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.segmentedControls.buttons["每日回顾"].exists, "011h-2 返回状态页后不应重新出现每日回顾分段")
        let reviewToggle = element(identifier: "status.reviewDetails.toggle", in: app)
        XCTAssertTrue(scrollToHittable(reviewToggle, in: app, maxSwipes: 30), "状态页内应有统计与反馈折叠入口")
        reviewToggle.tap()
        XCTAssertTrue(element(identifier: "dailyReview.home", in: app).waitForExistence(timeout: 10), "展开统计与反馈未加载每日回顾汇总")
        XCTAssertTrue(app.navigationBars["状态"].exists, "011h-2 每日回顾汇总应内嵌状态页")
        XCTAssertFalse(app.navigationBars["每日回顾"].exists, "011h-2 不应导航到独立每日回顾页")

        openHeartRateDetail(app)
        app.navigationBars["心率"].buttons.element(boundBy: 0).tap()
        let catalogBar = app.navigationBars["全量类型目录"]
        XCTAssertTrue(catalogBar.waitForExistence(timeout: 10), "未从详情返回类型目录")
        let catalogBack = catalogBar.buttons.matching(identifier: "BackButton").firstMatch
        if !catalogBack.waitForExistence(timeout: 1) {
            // 搜索保持激活时导航栏第 0 个按钮是搜索的 Close，不是返回设置；先关闭搜索。
            let searchClose = catalogBar.buttons.element(boundBy: 0)
            XCTAssertTrue(searchClose.exists, "搜索激活时找不到关闭搜索按钮")
            searchClose.tap()
        }
        XCTAssertTrue(catalogBack.waitForExistence(timeout: 5), "关闭搜索后缺少返回设置按钮")
        catalogBack.tap()
        XCTAssertTrue(app.navigationBars["设置与导出"].waitForExistence(timeout: 10), "未从类型目录返回设置")
    }

    /// 011q-16：共享时间线只对照明显偏离与覆盖，不再绘制五档自评散点；
    /// 011q-17 起下卡时间线滑块与偏离标记共享同一选中时点；同一份状态快照的当前结论不随查看时点改写。
    /// 011q-18：删除旧底部时间轴的偏离/覆盖对照与自评散点入口；011q-19 的单一滑块同时驱动全天总览与两小时放大。
    func testHistoryChartsShareSingleSliderAndLegendWithoutSelfRatingRows() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "未进入状态页")
        resolvePendingFixtureIfPresent(app)

        let top = element(identifier: "status.current.value", in: app)
        XCTAssertTrue(top.waitForExistence(timeout: 5), "处理待评后缺少当前结论")
        let topBefore = top.label
        let upperSlider = element(identifier: "status.timeline.slider", in: app)
        let upperSelected = element(identifier: "status.timeline.selected", in: app)
        XCTAssertTrue(upperSlider.waitForExistence(timeout: 5), "缺少上卡指标滑块")
        let upperSelectedBefore = upperSelected.label
        let upperSliderBefore = upperSlider.value as? String

        let historyModule = element(identifier: "status.module.history", in: app)
        XCTAssertTrue(scrollUntilExists(historyModule, in: app, maxSwipes: 12), "缺少合并历史状态模块")
        let overviewChart = element(identifier: "status.history.chart", in: app)
        let zoomChart = element(identifier: "status.history.zoomChart", in: app)
        let overviewRange = element(identifier: "status.history.overviewRange", in: app)
        let zoomRange = element(identifier: "status.history.zoomRange", in: app)
        let legend = element(identifier: "status.history.legend", in: app)
        let historySlider = element(identifier: "status.history.slider", in: app)
        let historyTime = element(identifier: "status.history.selectedTime", in: app)
        let historySelected = element(identifier: "status.history.selected", in: app)
        XCTAssertTrue(overviewChart.waitForExistence(timeout: 5), "011q-19 缺少全天总览")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00", "011q-19 下卡只有固定全天总览")
        XCTAssertFalse(element(identifier: "status.history.rangePicker", in: app).exists, "011q-19 下卡不得恢复时段选择器")
        for removedIdentifier in ["status.timeline.window", "status.timeline.legend", "status.timeline.chart", "status.timeline.metricsToggle", "status.timeline.selected.rating", "status.timeline.selected.coverage", "status.timeline.selected.deviation", "status.timeline.selectedSummary", "status.history.timeline.slider"] {
            XCTAssertFalse(element(identifier: removedIdentifier, in: app).exists, "011q-18 已删除旧底部时间轴元素：\(removedIdentifier)")
        }
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "status.timeline.ratingPoint.")).count, 0, "011q-18 旧底部时间轴不应再提供自评散点")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "status.timeline.deviationPoint.")).count, 0, "011q-18 旧底部时间轴不应再提供偏离时间条")
        XCTAssertEqual(app.sliders.matching(identifier: "status.history.slider").count, 1, "011q-19 历史区域只保留一个同步滑块")
        XCTAssertTrue(historySlider.exists && historySlider.isEnabled, "011q-19 唯一历史滑块应可用")
        XCTAssertTrue(legend.exists, "011q-19 缺少两图共用图例")
        for lane in ["明显偏离", "轻微偏离", "与平时相近"] {
            XCTAssertTrue(app.staticTexts[lane].firstMatch.exists, "011q-19 合并历史图例缺少状态 \(lane)")
        }
        for word in ["证据不足", "缺测", "只读历史补算", "主动自评不画入趋势图"] {
            XCTAssertTrue(legend.label.contains(word), "011q-19 合并历史图例缺少 \(word)：\(legend.label)")
        }
        XCTAssertFalse(legend.label.contains("瞬时") || legend.label.contains("未计算"), "011q-19 图例不应保留旧底部时间轴瞬时/未计算项")
        let defaultTime = historyTime.label
        let defaultOverview = overviewChart.label
        let defaultZoom = zoomChart.label
        let defaultRange = zoomRange.label
        XCTAssertTrue(defaultTime.contains("10:30") && defaultOverview.contains("游标 10:30") && defaultZoom.contains("游标 10:30"), "011q-19 两图默认须同步当前时刻10:30")
        XCTAssertTrue(defaultOverview.contains("与下方两小时放大图共用同一批合并历史、图例和断线规则"), "011q-19 全天总览缺少两图共用说明")
        XCTAssertTrue(defaultZoom.contains("与上方全天总览共用同一批合并历史、图例和断线规则"), "011q-19 两小时放大缺少两图共用说明")

        XCTAssertTrue(scrollHistoryChartAndSliderIntoSameScreen(chart: overviewChart, slider: historySlider, in: app), "常规字号下全天总览、滑块应同屏")
        historySlider.adjust(toNormalizedSliderPosition: 0.75)
        XCTAssertTrue(waitForLabel(historyTime) { $0 != defaultTime }, "移动唯一历史滑块后所选时间应变化")
        let changedTime = historyTime.label
        let changedOverview = overviewChart.label
        let changedZoom = zoomChart.label
        let changedRange = zoomRange.label
        let newHM = String(changedTime.replacingOccurrences(of: "所选时间：", with: "").suffix(5))
        XCTAssertTrue(historySelected.label.contains("没有已记录判定"), "移动到缺口后历史详情应为无记录：\(historySelected.label)")
        XCTAssertTrue(changedOverview.contains("游标 " + newHM) && changedZoom.contains("游标 " + newHM), "011q-19 两图游标必须同步跟随唯一滑块")
        XCTAssertNotEqual(changedOverview, defaultOverview, "011q-19 全天总览游标应随滑块变化")
        XCTAssertNotEqual(changedZoom, defaultZoom, "011q-19 放大图横轴、游标应随滑块变化")
        XCTAssertNotEqual(changedRange, defaultRange, "011q-19 放大窗应随滑块平移")
        XCTAssertEqual(overviewRange.label, "全天总览 · 00:00–24:00")
        XCTAssertEqual(top.label, topBefore, "历史滑块不得改顶部当前结论")
        XCTAssertEqual(upperSelected.label, upperSelectedBefore, "011q-19 历史滑块不得改上卡指标选点")
        XCTAssertEqual(upperSlider.value as? String, upperSliderBefore, "011q-19 历史滑块不得改上卡指标滑块")
        attachScreenshot(app, name: "phone-status-011q19-history-shared-legend-synced")
    }
    func testReviewDetailsDailyRatingRefreshUpdatesParentWithoutSwitchingTab() {
        // DEF-011-003：无记录日按标准只显示「当天暂无记录」，不再挂自评入口；本用例验证保存后父页刷新，
        // 因此播入当天有记录的状态 fixture，自评入口才会出现在每日回顾卡里。
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusRegressionProbe"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 15), "未进入状态页")
        XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 30), "普通演示状态快照未就绪")
        let probe = element(identifier: "status.regressionProbe", in: app)
        XCTAssertTrue(probe.exists, "缺少刷新代次测试探针")
        let ratingPoints = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "status.timeline.ratingPoint."))

        let slider = element(identifier: "status.timeline.slider", in: app)
        XCTAssertTrue(scrollToHittable(slider, in: app, maxSwipes: 4), "找不到主时间线滑块")
        let selected = element(identifier: "status.timeline.selected", in: app)
        let selectedBefore = selected.label
        XCTAssertTrue(scrollSliderIntoSafeBand(slider, in: app), "主时间线滑块未完整位于可调整区域")
        slider.adjust(toNormalizedSliderPosition: 0.9)
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", selectedBefore), object: selected)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 3), .completed, "调整滑块后选中时点未变化")
        let chosen = selected.label
        let reloadsBeforeSave = probe.label

        let toggle = element(identifier: "status.reviewDetails.toggle", in: app)
        XCTAssertTrue(scrollToHittable(toggle, in: app, maxSwipes: 35), "无法滚到统计与反馈折叠入口")
        XCTAssertEqual(toggle.value as? String, "collapsed", "统计与反馈默认应折叠")
        toggle.tap()
        XCTAssertTrue(element(identifier: "dailyReview.home", in: app).waitForExistence(timeout: 20), "每日回顾内嵌主体未就绪")
        XCTAssertEqual(toggle.value as? String, "expanded", "展开统计与反馈后折叠项状态应更新")

        let rate = element(identifier: "dailyReview.dailyReview.rate", in: app)
        XCTAssertTrue(scrollToHittable(rate, in: app, maxSwipes: 20), "无法到达每日回顾自评入口")
        rate.tap()
        let level = element(identifier: "dailyReview.dailyReview.level.3", in: app)
        XCTAssertTrue(level.waitForExistence(timeout: 15) && level.isHittable, "每日回顾自评编辑器未出现")
        level.tap()
        let notice = element(identifier: "dailyReview.dailyReview.notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "首档保存后没有留页提示")
        XCTAssertEqual(notice.label, "心理压力已保存", "首档保存提示文案不符")
        let confirm = element(identifier: "dailyReview.dailyReview.confirmExit", in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5) && confirm.isEnabled, "保存后固定确认退出不可用")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 15), "确认退出后未关闭内嵌自评编辑器")
        XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 5), "确认退出后应仍在状态页")

        // 011q-16：五档自评散点已从时间线移除；仍须验证保存返回触发父页自行刷新（刷新代次增长），
        // 不切页签、不靠切栏兜底，并保持展开态与手工选中的时点。
        let refresh = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", reloadsBeforeSave), object: probe
        )
        XCTAssertEqual(XCTWaiter.wait(for: [refresh], timeout: 25), .completed,
                       "每日回顾自评确认退出后，未切栏父页应自行刷新；before=\(reloadsBeforeSave)，实际=\(probe.label)")
        XCTAssertEqual(toggle.value as? String, "expanded", "保存返回后统计与反馈应保持展开")
        XCTAssertEqual(selected.label, chosen, "父页刷新后手工选中的共同时点应保持：前后 \(chosen) / \(selected.label)")
        XCTAssertEqual(ratingPoints.count, 0, "011q-16 刷新后的共享时间线也不应恢复自评散点")
        attachScreenshot(app, name: "def011-022-review-rating-refresh")

        Thread.sleep(forTimeInterval: 2)
        let settledReloads = probe.label
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(probe.label, settledReloads, "保存返回后的刷新应收敛，不能形成持续读取循环：\(settledReloads) → \(probe.label)")
    }

    /// DEF-011-022 同类入口：顶部「主动自评」sheet 取消/确认关闭后，父状态页也应自行刷新。
    func testActiveRatingSheetDismissRefreshesParentTimelineWithoutSwitchingTab() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusRegressionProbe"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 15), "未进入状态页")
        XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 30), "普通演示状态快照未就绪")
        let ratingPoints = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "status.timeline.ratingPoint."))
        let probe = element(identifier: "status.regressionProbe", in: app)
        let reloadsBefore = probe.label

        let open = element(identifier: "status.activeRating", in: app)
        XCTAssertTrue(open.waitForExistence(timeout: 5), "找不到顶部主动自评入口")
        let ratingList = app.navigationBars["自评"]
        open.tap()
        // 模拟器偶有系统通知横幅遮住第一次点击，或首次点击落空；未呈现列表时再点一次同一入口。
        if !ratingList.waitForExistence(timeout: 10), open.exists, open.isHittable {
            open.tap()
        }
        XCTAssertTrue(ratingList.waitForExistence(timeout: 10), "顶部主动自评入口未打开自评列表")
        let openActive = element(identifier: "rating.active.open", in: app)
        XCTAssertTrue(openActive.waitForExistence(timeout: 5) && openActive.isHittable, "自评列表缺少可点击的主动自评入口")
        openActive.tap()
        let activeEditor = app.navigationBars["主动自评"]
        XCTAssertTrue(activeEditor.waitForExistence(timeout: 10), "主动自评编辑页未打开")
        let level = element(identifier: "rating.active.level.3", in: app)
        XCTAssertTrue(level.waitForExistence(timeout: 10) && level.isHittable, "主动自评五档不可点击")
        level.tap()
        let notice = element(identifier: "rating.active.notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "主动自选档后没有留页提示")
        XCTAssertEqual(notice.label, "心理压力已保存", "主动自评保存提示文案不符")
        let confirm = element(identifier: "rating.active.confirmExit", in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 5) && confirm.isEnabled, "主动自评确认退出不可用")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 15), "确认退出后主动自评编辑页未关闭")
        XCTAssertTrue(ratingList.waitForExistence(timeout: 10), "确认退出后应回到自评列表（顶部入口 sheet 仍待关闭）")
        // 顶部入口先是 SubjectiveRatingView 列表，再在其内打开主动自评编辑 sheet；
        // 内层确认退出只关编辑页，还要关闭外层入口 sheet，父页 onDismiss 才执行 load。
        // 外层是系统 sheet：先尝试默认速度的整屏下滑；仍存在则从 sheet 顶部向下拖（等同手动拉下 sheet）。
        app.swipeDown()
        if !ratingList.waitForNonExistence(timeout: 4) {
            let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.10))
            let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92))
            top.press(forDuration: 0.05, thenDragTo: bottom)
        }
        XCTAssertTrue(ratingList.waitForNonExistence(timeout: 10), "下滑关闭自评入口 sheet 后，自评列表应消失")
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "下滑关闭自评入口 sheet 后应回到状态页")

        let refresh = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", reloadsBefore), object: probe
        )
        XCTAssertEqual(XCTWaiter.wait(for: [refresh], timeout: 25), .completed,
                       "主动自评关闭后父页应自行刷新；before=\(reloadsBefore)，实际=\(probe.label)")
        XCTAssertEqual(ratingPoints.count, 0, "011q-16 主动自评返回后共享时间线也不应恢复自评散点")
        attachScreenshot(app, name: "def011-022-active-rating-refresh")
    }

    /// 011q-9（T-011-25）：演示模式不访问 HealthKit；状态页常驻快照/计龄信息，
    /// 下拉刷新必须真实进入手动同步路径并显示明确结束结果，而非只重算旧快照。
    func testDemoFreshnessPanelAndPullToRefreshFeedback() {
        let app = launchDemoApp()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 10), "未进入状态首页")
        let home = element(identifier: "status.home", in: app)
        XCTAssertTrue(home.waitForExistence(timeout: 20), "演示状态首页未加载")
        let state = element(identifier: "status.snapshot.state", in: app)
        XCTAssertTrue(state.waitForExistence(timeout: 20), "011q-9 状态页应常驻快照新鲜度状态")
        XCTAssertTrue(element(identifier: "status.snapshot.times", in: app).exists, "011q-9 应显示判定截止与快照生成时间")
        XCTAssertTrue(element(identifier: "status.sampled.heartRate", in: app).exists, "011q-9 应显示心率最新采样与窗口状态")
        XCTAssertTrue(element(identifier: "status.snapshot.refresh", in: app).exists, "011q-9 应提供可见的立即重算入口")
        attachScreenshot(app, name: "011q-9-freshness-panel-demo")

        // 状态页下拉必须真实进入手动同步路径，而不是只重算旧快照。演示模式验证等待结束与明确结果，且不调用 HealthKit。
        let pullStart = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let pullEnd = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82))
        pullStart.press(forDuration: 0.05, thenDragTo: pullEnd)
        let pullResult = element(identifier: "status.snapshot.syncResult", in: app)
        XCTAssertTrue(pullResult.waitForExistence(timeout: 15), "状态页下拉刷新应显示本次同步结果")
        XCTAssertEqual(pullResult.value as? String, "demo", "状态页演示下拉不得启动真实 HealthKit 采集")
        XCTAssertTrue(pullResult.label.contains("演示模式不调用 HealthKit"), "状态页下拉应说明演示未同步 HealthKit：\(pullResult.label)")
        XCTAssertFalse(element(identifier: "status.snapshot.syncInProgress", in: app).exists, "演示下拉已有结果后不应仍显示进行中")
        attachScreenshot(app, name: "011q-9-status-pull-sync-demo-result")
    }

    /// 011q-12：大字号一行可能很高；固定步幅 swipeUp 会从“贴着底部”直接跨到上一屏，
    /// scrollToHittable 的 isHittable 对半遮挡行不一定为真，随后一路向上滚过目标。
    /// 011f-1：展开的 DisclosureGroup 静态说明并非可点控件，isHittable 可能始终为 false；
    /// 本辅助函数只判断说明是否完整位于导航栏下沿与标签栏上沿之间。固定幅度的拖拽带惯性，
    /// 大字号说明会从标签栏下方直接弹到导航栏上方，反复 70 次仍无法命中；改为朝安全区中心
    /// 按实际差值做限幅、慢速并停稳的短拖，避免越过仅剩几十点的可容纳窗口。
    @discardableResult
    private func scrollIntoSafeViewport(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxMoves: Int = 60
    ) -> Bool {
        func fits() -> Bool {
            let navBar = app.navigationBars.firstMatch
            let tabBar = app.tabBars.firstMatch
            guard element.exists, navBar.exists, tabBar.exists else { return false }
            let frame = element.frame
            return frame.width > 0 && frame.minY >= navBar.frame.maxY - 0.5 && frame.maxY <= tabBar.frame.minY + 0.5
        }
        func settle(toward frame: CGRect, navBottom: CGFloat, tabTop: CGFloat) {
            let appHeight = app.frame.height
            let desiredCenter = (navBottom + tabTop) / 2
            // 目标偏低时向中心移动需要把内容上移，手指也随之向上；目标偏高则反向。
            let shift = desiredCenter - frame.midY
            let limited = max(-96, min(96, shift))
            let baseY = 0.58
            let startY = baseY - limited / (2 * appHeight)
            let endY = baseY + limited / (2 * appHeight)
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: startY))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: endY))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.35)
            Thread.sleep(forTimeInterval: 0.4)
        }
        if fits() { return true }
        for _ in 0..<maxMoves {
            if fits() { return true }
            guard element.exists else {
                scrollContent(app, swipingUp: true)
                Thread.sleep(forTimeInterval: 0.4)
                continue
            }
            settle(toward: element.frame,
                   navBottom: app.navigationBars.firstMatch.frame.maxY,
                   tabTop: app.tabBars.firstMatch.frame.minY)
        }
        return fits()
    }

    /// 011q-12：大字号折叠入口可达 387pt，安全区只富余约 30pt；固定步幅容易在安全区两侧来回越过。
    /// 011q-16：把“足够可见”卡在 80pt 时，滚动停在阈值附近后若再上滑一次，入口会大半进入
    /// 导航栏下；之后的持续下滑又回不到阈值，已可点的入口永远不会被 tap。命中按钮只需可见区内
    /// 有 44pt 高的触控带，因此达到 44pt 就点该可见带的中间。展开后的逐项说明仍由
    /// scrollIntoSafeViewport 要求完整落在导航栏与标签栏之间。
    @discardableResult
    private func tapMetricDisclosureWhenVisible(
        _ disclosure: XCUIElement,
        in app: XCUIApplication,
        maxMoves: Int = 30
    ) -> Bool {
        let appFrame = app.frame
        let minimumVisibleHeight: CGFloat = 44
        for _ in 0..<maxMoves {
            let navBottom = app.navigationBars.firstMatch.frame.maxY
            let tabTop = app.tabBars.firstMatch.frame.minY
            if disclosure.exists {
                let frame = disclosure.frame
                let visibleTop = max(frame.minY, navBottom)
                let visibleBottom = min(frame.maxY, tabTop)
                if visibleBottom - visibleTop >= minimumVisibleHeight {
                    let point = app.coordinate(withNormalizedOffset: CGVector(
                        dx: frame.midX / appFrame.width,
                        dy: (visibleTop + minimumVisibleHeight / 2) / appFrame.height
                    ))
                    point.tap()
                    return true
                }
                if frame.minY < navBottom {
                    app.swipeDown(velocity: .slow)
                } else {
                    app.swipeUp(velocity: .slow)
                }
            } else {
                app.swipeUp(velocity: .slow)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return false
    }

    /// 011q-12（T-011-23 v1.3）：小屏辅助功能大字号下，动态三周期基线的公共时刻、
    /// 每条周期标题与线型标记、每项说明都可逐项读到并完整留在可见区，不靠截断隐藏文本。
    func testTimelineLegendFitsWithoutTruncationAtAccessibilityTextSize() {
        let app = launchDemoApp(extraArguments: [
            "-UITestStatusFixture",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ])
        let specs: [(key: String, valueLabel: String, unit: String)] = [
            ("heartRate", "心率", "次/分"),
            ("hrvSDNN", "心率变异性 SDNN", "毫秒"),
        ]
        for (index, spec) in specs.enumerated() {
            if index > 0 {
                // 每张图从同一干净演示首页开始，避免展开上一张图改变后续折叠入口。
                app.terminate()
                app.launch()
                XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20), "重新启动后标签栏未出现")
            }
            XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 15), "未进入状态首页")
            XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 30), "演示状态首页未就绪")
            let disclosure = app.buttons.matching(identifier: "status.metricDisclosure.\(spec.key)").firstMatch
            XCTAssertTrue(tapMetricDisclosureWhenVisible(disclosure, in: app),
                          "大字号下无法点击可见的\(spec.valueLabel)展开入口：\(disclosure.exists ? String(describing: disclosure.frame) : "不存在")")
            let chart = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "游标", "\(spec.valueLabel)曲线")).firstMatch
            XCTAssertTrue(scrollUntilExists(chart, in: app, maxSwipes: 12), "大字号下展开\(spec.valueLabel)后未出现图表")
            let labelDeadline = Date().addingTimeInterval(25)
            while Date() < labelDeadline, !chart.label.contains("所选时刻：") { usleep(250_000) }
            let chartLabel = chart.label
            XCTAssertTrue(chartLabel.contains("所选时刻："), "大字号\(spec.valueLabel)图缺少基线文字：\(chartLabel)")
            guard let start = chartLabel.range(of: "所选时刻：")?.lowerBound else { continue }
            let tail = String(chartLabel[start...])
            let normalized = tail.hasSuffix("。") ? String(tail.dropLast()) : tail
            let groups = normalized.components(separatedBy: "；")
            XCTAssertEqual(groups.count, 4, "\(spec.valueLabel)应有一行公共时刻和三组独立周期文案：\(tail)")
            XCTAssertTrue(groups.first?.hasPrefix("所选时刻：") == true, "公共所选时刻应独立首行")
            let expectedTitles = ["7 天基线", "30 天基线", "90 天基线"]
            let expectedStyles = ["线型：实线", "线型：长虚线", "线型：点线"]
            var expectedLines: [String] = [groups[0]]
            for periodIndex in 0..<3 {
                let parts = groups[periodIndex + 1].components(separatedBy: "，")
                XCTAssertEqual(parts[0], expectedTitles[periodIndex], "周期标题与线型应一一对应")
                XCTAssertEqual(parts[1], expectedStyles[periodIndex], "周期线型应保持实线/长虚线/点线")
                // 无 fixture 的普通演示会按当前时间合成数据；大字号用例检查排版，
                // 合格与不合格周期都必须保持标题/线型一组、说明逐项独立且不串点号。
                if parts.dropFirst(2).contains(where: { $0.hasPrefix("中位数：") }) {
                    XCTAssertEqual(parts.count, 8, "合格周期应有标题、线型与六项读值说明：\(groups[periodIndex + 1])")
                    XCTAssertTrue(parts[2].hasPrefix("中位数：") && parts[2].contains(spec.unit), "中位数应保留单位：\(parts[2])")
                    for prefix in ["实际窗口：", "钟点带：±", "有效日：", "格数：", "覆盖："] {
                        XCTAssertTrue(parts.contains { $0.hasPrefix(prefix) }, "缺少\(prefix)独立说明：\(parts)")
                    }
                } else {
                    XCTAssertEqual(parts.last, "此处断线", "不合格周期须明确断线：\(groups[periodIndex + 1])")
                    XCTAssertTrue(parts.contains { $0.hasPrefix("无合格窗：") && $0.count > "无合格窗：".count }, "不合格周期须保留可读原因：\(parts)")
                    XCTAssertFalse(parts.contains { $0.hasPrefix("中位数：") }, "无合格窗不得给中位数或补零：\(parts)")
                    if parts.contains(where: { $0.hasPrefix("格数：") }) {
                        for prefix in ["有效日：", "格数：", "覆盖："] {
                            XCTAssertTrue(parts.contains { $0.hasPrefix(prefix) }, "出现格数时应同组保留\(prefix)：\(parts)")
                        }
                    }
                }
                for part in parts {
                    XCTAssertFalse(part.contains("·"), "基线条目应分行，不再以点号串接：\(part)")
                    expectedLines.append(part)
                }
            }
            for expected in expectedLines {
                let item = app.staticTexts.matching(NSPredicate(format: "label == %@", expected)).firstMatch
                XCTAssertTrue(scrollIntoSafeViewport(item, in: app),
                              "大字号下说明应可完整滚到可视区：\(expected)；frame=\(item.exists ? String(describing: item.frame) : "不存在")")
                let frame = item.frame
                let appFrame = app.frame
                XCTAssertGreaterThan(frame.width, 0, "说明不应被压成零宽：\(expected)")
                XCTAssertGreaterThanOrEqual(frame.minX, appFrame.minX - 0.5, "说明左侧不应被截断：\(expected)，\(frame)")
                XCTAssertLessThanOrEqual(frame.maxX, appFrame.maxX + 0.5, "说明右侧不应被截断：\(expected)，\(frame)")
                XCTAssertFalse(item.label.hasSuffix("…") || item.label.hasSuffix("..."),
                               "说明文本不应以截断省略号结尾：\(expected)")
            }
            attachScreenshot(app, name: "011q12-large-text-\(spec.key)")
        }
    }

    /// 011r-5（T-011-11/19/20 v1.3）：当前规则样例固定为双基线与短期变化三行。
    /// 每个指标只能有短期变化、7 天、30 天，不再构造 90 天评分行或将 90 天画入基线图例。
    func testDualBaselineShortTermRowsReplaceNinetyDayScoringInCurrentFixture() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusCurrentPolicyFixture"])
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 15), "未进入状态首页")
        XCTAssertTrue(element(identifier: "status.home", in: app).waitForExistence(timeout: 30), "当前规则样例首页未加载")
        let composite = element(identifier: "status.current.compositeScore", in: app)
        XCTAssertTrue(waitForLabel(composite) { $0 == "综合偏离分 97.7 分" }, "双基线与短期加分后的综合分不符：\(composite.exists ? composite.label : "缺失")")
        let axisHint = element(identifier: "status.comparison.axisHint", in: app)
        XCTAssertTrue(axisHint.exists, "当前规则缺少三行方向条刻度说明")
        XCTAssertTrue(axisHint.label.contains("条长按短期分或基础周期分 ÷ 100 占半轴"), "读数条应说明实际加分不计入条长：\(axisHint.label)")
        XCTAssertFalse(axisHint.label.contains("条长按周期分 ÷ 100 占半轴"), "当前规则不应沿用旧三周期刻度：\(axisHint.label)")
        for metric in ["heartRate", "hrvSDNN"] {
            for lookback in ["shortTerm", "7", "30"] {
                let row = element(identifier: "status.comparison.row.\(metric).\(lookback)", in: app)
                XCTAssertTrue(row.exists, "当前规则缺少 \(metric) · \(lookback) 行")
            }
            XCTAssertFalse(element(identifier: "status.comparison.row.\(metric).90", in: app).exists, "当前规则不应再有 \(metric) · 90 天评分行")
        }
        let hrShort = element(identifier: "status.comparison.row.heartRate.shortTerm", in: app)
        XCTAssertEqual(hrShort.label, "心率 · 短期变化：未参与（短期参照样本不足）。短期变化方向评分条：未参与，未填充；不补零。", "心率短期样例只有两块5分钟格，必须未参与而不是0分：\(hrShort.label)")
        let sdnnShort = element(identifier: "status.comparison.row.hrvSDNN.shortTerm", in: app)
        XCTAssertEqual(sdnnShort.label, "心率变异性 SDNN · 短期变化：偏高 · 短期分 93.7 分 · 实际加分 +6.7 分 · 已封顶。短期变化方向评分条：偏高，+93.7 分，从零点向右，条长占半轴 93.7%；共用刻度 −100 到 +100，零点居中。", "SDNN短期方向、实际加分或封顶文案不符：\(sdnnShort.label)")
        for (identifier, fragment) in [
            ("status.comparison.row.heartRate.7", "7 天：明显偏离（偏高） · +92.5 分"),
            ("status.comparison.row.heartRate.30", "30 天：明显偏离（偏高） · +92.5 分"),
            ("status.comparison.row.hrvSDNN.7", "7 天：明显偏离（偏高） · +93.1 分"),
            ("status.comparison.row.hrvSDNN.30", "30 天：明显偏离（偏高） · +93.7 分"),
        ] {
            let row = element(identifier: identifier, in: app)
            XCTAssertTrue(row.exists && row.label.contains(fragment), "双基线行\(identifier)缺基础周期分 \(fragment)：\(row.exists ? row.label : "缺失")")
        }
        attachScreenshot(app, name: "011r5-dual-baseline-three-rows")

        let disclosure = app.buttons.matching(identifier: "status.metricDisclosure.heartRate").firstMatch
        XCTAssertTrue(tapMetricDisclosureWhenVisible(disclosure, in: app), "无法展开当前规则的心率图卡")
        let heartChart = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "游标", "心率曲线")).firstMatch
        XCTAssertTrue(scrollUntilExists(heartChart, in: app, maxSwipes: 12), "展开后找不到心率动态基线图")
        let legendDeadline = Date().addingTimeInterval(25)
        while Date() < legendDeadline, !heartChart.label.contains("所选时刻：") { usleep(250_000) }
        let legendLabel = heartChart.label
        XCTAssertTrue(legendLabel.contains("7 天基线，线型：实线"), "当前双基线图缺7天图例：\(legendLabel)")
        XCTAssertTrue(legendLabel.contains("30 天基线，线型：长虚线"), "当前双基线图缺30天图例：\(legendLabel)")
        XCTAssertFalse(legendLabel.contains("90 天基线") || legendLabel.contains("线型：点线"), "当前双基线图不应显示90天：\(legendLabel)")
        XCTAssertEqual(legendLabel.components(separatedBy: "线型：").count - 1, 2, "每个指标只应有7/30两条动态基线：\(legendLabel)")
        let title7 = app.staticTexts.matching(NSPredicate(format: "label == %@", "7 天基线")).firstMatch
        XCTAssertTrue(scrollUntilExists(title7, in: app, maxSwipes: 6), "当前双基线图例缺可见7天标题")
        let title30 = app.staticTexts.matching(NSPredicate(format: "label == %@", "30 天基线")).firstMatch
        XCTAssertTrue(scrollUntilExists(title30, in: app, maxSwipes: 3), "当前双基线图例缺可见30天标题")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label == %@", "90 天基线")).firstMatch.exists, "当前双基线图例不应出现90天标题")
        attachScreenshot(app, name: "011r5-dual-baseline-chart-legend")
    }

    /// DEF-011-029：011r-5 当前规则下，诊断与回放必须讲双基线 + 短期变化，
    /// 不能继续把 90 天、六条基线或 011r-4 的计分口径写成当前规则。
    func testCurrentRuleDiagnosticsDescribeDualBaselineAndShortTermOnly() {
        let app = launchDemoApp(extraArguments: ["-UITestStatusFixture", "-UITestStatusCurrentPolicyFixture"])
        app.tabBars.buttons["设置"].tap()
        let entry = element(identifier: "settings.diagnosticsReplay", in: app)
        XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 50), "设置中找不到诊断与回放入口")
        entry.tap()
        XCTAssertTrue(app.navigationBars["诊断与回放"].waitForExistence(timeout: 10), "未进入诊断与回放")
        XCTAssertTrue(element(identifier: "diagnostics.home", in: app).waitForExistence(timeout: 25), "诊断页主体未加载")

        let baseline = element(identifier: "diagnostics.baselines", in: app)
        XCTAssertTrue(scrollUntilExists(baseline, in: app, maxSwipes: 20), "诊断页缺少当前规则的基线详情")
        let baselineSummary = element(identifier: "diagnostics.baselines.summary", in: app)
        XCTAssertTrue(baselineSummary.waitForExistence(timeout: 10), "缺少当前规则基线详情说明")
        let summary = baselineSummary.label
        XCTAssertTrue(summary.contains("双基线 + 短期变化") && summary.contains("7/30 天") && summary.contains("10 分") && summary.contains("最终分"),
                      "基线详情未说明双基线、短期加分或最终分归属：\(summary)")
        XCTAssertFalse(summary.contains("六条") || summary.contains("90 天") || summary.contains("011r-1"),
                       "当前基线详情不应再出现旧六条/90天/011r-1：\(summary)")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "规则版本 011r5-dual-baseline-short-term-v1")).firstMatch.exists,
                      "基线详情未显示当前规则版本")

        for metric in ["heartRate", "hrvSDNN"] {
            let baselineMetric = element(identifier: "diagnostics.baselines.metric.\(metric)", in: app)
            XCTAssertTrue(scrollUntilExists(baselineMetric, in: app, maxSwipes: 6), "基线详情缺少 \(metric) 当前规则行")
            let line = baselineMetric.label
            XCTAssertTrue(line.contains("7 天") && line.contains("30 天") && line.contains("短期变化") && line.contains("最终分"),
                          "\(metric) 基线详情未同时展示双基线与短期变化：\(line)")
            XCTAssertFalse(line.contains("90 天"), "\(metric) 基线详情不应再现旧 90 天基线：\(line)")
        }

        let reconciliation = element(identifier: "diagnostics.reconciliation", in: app)
        XCTAssertTrue(scrollUntilExists(reconciliation, in: app, maxSwipes: 20), "诊断页缺少当前规则对账")
        let reconciliationSummary = element(identifier: "diagnostics.reconciliation.summary", in: app)
        XCTAssertTrue(waitForLabel(reconciliationSummary) { $0.contains("011r5-dual-baseline-short-term-v1") },
                      "对账说明未采用当前规则版本：\(reconciliationSummary.exists ? reconciliationSummary.label : "缺失")")
        let summaryText = reconciliationSummary.label
        XCTAssertTrue(summaryText.contains("7/30 天双基线") && summaryText.contains("7 天 60%") && summaryText.contains("30 天 40%")
                        && summaryText.contains("至少 3 个有效 5 分钟格") && summaryText.contains("4 小时内至少 1 条独立样本"),
                      "对账说明未按 011r-5 双基线/短期窗口/权重解释：\(summaryText)")
        XCTAssertFalse(summaryText.contains("六条") || summaryText.contains("90 天") || summaryText.contains("011r-4"),
                       "当前对账说明不应残留旧六条/90天/011r-4：\(summaryText)")

        for metric in ["heartRate", "hrvSDNN"] {
            let line = element(identifier: "diagnostics.reconciliation.metric.\(metric)", in: app)
            XCTAssertTrue(scrollUntilExists(line, in: app, maxSwipes: 12), "对账缺少 \(metric) 当前规则评分权重行")
            XCTAssertTrue(line.label.contains("短期变化") && line.label.contains("最终分") && line.label.contains("平滑权重") && line.label.contains("贡献"),
                          "\(metric) 对账行未同时展示短期变化、最终分与综合计权：\(line.label)")
            XCTAssertFalse(line.label.contains("90 天"), "\(metric) 对账行仍引用旧 90 天评分：\(line.label)")
        }

        let weights = element(identifier: "diagnostics.reconciliation.weights", in: app)
        XCTAssertTrue(scrollUntilExists(weights, in: app, maxSwipes: 20), "对账缺少计分口径说明")
        XCTAssertTrue(weights.label.contains("实际采样龄平滑权重") && weights.label.contains("30 天优先")
                        && weights.label.contains("整对回退 7 天") && weights.label.contains("不重复加短期变化"),
                      "对账计分口径未说明平滑权重、短期参照回退及不重复加分：\(weights.label)")
        XCTAssertFalse(weights.label.contains("011r-4") || weights.label.contains("三基线") || weights.label.contains("90 天") || weights.label.contains("六条"),
                       "对账计分口径不应继续描述旧规则：\(weights.label)")
        attachScreenshot(app, name: "def011029-current-rule-diagnostics")
    }

}
