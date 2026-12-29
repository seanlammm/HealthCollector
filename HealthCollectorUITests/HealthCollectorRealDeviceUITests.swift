import XCTest

/// 真机真实数据验收（只读）。不传 -UITestForceDemo，因此使用 standard 偏好与真实健康库。
/// 只在连接本人 iPhone 且已授权时运行：
///   xcodebuild test -only-testing:HealthCollectorUITests/HealthCollectorRealDeviceUITests
/// 任何空结果都按“未授权/未采集”如实失败，不伪造通过。
final class HealthCollectorRealDeviceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchRealApp(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // 不带 -UITestForceDemo / -UITestIsolatedDefaults：沿用真实模式与真实授权。
        app.launchArguments = extraArguments
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30), "App 未显示标签栏")
        return app
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// 从无障碍 label/value 里取整数；用于“已加载记录 50/165693”与“台账已存样本 165693”。
    private static func integers(from element: XCUIElement) -> [Int] {
        let raw = [element.label, (element.value as? String) ?? ""].joined(separator: " ")
        let parts = raw.replacingOccurrences(of: ",", with: "")
            .split(whereSeparator: { !$0.isNumber })
        return parts.compactMap { Int($0) }
    }

    private func waitForInteger(
        _ element: XCUIElement,
        timeout: TimeInterval = 30,
        where predicate: @escaping (Int) -> Bool
    ) -> Int? {
        guard element.waitForExistence(timeout: 10) else { return nil }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { object, _ in
                guard let element = object as? XCUIElement,
                      let first = Self.integers(from: element).first else { return false }
                return predicate(first)
            },
            object: element
        )
        _ = XCTWaiter.wait(for: [expectation], timeout: timeout)
        return Self.integers(from: element).first
    }

    /// 011q-6：设置是第三栏，且顶部是采集概览。若还停在设置的详情页，逐级返回设置根页。
    private func openSettingsRoot(_ app: XCUIApplication) {
        app.tabBars.buttons["设置"].tap()
        if app.navigationBars["设置与导出"].waitForExistence(timeout: 2) { return }
        for _ in 0..<8 {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap() }
            if app.navigationBars["设置与导出"].waitForExistence(timeout: 2) { return }
        }
        XCTAssertTrue(app.navigationBars["设置与导出"].waitForExistence(timeout: 5), "未回到设置根页")
    }

    @discardableResult
    private func scrollToHittable(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 20) -> Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<maxSwipes {
            app.swipeUp()
            if element.exists && element.isHittable { return true }
        }
        // TR-20261226-05：从详情页返回后设置页仍保留深滚动位置；
        // 只向上会跨过顶部的采集概览。反向兜底，避免把脚本定位失败误判为产品回归。
        for _ in 0..<maxSwipes {
            app.swipeDown()
            if element.exists && element.isHittable { return true }
        }
        return element.exists && element.isHittable
    }

    /// TR-20261226-05：新一轮手动采集进行中仍会显示上一轮的 collectionMessage，
    /// 不能拿文案存在当作本轮结束。Overview 的进行中/结果元素由同一次手动请求的
    /// in-flight 计数驱动：先等本轮进行中出现，再等它消失且本轮结果出现。
    @discardableResult
    private func waitForManualCollectionCompletion(
        in app: XCUIApplication,
        timeout: TimeInterval = 600,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let progress = element("overview.manualSyncInProgress", in: app)
        for _ in 0..<8 where !progress.exists { app.swipeUp() }
        XCTAssertTrue(
            progress.waitForExistence(timeout: 10),
            "点击“开始/继续采集”后没有出现本轮进行中标记",
            file: file,
            line: line
        )
        let finished = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: progress
        )
        let result = element("overview.manualSyncResult", in: app)
        let resultShown = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true"),
            object: result
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [finished, resultShown], timeout: timeout),
            .completed,
            "等待本轮手动采集完成超时",
            file: file,
            line: line
        )
        return result
    }

    private func openCatalogFromSettings(_ app: XCUIApplication) {
        openSettingsRoot(app)
        let entry = element("settings.typeCatalog", in: app)
        if !scrollToHittable(entry, in: app, maxSwipes: 40) {
            for _ in 0..<20 { app.swipeDown() }
            XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 40), "设置中找不到类型目录入口")
        }
        entry.tap()
        XCTAssertTrue(app.navigationBars["全量类型目录"].waitForExistence(timeout: 15), "未进入类型目录")
    }

    private func revealCatalogSearch(_ app: XCUIApplication) -> XCUIElement {
        XCTAssertTrue(app.navigationBars["全量类型目录"].waitForExistence(timeout: 15), "未进入类型目录")
        let search = app.searchFields.firstMatch
        if search.waitForExistence(timeout: 3) { return search }
        for button in [app.navigationBars.buttons["搜索"], app.buttons["搜索"]] where button.exists && button.isHittable {
            button.tap()
            if search.waitForExistence(timeout: 3) { return search }
        }
        for _ in 0..<3 {
            app.swipeDown()
            if search.waitForExistence(timeout: 3) { return search }
        }
        XCTAssertTrue(search.waitForExistence(timeout: 5), "无法展开目录搜索框")
        return search
    }

    /// 清空上一次搜索，避免 "HeartRate" + "StepCount" 拼成不存在的关键词。
    private func clearSearch(_ search: XCUIElement, in app: XCUIApplication) {
        let clear = app.buttons.matching(
            NSPredicate(format: "label IN %@", ["Clear text", "清除文本"])
        ).firstMatch
        if clear.exists && clear.isHittable {
            clear.tap()
            return
        }
        guard let value = search.value as? String, !value.isEmpty, value != "搜索" else { return }
        search.tap()
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
    }

    private func openDetail(_ identifier: String, searchText: String, in app: XCUIApplication) {
        openCatalogFromSettings(app)
        let search = revealCatalogSearch(app)
        search.tap()
        clearSearch(search, in: app)
        search.typeText(searchText)
        let row = element("catalog.row.\(identifier)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "搜索后找不到 \(identifier)")
        if !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.isHittable, "\(identifier) 行不可点击")
        row.tap()
        XCTAssertTrue(element("detail.ledgerStored", in: app).waitForExistence(timeout: 20), "详情页未加载")
    }

    private func chooseRange(_ app: XCUIApplication, identifier: String, label: String) {
        let menu = element("detail.range.menu", in: app)
        // 台账状态在摘要上方；上一步滚动后可能已被 List 卸载，先向下滚回。
        for _ in 0..<8 where !menu.exists { app.swipeDown() }
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "找不到浏览范围菜单")
        for _ in 0..<3 where !menu.isHittable { app.swipeUp() }
        XCTAssertTrue(menu.isHittable, "浏览范围菜单不可点击")
        menu.tap()
        let byIdentifier = app.buttons[identifier]
        if byIdentifier.waitForExistence(timeout: 3) {
            byIdentifier.tap()
            return
        }
        let byLabel = app.buttons["切换到\(label)"]
        XCTAssertTrue(byLabel.waitForExistence(timeout: 3), "找不到范围选项：\(label)")
        byLabel.tap()
    }

    private func scrollUpTo(_ element: XCUIElement, in app: XCUIApplication, attempts: Int = 20) {
        for _ in 0..<attempts where !element.exists { app.swipeUp() }
    }

    /// 真实模式横幅 + 目录 + 心率详情：台账计数、分页计数、范围切换、来源筛选。
    func testRealModeCatalogAndDetailChecks() throws {
        let app = launchRealApp()
        let banner = element("mode.bannerText", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 10), "缺少模式横幅")
        XCTAssertTrue(banner.label.contains("真实采集模式"), "当前不是真实采集模式：\(banner.label)")
        attachScreenshot(app, name: "real-01-overview")

        openDetail("HKQuantityTypeIdentifierHeartRate", searchText: "HeartRate", in: app)
        let ledger = element("detail.ledgerStored", in: app)
        let stored = waitForInteger(ledger, timeout: 30) { $0 > 0 }
        XCTAssertNotNil(stored, "台账已存样本不是正数：\(ledger.label) / \(String(describing: ledger.value))")

        let loaded = element("detail.loadedRecords", in: app)
        // List 是懒加载：摘要区在首屏之外时 exists 为 false，必须先滚动。
        for _ in 0..<8 where !loaded.exists { app.swipeUp() }
        XCTAssertTrue(loaded.waitForExistence(timeout: 20), "缺少已加载记录计数")
        let pair = Self.integers(from: loaded)
        XCTAssertGreaterThanOrEqual(pair.count, 2, "已加载记录不是 X/Y 形式：\(loaded.label)")
        XCTAssertGreaterThan(pair[1], 0, "当前范围没有已加载记录：\(loaded.label)")
        attachScreenshot(app, name: "real-02-heartrate-detail")

        // 时间窗口：1 周 → 全部，计数必须仍在且为正。
        chooseRange(app, identifier: "detail.range.week", label: "1 周")
        for _ in 0..<8 where !loaded.exists { app.swipeUp() }
        let weekPair = Self.integers(from: loaded)
        XCTAssertGreaterThan(weekPair.first ?? 0, 0, "1 周窗口没有已加载记录")

        chooseRange(app, identifier: "detail.range.all", label: "全部")
        for _ in 0..<8 where !loaded.exists { app.swipeUp() }
        let allPair = Self.integers(from: loaded)
        XCTAssertGreaterThanOrEqual(allPair.count, 2, "切到全部后计数缺失")

        // 来源筛选菜单：至少出现“全部来源”。
        let filter = element("detail.filter", in: app)
        XCTAssertTrue(filter.waitForExistence(timeout: 10), "缺少筛选菜单")
        filter.tap()
        XCTAssertTrue(app.buttons["全部来源"].waitForExistence(timeout: 5), "筛选菜单没有来源选项")
        attachScreenshot(app, name: "real-03-source-filter")
        if app.buttons["全部来源"].isHittable { app.buttons["全部来源"].tap() }

        // 分页：滚到原始明细区，读“已显示 X / 共 Y”；能点到“加载更多”就点一次并确认 X 增加。
        let raw = element("detail.rawHeader", in: app)
        for _ in 0..<25 where !raw.exists { app.swipeUp() }
        XCTAssertTrue(raw.waitForExistence(timeout: 10), "未找到原始明细分页头")
        let nums = Self.integers(from: raw)
        XCTAssertGreaterThanOrEqual(nums.count, 2, "原始明细头不是“已显示 X / 共 Y”：\(raw.label)")
        XCTAssertGreaterThan(nums[0], 0, "原始明细没有已显示记录")
        XCTAssertGreaterThanOrEqual(nums[1], nums[0], "总记录数小于已显示数：\(raw.label)")

        let loadMore = element("detail.loadMore", in: app)
        if loadMore.exists && loadMore.isHittable {
            let before = nums[0]
            loadMore.tap()
            let increased = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in (Self.integers(from: raw).first ?? 0) > before },
                object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [increased], timeout: 30), .completed, "点“加载更多”后已显示数未增加")
        }
        attachScreenshot(app, name: "real-04-pagination")
    }

    /// 数值单位与累计按日：心率图单位/min-max，步数切“按日合计”后的归属日说明。
    func testRealModeUnitsAndDailyAggregate() throws {
        let app = launchRealApp()
        openDetail("HKQuantityTypeIdentifierHeartRate", searchText: "HeartRate", in: app)

        // 摘要区在图表之上，先查 min/max，再向下滚到单位标签，避免滚过摘要。
        let minMax = element("detail.minMax", in: app)
        scrollUpTo(minMax, in: app, attempts: 10)
        XCTAssertTrue(minMax.waitForExistence(timeout: 15), "摘要未显示 min/max")
        XCTAssertFalse(minMax.label.contains("未知"), "摘要数值被标为未知：\(minMax.label)")

        let unitText = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "单位：")
        ).firstMatch
        scrollUpTo(unitText, in: app)
        XCTAssertTrue(unitText.waitForExistence(timeout: 15), "图表未显示单位标签")
        XCTAssertFalse(unitText.label.contains("未知"), "单位被标为未知：\(unitText.label)")
        attachScreenshot(app, name: "real-05-units")

        openDetail("HKQuantityTypeIdentifierStepCount", searchText: "StepCount", in: app)
        let daily = app.segmentedControls.buttons["按日合计"]
        scrollUpTo(daily, in: app)
        XCTAssertTrue(daily.waitForExistence(timeout: 15), "累计量没有“按日合计”切换")
        daily.tap()

        let rule = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "按样本 startDate 归属日")
        ).firstMatch
        scrollUpTo(rule, in: app, attempts: 12)
        XCTAssertTrue(rule.waitForExistence(timeout: 20), "按日合计未显示归属日与来源说明")
        XCTAssertTrue(rule.label.contains("来源"), "按日说明缺少来源隔离：\(rule.label)")
        attachScreenshot(app, name: "real-06-daily")
    }

    /// 分类/区间与载荷预览：睡眠阶段区间图，步数 quantity-series 载荷的 32 KiB 预览。
    ///
    /// 耳机音频暴露的载荷依赖旧库/可选类型；2026-12-08 重装后默认只采集 10 类，
    /// 当前真实台账没有 HeadphoneAudioExposure 载荷（导出 payload_index 只有
    /// ActiveEnergyBurned / StepCount 的 quantity_series），因此载荷入口改用
    /// 当前采集必然产生的步数载荷验证，避免把“无数据”误判成“载荷 UI 回归”。
    func testRealModeCategoryAndPayload() throws {
        let app = launchRealApp()
        openDetail("HKCategoryTypeIdentifierSleepAnalysis", searchText: "SleepAnalysis", in: app)

        let intervalHeader = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "区间与事件分布（已加载")
        ).firstMatch
        scrollUpTo(intervalHeader, in: app)
        XCTAssertTrue(intervalHeader.waitForExistence(timeout: 15), "分类详情未显示区间分布")
        let categoryRule = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "分类/区间按原始编码")
        ).firstMatch
        scrollUpTo(categoryRule, in: app, attempts: 10)
        XCTAssertTrue(categoryRule.waitForExistence(timeout: 10), "分类页缺少区间/编码说明")
        XCTAssertTrue(categoryRule.label.contains("零长度事件画点"), "缺少零长度事件说明")
        attachScreenshot(app, name: "real-07-category")

        // 当前台账有 quantity-series 载荷：步数（ActiveEnergyBurned 也有，但步数更稳定）。
        openDetail("HKQuantityTypeIdentifierStepCount", searchText: "StepCount", in: app)
        // 载荷区在原始明细之后；先收窄到 1 小时，避免 200 行列表挡住。
        chooseRange(app, identifier: "detail.range.hour", label: "1 小时")
        let payloadHeader = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "特殊载荷（已显示")
        ).firstMatch
        scrollUpTo(payloadHeader, in: app, attempts: 30)
        XCTAssertTrue(payloadHeader.waitForExistence(timeout: 15), "步数详情未显示特殊载荷")

        let payloadRow = app.descendants(matching: .any)
            .matching(identifier: "detail.payloadLink")
            .firstMatch
        XCTAssertTrue(payloadRow.waitForExistence(timeout: 10), "找不到可点击的载荷行")
        if !payloadRow.isHittable { app.swipeUp() }
        XCTAssertTrue(payloadRow.isHittable, "载荷行不可点击")
        payloadRow.tap()

        XCTAssertTrue(app.navigationBars["载荷详情"].waitForExistence(timeout: 15), "未进入载荷详情")
        let previewNote = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "预览每次只读 32 KiB")
        ).firstMatch
        // 预览说明在载荷内容与分页控件之后；载荷较大时首屏不可见，List 尚未实例化。
        scrollUpTo(previewNote, in: app, attempts: 20)
        XCTAssertTrue(previewNote.waitForExistence(timeout: 10), "载荷详情缺少分页预览说明")
        attachScreenshot(app, name: "real-08-payload")
    }
    /// 011q-6：真实模式和真实库下验证三栏导航、隐藏独立睡眠入口、状态不空白，以及旧睡眠选择值能回退状态。
    /// 只读，不改真实数据；不把模拟器/演示模式结果当作真机真实数据结论。
    func testRealModeThreeTabNavigationHidesSleepAndUsesPressureStatus() throws {
        executionTimeAllowance = 600
        let app = launchRealApp()
        XCTAssertEqual(
            app.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["状态", "自评", "设置"],
            "真实模式底栏应仅有且依次为状态、自评、设置"
        )
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 30), "真实模式冷启动应默认进入状态页")
        XCTAssertFalse(app.tabBars.buttons["睡眠"].exists, "手机端不应再显示独立睡眠标签")
        XCTAssertFalse(app.navigationBars["睡眠"].exists, "手机端不应再显示独立睡眠页")
        XCTAssertTrue(element("status.home", in: app).waitForExistence(timeout: 300), "真实模式状态页未在 300 秒内就绪")
        attachScreenshot(app, name: "real-18-pressure-status-three-tabs")

        // 三栏往返：自评与设置在真实模式下仍可达，回到状态不为空页。
        app.tabBars.buttons["自评"].tap()
        XCTAssertTrue(app.navigationBars["自评"].waitForExistence(timeout: 20), "真实模式无法进入自评")
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["设置与导出"].waitForExistence(timeout: 20), "真实模式无法进入设置与导出")
        app.tabBars.buttons["状态"].tap()
        XCTAssertTrue(app.navigationBars["状态"].waitForExistence(timeout: 20), "真实模式切回状态未回到状态页")
        XCTAssertTrue(element("status.home", in: app).waitForExistence(timeout: 30), "真实模式切回状态后内容为空")

        // 模拟旧「睡眠」选择值的恢复路径：应落到状态页而不是空白页，也不改数据/授权。
        app.terminate()
        let legacyApp = launchRealApp(extraArguments: ["-UITestLegacySleepTab"])
        XCTAssertEqual(
            legacyApp.tabBars.buttons.allElementsBoundByIndex.map(\.label),
            ["状态", "自评", "设置"],
            "旧睡眠选择回退后只应有本版三栏"
        )
        XCTAssertTrue(legacyApp.navigationBars["状态"].waitForExistence(timeout: 30), "旧睡眠路由未回退到状态页")
        XCTAssertTrue(element("status.home", in: legacyApp).waitForExistence(timeout: 300), "旧睡眠路由回退后状态页为空")
        XCTAssertFalse(legacyApp.tabBars.buttons["睡眠"].exists, "旧睡眠选择不应恢复已移除的睡眠标签")
        attachScreenshot(legacyApp, name: "real-19-legacy-sleep-fallback")
    }
    func testRealModeExportGeneration() throws {
        executionTimeAllowance = 1200
        let app = launchRealApp()
        openSettingsRoot(app)
        let entry = element("settings.exportCenter", in: app)
        XCTAssertTrue(scrollToHittable(entry, in: app, maxSwipes: 50), "设置页缺少“导出中心”入口")
        entry.tap()
        XCTAssertTrue(app.navigationBars["导出中心"].waitForExistence(timeout: 15), "未进入导出中心")

        let count = element("export.localSampleCount", in: app)
        scrollUpTo(count, in: app, attempts: 10)
        XCTAssertTrue(count.waitForExistence(timeout: 20), "导出页未显示本地样本数")
        XCTAssertNotNil(waitForInteger(count, timeout: 30) { $0 > 0 }, "本地样本数不是正数：\(count.label)")

        let generate = element("export.generate", in: app)
        scrollUpTo(generate, in: app, attempts: 10)
        XCTAssertTrue(generate.waitForExistence(timeout: 15), "找不到生成导出包按钮")
        XCTAssertTrue(generate.isEnabled, "导出按钮不可用：\(generate.label)")
        generate.tap()

        let status = element("export.resultStatus", in: app)
        XCTAssertTrue(status.waitForExistence(timeout: 600), "导出未在 10 分钟内结束")
        scrollUpTo(status, in: app, attempts: 8)
        XCTAssertTrue(status.label.contains("complete") || status.label.contains("partial"),
                      "导出结果状态异常：\(status.label)")
        // 结果区插入后状态行可能停在可视区边缘，导出 ID 行尚未被 List 实例化；
        // 先滚到 ID 行再断言，避免把懒加载误判成缺字段。
        let idRow = element("export.resultExportID", in: app)
        scrollUpTo(idRow, in: app, attempts: 8)
        XCTAssertTrue(idRow.waitForExistence(timeout: 20), "结果区缺少导出 ID")
        let sha = element("export.resultManifestSHA", in: app)
        scrollUpTo(sha, in: app, attempts: 10)
        XCTAssertTrue(sha.waitForExistence(timeout: 20), "结果区缺少 manifest SHA-256")
        attachScreenshot(app, name: "real-09-export-result")
    }

    /// 活动摘要查询回归：HealthKit 的活动摘要谓词要求 DateComponents 带 calendar。
    /// 打开活动摘要并采集一次，确认构造谓词时不再因
    /// `startDateComponents: Date components require a calendar.` 崩溃。
    /// 单独运行：
    ///   TEST_RUNNER_EXPECT_ACTIVITY_SUMMARY=1 xcodebuild test ... -only-testing:HealthCollectorUITests/HealthCollectorRealDeviceUITests/testRealModeActivitySummaryDoesNotCrash
    func testRealModeActivitySummaryDoesNotCrash() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["EXPECT_ACTIVITY_SUMMARY"] == "1",
            "需要真机并允许改动活动摘要启用状态；设置 EXPECT_ACTIVITY_SUMMARY=1 后只跑本测试"
        )
        executionTimeAllowance = 1200
        let app = launchRealApp()

        openDetail("special.activitySummary", searchText: "activitySummary", in: app)
        let toggle = element("detail.enableToggle", in: app)
        for _ in 0..<8 where !toggle.exists { app.swipeUp() }
        XCTAssertTrue(toggle.waitForExistence(timeout: 15), "活动摘要详情没有启用开关")
        if (toggle.value as? String) != "1" {
            // SwiftUI 的 Toggle 在 List 行里把 label 和开关合并成一个无障碍元素；
            // element.tap() 落在整行中心（文字区）不会切换开关，必须点右侧开关本体。
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        // SwiftUI 的 Toggle 值经 @Query 回写，点击后无障碍树可能还停留在旧值；
        // 等待状态收敛，避免把正常的异步刷新误判成“没有启用”。
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "1"),
            object: toggle
        )
        let enabledResult = XCTWaiter.wait(for: [enabled], timeout: 8)
        attachScreenshot(app, name: "real-12-activity-summary-enabled")
        XCTAssertEqual(enabledResult, .completed, "活动摘要没有启用：\(String(describing: toggle.value))")

        openSettingsRoot(app)
        let start = app.buttons["开始/继续采集"].firstMatch
        XCTAssertTrue(scrollToHittable(start, in: app, maxSwipes: 40), "设置顶部“采集概览”找不到“开始/继续采集”")
        XCTAssertTrue(start.isHittable, "“开始/继续采集”不可点击")
        start.tap()

        let result = waitForManualCollectionCompletion(in: app, timeout: 600)
        let message = element("overview.collectionMessage", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 15), "采集结束但没有结果文案")
        print("ACTIVITY_SUMMARY_MESSAGE: \(message.label)")
        print("ACTIVITY_SUMMARY_RESULT: \(String(describing: result.value))")
        XCTAssertNotEqual(app.state, .notRunning, "采集活动摘要后 App 进程退出（疑似崩溃）")
        attachScreenshot(app, name: "real-13-activity-summary-after-run")
    }

    /// 撤权/0 条警告：仅在权限全关时手工运行：
    ///   TEST_RUNNER_EXPECT_ZERO_READ=1 xcodebuild test ... -only-testing:HealthCollectorUITests/HealthCollectorRealDeviceUITests/testRealModeZeroReadWarning
    /// 权限恢复后该测试会跳过，避免把“有数据”误判为失败。
    func testRealModeZeroReadWarning() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["EXPECT_ZERO_READ"] == "1",
            "需要权限全关；设置 EXPECT_ZERO_READ=1 后只跑本测试"
        )
        executionTimeAllowance = 1200
        let app = launchRealApp()

        openSettingsRoot(app)
        let start = app.buttons["开始/继续采集"].firstMatch
        XCTAssertTrue(scrollToHittable(start, in: app, maxSwipes: 40), "设置顶部“采集概览”找不到“开始/继续采集”")
        XCTAssertTrue(start.isHittable, "“开始/继续采集”不可点击")
        start.tap()

        // 先等本轮结果出现，避免在采集未结束时盲等警告卡；旧文案在进行中仍可见。
        let result = waitForManualCollectionCompletion(in: app, timeout: 600)
        let message = element("overview.collectionMessage", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 15), "采集结束但没有结果文案")
        print("ZERO_READ_MESSAGE: \(message.label)")
        print("ZERO_READ_RESULT: \(String(describing: result.value))")

        // 警告卡在“采集控制”上方；点按钮时列表停在下方，List 懒加载不会创建它。
        let card = element("overview.zeroReadCard", in: app)
        for _ in 0..<12 where !card.exists { app.swipeDown() }
        print("ZERO_READ_CARD_EXISTS: \(card.exists)")
        if !card.exists {
            print("ZERO_READ_TREE_BEGIN\n\(app.debugDescription)\nZERO_READ_TREE_END")
            attachScreenshot(app, name: "real-10-zero-read-missing")
        }
        XCTAssertTrue(card.waitForExistence(timeout: 20), "0 条采集结束但没有出现“本轮未读取到样本”警告")
        let zeroText = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "未读取到任何健康样本"))
            .firstMatch
        XCTAssertTrue(zeroText.waitForExistence(timeout: 20), "界面没有说明未读取到健康样本")
        let permissionText = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "不会把读取权限被撤销或拒绝作为错误返回"))
            .firstMatch
        XCTAssertTrue(permissionText.waitForExistence(timeout: 5), "界面没有解释系统不暴露撤权")
        attachScreenshot(app, name: "real-10-zero-read")
    }

    /// 后台补拉/observer 占用槽位时，控制区不能切成“暂停/取消”，
    /// 手动点击必须排队而不是静默无反应；排队可取消，之后仍能手动采集。
    /// 单独运行：
    ///   TEST_RUNNER_EXPECT_BACKGROUND_STABILITY=1 xcodebuild test ... -only-testing:HealthCollectorUITests/HealthCollectorRealDeviceUITests/testRealModeBackgroundStability
    func testRealModeBackgroundStability() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["EXPECT_BACKGROUND_STABILITY"] == "1",
            "需要真机且允许启动补拉；设置 EXPECT_BACKGROUND_STABILITY=1 后只跑本测试"
        )
        executionTimeAllowance = 1800
        let app = launchRealApp()
        openSettingsRoot(app)

        let pause = app.buttons["暂停"]
        let cancel = app.buttons["取消"]
        // 启动后强制补拉会占用后台槽位；旧实现这里会出现“暂停/取消”，
        // 新实现必须保持手动控制区不闪。
        for _ in 0..<10 {
            XCTAssertFalse(pause.exists, "后台补拉期间出现了手动“暂停”按钮")
            XCTAssertFalse(cancel.exists, "后台补拉期间出现了手动“取消”按钮")
            Thread.sleep(forTimeInterval: 2)
        }
        attachScreenshot(app, name: "real-14-background-stable")

        openSettingsRoot(app)
        let start = app.buttons["开始/继续采集"].firstMatch
        XCTAssertTrue(scrollToHittable(start, in: app, maxSwipes: 40), "设置顶部“采集概览”找不到“开始/继续采集”")
        XCTAssertTrue(start.isHittable, "“开始/继续采集”不可点击")
        start.tap()

        let queued = element("overview.manualStartQueued", in: app)
        if queued.waitForExistence(timeout: 5) {
            attachScreenshot(app, name: "real-15-manual-start-queued")
            XCTAssertTrue(pause.exists == false, "排队期间不应出现手动“暂停”")
            let cancelQueue = element("overview.cancelManualStartQueue", in: app)
            XCTAssertTrue(cancelQueue.waitForExistence(timeout: 5), "排队后没有取消入口")
            cancelQueue.tap()
            XCTAssertFalse(queued.waitForExistence(timeout: 5), "取消排队后仍显示已排队")
            XCTAssertTrue(start.waitForExistence(timeout: 5), "取消排队后没有恢复开始按钮")
            start.tap()
        }

        let result = waitForManualCollectionCompletion(in: app, timeout: 900)
        let message = element("overview.collectionMessage", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 15), "手动采集结束但没有结果文案")
        print("BACKGROUND_STABILITY_MESSAGE: \(message.label)")
        print("BACKGROUND_STABILITY_RESULT: \(String(describing: result.value))")
        XCTAssertNotEqual(app.state, .notRunning, "后台补拉或手动采集后 App 进程退出")
        XCTAssertFalse(app.buttons["暂停"].exists, "采集结束后仍显示“暂停”")
        attachScreenshot(app, name: "real-16-background-after-manual")

        openSettingsRoot(app)
        let toggle = element("settings.backgroundToggle", in: app)
        XCTAssertTrue(scrollToHittable(toggle, in: app, maxSwipes: 60), "设置页找不到后台交付开关")
        attachScreenshot(app, name: "real-17-background-settings")

        let status = element("settings.backgroundStatus", in: app)
        scrollUpTo(status, in: app, attempts: 20)
        XCTAssertTrue(status.waitForExistence(timeout: 10), "后台交付区没有状态文案")
        print("BACKGROUND_STATUS: \(status.label)")

        // 后台回调记录区：没有后台回调时显示空态；有记录时显示列表。
        let eventsEmpty = element("settings.backgroundEventsEmpty", in: app)
        let eventsList = element("settings.backgroundEvents", in: app)
        for _ in 0..<20 where !eventsEmpty.exists && !eventsList.exists { app.swipeUp() }
        XCTAssertTrue(
            eventsEmpty.exists || eventsList.exists,
            "设置页没有后台回调记录区（空态或列表）"
        )
        if eventsList.exists {
            print("BACKGROUND_EVENTS: \(eventsList.label)")
        } else {
            print("BACKGROUND_EVENTS: empty")
        }
        attachScreenshot(app, name: "real-18-background-events")
    }

    /// 有读取权限、但本次增量没有新样本/删除时，不应出现 0 样本警告。
    /// 单独运行：
    ///   TEST_RUNNER_EXPECT_READ_ACCESS=1 xcodebuild test ... -only-testing:HealthCollectorUITests/HealthCollectorRealDeviceUITests/testRealModeNoNewChangesDoesNotWarn
    func testRealModeNoNewChangesDoesNotWarn() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["EXPECT_READ_ACCESS"] == "1",
            "需要已授权；设置 EXPECT_READ_ACCESS=1 后只跑本测试"
        )
        executionTimeAllowance = 1200
        let app = launchRealApp()

        openSettingsRoot(app)
        let start = app.buttons["开始/继续采集"].firstMatch
        XCTAssertTrue(scrollToHittable(start, in: app, maxSwipes: 40), "设置顶部“采集概览”找不到“开始/继续采集”")
        XCTAssertTrue(start.isHittable, "“开始/继续采集”不可点击")
        start.tap()

        let result = waitForManualCollectionCompletion(in: app, timeout: 600)
        let message = element("overview.collectionMessage", in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 15), "采集结束但没有结果文案")
        print("READ_ACCESS_MESSAGE: \(message.label)")
        print("READ_ACCESS_RESULT: \(String(describing: result.value))")
        XCTAssertFalse(message.label.contains("未读取到任何健康样本"),
                       "有权限且历史探测应成功，却仍显示 0 样本警告：\(message.label)")

        // 回到顶部触发列表懒加载，确认警告卡确实不存在。
        let card = element("overview.zeroReadCard", in: app)
        for _ in 0..<12 where !card.exists { app.swipeDown() }
        XCTAssertFalse(card.exists, "有权限时不应出现“本轮未读取到样本”警告卡")
        attachScreenshot(app, name: "real-11-no-new-run")
    }
}
