import XCTest
import HealthSyncCore
@testable import HealthCollector

final class PhoneStatusScorePresentationTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }()

    private var asOf: Date { date(2026, 12, 16, 12, 0) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func fixture() -> PhoneStatusScreenData {
        // 旧版六条基线的呈现回归固定 011r-4；011r-5 的三行展示另用它自己的夹具。
        PhoneStatusDataBuilder.fixture(asOf: asOf, scorePolicy: .smoothHRVWeightV1)
    }

    /// DeviationScorePeriod 只暴露 Codable 而不是 public memberwise init；用 JSON 造纯呈现测试的边界周期，不改生产模型。
    private func period(
        lookback: BaselineLookback = .recent,
        score: Double?,
        direction: DeviationScoreDirection? = nil,
        failures: [DeviationScoreFailure] = []
    ) -> DeviationScorePeriod {
        var object: [String: Any] = [
            "lookback": lookback.rawValue,
            "attempts": [],
            "weight": lookback == .recent ? 0.5 : (lookback == .primary ? 0.3 : 0.2),
            "failures": failures.map(\.rawValue)
        ]
        if let score { object["score"] = score }
        if let direction { object["direction"] = direction.rawValue }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(DeviationScorePeriod.self, from: data)
    }

    private func observation(_ id: String, _ value: Double, at when: Date) -> BaselineObservation {
        BaselineObservation(id: id, metric: .heartRate, value: value, sampledAt: when)
    }

    private func sparseReport() -> DeviationScoreAssessment {
        let dayStart = calendar.startOfDay(for: asOf)
        var observations: [BaselineObservation] = []
        for daysAgo in 1...5 {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: dayStart)!
            for cell in 0..<8 {
                let when = calendar.date(bySettingHour: 11, minute: 0, second: 0, of: day)!
                    .addingTimeInterval(Double(cell) * 300)
                observations.append(observation("hr-\(daysAgo)-\(cell)", cell.isMultiple(of: 2) ? 50 : 70, at: when))
            }
        }
        observations.append(observation("hr-anchor", 89.652, at: asOf))
        return DeviationScoreEngine.assess(observations: observations, asOf: asOf, calendar: calendar)
    }

    func testSignedScoreAndBarFractionUseDirectionWithoutFlippingSDNN() throws {
        let report = try XCTUnwrap(fixture().assessment.scoreReport)
        let hr = try XCTUnwrap(report.metricResult(for: .heartRate))
        let sdnn = try XCTUnwrap(report.metricResult(for: .hrvSDNN))
        for result in [hr, sdnn] {
            for lookback in BaselineLookback.allCases {
                let item = try XCTUnwrap(result.period(lookback))
                let score = try XCTUnwrap(item.score)
                XCTAssertEqual(item.direction, .higher)
                XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.signedScore(item)), score, accuracy: 0.000001)
                XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.barFraction(item)), score / 100, accuracy: 0.000001)
            }
        }

        let higher = period(score: 70, direction: .higher)
        let lower = period(score: 70, direction: .lower)
        let centered = period(score: 0, direction: .centered)
        let mixed = period(score: 70, direction: .mixed)
        XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.signedScore(higher)), 70, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.signedScore(lower)), -70, accuracy: 0.000001)
        XCTAssertEqual(PhoneStatusScorePresentation.signedScore(centered), 0)
        XCTAssertNil(PhoneStatusScorePresentation.signedScore(mixed))
        XCTAssertNil(PhoneStatusScorePresentation.signedScore(period(score: nil, direction: .higher)))
        XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.barFraction(lower)), -0.7, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.barFraction(centered)), 0, accuracy: 0.000001)
        XCTAssertNil(PhoneStatusScorePresentation.barFraction(mixed))
        XCTAssertNil(PhoneStatusScorePresentation.barFraction(nil))
        XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.barFraction(period(score: 120, direction: .higher))), 1, accuracy: 0.000001)
    }

    func testPeriodResultTextShowsSignedScoreTinyNonZeroMixedAndUnavailableReasons() {
        let higher = period(score: 93.0588, direction: .higher)
        let lower = period(score: 93.0588, direction: .lower)
        XCTAssertEqual(PhoneStatusScorePresentation.periodResultText(higher, metricResult: nil), "明显偏离（偏高） · +93.1 分")
        XCTAssertEqual(PhoneStatusScorePresentation.periodResultText(lower, metricResult: nil), "明显偏离（偏低） · −93.1 分")
        XCTAssertEqual(PhoneStatusScorePresentation.periodResultText(period(score: 0, direction: .centered), metricResult: nil),
                       "与平时相近（居中） · 0.0 分")
        XCTAssertEqual(PhoneStatusScorePresentation.periodResultText(period(score: 0.05, direction: .higher), metricResult: nil),
                       "与平时相近（偏高） · 幅度小于 0.1 分")
        let mixedText = PhoneStatusScorePresentation.periodResultText(period(score: 78.4, direction: .mixed), metricResult: nil)
        XCTAssertTrue(mixedText.contains("方向不一致"), mixedText)
        XCTAssertTrue(mixedText.contains("78.4 分"), mixedText)

        let unavailable = period(score: nil, failures: [.insufficientCoverage, .zeroMAD])
        let unavailableText = PhoneStatusScorePresentation.periodResultText(unavailable, metricResult: nil)
        XCTAssertEqual(unavailableText, "数据不足（覆盖率不足、MAD 为 0）")
        XCTAssertFalse(unavailableText.contains("0 分"))
    }

    func testDirectionBarAccessibilityTextUsesSharedAxisAndNeverFillsCenteredOrMixed() {
        let higher = period(score: 93.0588, direction: .higher)
        XCTAssertEqual(PhoneStatusScorePresentation.directionBarAccessibilityText(higher),
                       "方向评分条：偏高，+93.1 分，从零点向右，条长占半轴 93.1%；共用刻度 −100 到 +100，零点居中。")
        let lower = period(score: 71.3, direction: .lower)
        let lowerText = PhoneStatusScorePresentation.directionBarAccessibilityText(lower)
        XCTAssertTrue(lowerText.contains("偏低，−71.3 分，从零点向左，条长占半轴 71.3%"), lowerText)
        let centeredText = PhoneStatusScorePresentation.directionBarAccessibilityText(period(score: 0, direction: .centered))
        XCTAssertTrue(centeredText.contains("0.0 分，居中，无填充"), centeredText)
        let tinyText = PhoneStatusScorePresentation.directionBarAccessibilityText(period(score: 0.05, direction: .higher))
        XCTAssertTrue(tinyText.contains("幅度小于 0.1 分，从零点向右的极小非零填充"), tinyText)
        XCTAssertEqual(PhoneStatusScorePresentation.directionBarAccessibilityText(period(score: 70, direction: .mixed)),
                       "方向评分条：无可用周期分，未填充；不填零。")
        XCTAssertEqual(PhoneStatusScorePresentation.directionBarAccessibilityText(nil),
                       "方向评分条：无可用周期分，未填充；不填零。")
    }

    func testGroupReadingTextShowsOriginalReadingUnitTimeAndMissingReason() throws {
        let report = try XCTUnwrap(fixture().assessment.scoreReport)
        let hr = try XCTUnwrap(report.metricResult(for: .heartRate))
        let text = PhoneStatusScorePresentation.groupReadingText(hr, calendar: calendar)
        XCTAssertTrue(text.contains("最新读数 96 次/分"), text)
        XCTAssertTrue(text.contains("采样 12月16日 10:29"), text)
        XCTAssertTrue(text.contains("当前可用"), text)
        let historical = PhoneStatusScorePresentation.groupReadingText(hr, calendar: calendar, isHistorical: true)
        XCTAssertTrue(historical.contains("旧快照记录（非当前可用）"), historical)
        XCTAssertTrue(historical.hasSuffix("· 旧快照记录（非当前可用）"), historical)
        XCTAssertFalse(historical.contains(" · 当前可用"), historical)

        let empty = DeviationScoreEngine.assess(observations: [], asOf: asOf, calendar: calendar)
        let missingHR = try XCTUnwrap(empty.metricResult(for: .heartRate))
        let missingText = PhoneStatusScorePresentation.groupReadingText(missingHR, calendar: calendar)
        XCTAssertTrue(missingText.contains("最新读数 无读数"), missingText)
        XCTAssertTrue(missingText.contains("采样时间未知"), missingText)
        XCTAssertTrue(missingText.contains("缺测"), missingText)
        XCTAssertFalse(missingText.contains("当前可用"), missingText)
    }

    private func dynamicPoint(
        metric: BaselineMetric = .heartRate,
        lookback: BaselineLookback = .recent,
        at: Date,
        median: Double? = nil,
        windowStart: Date? = nil,
        windowEnd: Date? = nil,
        bandMinutes: Int? = 60,
        effectiveDayCount: Int = 7,
        coverageDaySpan: Int = 7,
        coverage: Double = 1,
        cellCount: Int = 70,
        failures: [DeviationScoreFailure] = []
    ) -> PhoneDynamicBaselinePoint {
        PhoneDynamicBaselinePoint(
            metric: metric, lookback: lookback, at: at, median: median,
            windowStart: windowStart, windowEnd: windowEnd, bandMinutes: bandMinutes,
            effectiveDayCount: effectiveDayCount, coverageDaySpan: coverageDaySpan,
            coverage: coverage, cellCount: cellCount, failures: failures
        )
    }

    func testDynamicBaselineLineStyleIsDistinctForThreePeriods() {
        XCTAssertEqual(BaselineLookback.allCases.map { PhoneStatusScorePresentation.baselineLineStyle(for: $0) },
                       [.solid, .dashed, .dotted])
        XCTAssertEqual(Set(PhoneStatusScorePresentation.scoreMetrics.map { _ in PhoneStatusScorePresentation.baselineLineStyle(for: .recent) }).count, 1)
        XCTAssertEqual(Set(BaselineLookback.allCases.map { PhoneStatusScorePresentation.baselineLineStyle(for: $0).displayName }).count, 3)
        for style in PhoneMetricBaselineLineStyle.allCases {
            XCTAssertFalse(style.displayName.isEmpty)
        }
        XCTAssertEqual(PhoneMetricBaselineLineStyle.solid.dash, [])
        XCTAssertEqual(PhoneMetricBaselineLineStyle.dashed.dash, [7, 4])
        XCTAssertEqual(PhoneMetricBaselineLineStyle.dotted.dash, [1.5, 4])
    }

    func testDynamicBaselineLegendGroupsEachLineAndShowsSelectedTimeOnce() {
        let selected = date(2026, 12, 16, 10, 15).addingTimeInterval(30.5)
        let dayEnd = date(2026, 12, 16, 0, 0)
        let recent = dynamicPoint(
            at: selected, median: 62, windowStart: date(2026, 12, 9, 0, 0), windowEnd: dayEnd,
            effectiveDayCount: 6, coverage: 0.85, cellCount: 70
        )
        let primary = dynamicPoint(
            lookback: .primary, at: selected, median: 61, windowStart: date(2026, 11, 16, 0, 0), windowEnd: dayEnd,
            effectiveDayCount: 24, coverageDaySpan: 30, coverage: 0.8, cellCount: 240
        )
        let long = dynamicPoint(
            metric: .hrvSDNN, lookback: .longTerm, at: selected, median: 48.5,
            windowStart: date(2026, 9, 17, 0, 0), windowEnd: dayEnd, bandMinutes: 180,
            effectiveDayCount: 82, coverageDaySpan: 90, coverage: 82.0 / 90.0, cellCount: 1800
        )
        let content = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .hrvSDNN, points: [long, recent, primary], selectedAt: selected, calendar: calendar
        )
        XCTAssertEqual(content.state, .results)
        XCTAssertEqual(content.selectedAtLine, "所选时刻：12月16日 10:15:30")
        XCTAssertNil(content.message)
        XCTAssertEqual(content.lines.map { $0.title }, ["7 天基线", "30 天基线", "90 天基线"])
        XCTAssertEqual(content.lines.map { $0.lookback }, [.recent, .primary, .longTerm])
        XCTAssertEqual(content.lines[0].details, [
            "线型：实线", "中位数：62 毫秒", "实际窗口：12月9日 00:00–12月16日 00:00",
            "钟点带：±60 分钟", "有效日：6/7 天", "格数：70 格", "覆盖：85%",
        ])
        XCTAssertEqual(content.lines[2].details, [
            "线型：点线", "中位数：48.5 毫秒", "实际窗口：9月17日 00:00–12月16日 00:00",
            "钟点带：±180 分钟", "有效日：82/90 天", "格数：1800 格", "覆盖：91%",
        ])
        for line in content.lines {
            XCTAssertFalse(line.details.isEmpty)
            XCTAssertFalse(line.details.contains { $0.contains("·") }, line.details.joined(separator: " / "))
            XCTAssertEqual(line.accessibilityText, ([line.title] + line.details).joined(separator: "，"))
        }
        let summary = content.accessibilityText
        XCTAssertEqual(summary.components(separatedBy: "所选时刻：").count - 1, 1, summary)
        XCTAssertTrue(summary.contains("所选时刻：12月16日 10:15:30；7 天基线，线型：实线，中位数：62 毫秒"), summary)
        XCTAssertTrue(summary.contains("；30 天基线，线型：长虚线，中位数：61 毫秒"), summary)
        XCTAssertTrue(summary.contains("；90 天基线，线型：点线，中位数：48.5 毫秒"), summary)
        XCTAssertFalse(summary.contains("·"), summary)
        for removed in ["规则版本", "15 分钟", "网格预计算", "不填零", "不借用其他周期", "不改顶部", "基线只是历史参考"] {
            XCTAssertFalse(summary.contains(removed), "已移除的重复摘要或规则：\(removed)：\(summary)")
        }
        XCTAssertFalse((content.selectedAtLine ?? "").contains("当前快照基线"))
        let later = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .hrvSDNN, points: [long, recent, primary], selectedAt: selected.addingTimeInterval(60), calendar: calendar
        )
        XCTAssertEqual(later.selectedAtLine, "所选时刻：12月16日 10:16:30")
        XCTAssertNotEqual(later.selectedAtLine, content.selectedAtLine, "公共所选时刻随控件更新，旧值不得残留")
        XCTAssertEqual(later.lines, content.lines, "切换所选时刻不改变同一组周期与线型标题")
    }

    func testDynamicBaselineLegendSeparatesAvailablePartialAndAllMissing() {
        let selected = date(2026, 12, 16, 10, 15).addingTimeInterval(45)
        let dayEnd = date(2026, 12, 16, 0, 0)
        let unavailable = dynamicPoint(
            at: selected, median: nil, windowStart: date(2026, 12, 9, 0, 0), windowEnd: dayEnd, bandMinutes: nil,
            effectiveDayCount: 3, coverageDaySpan: 7, coverage: 3.0 / 7.0, cellCount: 20,
            failures: [.insufficientEffectiveDays, .zeroMAD]
        )
        let long = dynamicPoint(
            lookback: .longTerm, at: selected, median: 61.5, windowStart: date(2026, 9, 17, 0, 0), windowEnd: dayEnd,
            bandMinutes: 120, effectiveDayCount: 80, coverageDaySpan: 90, coverage: 80.0 / 90.0, cellCount: 1600
        )
        let partial = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .heartRate, points: [unavailable, long], selectedAt: selected, calendar: calendar
        )
        XCTAssertEqual(partial.state, .results)
        XCTAssertEqual(partial.lines[0].details, [
            "线型：实线", "无合格窗：有效日不足、MAD 为 0", "实际窗口：12月9日 00:00–12月16日 00:00",
            "有效日：3/7 天", "格数：20 格", "覆盖：43%", "此处断线",
        ])
        XCTAssertEqual(partial.lines[1].details, ["线型：长虚线", "该周期无结果，此处断线"])
        XCTAssertEqual(partial.lines[2].details.first, "线型：点线")
        XCTAssertTrue(partial.lines[2].details.contains("中位数：61.5 次/分"))
        XCTAssertTrue(partial.lines[2].details.contains("钟点带：±120 分钟"))
        XCTAssertFalse(partial.lines[0].details.contains { $0.contains("中位数") })
        XCTAssertFalse(partial.lines[0].details.contains { $0.contains("0 次/分") })
        XCTAssertFalse(partial.lines[0].accessibilityText.contains("中位数"))
        XCTAssertEqual(partial.lines.flatMap { $0.details }.filter { $0.contains("此处断线") }.count, 2)
        for line in partial.lines {
            XCTAssertFalse(line.details.contains { $0.contains("·") }, line.details.joined(separator: " / "))
            XCTAssertFalse(line.accessibilityText.contains("规则版本"), line.accessibilityText)
        }
        let allMissing = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .heartRate, points: [], selectedAt: selected, calendar: calendar
        )
        XCTAssertEqual(allMissing.state, .results)
        XCTAssertEqual(allMissing.lines.map { $0.details }, [
            ["线型：实线", "该周期无结果，此处断线"],
            ["线型：长虚线", "该周期无结果，此处断线"],
            ["线型：点线", "该周期无结果，此处断线"],
        ])
        XCTAssertEqual(allMissing.accessibilityText.components(separatedBy: "所选时刻：").count - 1, 1)
        XCTAssertFalse(allMissing.accessibilityText.contains("中位数"))
        XCTAssertFalse(allMissing.accessibilityText.contains("网格"))
    }

    func testDynamicBaselineLegendLoadingNoSelectionAndRMSSDKeepOwnStates() {
        let selected = date(2026, 12, 16, 10, 15).addingTimeInterval(45)
        let dayEnd = date(2026, 12, 16, 0, 0)
        let recent = dynamicPoint(
            at: selected, median: 62, windowStart: date(2026, 12, 9, 0, 0), windowEnd: dayEnd,
            effectiveDayCount: 7, coverageDaySpan: 7, coverage: 1, cellCount: 70
        )
        let loading = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .heartRate, points: nil, selectedAt: selected, calendar: calendar, isLoading: true
        )
        XCTAssertEqual(loading.state, .loading)
        XCTAssertEqual(loading.selectedAtLine, "所选时刻：12月16日 10:15:45")
        XCTAssertEqual(loading.message, "所选实际时刻的动态基线正在精确计算…")
        XCTAssertTrue(loading.lines.isEmpty)
        XCTAssertEqual(loading.accessibilityText, "所选时刻：12月16日 10:15:45；所选实际时刻的动态基线正在精确计算…。")
        XCTAssertEqual(loading.accessibilityText.components(separatedBy: "所选时刻：").count - 1, 1)
        for removed in ["中位数", "规则版本", "15 分钟", "不填零", "不改顶部"] {
            XCTAssertFalse(loading.accessibilityText.contains(removed), "计算中不得混用旧值或规则：\(removed)")
        }
        let noSelection = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .hrvSDNN, points: nil, selectedAt: nil, calendar: calendar, isLoading: false
        )
        XCTAssertEqual(noSelection.state, .noSelection)
        XCTAssertNil(noSelection.selectedAtLine)
        XCTAssertEqual(noSelection.message, "选择时间后显示该时刻的动态三周期基线。")
        XCTAssertTrue(noSelection.lines.isEmpty)
        XCTAssertEqual(noSelection.accessibilityText, "选择时间后显示该时刻的动态三周期基线。")
        XCTAssertFalse(noSelection.accessibilityText.contains("所选时刻："))
        let rmssd = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .hrvRMSSD, points: [recent], selectedAt: selected, calendar: calendar
        )
        XCTAssertEqual(rmssd.state, .unavailable)
        XCTAssertNil(rmssd.selectedAtLine)
        XCTAssertTrue(rmssd.lines.isEmpty)
        XCTAssertEqual(rmssd.message, "RMSSD 未建立三周期基线；保留原数据曲线，不套用 SDNN。")
        XCTAssertEqual(rmssd.accessibilityText, "RMSSD 未建立三周期基线；保留原数据曲线，不套用 SDNN。")
        XCTAssertFalse(rmssd.accessibilityText.contains("所选时刻："))
    }

    func testRemovedRepeatedCaptionAndSnapshotWarningsStillMatchCurrentStatusCopy() {
        XCTAssertEqual(PhoneStatusScorePresentation.snapshotStatusText(staleness: .inputChanged, isFixture: false),
                       "样本或自评有更新；旧结论仅作历史回看，正在后台重算")
        for stale in [PhoneStatusSnapshotStaleness.newDay, .inputChanged, .ruleChanged, .sampleExpired] {
            XCTAssertTrue(PhoneStatusScorePresentation.snapshotStatusText(staleness: stale, isFixture: false).contains("历史"), "\(stale)")
        }
        XCTAssertEqual(PhoneStatusScorePresentation.snapshotStatusText(staleness: .fresh, isFixture: true),
                       "固定合成样例，不代表真实数据")
    }

    // 011q-13：绘图和纵轴只读固定网格；超界精确值不能改图或改轴，只交给图例/读屏。
    func testExactSelectedValueOutsideFixedGridCannotChangeAxisOrBaselineGeometry() throws {
        let state = PhoneStatusDisplayState(data: fixture(), range: .sixHours)
        let series = try XCTUnwrap(state.dynamicBaselines[.heartRate])
        let curve = try XCTUnwrap(state.curves[.heartRate])
        let size = CGSize(width: 320, height: 112)
        let fixedScale = PhoneMetricChartPlot.scale(curve: curve, buckets: series.buckets)
        let fixedGeometry = BaselineLookback.allCases.map {
            PhoneMetricChartPlot.baselineSegments(curve: curve, buckets: series.buckets, lookback: $0, scale: fixedScale, size: size)
        }
        let grid = try XCTUnwrap(series.buckets.dropFirst().first)
        let selected = grid.evaluationAt.addingTimeInterval(30)
        let exact = PhoneDynamicBaselineBucket(
            minuteStart: grid.minuteStart, evaluationAt: selected,
            points: BaselineLookback.allCases.map { dynamicPoint(lookback: $0, at: selected, median: 9_999) }
        )
        // 模拟旧实现：把同分钟网格桶替换为超界精确桶。固定绘图函数不得接收这个数组。
        var overlaid = series.buckets
        overlaid.removeAll { $0.minuteStart == exact.minuteStart }
        overlaid.append(exact)
        overlaid.sort { $0.evaluationAt < $1.evaluationAt }
        let overlaidScale = PhoneMetricChartPlot.scale(curve: curve, buckets: overlaid)
        XCTAssertNotEqual(overlaidScale, fixedScale, "超界精确值若混入网格确实会改变纵轴，固定网格必须隔离它")
        let overlaidGeometry = BaselineLookback.allCases.map {
            PhoneMetricChartPlot.baselineSegments(curve: curve, buckets: overlaid, lookback: $0, scale: overlaidScale, size: size)
        }
        XCTAssertNotEqual(overlaidGeometry, fixedGeometry)
        XCTAssertEqual(PhoneMetricChartPlot.scale(curve: curve, buckets: series.buckets), fixedScale, "选点不应参与纵轴")
        for lookback in BaselineLookback.allCases {
            XCTAssertEqual(
                PhoneMetricChartPlot.baselineSegments(curve: curve, buckets: series.buckets, lookback: lookback, scale: fixedScale, size: size),
                fixedGeometry[BaselineLookback.allCases.firstIndex(of: lookback)!],
                "选点后固定网格的顶点、断线不得变化：\(lookback)"
            )
        }
    }

    func testFixedGridGeometryDefinesCoordinatesAndSplitsSegmentsAtMissingBuckets() throws {
        let state = PhoneStatusDisplayState(data: fixture(), range: .sixHours)
        let curve = try XCTUnwrap(state.curves[.heartRate])
        let start = curve.windowStart.addingTimeInterval(600)
        let times = [0, 300, 900, 1200].map { start.addingTimeInterval(Double($0)) }
        let validMedians: [Double] = [60, 63, 66, 69]
        let buckets = times.enumerated().map { index, time in
            let points: [PhoneDynamicBaselinePoint] = index == 1
                ? BaselineLookback.allCases.map { dynamicPoint(lookback: $0, at: time, median: nil, failures: [.zeroMAD]) }
                : BaselineLookback.allCases.map { dynamicPoint(lookback: $0, at: time, median: validMedians[index]) }
            return PhoneDynamicBaselineBucket(minuteStart: time, evaluationAt: time, points: points)
        }
        let size = CGSize(width: 320, height: 112)
        let scale = PhoneMetricChartPlot.scale(curve: curve, buckets: buckets)
        let width = max(1, size.width - PhoneMetricChartPlot.leftInset * 2)
        let chartHeight = max(1, size.height - PhoneMetricChartPlot.topInset * 2)
        let window = max(1, curve.windowEnd.timeIntervalSince(curve.windowStart))
        for lookback in BaselineLookback.allCases {
            let segments = PhoneMetricChartPlot.baselineSegments(curve: curve, buckets: buckets, lookback: lookback, scale: scale, size: size)
            XCTAssertEqual(segments.count, 2, "缺测桶必须断开，不能用直线补洞：\(lookback)")
            XCTAssertEqual(segments[0].count, 1)
            XCTAssertEqual(segments[1].count, 2)
            let flattened = segments.flatMap { $0 }
            for (point, index) in zip(flattened, [0, 2, 3]) {
                let time = times[index]
                let x = PhoneMetricChartPlot.leftInset + width * CGFloat(time.timeIntervalSince(curve.windowStart) / window)
                let y = PhoneMetricChartPlot.topInset + chartHeight * CGFloat(1 - (validMedians[index] - scale.lower) / scale.span)
                XCTAssertEqual(point.x, x, accuracy: 0.000001)
                XCTAssertEqual(point.y, y, accuracy: 0.000001)
            }
        }
    }

    func testExactRequestIdentityAndSelectionIsolateInFlightValuesFromNewSelectionOrData() {
        let id = UUID()
        let selected = date(2026, 12, 16, 10, 15)
        let base = PhoneDynamicExactBaselineRequest(
            dataIdentity: id, selectedAt: selected, windowStart: selected.addingTimeInterval(-6 * 3_600),
            windowEnd: selected, stepMinutes: 15
        )
        XCTAssertEqual(base, PhoneDynamicExactBaselineRequest(
            dataIdentity: id, selectedAt: selected, windowStart: base.windowStart, windowEnd: base.windowEnd, stepMinutes: 15
        ))
        XCTAssertNotEqual(base, PhoneDynamicExactBaselineRequest(
            dataIdentity: id, selectedAt: selected.addingTimeInterval(0.5), windowStart: base.windowStart, windowEnd: base.windowEnd, stepMinutes: 15
        ), "同分钟不同实际秒不能复用旧精确结果")
        XCTAssertNotEqual(base, PhoneDynamicExactBaselineRequest(
            dataIdentity: UUID(), selectedAt: selected, windowStart: base.windowStart, windowEnd: base.windowEnd, stepMinutes: 15
        ), "同选点但显示状态已重建，旧数据身份的结果必须失效")
        XCTAssertNotEqual(base, PhoneDynamicExactBaselineRequest(
            dataIdentity: id, selectedAt: selected, windowStart: base.windowStart.addingTimeInterval(-60), windowEnd: base.windowEnd, stepMinutes: 15
        ))
    }

    func testDisplayStateIdentityIsStableWithinStateAndRenewedForRebuiltState() {
        let data = fixture()
        let first = PhoneStatusDisplayState(data: data, range: .sixHours)
        XCTAssertEqual(first.identity, first.identity)
        let sameInputsRebuilt = PhoneStatusDisplayState(data: data, range: .sixHours)
        XCTAssertNotEqual(first.identity, sameInputsRebuilt.identity, "同输入重建也要换身份，不能复用旧图或精确值")
        let otherRange = PhoneStatusDisplayState(data: data, range: .allDay)
        XCTAssertNotEqual(first.identity, otherRange.identity)
    }
}
