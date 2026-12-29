import XCTest
@testable import HealthSyncCore
import Foundation

/// 011r-4 方案五：按 HRV 实际采样龄平滑降权；两项都必须可评分才可合成。
final class SmoothHRVWeightTests: XCTestCase {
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
    private func observe(_ id: String, metric: BaselineMetric = .heartRate, value: Double, at when: Date, arrivalAt: Date? = nil) -> BaselineObservation {
        BaselineObservation(id: id, metric: metric, value: value, sampledAt: when, arrivalAt: arrivalAt)
    }
    private func alternating(metric: BaselineMetric = .heartRate, daysAgo: [Int], cellsPerDay: [Int], startMinute: Int, idPrefix: String = "hist") -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for (index, days) in daysAgo.enumerated() {
            for cell in 0..<cellsPerDay[index] {
                result.append(observe("\(idPrefix)-\(metric.rawValue)-\(days)-\(cell)", metric: metric,
                    value: cell.isMultiple(of: 2) ? 50 : 70,
                    at: moment(daysAgo: days, minuteOfDay: startMinute + cell * 5)))
            }
        }
        return result
    }
    /// 5 天 × 8 格，M=60、MAD=10；anchor 在 asOf。心率的 60 分钟最近窗可用。
    private func heartRateHistory(anchorValue: Double, anchorAt: Date? = nil, idPrefix: String = "hist", startMinute: Int = 660, anchorID: String = "hr-anchor") -> [BaselineObservation] {
        var result = alternating(metric: .heartRate, daysAgo: [5, 4, 3, 2, 1], cellsPerDay: [8, 8, 8, 8, 8], startMinute: startMinute, idPrefix: idPrefix)
        result.append(observe(anchorID, value: anchorValue, at: anchorAt ?? asOf))
        return result
    }
    /// 4 天 × 2 格：按 HRV anchor 的本地分钟放置基线；最近窗要求 ±120 分钟、4 天、7 格。
    private func sdnnHistory(anchorValue: Double, anchorAt: Date? = nil, arrivalAt: Date? = nil) -> [BaselineObservation] {
        let sampledAt = anchorAt ?? asOf
        let parts = calendar.dateComponents([.hour, .minute], from: sampledAt)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        var result = alternating(metric: .hrvSDNN, daysAgo: [4, 3, 2, 1], cellsPerDay: [2, 2, 2, 2], startMinute: minute)
        result.append(observe("sdnn-anchor", metric: .hrvSDNN, value: anchorValue, at: sampledAt, arrivalAt: arrivalAt))
        return result
    }
    private func anchorValue(forScore score: Double) -> Double {
        let z = sqrt(score / (100 - score))
        return 60 + z * 1.4826 * 10
    }
    private func currentAssess(_ observations: [BaselineObservation], at when: Date) -> DeviationScoreAssessment {
        // 011r-4 回归固定使用当时政策；011r-5 的切换另见 DualBaselineShortTermTests。
        DeviationScoreEngine.assess(observations: observations, asOf: when, calendar: calendar, policy: .smoothHRVWeightV1)
    }

    func testSmoothCurveMatchesPolicyPointsAndIsMonotonicContinuous() {
        let curve = DeviationScorePolicy.current.hrvWeightCurve!
        let expected: [(TimeInterval, Double)] = [
            (0, 0.70), (2 * 3600, 0.70), (3 * 3600, 0.6375), (4 * 3600, 0.50),
            (5 * 3600, 0.3625), (6 * 3600, 0.30), (8 * 3600, 0.30)
        ]
        for (age, weight) in expected {
            XCTAssertEqual(curve.weight(ageSeconds: age), weight, accuracy: 1e-12)
            XCTAssertEqual(DeviationScorePolicy.current.smoothHRVWeight(atAgeSeconds: age)!, weight, accuracy: 1e-12)
            XCTAssertEqual(weight + (1 - weight), 1, accuracy: 1e-12)
        }
        XCTAssertGreaterThan(curve.weight(ageSeconds: 4 * 3600 - 1), 0.5)
        XCTAssertLessThan(curve.weight(ageSeconds: 4 * 3600 + 1), 0.5)
        for hour in [2.0, 3.0, 4.0, 5.0, 6.0] {
            let around = hour * 3600
            XCTAssertLessThan(abs(curve.weight(ageSeconds: around - 1) - curve.weight(ageSeconds: around + 1)), 0.0001)
        }
        var previous = curve.weight(ageSeconds: 0)
        for seconds in stride(from: 0.0, through: 8 * 3600.0, by: 600.0) {
            let value = curve.weight(ageSeconds: seconds)
            XCTAssertLessThanOrEqual(value, previous + 1e-15)
            XCTAssertGreaterThanOrEqual(value, 0.3)
            previous = value
        }
        XCTAssertFalse(DeviationScorePolicy.candidateV1.usesSmoothHRVWeight)
        XCTAssertTrue(DeviationScorePolicy.current.usesSmoothHRVWeight)
        XCTAssertEqual(DeviationScorePolicy.smoothHRVWeightV1.policyVersion, "011r4-smooth-hrv-weight-v1")
    }

    func testSmoothWeightedCompositionUsesActualHrvAgePastFourHours() {
        let curve = DeviationScorePolicy.current.hrvWeightCurve!
        let ages: [TimeInterval] = [0, 3600, 7200, 10800, 14400, 14401, 18000, 21600, 28800]
        for age in ages {
            let hrvAt = asOf.addingTimeInterval(-age)
            let observations = heartRateHistory(anchorValue: anchorValue(forScore: 80))
                + sdnnHistory(anchorValue: anchorValue(forScore: 80), anchorAt: hrvAt)
            let report = currentAssess(observations, at: asOf)
            let hr = report.metricResult(for: .heartRate)!
            let hrv = report.metricResult(for: .hrvSDNN)!
            let expectedHrvWeight = curve.weight(ageSeconds: age)
            XCTAssertEqual(report.policyVersion, "011r4-smooth-hrv-weight-v1")
            XCTAssertEqual(report.score!, 80, accuracy: 1e-7, "age=\(age)")
            XCTAssertEqual(report.band, .obvious, "age=\(age)")
            XCTAssertEqual(hr.effectiveWeight!, 1 - expectedHrvWeight, accuracy: 1e-12, "age=\(age)")
            XCTAssertEqual(hrv.effectiveWeight!, expectedHrvWeight, accuracy: 1e-12, "age=\(age)")
            XCTAssertEqual(hr.effectiveWeight! + hrv.effectiveWeight!, 1, accuracy: 1e-12)
            XCTAssertEqual(hr.normalizedWeight!, hr.effectiveWeight!, accuracy: 1e-12)
            XCTAssertEqual(hrv.normalizedWeight!, hrv.effectiveWeight!, accuracy: 1e-12)
            XCTAssertEqual(hr.contribution! + hrv.contribution!, report.score!, accuracy: 1e-9)
            XCTAssertNil(hr.decayFactor)
            XCTAssertNil(hrv.decayFactor)
            XCTAssertEqual(hrv.ageSeconds!, age, accuracy: 1e-9)
            XCTAssertEqual(hrv.isFresh, age <= 14400, "age=\(age)")
            XCTAssertNotNil(hrv.periodScore, "age=\(age)")
            XCTAssertNil(report.unavailableReason)
            XCTAssertEqual(Set(report.availableMetrics), [.heartRate, .hrvSDNN])
            XCTAssertEqual(report.totalEffectiveWeight, 1, accuracy: 1e-12)
        }
    }

    func testLateArrivalDoesNotResetActualHrvSampleAge() {
        let hrvAt = asOf.addingTimeInterval(-5 * 3600)
        let observations = heartRateHistory(anchorValue: anchorValue(forScore: 80))
            + sdnnHistory(anchorValue: anchorValue(forScore: 80), anchorAt: hrvAt, arrivalAt: asOf)
        let report = currentAssess(observations, at: asOf)
        let hrv = report.metricResult(for: .hrvSDNN)!
        XCTAssertEqual(hrv.latestSampledAt, hrvAt)
        XCTAssertEqual(hrv.ageSeconds!, 5 * 3600, accuracy: 1e-9)
        XCTAssertEqual(hrv.effectiveWeight!, 0.3625, accuracy: 1e-12, "刷新/到达时刻不得重置为 70% 权重")
        XCTAssertFalse(hrv.isFresh)
        XCTAssertNotNil(hrv.periodScore)
        XCTAssertEqual(report.score!, 80, accuracy: 1e-7)
    }

    func testMissingOrUnusableMetricNeverFallsBackToSingleMetricScore() {
        // 仅心率完整：HR 周期分虽存在，也不能成为单独综合分或可续期的有效证据。
        let hrOnly = currentAssess(heartRateHistory(anchorValue: anchorValue(forScore: 90)), at: asOf)
        XCTAssertNil(hrOnly.score)
        XCTAssertNil(hrOnly.band)
        XCTAssertEqual(hrOnly.availableMetrics, [])
        XCTAssertEqual(hrOnly.totalEffectiveWeight, 0)
        XCTAssertEqual(hrOnly.participantSampleIDs, [])
        XCTAssertEqual(hrOnly.unavailableReason, .missingReading)
        let hrOnlyResult = hrOnly.metricResult(for: .heartRate)!
        XCTAssertNotNil(hrOnlyResult.periodScore)
        XCTAssertNil(hrOnlyResult.effectiveWeight)
        XCTAssertNil(hrOnlyResult.normalizedWeight)
        XCTAssertNil(hrOnlyResult.contribution)

        // 仅 SDNN 完整：HRV 单独也不能组成综合分，更不能留下虚假的有效权重。
        let hrvOnly = currentAssess(sdnnHistory(anchorValue: anchorValue(forScore: 90)), at: asOf)
        XCTAssertNil(hrvOnly.score)
        XCTAssertEqual(hrvOnly.availableMetrics, [])
        XCTAssertEqual(hrvOnly.totalEffectiveWeight, 0)
        XCTAssertEqual(hrvOnly.unavailableReason, .missingReading)
        let hrvOnlyResult = hrvOnly.metricResult(for: .hrvSDNN)!
        XCTAssertNotNil(hrvOnlyResult.periodScore)
        XCTAssertTrue(hrvOnlyResult.isFresh)
        XCTAssertEqual(hrvOnlyResult.baseWeight, 0.70, accuracy: 1e-12)
        XCTAssertNil(hrvOnlyResult.effectiveWeight)
        XCTAssertNil(hrvOnlyResult.contribution)

        // 新鲜 HRV 没有基线（periodScore 为空）：不能凭新鲜就假装能评分、续期或清除中断。
        let hr = heartRateHistory(anchorValue: anchorValue(forScore: 80))
        let freshNoBaselineSDNN = observe("sdnn-only-current", metric: .hrvSDNN, value: 100, at: asOf)
        let noBaseline = currentAssess(hr + [freshNoBaselineSDNN], at: asOf)
        let noBaselineHRV = noBaseline.metricResult(for: .hrvSDNN)!
        XCTAssertTrue(noBaselineHRV.isFresh)
        XCTAssertNil(noBaselineHRV.periodScore)
        XCTAssertEqual(noBaselineHRV.unavailableReason, .insufficientBaseline)
        XCTAssertNil(noBaselineHRV.effectiveWeight)
        XCTAssertNil(noBaseline.score)
        XCTAssertEqual(noBaseline.availableMetrics, [])
        XCTAssertEqual(noBaseline.totalEffectiveWeight, 0)
        XCTAssertEqual(noBaseline.unavailableReason, .insufficientBaseline)

        // 心率超过 4 小时失效，即使 HRV 仍可参与也不能按 HRV 单项评分。
        let expiredHeartAt = asOf.addingTimeInterval(-5 * 3600)
        let expiredHR = heartRateHistory(anchorValue: anchorValue(forScore: 90), anchorAt: expiredHeartAt)
        let hrvCurrent = sdnnHistory(anchorValue: anchorValue(forScore: 90), anchorAt: asOf)
        let expiredHRReport = currentAssess(expiredHR + hrvCurrent, at: asOf)
        let expiredHeart = expiredHRReport.metricResult(for: .heartRate)!
        let currentHRV = expiredHRReport.metricResult(for: .hrvSDNN)!
        XCTAssertFalse(expiredHeart.isFresh)
        XCTAssertNil(expiredHeart.periodScore)
        XCTAssertEqual(expiredHeart.unavailableReason, .staleReading)
        XCTAssertNotNil(currentHRV.periodScore)
        XCTAssertNil(currentHRV.effectiveWeight)
        XCTAssertNil(expiredHRReport.score)
        XCTAssertEqual(expiredHRReport.availableMetrics, [])
        XCTAssertEqual(expiredHRReport.totalEffectiveWeight, 0)
        XCTAssertEqual(expiredHRReport.unavailableReason, .staleReading)
    }

    func testAgeOnlyBandChangeDoesNotStartEpisodeUntilNewQualifiedSample() {
        let start = asOf
        // 心率周期分 90、HRV 周期分 70：12:00 权重 30/70 → 76；16:00 权重各 50% → 80。
        var observations = heartRateHistory(anchorValue: anchorValue(forScore: 90), anchorAt: start)
            + sdnnHistory(anchorValue: anchorValue(forScore: 70), anchorAt: start)
        let before = currentAssess(observations, at: start)
        XCTAssertEqual(before.score!, 76, accuracy: 1e-7)
        XCTAssertEqual(before.band, .mild)
        let atFourHours = start.addingTimeInterval(4 * 3600)
        let aged = currentAssess(observations, at: atFourHours)
        XCTAssertEqual(aged.metricResult(for: .hrvSDNN)!.isFresh, true)
        XCTAssertEqual(aged.score!, 80, accuracy: 1e-7)
        XCTAssertEqual(aged.band, .obvious)
        XCTAssertEqual(aged.metricResult(for: .hrvSDNN)!.ageSeconds!, 4 * 3600, accuracy: 1e-9)

        let beforeAssessment = DeviationDetector.assessment(from: before, evaluationAsOf: start)
        let agedAssessment = DeviationDetector.assessment(from: aged, evaluationAsOf: atFourHours)
        XCTAssertTrue(agedAssessment.isTriggerEligible)
        var tracker = DeviationEpisodeTracker()
        XCTAssertNil(tracker.consume(beforeAssessment).startedEpisodeID)
        let timeOnly = tracker.consume(agedAssessment)
        XCTAssertNil(timeOnly.startedEpisodeID, "纯时间推移导致档位/权重变化不能新开事件")
        XCTAssertNil(timeOnly.endedEpisodeID)
        XCTAssertTrue(tracker.episodes.isEmpty)

        // 同一时点新增一条真正新鲜的合格样本，可凭新证据与已经满足的触发条件开启事件。
        // 16:00 的新心率必须有对应钟点基线与前序格；不能借用 12:00 前的上午基线。
        observations += heartRateHistory(anchorValue: anchorValue(forScore: 99), anchorAt: atFourHours, idPrefix: "late", startMinute: 900, anchorID: "late-hr-anchor")
        let withNewSample = currentAssess(observations, at: atFourHours)
        XCTAssertEqual(withNewSample.score!, 84.5, accuracy: 1e-7)
        XCTAssertEqual(withNewSample.band, .obvious)
        XCTAssertTrue(withNewSample.participantSampleIDs.contains("late-hr-anchor"))
        let newAssessment = DeviationDetector.assessment(from: withNewSample, evaluationAsOf: atFourHours)
        let withSample = tracker.consume(newAssessment)
        XCTAssertNotNil(withSample.startedEpisodeID)
        XCTAssertEqual(tracker.episodes.count, 1)
    }

    func testFreshHrvAloneCannotExtendActiveEventEvidenceWindow() {
        let start = asOf
        let both = heartRateHistory(anchorValue: anchorValue(forScore: 80), anchorAt: start)
            + sdnnHistory(anchorValue: anchorValue(forScore: 80), anchorAt: start)
        let initialReport = currentAssess(both, at: start)
        var tracker = DeviationEpisodeTracker()
        let first = tracker.consume(DeviationDetector.assessment(from: initialReport, evaluationAsOf: start))
        XCTAssertNotNil(first.startedEpisodeID)
        XCTAssertEqual(tracker.evidenceValidUntil, start.addingTimeInterval(4 * 3600))

        let later = start.addingTimeInterval(100)
        let hrvOnly = sdnnHistory(anchorValue: anchorValue(forScore: 80), anchorAt: later)
        let loneReport = currentAssess(hrvOnly, at: later)
        XCTAssertNil(loneReport.score)
        XCTAssertNil(loneReport.metricResult(for: .hrvSDNN)!.effectiveWeight)
        let change = tracker.consume(DeviationDetector.assessment(from: loneReport, evaluationAsOf: later))
        XCTAssertNil(change.startedEpisodeID)
        XCTAssertNil(change.endedEpisodeID)
        XCTAssertEqual(tracker.activeEpisodeID, first.startedEpisodeID)
        XCTAssertEqual(tracker.evidenceValidUntil, start.addingTimeInterval(4 * 3600),
                       "单独的 HRV 即使新鲜也不能算共同判定的新合格证据，不能推进有效期")
    }

    func testAgeOnlyWeightChangeCrossesMildBoundaryBetweenFiveAndSixHoursWithoutNewEpisode() {
        let start = asOf
        // 心率周期分 90、HRV 周期分 60：3h 70.875、4h 75、5h 79.125 均为轻微，6h 81 明显。
        // 心率锚点在 14:00：到 18:00 仍是 4 小时内的当前证据，期间没有新增合格样本。
        let observations = heartRateHistory(
            anchorValue: anchorValue(forScore: 90), anchorAt: start.addingTimeInterval(2 * 3600),
            idPrefix: "late", startMinute: 780, anchorID: "late-hr-anchor"
        ) + sdnnHistory(anchorValue: anchorValue(forScore: 60), anchorAt: start)
        let expected: [(hours: Double, score: Double, band: DeviationScoreBand)] = [
            (3, 70.875, .mild), (4, 75, .mild), (5, 79.125, .mild), (6, 81, .obvious)
        ]
        var tracker = DeviationEpisodeTracker()
        for item in expected {
            let when = start.addingTimeInterval(item.hours * 3600)
            let report = currentAssess(observations, at: when)
            XCTAssertEqual(report.score!, item.score, accuracy: 1e-7, "age=\(item.hours)h")
            XCTAssertEqual(report.band, item.band, "age=\(item.hours)h")
            let hrv = report.metricResult(for: .hrvSDNN)!
            XCTAssertEqual(hrv.ageSeconds!, item.hours * 3600, accuracy: 1e-9)
            XCTAssertEqual(hrv.isFresh, item.hours <= 4)
            XCTAssertNotNil(hrv.periodScore)
            XCTAssertNotNil(hrv.effectiveWeight)
            XCTAssertEqual(report.totalEffectiveWeight, 1, accuracy: 1e-12)
            let change = tracker.consume(DeviationDetector.assessment(from: report, evaluationAsOf: when))
            XCTAssertNil(change.startedEpisodeID, "纯采样龄造成的阈值跨越不能开启事件：\(item.hours)h")
            XCTAssertNil(change.endedEpisodeID)
        }
        XCTAssertTrue(tracker.episodes.isEmpty, "3h 到 6h 全程没有新的合格采样，不应凭时间跨越提醒")
    }
}
