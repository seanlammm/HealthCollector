import XCTest
@testable import HealthSyncCore
import Foundation

/// 011r-5：正式采用双基线（7 天 60% + 30 天 40%）与两项各自独立的短期变化加分。
final class DualBaselineShortTermTests: XCTestCase {
    private var calendar: Calendar = {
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

    private func observe(_ id: String, metric: BaselineMetric = .heartRate, value: Double, at when: Date) -> BaselineObservation {
        BaselineObservation(id: id, metric: metric, value: value, sampledAt: when, arrivalAt: nil)
    }

    private func alternating(metric: BaselineMetric, daysAgo: [Int], cellsPerDay: Int, startMinute: Int, idPrefix: String) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for days in daysAgo {
            for cell in 0..<cellsPerDay {
                result.append(observe("\(idPrefix)-\(days)-\(cell)", metric: metric,
                    value: cell.isMultiple(of: 2) ? 50 : 70,
                    at: moment(daysAgo: days, minuteOfDay: startMinute + cell * 5)))
            }
        }
        return result
    }

    /// 完整 30 天：心率每天 8 个有效 5 分钟格，SDNN 每天 2 条；两种基线窗都有 M=60、MAD=10。
    private func fullHistory() -> [BaselineObservation] {
        alternating(metric: .heartRate, daysAgo: Array(1...30), cellsPerDay: 8, startMinute: 660, idPrefix: "r5-hr")
            + alternating(metric: .hrvSDNN, daysAgo: Array(1...30), cellsPerDay: 2, startMinute: 720, idPrefix: "r5-sdnn")
    }

    /// 只有 7 天基线可能达标的历史：心率 5 天×8 格，SDNN 4 天×2 格，均 M=60、MAD=10。
    private func recentOnlyHistory() -> [BaselineObservation] {
        alternating(metric: .heartRate, daysAgo: Array(1...5), cellsPerDay: 8, startMinute: 660, idPrefix: "r5-short-hr")
            + alternating(metric: .hrvSDNN, daysAgo: Array(1...4), cellsPerDay: 2, startMinute: 720, idPrefix: "r5-short-sdnn")
    }

    private func anchors(_ observations: [BaselineObservation], heartRate: Double = 80, sdnn: Double = 80) -> [BaselineObservation] {
        observations
            + [observe("hr-anchor", value: heartRate, at: asOf), observe("sdnn-anchor", metric: .hrvSDNN, value: sdnn, at: asOf)]
    }

    /// 3 个不同心率 5 分钟格；都在 [anchor−30m, anchor) 内。
    private func heartRateReference(_ values: [Double] = [60, 60, 60]) -> [BaselineObservation] {
        zip([695, 700, 705], values).map { minute, value in
            observe("hr-short-\(minute)", value: value, at: moment(daysAgo: 0, minuteOfDay: minute))
        }
    }

    private func sdnnReference(_ value: Double = 50) -> [BaselineObservation] {
        [observe("sdnn-short", metric: .hrvSDNN, value: value, at: moment(daysAgo: 0, minuteOfDay: 660))]
    }

    private func assess(_ observations: [BaselineObservation], at when: Date? = nil) -> DeviationScoreAssessment {
        DeviationScoreEngine.assess(observations: observations, asOf: when ?? asOf, calendar: calendar, policy: .current)
    }

