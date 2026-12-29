import XCTest
import HealthSyncCore
@testable import HealthCollector

/// 011r-5：正式切换后的三行展示、单指标最终分与双基线图例。
final class DualBaselineShortTermPresentationTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }()

    private func fixture() -> PhoneStatusScreenData {
        let asOf = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12))!
        return PhoneStatusDataBuilder.fixture(asOf: asOf)
    }

    private func modifiedShortTerm(
        _ result: DeviationScoreMetricResult,
        score: Double?, direction: DeviationScoreDirection, applied: Double, capped: Bool = false
    ) throws -> DeviationScoreMetricResult {
        let encoded = try JSONEncoder().encode(result)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var term = try XCTUnwrap(object["shortTerm"] as? [String: Any])
        term["shortTermScore"] = score
        term["direction"] = direction.rawValue
        term["appliedGain"] = applied
        term["wasCapped"] = capped
        term["unavailableReason"] = NSNull()
        object["shortTerm"] = term
        return try JSONDecoder().decode(DeviationScoreMetricResult.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testCurrentFixtureUsesDualBaselineAndShowsThreeRowsWithActualBonus() throws {
        let report = try XCTUnwrap(fixture().assessment.scoreReport)
        XCTAssertEqual(report.policy.policyVersion, "011r5-dual-baseline-short-term-v1")
        XCTAssertEqual(report.policy.effectiveScoringLookbacks, [.recent, .primary])
        XCTAssertEqual(report.policy.recentWeight, 0.60, accuracy: 0.000001)
        XCTAssertEqual(report.policy.primaryWeight, 0.40, accuracy: 0.000001)
        XCTAssertEqual(report.score ?? 0, 97.74461826947899, accuracy: 0.000001)
        XCTAssertEqual(report.band, .obvious)
        let hr = try XCTUnwrap(report.metricResult(for: .heartRate))
        let sdnn = try XCTUnwrap(report.metricResult(for: .hrvSDNN))
        for result in [hr, sdnn] {
            XCTAssertEqual(result.periods.map(\.lookback), [.recent, .primary], "正式展示只为每条指标保留7/30两行基础偏离")
            XCTAssertNil(result.period(.longTerm))
            XCTAssertEqual(result.normalizedWeight, result.effectiveWeight)
        }
        XCTAssertEqual(try XCTUnwrap(hr.finalScore), try XCTUnwrap(hr.periodScore), accuracy: 0.000001, "心率短期样本不足未参与：基础分不加减")
        XCTAssertEqual(try XCTUnwrap(sdnn.periodScore), 93.31243633382394, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(sdnn.finalScore), 100, accuracy: 0.000001, "最终分封顶100")
        XCTAssertEqual(try XCTUnwrap(sdnn.shortTerm?.appliedGain), 100 - 93.31243633382394, accuracy: 0.000001, "实际加分只能加到封顶差值")
        XCTAssertEqual(sdnn.band, .obvious, "档位按加入短期加分后的最终分判断")

        let hrShort = try XCTUnwrap(hr.shortTerm)
        XCTAssertEqual(hrShort.unavailableReason, .insufficientReference)
        XCTAssertEqual(hrShort.referenceValue ?? 0, 80, accuracy: 0.000001)
        XCTAssertEqual(hrShort.referenceCount, 2)
        XCTAssertEqual(hrShort.requiredReferenceCount, 3)
        XCTAssertNil(hrShort.shortTermScore)
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermResultText(metricResult: hr), "未参与（短期参照样本不足）")
        XCTAssertFalse(PhoneStatusScorePresentation.shortTermResultText(metricResult: hr).contains("0.0 分"))
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermBarAccessibilityText(metricResult: hr), "短期变化方向评分条：未参与，未填充；不补零。")
        XCTAssertNil(PhoneStatusScorePresentation.barFraction(score: hrShort.shortTermScore, direction: hrShort.direction))

        let sdnnShort = try XCTUnwrap(sdnn.shortTerm)
        XCTAssertTrue(sdnnShort.isAvailable)
        XCTAssertEqual(sdnnShort.baselineLookback, .primary)
        XCTAssertEqual(sdnnShort.referenceCount, 6)
        XCTAssertEqual(sdnnShort.requiredReferenceCount, 1)
        XCTAssertEqual(try XCTUnwrap(sdnnShort.shortTermScore), 93.6928856637952, accuracy: 0.000001)
        XCTAssertTrue(sdnnShort.wasCapped)
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermResultText(metricResult: sdnn), "偏高 · 短期分 93.7 分 · 实际加分 +6.7 分 · 已封顶")
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermBarAccessibilityText(metricResult: sdnn), "短期变化方向评分条：偏高，+93.7 分，从零点向右，条长占半轴 93.7%；共用刻度 −100 到 +100，零点居中。")
        XCTAssertEqual(try XCTUnwrap(PhoneStatusScorePresentation.barFraction(score: sdnnShort.shortTermScore, direction: sdnnShort.direction)), 0.936928856637952, accuracy: 0.000001)
        XCTAssertTrue(PhoneStatusScorePresentation.shortTermRowAccessibilityText(metric: .hrvSDNN, metricResult: sdnn).contains("短期变化：偏高 · 短期分 93.7 分 · 实际加分 +6.7 分 · 已封顶"))

        XCTAssertEqual(DeviationScoreExplanationText.metricWeightText(hr, policy: report.policy),
                       "可用周期 2/2 · 周期权重和 100% · 完整度 100% · 平滑权重 30% = 有效权重 30% · 归一权重 30% · 贡献 27.7 分")
        XCTAssertEqual(DeviationScoreExplanationText.metricWeightText(sdnn, policy: report.policy),
                       "可用周期 2/2 · 周期权重和 100% · 完整度 100% · 平滑权重 70% = 有效权重 70% · 归一权重 70% · 贡献 70.0 分")
        let detail = try XCTUnwrap(DeviationScoreExplanationText.shortTermDetail(sdnn, policy: report.policy, calendar: calendar))
        for fragment in ["前 240 分钟", "独立样本 6/≥1", "参照 42.5 毫秒", "跨午夜连续、不含当前样本", "同组 30 天基线 M 47.5 MAD 3.5", "Δ +25 毫秒", "D 20", "方向 偏高", "原始加分 9.4 分", "实际加分 +6.7 分（已封顶）", "不在综合层重复加"] {
            XCTAssertTrue(detail.contains(fragment), "短期说明缺少 \(fragment)：\(detail)")
        }
        let missingDetail = try XCTUnwrap(DeviationScoreExplanationText.shortTermDetail(hr, policy: report.policy, calendar: calendar))
        XCTAssertTrue(missingDetail.contains("有效 5 分钟格 2/≥3"))
        XCTAssertTrue(missingDetail.contains("未参与（短期参照样本不足） · 不填零、不放宽窗口"))
    }

    func testShortTermRecoveryAndZeroAreValidButUnavailableNeverBecomesZero() throws {
        let report = try XCTUnwrap(fixture().assessment.scoreReport)
        let sdnn = try XCTUnwrap(report.metricResult(for: .hrvSDNN))
        let recovered = try modifiedShortTerm(sdnn, score: 0, direction: .centered, applied: 0)
        XCTAssertTrue(try XCTUnwrap(recovered.shortTerm).isAvailable)
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermResultText(metricResult: recovered), "居中 · 短期分 0.0 分 · 实际加分 +0.0 分")
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermBarAccessibilityText(metricResult: recovered), "短期变化方向评分条：0.0 分，居中，无填充；共用刻度 −100 到 +100，零点居中。")
        let lower = try modifiedShortTerm(sdnn, score: 75, direction: .lower, applied: 0)
        let lowerText = PhoneStatusScorePresentation.shortTermResultText(metricResult: lower)
        XCTAssertTrue(lowerText.contains("偏低 · 短期分 75.0 分 · 实际加分 +0.0 分"), lowerText)
        let lowerBar = PhoneStatusScorePresentation.shortTermBarAccessibilityText(metricResult: lower)
        XCTAssertTrue(lowerBar.contains("偏低，−75.0 分，从零点向左，条长占半轴 75.0%"), lowerBar)
        let missing = try XCTUnwrap(report.metricResult(for: .heartRate))
        XCTAssertEqual(missing.finalScore, missing.periodScore, "未参与的短期变化不能改成0或改变基础分")
        XCTAssertEqual(PhoneStatusScorePresentation.shortTermResultText(metricResult: missing), "未参与（短期参照样本不足）")
    }

    func testDualBaselineLegendShowsOnlyRecentAndThirtyDayWhileLegacyStaysThree() throws {
        let report = try XCTUnwrap(fixture().assessment.scoreReport)
        let selected = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 10, minute: 15))!
        let current = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .heartRate, points: [], selectedAt: selected, calendar: calendar,
            scoringLookbacks: report.policy.effectiveScoringLookbacks
        )
        XCTAssertEqual(current.lines.map(\.title), ["7 天基线", "30 天基线"])
        XCTAssertEqual(current.lines.map(\.lookback), [.recent, .primary])
        XCTAssertFalse(current.accessibilityText.contains("90 天基线"))
        XCTAssertFalse(current.accessibilityText.contains("点线"))
        let noSelection = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .hrvSDNN, points: [], selectedAt: nil, calendar: calendar,
            scoringLookbacks: report.policy.effectiveScoringLookbacks
        )
        XCTAssertEqual(noSelection.message, "选择时间后显示该时刻的动态双基线。")
        let rmssd = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .hrvRMSSD, points: [], selectedAt: selected, calendar: calendar,
            scoringLookbacks: report.policy.effectiveScoringLookbacks
        )
        XCTAssertEqual(rmssd.message, "RMSSD 未建立双基线；保留原数据曲线，不套用 SDNN。")
        let legacy = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: .heartRate, points: [], selectedAt: selected, calendar: calendar
        )
        XCTAssertEqual(legacy.lines.map(\.title), ["7 天基线", "30 天基线", "90 天基线"], "旧快照/旧政策仍按原三周期显示")
    }
}
