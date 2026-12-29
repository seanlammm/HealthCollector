import XCTest
@testable import HealthSyncCore
import Foundation

/// 011r-1：DeviationDetector 的旧字段映射测试。数值评分规则本身由 DeviationScoreEngineTests 覆盖。
final class DeviationEngineTests: XCTestCase {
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

    private func observe(
        _ id: String, metric: BaselineMetric = .heartRate, value: Double, at when: Date
    ) -> BaselineObservation {
        BaselineObservation(id: id, metric: metric, value: value, sampledAt: when)
    }

    private func alternating(metric: BaselineMetric = .heartRate, daysAgo: [Int], startMinute: Int) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for days in daysAgo {
            for cell in 0..<8 {
                result.append(observe(
                    "hist-\(metric.rawValue)-\(days)-\(cell)", metric: metric,
                    value: cell.isMultiple(of: 2) ? 50 : 70,
                    at: moment(daysAgo: days, minuteOfDay: startMinute + cell * 5)
                ))
            }
        }
        return result
    }

    /// 5 天 × 8 格 = 40 格；M=60，MAD=10，1.4826×MAD=14.826。
    private func heartRateBase(anchorValue: Double) -> [BaselineObservation] {
        alternating(daysAgo: [5, 4, 3, 2, 1], startMinute: 660)
            + [observe("hr-anchor", value: anchorValue, at: asOf)]
    }

    /// 4 天 × 2 格 = 8 格；M=60，MAD=10，1.4826×MAD=14.826。
    private func sdnnBase(anchorValue: Double) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for days in [4, 3, 2, 1] {
            result.append(observe("hist-sdnn-\(days)-0", metric: .hrvSDNN, value: 50, at: moment(daysAgo: days, minuteOfDay: 660)))
            result.append(observe("hist-sdnn-\(days)-1", metric: .hrvSDNN, value: 70, at: moment(daysAgo: days, minuteOfDay: 665)))
        }
        result.append(observe("sdnn-anchor", metric: .hrvSDNN, value: anchorValue, at: asOf))
        return result
    }

    private func assess(_ observations: [BaselineObservation], at when: Date? = nil) -> DeviationAssessment {
        // 此处断言 011r-1 旧字段映射，固定用 candidateV1；现行 011r-4 由独立测试覆盖。
        DeviationDetector.assess(observations: observations, asOf: when ?? asOf, calendar: calendar, scorePolicy: .candidateV1)
    }

    // MARK: - 规则与映射

    func testAcuteJudgmentMetricsExcludeRMSSD() {
        XCTAssertEqual(DeviationDetector.acuteJudgmentMetrics, [.heartRate, .hrvSDNN])
        // 仅有 RMSSD 的新鲜样本不能进入 011r-1 判定。
        let rmssd = observe("rmssd-anchor", metric: .hrvRMSSD, value: 99, at: asOf)
        let result = assess([rmssd])
        XCTAssertEqual(result.status, .abstained)
        XCTAssertEqual(result.abstentionReason, .missingReading)
        XCTAssertTrue(result.supportingMetrics.isEmpty)
    }

    func testObviousBandMapsToTriggerEligibleAssessment() {
        let result = assess(heartRateBase(anchorValue: 60 + 2 * 14.826))
        XCTAssertEqual(result.status, .obviousDeviation)
        XCTAssertTrue(result.isTriggerEligible)
        XCTAssertEqual(result.band?.direction, .higher)
        XCTAssertEqual(result.confirmationBasis, .heartRateOnly)
        XCTAssertEqual(result.supportingMetrics, [.heartRate])
        XCTAssertEqual(result.latestEvidenceSampledAt, asOf)
        XCTAssertEqual(result.heartRateMetricResult?.latestSampleID, "hr-anchor")
        XCTAssertEqual(result.jointDecision?.participatingMetrics, [.heartRate])
        XCTAssertEqual(result.jointDecision?.decisionSampleIDs, ["hr-anchor"])
        XCTAssertEqual(result.acuteFreshnessSeconds, 14_400)
        XCTAssertEqual(result.policyVersion, "011r1-composite-score-v1")
        XCTAssertNotNil(result.scoreReport)
        XCTAssertEqual(result.scoreReport?.score ?? -1, 80, accuracy: 1e-9)
        XCTAssertTrue(result.directionalDisplayName.contains("偏高"))
    }

    func testMildBandIsDisplayOnlyAndSimilarIsNotTriggerEligible() {
        let mild = assess(heartRateBase(anchorValue: 60 + 1.5 * 14.826))
        XCTAssertEqual(mild.status, .mildDeviation)
        XCTAssertFalse(mild.isTriggerEligible)
        XCTAssertEqual(mild.band?.direction, .higher)
        XCTAssertTrue(mild.directionalDisplayName.contains("轻微偏离"))

        let similar = assess(heartRateBase(anchorValue: 60))
        XCTAssertEqual(similar.status, .similar)
        XCTAssertFalse(similar.isTriggerEligible)
        XCTAssertEqual(similar.band, .similar)
        XCTAssertEqual(similar.directionalDisplayName, "与平时相近")
        XCTAssertEqual(similar.scoreReport?.score ?? -1, 0, accuracy: 1e-9)
    }

    func testAbstentionReasonsDistinguishMissingStaleAndInsufficientBaseline() {
        let missing = assess([])
        XCTAssertEqual(missing.status, .abstained)
        XCTAssertEqual(missing.abstentionReason, .missingReading)
        XCTAssertTrue(missing.abstentionReason?.displayName.contains("缺测") ?? false)
        XCTAssertNil(missing.jointDecision)

        // 4 小时整仍有效；多 1 秒即过期。锚点固定在 08:00，历史也落在同一钟点附近。
        var observations = alternating(daysAgo: [5, 4, 3, 2, 1], startMinute: 480)
        let boundary = asOf.addingTimeInterval(-14_400)
        observations.append(observe("hr-anchor", value: 80, at: boundary))
        XCTAssertNotEqual(assess(observations).status, .abstained)
        observations[observations.count - 1] = observe("hr-anchor", value: 80, at: boundary.addingTimeInterval(-1))
        let stale = assess(observations)
        XCTAssertEqual(stale.status, .abstained)
        XCTAssertEqual(stale.abstentionReason, .staleReading)
        XCTAssertTrue(stale.abstentionReason?.displayName.contains("过期") ?? false)

        let insufficient = assess([observe("hr-anchor", value: 80, at: asOf)])
        XCTAssertEqual(insufficient.status, .abstained)
        XCTAssertEqual(insufficient.abstentionReason, .insufficientScoreBaseline)
        XCTAssertTrue(insufficient.abstentionReason?.displayName.contains("基线不足") ?? false)
    }

    func testJointDecisionUsesBothAvailableMetricsAndKeepsMixedDirectionVisible() {
        var observations = heartRateBase(anchorValue: 60 + 2 * 14.826)
        observations += sdnnBase(anchorValue: 60 - 2 * 14.826)
        let result = assess(observations)
        XCTAssertEqual(result.status, .obviousDeviation)
        XCTAssertEqual(Set(result.supportingMetrics), [.hrvSDNN, .heartRate])
        XCTAssertEqual(result.jointDecision?.participatingMetrics.count, 2)
        XCTAssertEqual(Set(result.jointDecision?.decisionSampleIDs ?? []), ["hr-anchor", "sdnn-anchor"])
        XCTAssertEqual(result.jointDecision?.conflictingMetrics.count, 2)
        XCTAssertEqual(result.scoreReport?.direction, .mixed)
        XCTAssertTrue(result.directionalDisplayName.contains("方向不一致"))
        XCTAssertEqual(result.confirmationBasis, .joint)
        // 方向不抵消：两者都达明显档，最终仍是明显偏离。
        XCTAssertEqual(result.scoreReport?.band, .obvious)
    }

    func testLookbackViewsAreDerivedFromScorePeriods() {
        var observations = heartRateBase(anchorValue: 60 + 2 * 14.826)
        observations += sdnnBase(anchorValue: 60 + 2 * 14.826)
        let result = assess(observations)
        let report = try! XCTUnwrap(result.scoreReport)
        let hr = result.heartRateMetricResult
        XCTAssertEqual(hr?.lookbackViews.count, 3)
        for view in hr?.lookbackViews ?? [] {
            let period = report.metricResult(for: .heartRate)?.period(view.lookback)
            XCTAssertEqual(view.baselineVersionID, period?.selectedWindow?.resultID)
            XCTAssertEqual(view.isAvailable, period?.isAvailable ?? false)
        }
        XCTAssertEqual(hr?.lookbackViews.first { $0.lookback == .recent }?.band?.direction, .higher)
        XCTAssertEqual(result.heartRateMetricResult?.freshSampleCount, 1)
        XCTAssertEqual(result.heartRateMetricResult?.latestSampleID, "hr-anchor")
    }

    func testResultVersionIsDeterministicAndChangesWithInput() {
        let a = assess(heartRateBase(anchorValue: 80))
        let b = assess(heartRateBase(anchorValue: 80))
        let c = assess(heartRateBase(anchorValue: 81))
        XCTAssertEqual(a.resultVersion, b.resultVersion)
        XCTAssertNotEqual(a.resultVersion, c.resultVersion)
        XCTAssertTrue(a.resultVersion.hasPrefix("deviation-result-v1-"))
        XCTAssertNotEqual(a.scoreReport?.resultVersion, c.scoreReport?.resultVersion)
    }

    func testConfirmedExerciseExclusionsRemoveHistoryForAllPeriodsWithoutErasingAnchor() {
        var observations = heartRateBase(anchorValue: 60 + 2 * 14.826)
        observations += sdnnBase(anchorValue: 60 + 2 * 14.826)
        let before = assess(observations)
        let exclusion = BaselineExcludedInterval(
            id: "ex-1", kind: .confirmedExercise,
            start: moment(daysAgo: 5, minuteOfDay: 600), end: moment(daysAgo: 1, minuteOfDay: 800),
            confirmedAt: asOf.addingTimeInterval(-3600)
        )
        let after = DeviationDetector.assess(
            observations: observations, asOf: asOf, calendar: calendar, confirmedExclusions: [exclusion]
        )
        XCTAssertEqual(before.status, .obviousDeviation)
        // 历史全被排除后，只有最新样本无法构成基线：但最新读数本身仍在。
        XCTAssertEqual(after.heartRateMetricResult?.latestSampleID, "hr-anchor")
        XCTAssertEqual(after.status, .abstained)
        XCTAssertEqual(after.abstentionReason, .insufficientScoreBaseline)
        XCTAssertNotNil(after.scoreReport?.excludedObservationCount ?? 0 > 0 ? 1 : nil)
    }
}