    func testCurrentPolicyPublishesDualBaselineAndShortTermRules() {
        let policy = DeviationScorePolicy.current
        XCTAssertEqual(policy.policyVersion, "011r5-dual-baseline-short-term-v1")
        XCTAssertEqual(policy.policyVersion, DeviationScorePolicy.dualBaselineShortTermPolicyVersion)
        XCTAssertEqual(policy.recentWeight, 0.60, accuracy: 1e-12)
        XCTAssertEqual(policy.primaryWeight, 0.40, accuracy: 1e-12)
        XCTAssertEqual(policy.longTermWeight, 0, accuracy: 1e-12)
        XCTAssertEqual(policy.lookbackWeight(.recent), 0.60, accuracy: 1e-12)
        XCTAssertEqual(policy.lookbackWeight(.primary), 0.40, accuracy: 1e-12)
        XCTAssertEqual(policy.lookbackWeight(.longTerm), 0, accuracy: 1e-12)
        XCTAssertEqual(policy.effectiveScoringLookbacks, [.recent, .primary])
        XCTAssertTrue(policy.usesShortTermChangeScoring)
        XCTAssertTrue(policy.usesSmoothHRVWeight)
        let rule = policy.shortTermRule!
        XCTAssertEqual(rule.heartRateWindowMinutes, 30)
        XCTAssertEqual(rule.minimumHeartRateCells, 3)
        XCTAssertEqual(rule.hrvWindowMinutes, 240)
        XCTAssertEqual(rule.minimumHRVSamples, 1)
        XCTAssertEqual(rule.maximumBonusPoints, 10)
        XCTAssertEqual(policy.hrvWeightCurve, DeviationScorePolicy.smoothHRVWeightV1.hrvWeightCurve)

        // 旧规则身份仍可按原样解码/回放，不被当前规则偷换。
        XCTAssertEqual(DeviationScorePolicy.smoothHRVWeightV1.policyVersion, "011r4-smooth-hrv-weight-v1")
        XCTAssertNil(DeviationScorePolicy.smoothHRVWeightV1.shortTermRule)
        XCTAssertFalse(DeviationScorePolicy.smoothHRVWeightV1.usesShortTermChangeScoring)
        XCTAssertEqual(DeviationScorePolicy.smoothHRVWeightV1.effectiveScoringLookbacks, [.recent, .primary, .longTerm])
        XCTAssertEqual(DeviationScorePolicy.candidateV1.policyVersion, "011r1-composite-score-v1")
        XCTAssertEqual(DeviationScorePolicy.sixWindowBaselinePolicyVersion, "011r1-six-window-baseline-v1")
    }

    func testScoringUsesSevenDaySixtyAndThirtyDayFortyWithoutNinetyDayPeriod() {
        let observations = anchors(fullHistory())
        let report = assess(observations)
        XCTAssertEqual(report.policyVersion, "011r5-dual-baseline-short-term-v1")
        let heart = report.metricResult(for: .heartRate)!
        XCTAssertEqual(heart.periods.map(\.lookback), [.recent, .primary])
        XCTAssertNil(heart.period(.longTerm))
        XCTAssertEqual(heart.period(.recent)!.weight, 0.60, accuracy: 1e-12)
        XCTAssertEqual(heart.period(.primary)!.weight, 0.40, accuracy: 1e-12)
        let recent = heart.period(.recent)!.score!
        let primary = heart.period(.primary)!.score!
        XCTAssertGreaterThan(primary, 0)
        XCTAssertEqual(heart.periodScore!, recent * 0.60 + primary * 0.40, accuracy: 1e-8)
        XCTAssertEqual(heart.availablePeriodWeightSum, 1, accuracy: 1e-12)
        XCTAssertEqual(heart.completeness, 1, accuracy: 1e-12)
        XCTAssertEqual(heart.period(.recent)!.normalizedWeight!, 0.60, accuracy: 1e-12)
        XCTAssertEqual(heart.period(.primary)!.normalizedWeight!, 0.40, accuracy: 1e-12)
        XCTAssertEqual(heart.finalScore!, heart.periodScore!, accuracy: 1e-12, "短期参照不足时基础分保持不变")
        XCTAssertEqual(heart.shortTerm?.unavailableReason, .insufficientReference)
        XCTAssertNil(heart.shortTerm?.shortTermScore, "未参与不是 0 分")

        // 90 天前的极值仍保留在原始观测中，但不会创建第 3 条计分周期，也不得改变当前分数。
        let extra = alternating(metric: .heartRate, daysAgo: [60, 70, 80], cellsPerDay: 8, startMinute: 660, idPrefix: "old-hr")
            + alternating(metric: .hrvSDNN, daysAgo: [60, 70, 80], cellsPerDay: 2, startMinute: 720, idPrefix: "old-sdnn")
        let withOld = assess(observations + extra)
        XCTAssertNil(withOld.metricResult(for: .heartRate)!.period(.longTerm))
        XCTAssertEqual(withOld.metricResult(for: .heartRate)!.periods.map(\.lookback), [.recent, .primary])
        XCTAssertEqual(withOld.score!, report.score!, accuracy: 1e-12)
        XCTAssertEqual(withOld.metricResult(for: .heartRate)!.periodScore!, heart.periodScore!, accuracy: 1e-12)
    }

