import XCTest
@testable import HealthSyncCore
import Foundation

final class DeviationScoreEngineTests: XCTestCase {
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
        let hour = minuteOfDay / 60
        let minute = minuteOfDay % 60
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
    }

    private func observe(
        _ id: String,
        metric: BaselineMetric = .heartRate,
        value: Double,
        at when: Date
    ) -> BaselineObservation {
        BaselineObservation(id: id, metric: metric, value: value, sampledAt: when)
    }

    /// 在指定若干天、每天从 startMinute 起每 5 分钟一个合格样本；值交替 50/70。
    private func alternating(
        metric: BaselineMetric = .heartRate,
        daysAgo: [Int],
        cellsPerDay: [Int],
        startMinute: Int
    ) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for (index, days) in daysAgo.enumerated() {
            for cell in 0..<cellsPerDay[index] {
                result.append(observe(
                    "hist-\(metric.rawValue)-\(days)-\(cell)",
                    metric: metric,
                    value: cell.isMultiple(of: 2) ? 50 : 70,
                    at: moment(daysAgo: days, minuteOfDay: startMinute + cell * 5)
                ))
            }
        }
        return result
    }

    /// 5 天 × 8 格 = 40 格，均在 11:00–11:35；M=60，MAD=10，1.4826×MAD=14.826。
    private func heartRateBase(anchorValue: Double, anchorID: String = "hr-anchor") -> [BaselineObservation] {
        var result = alternating(daysAgo: [5, 4, 3, 2, 1], cellsPerDay: [8, 8, 8, 8, 8], startMinute: 660)
        result.append(observe(anchorID, value: anchorValue, at: asOf))
        return result
    }

    /// 4 天 × 2 格 = 8 格，11:00/11:05；M=60，MAD=10，1.4826×MAD=14.826。
    private func sdnnBase(anchorValue: Double, anchorAt: Date? = nil, startMinute: Int = 660) -> [BaselineObservation] {
        var result = alternating(metric: .hrvSDNN, daysAgo: [4, 3, 2, 1], cellsPerDay: [2, 2, 2, 2], startMinute: startMinute)
        result.append(observe("sdnn-anchor", metric: .hrvSDNN, value: anchorValue, at: anchorAt ?? asOf))
        return result
    }

    /// 既有 011r-1 公式/窗口测试固定验证已冻结的 candidateV1；011r-4 方案五由独立测试文件覆盖。
    private func legacyAssess(
        observations: [BaselineObservation],
        asOf: Date,
        calendar: Calendar,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) -> DeviationScoreAssessment {
        DeviationScoreEngine.assess(
            observations: observations, asOf: asOf, calendar: calendar,
            confirmedExclusions: confirmedExclusions, policy: .candidateV1
        )
    }

    // MARK: - 表与阈值

    func testWindowTableMatchesConfirmedSixBaselines() {
        let hrRecent = DeviationScoreWindowTable.candidates(metric: .heartRate, lookback: .recent)
        XCTAssertEqual(hrRecent.map(\.bandMinutes), [60, 90, 120])
        XCTAssertEqual(hrRecent.map(\.minimumEffectiveDays), [5, 5, 5])
        XCTAssertEqual(hrRecent.map(\.minimumCellCount), [40, 40, 40])
        XCTAssertEqual(DeviationScoreWindowTable.candidates(metric: .heartRate, lookback: .primary).map(\.bandMinutes), [60, 90, 120])
        XCTAssertEqual(DeviationScoreWindowTable.candidates(metric: .heartRate, lookback: .primary).map(\.minimumEffectiveDays), [7, 7, 7])
        XCTAssertEqual(DeviationScoreWindowTable.candidates(metric: .heartRate, lookback: .primary).map(\.minimumCellCount), [40, 40, 40])
        let hrLong = DeviationScoreWindowTable.candidates(metric: .heartRate, lookback: .longTerm)
        XCTAssertEqual(hrLong.map(\.bandMinutes), [60, 90, 120])
        XCTAssertEqual(hrLong.map(\.minimumEffectiveDays), [7, 7, 7])
        XCTAssertEqual(hrLong.map(\.minimumCellCount), [60, 60, 60])
        let sdnnRecent = DeviationScoreWindowTable.candidates(metric: .hrvSDNN, lookback: .recent)
        XCTAssertEqual(sdnnRecent.map(\.bandMinutes), [120, 150, 180])
        XCTAssertEqual(sdnnRecent.map(\.minimumEffectiveDays), [4, 4, 4])
        XCTAssertEqual(sdnnRecent.map(\.minimumCellCount), [7, 7, 7])
        let sdnnPrimary = DeviationScoreWindowTable.candidates(metric: .hrvSDNN, lookback: .primary)
        XCTAssertEqual(sdnnPrimary.map(\.bandMinutes), [90, 120, 150])
        XCTAssertEqual(sdnnPrimary.map(\.minimumEffectiveDays), [7, 7, 7])
        XCTAssertEqual(sdnnPrimary.map(\.minimumCellCount), [20, 20, 20])
        let sdnnLong = DeviationScoreWindowTable.candidates(metric: .hrvSDNN, lookback: .longTerm)
        XCTAssertEqual(sdnnLong.map(\.bandMinutes), [60, 90, 120])
        XCTAssertEqual(sdnnLong.map(\.minimumEffectiveDays), [7, 7, 7])
        XCTAssertEqual(sdnnLong.map(\.minimumCellCount), [20, 20, 20])
        XCTAssertTrue(DeviationScoreWindowTable.candidates(metric: .hrvRMSSD, lookback: .recent).isEmpty)
        XCTAssertEqual(DeviationScoreMetric.judgmentMetrics, [.heartRate, .hrvSDNN])
    }

    func testZScoreCurveAndUnroundedBandThresholds() {
        XCTAssertEqual(DeviationScoreEngine.score(zScore: 0)!, 0, accuracy: 1e-12)
        XCTAssertEqual(DeviationScoreEngine.score(zScore: 1)!, 50, accuracy: 1e-12)
        XCTAssertEqual(DeviationScoreEngine.score(zScore: -1)!, 50, accuracy: 1e-12)
        XCTAssertEqual(DeviationScoreEngine.score(zScore: 2)!, 80, accuracy: 1e-12)
        XCTAssertEqual(DeviationScoreEngine.score(zScore: 3)!, 90, accuracy: 1e-12)
        XCTAssertEqual(DeviationScoreBand.band(forScore: 59.99), .similar)
        XCTAssertEqual(DeviationScoreBand.band(forScore: 60), .mild)
        XCTAssertEqual(DeviationScoreBand.band(forScore: 79.99), .mild)
        XCTAssertEqual(DeviationScoreBand.band(forScore: 80), .obvious)
        let policy = DeviationScorePolicy.candidateV1
        XCTAssertEqual(policy.policyVersion, "011r1-composite-score-v1")
        XCTAssertEqual(policy.recentWeight, 0.5)
        XCTAssertEqual(policy.primaryWeight, 0.3)
        XCTAssertEqual(policy.longTermWeight, 0.2)
        XCTAssertEqual(policy.heartRateWeight, 0.4)
        XCTAssertEqual(policy.hrvWeight, 0.6)
        XCTAssertEqual(policy.freshnessSeconds, 14_400)
    }

    func testScoreCurveBoundsAreSymmetricForNegativeZ() {
        // 用与 z=1 同样的数据、只是 anchor 在 M 下方，分数相同、方向为偏低。
        let high = legacyAssess(observations: heartRateBase(anchorValue: 74.826), asOf: asOf, calendar: calendar)
        let low = legacyAssess(observations: heartRateBase(anchorValue: 45.174), asOf: asOf, calendar: calendar)
        XCTAssertEqual(high.score!, 50, accuracy: 1e-9)
        XCTAssertEqual(low.score!, 50, accuracy: 1e-9)
        XCTAssertEqual(high.direction, .higher)
        XCTAssertEqual(low.direction, .lower)
    }

    // MARK: - 7 天心率

    func testHeartRateSevenDayWindowNeedsFiveDaysFortyCells() {
        let report = legacyAssess(observations: heartRateBase(anchorValue: 89.652), asOf: asOf, calendar: calendar)
        let hr = report.metricResult(for: .heartRate)!
        XCTAssertTrue(hr.isFresh)
        XCTAssertEqual(hr.latestSampleID, "hr-anchor")
        XCTAssertEqual(hr.availablePeriodWeightSum, 0.5, accuracy: 1e-12)
        XCTAssertEqual(hr.completeness, 0.5, accuracy: 1e-12)
        let recent = hr.period(.recent)!
        XCTAssertEqual(recent.selectedIndex, 0)
        let window = recent.selectedWindow!
        XCTAssertEqual(window.bandMinutes, 60)
        XCTAssertEqual(window.cellCount, 40)
        XCTAssertEqual(window.effectiveDayCount, 5)
        XCTAssertEqual(window.coverageDaySpan, 5)
        XCTAssertEqual(window.coverage, 1, accuracy: 1e-12)
        XCTAssertEqual(window.median!, 60, accuracy: 1e-12)
        XCTAssertEqual(window.mad!, 10, accuracy: 1e-12)
        XCTAssertEqual(window.relativeDispersion!, 1.4826 * 10 / 60, accuracy: 1e-12)
        XCTAssertEqual(window.zScore!, 2, accuracy: 1e-12)
        XCTAssertEqual(window.score!, 80, accuracy: 1e-9)
        XCTAssertEqual(window.direction, .higher)
        XCTAssertTrue(window.failures.isEmpty)
        // 30 天与 90 天都只有 5 个有效日，达不到 7 日下限 → 整周期不可用。
        XCTAssertNil(hr.period(.primary)?.score)
        XCTAssertNil(hr.period(.longTerm)?.score)
        XCTAssertEqual(hr.periodScore!, 80, accuracy: 1e-9)
        XCTAssertEqual(hr.direction, .higher)
        XCTAssertEqual(hr.periods[0].normalizedWeight!, 1, accuracy: 1e-12)
        XCTAssertEqual(report.availableMetrics, [.heartRate])
        // 只剩 HR 可用：在可用指标之间归一（40% → 100%），分值仍只由该指标决定。
        XCTAssertEqual(hr.effectiveWeight!, 0.4, accuracy: 1e-12)
        XCTAssertEqual(hr.normalizedWeight!, 1, accuracy: 1e-12)
        XCTAssertEqual(hr.contribution!, 80, accuracy: 1e-9)
        XCTAssertEqual(report.score!, 80, accuracy: 1e-9)
        XCTAssertEqual(report.totalEffectiveWeight, 0.4, accuracy: 1e-12)
        XCTAssertEqual(report.band, .obvious)
        XCTAssertEqual(report.unavailableReason, nil)
    }

    func test39CellsFailsThenWidensTo90MinuteBand() {
        // 4 天 × 8 格 + 1 天 × 7 格 = 39 格，达不到 40 格；在 60 分钟带外、90 分钟带内再放 1 格。
        var observations = alternating(daysAgo: [5, 4, 3, 2], cellsPerDay: [8, 8, 8, 8], startMinute: 660)
        observations += alternating(daysAgo: [1], cellsPerDay: [7], startMinute: 660)
        // 10:45 = 645，落在 anchor 12:00 的 90 分钟带 [10:30,13:30)，但在 60 分钟带 [11:00,13:00) 外。
        observations.append(observe("wide-cell", value: 70, at: moment(daysAgo: 1, minuteOfDay: 645)))
        observations.append(observe("hr-anchor", value: 74.826, at: asOf))

        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let recent = report.metricResult(for: .heartRate)!.period(.recent)!
        XCTAssertEqual(recent.attempts.count, 3)
        XCTAssertEqual(recent.attempts[0].cellCount, 39)
        XCTAssertTrue(recent.attempts[0].failures.contains(.insufficientCellCount))
        XCTAssertNil(recent.attempts[0].score)
        XCTAssertEqual(recent.selectedIndex, 1)
        XCTAssertEqual(recent.selectedWindow!.bandMinutes, 90)
        XCTAssertEqual(recent.selectedWindow!.cellCount, 40)
        XCTAssertEqual(recent.selectedWindow!.effectiveDayCount, 5)
        XCTAssertNotNil(recent.selectedWindow!.score)
        XCTAssertNil(report.metricResult(for: .hrvSDNN)?.periodScore)
    }

    // MARK: - 7 天 SDNN

    func testSDNNSevenDayWindowUsesFourDaysSevenCells() {
        // 7 格分布在 4 天：值 40/50/60/70/80/90/100 → M=70，MAD=20。
        var observations: [BaselineObservation] = []
        let values: [Double] = [40, 50, 60, 70, 80, 90, 100]
        let days = [4, 4, 4, 4, 3, 2, 1]
        for (index, value) in values.enumerated() {
            observations.append(observe(
                "sdnn-\(index)", metric: .hrvSDNN, value: value,
                at: moment(daysAgo: days[index], minuteOfDay: 660 + (index % 4) * 5)
            ))
        }
        observations.append(observe("sdnn-anchor", metric: .hrvSDNN, value: 99.652, at: asOf))
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let sdnn = report.metricResult(for: .hrvSDNN)!
        let recent = sdnn.period(.recent)!
        XCTAssertEqual(recent.selectedIndex, 0)
        let window = recent.selectedWindow!
        XCTAssertEqual(window.bandMinutes, 120)
        XCTAssertEqual(window.cellCount, 7)
        XCTAssertEqual(window.effectiveDayCount, 4)
        XCTAssertEqual(window.median!, 70, accuracy: 1e-12)
        XCTAssertEqual(window.mad!, 20, accuracy: 1e-12)
        XCTAssertEqual(window.relativeDispersion!, 1.4826 * 20 / 70, accuracy: 1e-12)
        XCTAssertEqual(window.zScore!, 1, accuracy: 1e-9)
        XCTAssertEqual(window.score!, 50, accuracy: 1e-9)
        XCTAssertEqual(sdnn.periodScore!, 50, accuracy: 1e-9)
        XCTAssertEqual(report.availableMetrics, [.hrvSDNN])
    }

    // MARK: - 跨午夜与日期边界

    func testMidnightWrapAndHistoryDateBoundary() {
        let midnight = date(2026, 12, 16, 0, 30)
        var observations: [BaselineObservation] = []
        for offset in 1...5 {
            observations.append(observe("wrap-late-\(offset)", value: 60, at: moment(daysAgo: offset, minuteOfDay: 23 * 60 + 45)))
            observations.append(observe("wrap-early-\(offset)", value: 60, at: moment(daysAgo: offset, minuteOfDay: 10)))
        }
        // 窗口外：D−8 晚上（早于 [D−7,D) 的日期范围）与今天的 00:10（今天不入历史）。
        observations.append(observe("outside-old", value: 60, at: moment(daysAgo: 8, minuteOfDay: 23 * 60 + 50)))
        observations.append(observe("outside-today", value: 60, at: moment(daysAgo: 0, minuteOfDay: 10)))
        observations.append(observe("anchor", value: 60, at: midnight))

        let report = legacyAssess(observations: observations, asOf: midnight, calendar: calendar)
        let recent = report.metricResult(for: .heartRate)!.period(.recent)!
        let window = recent.attempts[0]
        XCTAssertEqual(window.bandMinutes, 60)
        XCTAssertEqual(window.anchorLocalMinute, 30)
        XCTAssertEqual(window.cellCount, 10)
        XCTAssertEqual(window.effectiveDayCount, 5)
        XCTAssertEqual(window.coverageDaySpan, 5)
    }

    // MARK: - 不可评分与不可用原因

    func testZeroMADMakesAllWindowsUnavailableAndDoesNotFillZeroScore() {
        // 全部同一个值 → MAD=0，任何窗口都不可评分。
        var observations = alternating(daysAgo: [5, 4, 3, 2, 1], cellsPerDay: [8, 8, 8, 8, 8], startMinute: 660)
        observations = observations.map { item in
            BaselineObservation(id: item.id, metric: item.metric, value: 60, sampledAt: item.sampledAt)
        }
        observations.append(observe("hr-anchor", value: 90, at: asOf))
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let hr = report.metricResult(for: .heartRate)!
        XCTAssertEqual(hr.period(.recent)!.attempts.count, 3)
        for attempt in hr.period(.recent)!.attempts {
            XCTAssertNil(attempt.score)
            XCTAssertTrue(attempt.failures.contains(.zeroMAD))
        }
        XCTAssertNil(hr.periodScore)
        XCTAssertNil(report.score)
        XCTAssertNil(report.band)
        XCTAssertEqual(report.unavailableReason, .insufficientBaseline)
        XCTAssertEqual(hr.unavailableReason, .insufficientBaseline)
    }

    func testNoValidCellsIsReportedExplicitly() {
        let report = legacyAssess(
            observations: [observe("hr-anchor", value: 70, at: asOf)],
            asOf: asOf, calendar: calendar
        )
        let hr = report.metricResult(for: .heartRate)!
        let window = hr.period(.recent)!.attempts[0]
        XCTAssertEqual(window.cellCount, 0)
        XCTAssertTrue(window.failures.contains(.noValidCells))
        XCTAssertTrue(window.failures.contains(.insufficientCoverage))
        XCTAssertNil(window.score)
        XCTAssertEqual(report.unavailableReason, .insufficientBaseline)
    }

    func testMissingAndStaleReadingsAreDistinguished() {
        let missing = legacyAssess(observations: [], asOf: asOf, calendar: calendar)
        XCTAssertEqual(missing.unavailableReason, .missingReading)
        XCTAssertNil(missing.score)
        XCTAssertEqual(missing.metricResult(for: .heartRate)?.unavailableReason, .missingReading)

        let staleAt = asOf.addingTimeInterval(-14_401)
        let stale = legacyAssess(
            observations: [observe("hr-old", value: 90, at: staleAt)],
            asOf: asOf, calendar: calendar
        )
        XCTAssertEqual(stale.unavailableReason, .staleReading)
        XCTAssertEqual(stale.metricResult(for: .heartRate)?.unavailableReason, .staleReading)
        XCTAssertNil(stale.score)
        XCTAssertEqual(stale.metricResult(for: .heartRate)?.isFresh, false)
    }

    func testFourHoursIsStillFreshWithDecayAndOneSecondMoreIsStale() {
        // SDNN anchor 08:00，数据在 07:00/07:05 → 08:00 anchor 的 120 分钟带 [06:00,10:00) 包含。
        let anchorAt = asOf.addingTimeInterval(-14_400)
        let observations = sdnnBase(anchorValue: 74.826, anchorAt: anchorAt, startMinute: 420)
        let atBoundary = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let sdnn = atBoundary.metricResult(for: .hrvSDNN)!
        XCTAssertTrue(sdnn.isFresh)
        XCTAssertEqual(sdnn.ageSeconds!, 14_400, accuracy: 1e-9)
        XCTAssertEqual(sdnn.decayFactor!, 0.25, accuracy: 1e-12)
        XCTAssertEqual(sdnn.periodScore!, 50, accuracy: 1e-9)
        XCTAssertEqual(atBoundary.score!, 50, accuracy: 1e-9)

        let past = legacyAssess(observations: observations, asOf: asOf.addingTimeInterval(1), calendar: calendar)
        let staleSDNN = past.metricResult(for: .hrvSDNN)!
        XCTAssertFalse(staleSDNN.isFresh)
        XCTAssertEqual(staleSDNN.unavailableReason, .staleReading)
        XCTAssertEqual(past.unavailableReason, .staleReading)
        XCTAssertNil(past.score)
    }

    // MARK: - 两层加权

    func testCompositeExample54WhenBothFresh() {
        let observations = heartRateBase(anchorValue: 104.478) + sdnnBase(anchorValue: 69.70589532191647)
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let hr = report.metricResult(for: .heartRate)!
        let sdnn = report.metricResult(for: .hrvSDNN)!
        XCTAssertEqual(hr.periodScore!, 90, accuracy: 1e-7)
        XCTAssertEqual(sdnn.periodScore!, 30, accuracy: 1e-6)
        XCTAssertEqual(report.availableMetrics, [.heartRate, .hrvSDNN])
        XCTAssertEqual(hr.normalizedWeight!, 0.4, accuracy: 1e-12)
        XCTAssertEqual(sdnn.normalizedWeight!, 0.6, accuracy: 1e-12)
        XCTAssertEqual(hr.contribution!, 36, accuracy: 1e-7)
        XCTAssertEqual(sdnn.contribution!, 18, accuracy: 1e-6)
        XCTAssertEqual(report.score!, 54, accuracy: 1e-6)
        XCTAssertEqual(report.totalEffectiveWeight, 1, accuracy: 1e-12)
        XCTAssertEqual(report.direction, .higher)
    }

    func testCompositeExample64Point2857WhenHRVTwoHoursOld() {
        let observations = heartRateBase(anchorValue: 104.478)
            + sdnnBase(anchorValue: 69.70589532191647, anchorAt: asOf.addingTimeInterval(-7_200))
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let sdnn = report.metricResult(for: .hrvSDNN)!
        XCTAssertEqual(sdnn.ageSeconds!, 7_200, accuracy: 1e-9)
        XCTAssertEqual(sdnn.decayFactor!, 0.5, accuracy: 1e-12)
        XCTAssertEqual(sdnn.periodScore!, 30, accuracy: 1e-6)
        XCTAssertEqual(sdnn.effectiveWeight!, 0.3, accuracy: 1e-12)
        XCTAssertEqual(sdnn.normalizedWeight!, 0.3 / 0.7, accuracy: 1e-12)
        XCTAssertEqual(report.score!, 64.2857142857, accuracy: 1e-6)
        XCTAssertEqual(report.totalEffectiveWeight, 0.7, accuracy: 1e-12)
    }

    func testOppositeDirectionsDoNotCancelOrAbstain() {
        // HR 偏高 z=+2（80 分），SDNN 偏低 z=−2（80 分）→ 仍合成 80 分、方向 single.
        let observations = heartRateBase(anchorValue: 89.652) + sdnnBase(anchorValue: 30.348)
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        XCTAssertEqual(report.score!, 80, accuracy: 1e-7)
        XCTAssertEqual(report.band, .obvious)
        XCTAssertEqual(report.direction, .mixed)
        XCTAssertEqual(report.metricResult(for: .heartRate)!.direction, .higher)
        XCTAssertEqual(report.metricResult(for: .hrvSDNN)!.direction, .lower)
        XCTAssertEqual(report.availableMetrics, [.heartRate, .hrvSDNN])
    }

    func testMissingSevenDayPeriodRenormalizes30And90WeightsTo60And40() {
        // 近 7 天只有 4 天 × 8 格 = 32 格 → 7 天三档都达不到 5 日 / 40 格。
        // 更早 9 天每天 8 格（都在同一钟点带内）→ 30 天窗口 13 日 104 格，90 天窗口同样满足 7 日 60 格下限。
        var observations = alternating(daysAgo: [1, 2, 3, 4], cellsPerDay: [8, 8, 8, 8], startMinute: 660)
        observations += alternating(daysAgo: [8, 9, 10], cellsPerDay: [8, 8, 8], startMinute: 660)
        observations += alternating(daysAgo: [12, 13, 14, 15, 16, 17], cellsPerDay: [8, 8, 8, 8, 8, 8], startMinute: 660)
        observations.append(observe("hr-anchor", value: 74.826, at: asOf))
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        let hr = report.metricResult(for: .heartRate)!
        XCTAssertNil(hr.period(.recent)?.score)
        XCTAssertEqual(hr.period(.recent)!.attempts[0].effectiveDayCount, 4)
        XCTAssertEqual(hr.period(.recent)!.attempts[0].cellCount, 32)
        let primary = hr.period(.primary)!
        let longTerm = hr.period(.longTerm)!
        XCTAssertNotNil(primary.score)
        XCTAssertNotNil(longTerm.score)
        XCTAssertEqual(primary.selectedIndex, 0)
        XCTAssertEqual(longTerm.selectedIndex, 0)
        XCTAssertEqual(primary.selectedWindow!.effectiveDayCount, 13)
        XCTAssertEqual(primary.selectedWindow!.cellCount, 104)
        XCTAssertEqual(longTerm.selectedWindow!.effectiveDayCount, 13)
        XCTAssertEqual(longTerm.selectedWindow!.cellCount, 104)
        XCTAssertEqual(primary.normalizedWeight!, 0.6, accuracy: 1e-12)
        XCTAssertEqual(longTerm.normalizedWeight!, 0.4, accuracy: 1e-12)
        XCTAssertEqual(primary.contribution! + longTerm.contribution!, hr.periodScore!, accuracy: 1e-9)
        XCTAssertEqual(hr.completeness, 0.5, accuracy: 1e-12)
        XCTAssertEqual(hr.availablePeriodWeightSum, 0.5, accuracy: 1e-12)
        XCTAssertEqual(hr.periodScore!, 50, accuracy: 1e-6)
    }

    func testZeroScoreAtMedianIsCenteredAndSimilar() {
        let report = legacyAssess(observations: heartRateBase(anchorValue: 60), asOf: asOf, calendar: calendar)
        XCTAssertEqual(report.score!, 0, accuracy: 1e-12)
        XCTAssertEqual(report.band, .similar)
        XCTAssertEqual(report.direction, .centered)
        XCTAssertEqual(report.metricResult(for: .heartRate)!.period(.recent)!.selectedWindow!.direction, .centered)
    }

    // MARK: - 排除与指标范围

    func testConfirmedExclusionRemovesFromAllSixWindowsButDoesNotEraseCurrentReading() {
        var observations = heartRateBase(anchorValue: 89.652)
        observations += sdnnBase(anchorValue: 69.70589532191647)
        // 排除 D−1 的一天（含 HR 8 格 + SDNN 2 格），并覆盖当前锚点时间。
        let exclusionStart = moment(daysAgo: 1, minuteOfDay: 0)
        let exclusion = BaselineExcludedInterval(
            id: "exercise-1", kind: .confirmedExercise,
            start: exclusionStart, end: asOf, confirmedAt: asOf.addingTimeInterval(-60)
        )
        let report = legacyAssess(
            observations: observations, asOf: asOf, calendar: calendar, confirmedExclusions: [exclusion]
        )
        let hr = report.metricResult(for: .heartRate)!
        // HR 7 天剩 4 个有效日（<5），30/90 也不够 7 日。
        XCTAssertEqual(hr.period(.recent)!.attempts[0].effectiveDayCount, 4)
        XCTAssertNil(hr.periodScore)
        // SDNN 7 天剩 3 个有效日（<4）。
        XCTAssertEqual(report.metricResult(for: .hrvSDNN)!.period(.recent)!.attempts[0].effectiveDayCount, 3)
        XCTAssertNil(report.metricResult(for: .hrvSDNN)!.periodScore)
        XCTAssertGreaterThan(report.excludedObservationCount, 0)
        // 当前状态评分仍使用锚点样本本身（最新读数不被排除）。
        XCTAssertEqual(hr.latestSampleID, "hr-anchor")
        XCTAssertTrue(hr.isFresh)
        XCTAssertEqual(hr.freshSampleCount, 1)
    }

    /// 保留旧版睡眠排除范围：睡眠只排 7 天最近窗；运动/生病仍排全部六条动态基线窗口。
    func testSleepExclusionKeepsThirtyAndNinetyDayWindowsWhileExerciseAndIllnessExcludeAllLookbacks() {
        let observations = alternating(
            metric: .heartRate,
            daysAgo: Array(1...7),
            cellsPerDay: Array(repeating: 10, count: 7),
            startMinute: 660
        ) + [observe("hr-anchor", value: 89.652, at: asOf)]
        let start = moment(daysAgo: 1, minuteOfDay: 0)
        let confirmedAt = asOf.addingTimeInterval(-60)

        let baseline = legacyAssess(
            observations: observations, asOf: asOf, calendar: calendar
        )
        let baselineHR = baseline.metricResult(for: .heartRate)!
        for lookback in [BaselineLookback.recent, .primary, .longTerm] {
            XCTAssertNotNil(baselineHR.period(lookback)?.score, "对照：\(lookback) 应可用")
        }

        for kind in [BaselineExclusionKind.confirmedExercise, .confirmedIllness] {
            let exclusion = BaselineExcludedInterval(
                id: "all-six-\(kind.rawValue)", kind: kind,
                start: start, end: asOf, confirmedAt: confirmedAt
            )
            let report = legacyAssess(
                observations: observations, asOf: asOf, calendar: calendar,
                confirmedExclusions: [exclusion]
            )
            let hr = report.metricResult(for: .heartRate)!
            XCTAssertEqual(hr.period(.recent)?.selectedWindow?.effectiveDayCount, 6)
            XCTAssertNotNil(hr.period(.recent)?.score, "排除后最近窗 6 日仍达 5 日门槛")
            XCTAssertNil(hr.period(.primary)?.score, "\(kind.rawValue) 应排除 30 天窗并使有效日 6 < 7")
            XCTAssertNil(hr.period(.longTerm)?.score, "\(kind.rawValue) 应排除 90 天窗并使有效日 6 < 7")
            XCTAssertEqual(hr.period(.primary)?.attempts[0].effectiveDayCount, 6)
            XCTAssertEqual(hr.period(.longTerm)?.attempts[0].effectiveDayCount, 6)
        }

        let sleep = BaselineExcludedInterval(
            id: "sleep-recent-only", kind: .confirmedSleep,
            start: start, end: asOf, confirmedAt: confirmedAt
        )
        let sleepReport = legacyAssess(
            observations: observations, asOf: asOf, calendar: calendar,
            confirmedExclusions: [sleep]
        )
        let sleepHR = sleepReport.metricResult(for: .heartRate)!
        XCTAssertEqual(sleepHR.period(.recent)?.selectedWindow?.effectiveDayCount, 6)
        XCTAssertNotNil(sleepHR.period(.recent)?.score)
        XCTAssertEqual(sleepHR.period(.primary)?.selectedWindow?.effectiveDayCount, 7)
        XCTAssertEqual(sleepHR.period(.longTerm)?.selectedWindow?.effectiveDayCount, 7)
        XCTAssertNotNil(sleepHR.period(.primary)?.score, "睡眠不得排除 30 天窗")
        XCTAssertNotNil(sleepHR.period(.longTerm)?.score, "睡眠不得排除 90 天窗")
    }

    func testExclusionOnlyAppliesOnceConfirmedAndNeverBeforeAsOf() {
        let observations = heartRateBase(anchorValue: 89.652)
        let exclusion = BaselineExcludedInterval(
            id: "future-confirm", kind: .confirmedExercise,
            start: moment(daysAgo: 1, minuteOfDay: 0), end: asOf,
            confirmedAt: asOf.addingTimeInterval(1)
        )
        let report = legacyAssess(
            observations: observations, asOf: asOf, calendar: calendar, confirmedExclusions: [exclusion]
        )
        XCTAssertEqual(report.excludedObservationCount, 0)
        XCTAssertEqual(report.metricResult(for: .heartRate)!.period(.recent)!.attempts[0].cellCount, 40)
        XCTAssertNotNil(report.score)
    }

    func testRMSSDAndOtherMetricsNeverEnterScore() {
        var observations = heartRateBase(anchorValue: 104.478) + sdnnBase(anchorValue: 69.70589532191647)
        observations.append(observe("rmssd-outlier", metric: .hrvRMSSD, value: 400, at: asOf))
        observations.append(observe("resp-outlier", metric: .respiratoryRate, value: 40, at: asOf))
        let report = legacyAssess(observations: observations, asOf: asOf, calendar: calendar)
        XCTAssertEqual(report.metricResults.map(\.metric), [.heartRate, .hrvSDNN])
        XCTAssertEqual(report.score!, 54, accuracy: 1e-6)
        XCTAssertFalse(report.metricResults.contains { $0.metric == .hrvRMSSD })
    }

    func testResultVersionIsStableAndChangesWithInput() {
        let first = legacyAssess(observations: heartRateBase(anchorValue: 89.652), asOf: asOf, calendar: calendar)
        let same = legacyAssess(observations: heartRateBase(anchorValue: 89.652), asOf: asOf, calendar: calendar)
        let changed = legacyAssess(observations: heartRateBase(anchorValue: 90), asOf: asOf, calendar: calendar)
        XCTAssertEqual(first.resultVersion, same.resultVersion)
        XCTAssertNotEqual(first.resultVersion, changed.resultVersion)
        XCTAssertTrue(first.resultVersion.hasPrefix("deviation-score-v1-"))
    }
}
