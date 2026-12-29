import XCTest
import HealthSyncCore
@testable import HealthCollector

final class DeviationScoreExplanationTextTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }()
    private var asOf: Date { date(2026, 12, 16, 12, 0) }
    private var dayStart: Date { calendar.startOfDay(for: asOf) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func moment(daysAgo: Int, minuteOfDay: Int) -> Date {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: dayStart)!
        return calendar.date(bySettingHour: minuteOfDay / 60, minute: minuteOfDay % 60, second: 0, of: day)!
    }

    private func observation(_ id: String, _ value: Double, _ when: Date, metric: BaselineMetric = .heartRate) -> BaselineObservation {
        BaselineObservation(id: id, metric: metric, value: value, sampledAt: when)
    }

    private func alternating(daysAgo: [Int], cellsPerDay: [Int], startMinute: Int = 660, valueAt: (Int) -> Double = { $0.isMultiple(of: 2) ? 50 : 70 }) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for (index, day) in daysAgo.enumerated() {
            for cell in 0..<cellsPerDay[index] {
                result.append(observation("hr-\(day)-\(cell)", valueAt(cell), moment(daysAgo: day, minuteOfDay: startMinute + cell * 5)))
            }
        }
        return result
    }

    private func base(anchorValue: Double) -> [BaselineObservation] {
        alternating(daysAgo: [5, 4, 3, 2, 1], cellsPerDay: [8, 8, 8, 8, 8]) + [observation("hr-anchor", anchorValue, asOf)]
    }

    /// 011r-4：4 天 × 2 格 HRV 基线放在锚点的本地分钟；锚点必须显式给出其实际采样时间。
    private func sdnnBaseline(anchorAt: Date, anchorValue: Double = 89.652, idPrefix: String = "sdnn") -> [BaselineObservation] {
        let parts = calendar.dateComponents([.hour, .minute], from: anchorAt)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        var result: [BaselineObservation] = []
        for day in [4, 3, 2, 1] {
            for cell in 0..<2 {
                result.append(observation("\(idPrefix)-\(day)-\(cell)", cell.isMultiple(of: 2) ? 50 : 70,
                                          moment(daysAgo: day, minuteOfDay: minute + cell * 5), metric: .hrvSDNN))
            }
        }
        result.append(observation("\(idPrefix)-anchor", anchorValue, anchorAt, metric: .hrvSDNN))
        return result
    }

    private func smoothReport(hrvAt: Date) -> DeviationScoreAssessment {
        report(base(anchorValue: 89.652) + sdnnBaseline(anchorAt: hrvAt), policy: .smoothHRVWeightV1)
    }

    private func report(_ observations: [BaselineObservation], policy: DeviationScorePolicy = .candidateV1) -> DeviationScoreAssessment {
        DeviationScoreEngine.assess(observations: observations, asOf: asOf, calendar: calendar, policy: policy)
    }

    func testAvailablePeriodShowsActualWindowSamplingThresholdsStatisticsAndAllAttempts() {
        let report = report(base(anchorValue: 89.652))
        let hr = report.metricResult(for: .heartRate)!
        let recent = hr.period(.recent)!
        XCTAssertNotNil(recent.score)
        let text = DeviationScoreExplanationText.periodDetail(recent, metric: .heartRate, unavailableReason: hr.unavailableReason, policy: report.policy, calendar: calendar)

        XCTAssertTrue(text.contains("7 天：80.0 分 · 明显偏离（偏高） · 已选候选 1（±60 分钟）"), text)
        XCTAssertTrue(text.contains("周期权重 50% → 归一 100% · 贡献 80.0 分"), text)
        XCTAssertTrue(text.contains("实际窗口 [D−7 天,D)：12月9日 00:00 ～ 12月16日 00:00"), text)
        XCTAssertTrue(text.contains("锚点采样 12月16日 12:00（本地钟点 12:00） · 最新值 89.652 次/分"), text)
        XCTAssertTrue(text.contains("门槛与实测：有效日 5/≥5 ✓；格数 40/≥40 ✓；覆盖率 100%（5÷5 天）/≥50% ✓；相对离散度 0.247/≤0.5 ✓；中位数 M 60.000≠0 ✓；MAD 10.000>0 ✓；数值有限 ✓"), text)
        XCTAssertTrue(text.contains("统计：M 60.000 · MAD 10.000 · Z 2.000 · 方向 偏高 · 分数 80.0（明显偏离（偏高））"), text)
        XCTAssertEqual(text.components(separatedBy: "所有失败原因：").count - 1, recent.attempts.count, "每个候选都要列出全部失败原因：\(text)")
        XCTAssertTrue(text.contains("所有失败原因：无"), text)
        XCTAssertTrue(text.contains("候选 2 · ±90 分钟"), text)
        XCTAssertTrue(text.contains("候选 3 · ±120 分钟"), text)
        XCTAssertFalse(text.contains("全天"), "新评分不能把 7 天叫作全天：\(text)")
    }

    func testAGateFailurePreservesAllReasonsAndSelectsTheFirstPassingCandidate() {
        // 39 格使 60 分钟窗因格数不足失败；90 分钟窗补到 40 格并通过。
        var observations = alternating(daysAgo: [5, 4, 3, 2], cellsPerDay: [8, 8, 8, 8])
        observations += alternating(daysAgo: [1], cellsPerDay: [7])
        observations.append(observation("wide-cell", 70, moment(daysAgo: 1, minuteOfDay: 645)))
        observations.append(observation("hr-anchor", 74.826, asOf))
        let report = report(observations)
        let hr = report.metricResult(for: .heartRate)!
        let recent = hr.period(.recent)!
        let text = DeviationScoreExplanationText.periodDetail(recent, metric: .heartRate, unavailableReason: hr.unavailableReason, policy: report.policy, calendar: calendar)

        XCTAssertEqual(recent.selectedIndex, 1)
        XCTAssertTrue(text.contains("候选 1 · ±60 分钟 · 未通过"), text)
        XCTAssertTrue(text.contains("格数 39/≥40 ✗"), text)
        XCTAssertTrue(text.contains("所有失败原因：有效格数不足"), text)
        XCTAssertTrue(text.contains("候选 2 · ±90 分钟 · 已选（首个全部门槛通过）"), text)
        XCTAssertTrue(text.contains("格数 40/≥40 ✓"), text)
        XCTAssertTrue(text.contains("已选候选 2（±90 分钟）"), text)
    }

    func testUnavailablePeriodShowsEveryAttemptsFailuresWithoutWritingZero() {
        let report = report(base(anchorValue: 89.652))
        let hr = report.metricResult(for: .heartRate)!
        let primary = hr.period(.primary)!
        let primaryText = DeviationScoreExplanationText.periodDetail(primary, metric: .heartRate, unavailableReason: hr.unavailableReason, policy: report.policy, calendar: calendar)
        XCTAssertTrue(primaryText.contains("30 天：无法计算（基线不足） · 周期权重 30%（未计入归一）"), primaryText)
        XCTAssertTrue(primaryText.contains("周期失败原因（所有候选汇总）：有效日不足。没有周期分时不填 0。"), primaryText)
        XCTAssertTrue(primaryText.contains("有效日 5/≥7 ✗"), primaryText)
        XCTAssertTrue(primaryText.contains("格数 40/≥40 ✓"), primaryText)
        XCTAssertEqual(primaryText.components(separatedBy: "所有失败原因：").count - 1, 3)

        let longText = DeviationScoreExplanationText.periodDetail(hr.period(.longTerm)!, metric: .heartRate, unavailableReason: hr.unavailableReason, policy: report.policy, calendar: calendar)
        XCTAssertTrue(longText.contains("周期失败原因（所有候选汇总）：有效日不足、有效格数不足"), longText)
        XCTAssertTrue(longText.contains("格数 40/≥60 ✗"), longText)
        XCTAssertTrue(longText.contains("没有周期分时不填 0"), longText)
    }

    func testZeroMADShowsAllComputedValuesAndFailureWithoutZeroScore() {
        let observations = alternating(daysAgo: [5, 4, 3, 2, 1], cellsPerDay: Array(repeating: 8, count: 5), valueAt: { _ in 60 }) + [observation("hr-anchor", 90, asOf)]
        let report = report(observations)
        let hr = report.metricResult(for: .heartRate)!
        let recent = hr.period(.recent)!
        XCTAssertNil(hr.periodScore)
        let text = DeviationScoreExplanationText.periodDetail(recent, metric: .heartRate, unavailableReason: hr.unavailableReason, policy: report.policy, calendar: calendar)
        XCTAssertTrue(text.contains("中位数 M 60.000≠0 ✓；MAD 0.000>0 ✗"), text)
        XCTAssertTrue(text.contains("Z — · 方向 — · 分数 —（—）"), text)
        XCTAssertTrue(text.contains("所有失败原因：MAD 为 0"), text)
        XCTAssertFalse(text.contains("100% 分"), text)
        XCTAssertEqual(hr.unavailableReason, .insufficientBaseline)
        XCTAssertEqual(report.unavailableReason, .insufficientBaseline)
        XCTAssertTrue(DeviationScoreExplanationText.decisionSummary(report).contains("无法计算"), "有新鲜读数但无法计算必须区别说过期或缺测")
    }

    func testStaleAndMissingReadingsAreDistinctAtSummaryFreshnessAndPeriodLevels() {
        var staleObservations = base(anchorValue: 89.652).filter { $0.id != "hr-anchor" }
        let staleAt = asOf.addingTimeInterval(-5 * 3600)
        staleObservations.append(observation("hr-anchor", 89.652, staleAt))
        let stale = report(staleObservations)
        let staleHR = stale.metricResult(for: .heartRate)!
        XCTAssertEqual(staleHR.unavailableReason, .staleReading)
        let staleFreshness = DeviationScoreExplanationText.metricFreshnessText(staleHR, policy: stale.policy, asOf: asOf, calendar: calendar)
        XCTAssertTrue(staleFreshness.contains("采样 12月16日 07:00"), staleFreshness)
        XCTAssertTrue(staleFreshness.contains("采样龄 5 小时 · 新鲜门槛：采样龄 ≤4 小时（含边界） ✗ → 读数过期，未参与本次评分（不是缺测）"), staleFreshness)
        XCTAssertTrue(staleFreshness.contains("过期读数不进入候选窗门槛"), staleFreshness)
        let stalePeriod = DeviationScoreExplanationText.periodDetail(staleHR.period(.recent)!, metric: .heartRate, unavailableReason: staleHR.unavailableReason, policy: stale.policy, calendar: calendar)
        XCTAssertTrue(stalePeriod.contains("7 天：未计算（读数过期）"), stalePeriod)
        XCTAssertTrue(stalePeriod.contains("有读数但过期，不等同缺测，不能进入候选窗评分"), stalePeriod)
        XCTAssertFalse(stalePeriod.contains("格数 "), "过期时不进入候选窗门槛，不能伪造门槛失败：\(stalePeriod)")
        XCTAssertTrue(DeviationScoreExplanationText.decisionSummary(stale).contains("读数过期"), staleFreshness)

        // 全部缺失：两项都要明确标成缺测（不是读数过期），三周期都未计算，不给 0 分。
        let missing = report([])
        XCTAssertNil(missing.score)
        XCTAssertEqual(missing.availableMetrics, [])
        XCTAssertEqual(missing.unavailableReason, .missingReading)
        let missingSummary = DeviationScoreExplanationText.decisionSummary(missing)
        XCTAssertTrue(missingSummary.contains("缺测。没有心率或 SDNN 读数；这不是读数过期"), missingSummary)
        XCTAssertFalse(missingSummary.contains("0 分"), missingSummary)
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let missingMetric = missing.metricResult(for: metric)!
            XCTAssertEqual(missingMetric.unavailableReason, .missingReading)
            let missingFreshness = DeviationScoreExplanationText.metricFreshnessText(missingMetric, policy: missing.policy, asOf: asOf, calendar: calendar)
            XCTAssertTrue(missingFreshness.contains("未找到该指标读数 → 缺测（不是读数过期）"), missingFreshness)
            for period in missingMetric.periods {
                let missingPeriod = DeviationScoreExplanationText.periodDetail(period, metric: metric, unavailableReason: missingMetric.unavailableReason, policy: missing.policy, calendar: calendar)
                XCTAssertTrue(missingPeriod.contains("：未计算（缺测）"), missingPeriod)
                XCTAssertTrue(missingPeriod.contains("没有该指标读数；不等同读数过期"), missingPeriod)
                XCTAssertFalse(missingPeriod.contains(" 0 分 ") || missingPeriod.contains("分数 0"), missingPeriod)
            }
            let base = metric == .heartRate ? "40%" : "60%"
            XCTAssertEqual(DeviationScoreExplanationText.metricWeightText(missingMetric, policy: missing.policy), "可用周期 0/3 · 周期权重和 0% · 完整度 0% · 基础权重 \(base) × 衰减 — = 有效权重 — · 归一权重 — · 贡献 — 分")
        }

        let insufficient = report(alternating(daysAgo: [1], cellsPerDay: [8]) + [observation("hr-anchor", 89.652, asOf)])
        XCTAssertEqual(insufficient.unavailableReason, .insufficientBaseline)
        let insufficientFreshness = DeviationScoreExplanationText.metricFreshnessText(insufficient.metricResult(for: .heartRate)!, policy: insufficient.policy, asOf: asOf, calendar: calendar)
        XCTAssertTrue(insufficientFreshness.contains("无法计算（基线不足）"), insufficientFreshness)
        XCTAssertTrue(insufficientFreshness.contains("新鲜门槛：采样龄 ≤4 小时（含边界） ✓"), insufficientFreshness)
    }

    func testSingleAvailableMetricAndFreshDecayAreShownWithoutPretendingOtherMetricExists() {
        let report = report(base(anchorValue: 89.652))
        let hr = report.metricResult(for: .heartRate)!
        XCTAssertEqual(report.availableMetrics, [.heartRate])
        XCTAssertNil(report.metricResult(for: .hrvSDNN)!.latestSampledAt)
        XCTAssertEqual(report.metricResult(for: .hrvSDNN)!.unavailableReason, .missingReading)
        let freshness = DeviationScoreExplanationText.metricFreshnessText(hr, policy: report.policy, asOf: asOf, calendar: calendar)
        XCTAssertTrue(freshness.contains("采样 12月16日 12:00 · 采样龄 0 秒 · 新鲜门槛：采样龄 ≤4 小时（含边界） ✓ · 衰减 1.000（半衰期 2 小时，按采样龄计）"), freshness)
        let weight = DeviationScoreExplanationText.metricWeightText(hr, policy: report.policy)
        XCTAssertEqual(weight, "可用周期 1/3 · 周期权重和 50% · 完整度 50% · 基础权重 40% × 衰减 1.00 = 有效权重 40% · 归一权重 100% · 贡献 80.0 分")
    }

    func testSmoothHRVStaleNoticeShowsOriginalSampleTimeAndActualAge() {
        let report = smoothReport(hrvAt: asOf.addingTimeInterval(-5 * 3600))
        let hrv = report.metricResult(for: .hrvSDNN)!
        XCTAssertEqual(report.score!, 80, accuracy: 1e-7)
        XCTAssertFalse(hrv.isFresh)
        XCTAssertEqual(hrv.ageSeconds!, 5 * 3600, accuracy: 1e-9)
        XCTAssertNotNil(hrv.periodScore)
        let notice = DeviationScoreExplanationText.hrvStaleNotice(report: report, calendar: calendar)
        XCTAssertEqual(notice?.title, "HRV 数据已过期，仍参与计算")
        XCTAssertEqual(notice?.detail, "原 HRV 采样时间：12月16日 07:00 · 采样龄 5 小时 · 按实际采样龄平滑计权")
        let freshness = DeviationScoreExplanationText.metricFreshnessText(hrv, policy: report.policy, asOf: asOf, calendar: calendar)
        XCTAssertTrue(freshness.contains("采样 12月16日 07:00 · 采样龄 5 小时"), freshness)
        XCTAssertTrue(freshness.contains("⚠ → HRV 数据已过期，仍参与计算；按实际采样龄取平滑权重。"), freshness)
        XCTAssertTrue(DeviationScoreExplanationText.metricWeightText(hrv, policy: report.policy).contains("平滑权重 36% = 有效权重 36% · 归一权重 36% · 贡献 29.0 分"))
        XCTAssertTrue(DeviationScoreExplanationText.metricWeightText(report.metricResult(for: .heartRate)!, policy: report.policy).contains("平滑权重 64% = 有效权重 64% · 归一权重 64% · 贡献 51.0 分"))
    }

    func testSmoothHRVExactlyFourHoursIsFreshAndHasNoStaleNotice() {
        let report = smoothReport(hrvAt: asOf.addingTimeInterval(-4 * 3600))
        let hrv = report.metricResult(for: .hrvSDNN)!
        XCTAssertEqual(report.score!, 80, accuracy: 1e-7)
        XCTAssertTrue(hrv.isFresh)
        XCTAssertEqual(hrv.ageSeconds!, 4 * 3600, accuracy: 1e-9)
        XCTAssertEqual(hrv.effectiveWeight!, 0.5, accuracy: 1e-12)
        XCTAssertNil(DeviationScoreExplanationText.hrvStaleNotice(report: report, calendar: calendar))
        let freshness = DeviationScoreExplanationText.metricFreshnessText(hrv, policy: report.policy, asOf: asOf, calendar: calendar)
        XCTAssertTrue(freshness.contains("✓ · 按实际采样龄平滑计权（超过 4 小时仍参与）"), freshness)
        XCTAssertFalse(freshness.contains("已过期"), freshness)
        XCTAssertTrue(DeviationScoreExplanationText.metricWeightText(hrv, policy: report.policy).contains("平滑权重 50% = 有效权重 50% · 归一权重 50% · 贡献 40.0 分"))
    }

    func testFreshHRVArrivalClearsStaleNoticeAndUnusableHRVNeverWarns() {
        let freshAt = asOf.addingTimeInterval(300)
        let staleHistory = sdnnBaseline(anchorAt: asOf.addingTimeInterval(-5 * 3600))
        let freshHistory = sdnnBaseline(anchorAt: freshAt, idPrefix: "sdnn-next")
        let nextAnchor = freshHistory.first { $0.id == "sdnn-next-anchor" }!
        var observations = base(anchorValue: 89.652) + staleHistory + freshHistory.filter { $0.id != nextAnchor.id }
        let stale = report(observations, policy: .smoothHRVWeightV1)
        XCTAssertNotNil(DeviationScoreExplanationText.hrvStaleNotice(report: stale, calendar: calendar))

        observations.append(nextAnchor)
        let refreshed = DeviationScoreEngine.assess(observations: observations, asOf: asOf.addingTimeInterval(360), calendar: calendar, policy: .smoothHRVWeightV1)
        let freshHRV = refreshed.metricResult(for: .hrvSDNN)!
        XCTAssertTrue(freshHRV.isFresh)
        XCTAssertEqual(freshHRV.latestSampledAt, freshAt)
        XCTAssertNotNil(freshHRV.effectiveWeight)
        XCTAssertNil(DeviationScoreExplanationText.hrvStaleNotice(report: refreshed, calendar: calendar))

        // HR 过期也会让 HRV 无法进入综合；这时只说数据不足，不能声称“仍参与计算”。
        let expiredHR = base(anchorValue: 89.652).filter { $0.id != "hr-anchor" }
            + [observation("hr-anchor", 89.652, asOf.addingTimeInterval(-5 * 3600))]
        let unusable = report(expiredHR + sdnnBaseline(anchorAt: asOf.addingTimeInterval(-5 * 3600)), policy: .smoothHRVWeightV1)
        XCTAssertNil(unusable.score)
        XCTAssertNil(unusable.metricResult(for: .hrvSDNN)!.effectiveWeight)
        XCTAssertNil(DeviationScoreExplanationText.hrvStaleNotice(report: unusable, calendar: calendar))
    }
}