    func testShortTermHeartRateBonusAndPrimaryBaselinePairUseActualEvidence() {
        let observations = anchors(fullHistory()) + heartRateReference([60, 60, 60])
        let report = assess(observations)
        let heart = report.metricResult(for: .heartRate)!
        let evaluation = heart.shortTerm!
        XCTAssertEqual(evaluation.anchorSampleID, "hr-anchor")
        XCTAssertEqual(evaluation.anchorSampledAt, asOf)
        XCTAssertEqual(evaluation.referenceWindowMinutes, 30)
        XCTAssertEqual(evaluation.referenceValue!, 60, accuracy: 1e-12)
        XCTAssertEqual(evaluation.referenceCount, 3)
        XCTAssertEqual(evaluation.requiredReferenceCount, 3)
        XCTAssertTrue(evaluation.thresholdMet)
        XCTAssertEqual(evaluation.baselineLookback, .primary, "30 天主基线的整组 B/MAD 优先")
        XCTAssertEqual(evaluation.baselineMedian!, 60, accuracy: 1e-12)
        XCTAssertEqual(evaluation.baselineMAD!, 10, accuracy: 1e-12)
        XCTAssertEqual(evaluation.delta!, 20, accuracy: 1e-12)
        XCTAssertEqual(evaluation.direction, .higher)
        XCTAssertEqual(evaluation.directionalDistance!, 20, accuracy: 1e-12)
        let expectedZ = 20 / (1.4826 * 10)
        XCTAssertEqual(evaluation.zScore!, expectedZ, accuracy: 1e-12)
        let expectedShort = 100 * expectedZ * expectedZ / (1 + expectedZ * expectedZ)
        XCTAssertEqual(evaluation.shortTermScore!, expectedShort, accuracy: 1e-10)
        let expectedRaw = 10 * expectedShort / 100
        XCTAssertEqual(evaluation.rawGain!, expectedRaw, accuracy: 1e-10)
        XCTAssertEqual(evaluation.appliedGain!, expectedRaw, accuracy: 1e-10)
        XCTAssertFalse(evaluation.wasCapped)
        XCTAssertTrue(evaluation.isAvailable)
        XCTAssertNil(evaluation.unavailableReason)
        XCTAssertEqual(heart.periodScore!, heart.period(.recent)!.score! * 0.60 + heart.period(.primary)!.score! * 0.40, accuracy: 1e-8)
        XCTAssertEqual(heart.finalScore!, heart.periodScore! + expectedRaw, accuracy: 1e-8)
        XCTAssertEqual(heart.contribution!, heart.normalizedWeight! * heart.finalScore!, accuracy: 1e-8)
        XCTAssertEqual(report.score!, 0.30 * heart.finalScore! + 0.70 * report.metricResult(for: .hrvSDNN)!.finalScore!, accuracy: 1e-8)
        XCTAssertEqual(report.band, DeviationScoreBand.band(forScore: report.score!))
    }

    func testShortTermUsesMinimumOfShortChangeAndBaselineExcess() {
        let report = assess(anchors(fullHistory(), heartRate: 70) + heartRateReference([50, 50, 50]))
        let evaluation = report.metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(evaluation.delta!, 20, accuracy: 1e-12, "70 − 50：近期上升 20")
        XCTAssertEqual(evaluation.baselineMedian!, 60, accuracy: 1e-12)
        XCTAssertEqual(evaluation.directionalDistance!, 10, accuracy: 1e-12, "只能计相对基线超出 10，不是两倍或只取短期变化")
        let expectedZ = 10 / (1.4826 * 10)
        XCTAssertEqual(evaluation.zScore!, expectedZ, accuracy: 1e-12)
        let expectedShort = 100 * expectedZ * expectedZ / (1 + expectedZ * expectedZ)
        XCTAssertEqual(evaluation.shortTermScore!, expectedShort, accuracy: 1e-10)
        XCTAssertEqual(evaluation.rawGain!, expectedShort / 10, accuracy: 1e-10)
    }

    func testRecoveryDirectionHasZeroBonusAndNeverNegative() {
        let report = assess(anchors(fullHistory(), heartRate: 70) + heartRateReference([90, 90, 90]))
        let heart = report.metricResult(for: .heartRate)!
        let evaluation = heart.shortTerm!
        XCTAssertEqual(evaluation.delta!, -20, accuracy: 1e-12)
        XCTAssertEqual(evaluation.direction, .lower)
        XCTAssertTrue(evaluation.thresholdMet)
        XCTAssertEqual(evaluation.directionalDistance!, 0, accuracy: 1e-12, "与基线偏离方向相反是恢复，不跨方向借距离")
        XCTAssertEqual(evaluation.shortTermScore!, 0, accuracy: 1e-12)
        XCTAssertEqual(evaluation.rawGain!, 0, accuracy: 1e-12)
        XCTAssertEqual(evaluation.appliedGain!, 0, accuracy: 1e-12)
        XCTAssertFalse(evaluation.wasCapped)
        XCTAssertTrue(evaluation.isAvailable, "有效 0 分不是未参与")
        XCTAssertEqual(heart.finalScore!, heart.periodScore!, accuracy: 1e-12)
        XCTAssertGreaterThanOrEqual(heart.finalScore!, 0)
    }

    func testShortTermBonusCapIsAppliedAfterBaseAndExposesActualGain() {
        let report = assess(anchors(fullHistory(), heartRate: 150) + heartRateReference([60, 60, 60]))
        let heart = report.metricResult(for: .heartRate)!
        let evaluation = heart.shortTerm!
        XCTAssertGreaterThan(heart.periodScore!, 90)
        XCTAssertGreaterThan(evaluation.rawGain!, 0)
        XCTAssertEqual(heart.finalScore!, 100, accuracy: 1e-12)
        XCTAssertTrue(evaluation.wasCapped)
        XCTAssertEqual(evaluation.appliedGain!, 100 - heart.periodScore!, accuracy: 1e-8)
        XCTAssertLessThan(evaluation.appliedGain!, evaluation.rawGain!, "实际加分只取封顶后的差额")
        XCTAssertGreaterThan(evaluation.appliedGain!, 0)
        XCTAssertEqual(heart.contribution!, heart.normalizedWeight! * 100, accuracy: 1e-8)
    }

    func testShortTermReferenceRequiresThreeHeartRateCellsAndOneSdnnSample() {
        let base = anchors(recentOnlyHistory(), heartRate: 80, sdnn: 80)
        let initial = assess(base).metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(initial.referenceWindowMinutes, 30)
        XCTAssertEqual(initial.referenceCount, 0)
        XCTAssertEqual(initial.requiredReferenceCount, 3)
        XCTAssertFalse(initial.thresholdMet)
        XCTAssertEqual(initial.unavailableReason, .insufficientReference)
        XCTAssertNil(initial.shortTermScore)

        // 11:05/11:10/11:15 在其它窗口但不是短时参照：只接受 [11:30, 12:00)。
        var outside = base
        for minute in [665, 670, 675] {
            outside.append(observe("outside-\(minute)", value: 60, at: moment(daysAgo: 0, minuteOfDay: minute)))
        }
        XCTAssertEqual(assess(outside).metricResult(for: .heartRate)!.shortTerm!.referenceCount, 0)

        var twoCells = base
        for minute in [696, 702] {
            twoCells.append(observe("two-\(minute)", value: 60, at: moment(daysAgo: 0, minuteOfDay: minute)))
        }
        let two = assess(twoCells).metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(two.referenceCount, 2, "同一 5 分钟格多条只投一票")
        XCTAssertFalse(two.thresholdMet)
        XCTAssertEqual(two.unavailableReason, .insufficientReference)

        var threeCells = twoCells
        threeCells.append(observe("three-712", value: 60, at: moment(daysAgo: 0, minuteOfDay: 712)))
        let three = assess(threeCells).metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(three.referenceCount, 3)
        XCTAssertTrue(three.thresholdMet)
        XCTAssertNotNil(three.shortTermScore)

        let sdnnBefore = assess(base).metricResult(for: .hrvSDNN)!.shortTerm!
        XCTAssertEqual(sdnnBefore.referenceWindowMinutes, 240)
        XCTAssertEqual(sdnnBefore.requiredReferenceCount, 1)
        XCTAssertEqual(sdnnBefore.referenceCount, 0)
        XCTAssertFalse(sdnnBefore.thresholdMet)
        var oneSdnn = base
        oneSdnn.append(contentsOf: sdnnReference(55))
        let sdnn = assess(oneSdnn).metricResult(for: .hrvSDNN)!.shortTerm!
        XCTAssertEqual(sdnn.referenceCount, 1)
        XCTAssertEqual(sdnn.referenceValue!, 55, accuracy: 1e-12)
        XCTAssertTrue(sdnn.thresholdMet)
        XCTAssertNotNil(sdnn.shortTermScore)
    }

    func testShortTermReferenceExcludesConfirmedSleepEvenFromSevenDayWindow() {
        let base = anchors(fullHistory())
        let excluded = base + heartRateReference([60, 60, 60])
        let interval = BaselineExcludedInterval(
            id: "sleep-short", kind: .confirmedSleep,
            start: moment(daysAgo: 0, minuteOfDay: 690), end: moment(daysAgo: 0, minuteOfDay: 715),
            confirmedAt: asOf
        )
        let wake = DeviationScoreEngine.assess(observations: excluded, asOf: asOf, calendar: calendar, confirmedExclusions: [interval], policy: .current)
        let evaluation = wake.metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(evaluation.referenceCount, 0, "确认睡眠不提供短期变化参照")
        XCTAssertEqual(evaluation.unavailableReason, .insufficientReference)
        XCTAssertNil(evaluation.shortTermScore)
    }

    func testShortTermReferenceIncludesWindowStartExcludesAnchorAndCrossesMidnight() {
        // 011r-5 的参照窗是 [anchor−window, anchor)：恰好位于下界仍属于窗口，
        // anchor 同一时刻以及窗口外 1 秒的样本都不属于参照。
        var edge = anchors(fullHistory()) + [
            observe("hr-edge-start", value: 60, at: moment(daysAgo: 0, minuteOfDay: 690)),
            observe("hr-edge-middle", value: 60, at: moment(daysAgo: 0, minuteOfDay: 695)),
            observe("hr-edge-end", value: 60, at: moment(daysAgo: 0, minuteOfDay: 700)),
            observe("hr-edge-too-early", value: 60, at: moment(daysAgo: 0, minuteOfDay: 689).addingTimeInterval(59))
        ]
        let edgeEvaluation = assess(edge).metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(edgeEvaluation.referenceCount, 3, "下界所在格计入，窗口外 1 秒不计")
        XCTAssertEqual(edgeEvaluation.anchorSampledAt, asOf)
        XCTAssertTrue(edgeEvaluation.isAvailable)
        XCTAssertNotNil(edgeEvaluation.shortTermScore)

        // 同一时刻的另一样本必须被排除，不能凑出第 4 个格或替代 anchor 的采样时刻。
        edge.append(observe("hr-anchor-late", value: 80, at: asOf))
        let edgeAfter = assess(edge).metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(edgeAfter.referenceCount, 3, "t == anchor 的样本严格排除")
        XCTAssertEqual(edgeAfter.anchorSampledAt, asOf)
        XCTAssertTrue(edgeAfter.isAvailable)

        // 深夜 00:05：30 分钟与 4 小时窗口连续回看至前一日，不按自然日截断。
        // 单独准备同一时段（00 点附近）的基线历史，避免把“没有该时段基线”误当作跨午夜失败。
        let midnight = date(2026, 12, 16, 0, 5)
        let midnightDayStart = calendar.startOfDay(for: midnight)
        var night: [BaselineObservation] = []
        for daysAgo in 1...30 {
            let historyDay = calendar.date(byAdding: .day, value: -daysAgo, to: midnightDayStart)!
            for cell in 0..<8 {
                night.append(observe("night-hr-\(daysAgo)-\(cell)",
                    value: cell.isMultiple(of: 2) ? 50 : 70,
                    at: historyDay.addingTimeInterval(TimeInterval(cell * 300))))
            }
            for cell in 0..<2 {
                night.append(observe("night-sdnn-\(daysAgo)-\(cell)", metric: .hrvSDNN,
                    value: cell == 0 ? 50 : 70,
                    at: historyDay.addingTimeInterval(TimeInterval(cell * 300))))
            }
        }
        let heartRateWindowStart = midnight.addingTimeInterval(-30 * 60)
        for offsetMinutes in [0, 5, 10] {
            night.append(observe("night-hr-ref-\(offsetMinutes)", value: 60,
                at: heartRateWindowStart.addingTimeInterval(TimeInterval(offsetMinutes * 60))))
        }
        night.append(observe("night-hr-too-early", value: 60,
            at: heartRateWindowStart.addingTimeInterval(-1)))
        // 参照值取 60，避免围绕午夜的第二条 5 分钟格把同一时段的基线 MAD 压成 0。
        night.append(observe("night-sdnn-ref", metric: .hrvSDNN, value: 60,
            at: midnight.addingTimeInterval(-15 * 60)))
        night.append(observe("night-sdnn-too-early", metric: .hrvSDNN, value: 50,
            at: midnight.addingTimeInterval(-240 * 60 - 1)))
        night.append(contentsOf: [
            observe("hr-midnight-anchor", value: 80, at: midnight),
            observe("sdnn-midnight-anchor", metric: .hrvSDNN, value: 80, at: midnight)
        ])
        let crossed = DeviationScoreEngine.assess(
            observations: night, asOf: midnight, calendar: calendar, policy: .current
        )
        let nightHR = crossed.metricResult(for: .heartRate)!.shortTerm!
        XCTAssertEqual(nightHR.referenceWindowMinutes, 30)
        XCTAssertEqual(nightHR.referenceCount, 3, "前一日 23:35/23:40/23:45 均在连续窗口内，早 1 秒不计")
        XCTAssertEqual(nightHR.anchorSampledAt, midnight)
        XCTAssertTrue(nightHR.thresholdMet)
        XCTAssertTrue(nightHR.isAvailable)
        let nightHRV = crossed.metricResult(for: .hrvSDNN)!.shortTerm!
        XCTAssertEqual(nightHRV.referenceWindowMinutes, 240)
        XCTAssertEqual(nightHRV.referenceCount, 1, "前一日 23:50 的 SDNN 仍属 4 小时参照窗，早 1 秒不计")
        XCTAssertEqual(nightHRV.anchorSampledAt, midnight)
        XCTAssertTrue(nightHRV.isAvailable, "HRV 短期应可用；reason=\(String(describing: nightHRV.unavailableReason)) lookback=\(String(describing: nightHRV.baselineLookback)) score=\(String(describing: nightHRV.shortTermScore)) base=\(String(describing: crossed.metricResult(for: .hrvSDNN)!.periodScore)) metricReason=\(String(describing: crossed.metricResult(for: .hrvSDNN)!.unavailableReason))")
    }

    func testShortTermFallsBackWholePairToSevenDayWhenThirtyDayUnavailable() {
        let observations = anchors(recentOnlyHistory()) + heartRateReference([60, 60, 60])
        let report = assess(observations)
        let heart = report.metricResult(for: .heartRate)!
        XCTAssertNotNil(heart.period(.recent)?.score)
        XCTAssertNil(heart.period(.primary)?.score)
        XCTAssertEqual(heart.periods.map(\.lookback), [.recent, .primary])
        XCTAssertEqual(heart.period(.recent)!.normalizedWeight!, 1, accuracy: 1e-12)
        XCTAssertEqual(heart.periodScore!, heart.period(.recent)!.score!, accuracy: 1e-12)
        XCTAssertEqual(heart.completeness, 0.60, accuracy: 1e-12, "完整度仍按正式 60/40 权重显示，缺 30 天窗就是缺 40% 证据")
        XCTAssertEqual(heart.availablePeriodWeightSum, 0.60, accuracy: 1e-12)
        let evaluation = heart.shortTerm!
        XCTAssertEqual(evaluation.baselineLookback, .recent)
        XCTAssertEqual(evaluation.baselineMedian!, 60, accuracy: 1e-12)
        XCTAssertEqual(evaluation.baselineMAD!, 10, accuracy: 1e-12)
        XCTAssertTrue(evaluation.isAvailable)
        XCTAssertEqual(heart.finalScore!, heart.periodScore! + evaluation.rawGain!, accuracy: 1e-8)
    }

    func testShortTermEvidenceNeverCreatesSingleMetricComposite() {
        let hrOnly = alternating(metric: .heartRate, daysAgo: Array(1...30), cellsPerDay: 8, startMinute: 660, idPrefix: "single")
            + heartRateReference([60, 60, 60])
            + [observe("hr-anchor", value: 80, at: asOf)]
        let report = assess(hrOnly)
        let heart = report.metricResult(for: .heartRate)!
        XCTAssertNotNil(heart.finalScore)
        XCTAssertTrue(heart.shortTerm!.isAvailable)
        XCTAssertNil(heart.effectiveWeight)
        XCTAssertNil(heart.contribution)
        XCTAssertNil(report.score)
        XCTAssertNil(report.band)
        XCTAssertEqual(report.availableMetrics, [])
        XCTAssertEqual(report.totalEffectiveWeight, 0)
        XCTAssertEqual(report.unavailableReason, .missingReading)
    }

    func testPreparedMatchesDirectAssessmentWithShortTerm() {
        let observations = anchors(fullHistory(), heartRate: 80, sdnn: 80)
            + heartRateReference([60, 60, 60]) + sdnnReference(50)
        let points = [asOf, asOf.addingTimeInterval(60), asOf.addingTimeInterval(3600)]
        var prepared = DeviationScoreEngine.Prepared(observations: observations, calendar: calendar, confirmedExclusions: [], policy: .current)
        for point in points {
            let expected = DeviationScoreEngine.assess(observations: observations, asOf: point, calendar: calendar, policy: .current)
            let actual = prepared.assess(asOf: point)
            XCTAssertEqual(actual, expected, "Prepared 与直接评估必须逐字段一致，含短期变化与封顶")
            XCTAssertNotNil(actual.metricResult(for: .heartRate)?.shortTerm?.shortTermScore)
            XCTAssertNotNil(actual.metricResult(for: .hrvSDNN)?.shortTerm?.shortTermScore)
        }
    }
}
