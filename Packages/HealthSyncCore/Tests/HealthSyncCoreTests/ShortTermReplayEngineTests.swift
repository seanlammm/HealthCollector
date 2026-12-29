import XCTest
@testable import HealthSyncCore
import Foundation

/// 合成样本只覆盖回放规则边界，不是真实设备数据。
 enum ShortTermReplayFixture {
    static let zoneID = "Asia/Shanghai"
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zoneID)!
        return calendar
    }
    static let anchor: Date = calendar.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 12))!
    static let arrival: Date = anchor.addingTimeInterval(300)

    static func hr(_ id: String, _ value: Double, at when: Date, arrival: Date? = ShortTermReplayFixture.arrival, ended: Date? = nil) -> ShortTermReplayObservation {
        ShortTermReplayObservation(id: id, metric: "heartRate", value: value, unit: "count/min", sampledAt: when, sampleEndedAt: ended, arrivalAt: arrival, quality: "accepted")
    }
    static func sdnn(_ id: String, _ value: Double, at when: Date, arrival: Date? = ShortTermReplayFixture.arrival, ended: Date? = nil) -> ShortTermReplayObservation {
        ShortTermReplayObservation(id: id, metric: "hrvSDNN", value: value, unit: "ms", sampledAt: when, sampleEndedAt: ended, arrivalAt: arrival, quality: "accepted")
    }

    /// 过去 8 个完整自然日，每日 5 个 5min 格，每格一个值。
    static func baselineRows() -> [ShortTermReplayObservation] {
        let hrValues: [Double] = [60, 62, 64, 66, 68]
        let sdnnValues: [Double] = [40, 44, 48, 52, 56]
        let offsets = [-50, -40, -30, -20, -10]
        var rows: [ShortTermReplayObservation] = []
        for daysAgo in 1...8 {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: anchor)!
            for (index, offset) in offsets.enumerated() {
                let when = day.addingTimeInterval(TimeInterval(offset * 60))
                rows.append(hr("hr-history-\(daysAgo)-\(index)", hrValues[index], at: when))
                rows.append(sdnn("sdnn-history-\(daysAgo)-\(index)", sdnnValues[index], at: when))
            }
        }
        return rows
    }

    /// 12:00 的 HR 为 74、SDNN 为 58；短期 HR 中位 70，SDNN 中位 52。
    static func completeRows() -> [ShortTermReplayObservation] {
        var rows = baselineRows()
        rows.append(contentsOf: [
            hr("hr-anchor", 74, at: anchor),
            sdnn("sdnn-anchor", 58, at: anchor),
            hr("hr-ref-1", 70, at: anchor.addingTimeInterval(-25 * 60)),
            hr("hr-ref-2", 70, at: anchor.addingTimeInterval(-20 * 60)),
            hr("hr-ref-3", 70, at: anchor.addingTimeInterval(-15 * 60)),
            sdnn("sdnn-ref-1", 52, at: anchor.addingTimeInterval(-120 * 60)),
            sdnn("sdnn-ref-2", 52, at: anchor.addingTimeInterval(-90 * 60)),
            sdnn("sdnn-ref-3", 52, at: anchor.addingTimeInterval(-60 * 60)),
        ])
        return rows
    }

    static func input(
        rows: [ShortTermReplayObservation] = completeRows(),
        exclusions: [ShortTermReplayExclusion] = [],
        timeZone: String? = zoneID,
        rulesVersion: String = "011r-2-synthetic"
    ) -> ShortTermReplayInput {
        ShortTermReplayInput(timeZone: timeZone, rulesVersion: rulesVersion, observations: rows, confirmedExclusions: exclusions)
    }
}

final class ShortTermReplayEngineTests: XCTestCase {
    func testWeightedBaselineUsesAvailablePeriods() {
        XCTAssertEqual(ShortTermReplayMath.weightedBaseline(recent: 70, primary: 80)!, 74, accuracy: 1e-12)
        XCTAssertEqual(ShortTermReplayMath.weightedBaseline(recent: 70, primary: nil), 70)
        XCTAssertEqual(ShortTermReplayMath.weightedBaseline(recent: nil, primary: 80), 80)
        XCTAssertNil(ShortTermReplayMath.weightedBaseline(recent: nil, primary: nil))
        XCTAssertNil(ShortTermReplayMath.weightedBaseline(recent: .infinity, primary: 80))
    }

    func testDirectionalDeviationSixBranches() {
        // 同向：短期偏离 / 基线偏离谁更小取谁；反向、零、非有限值均为 0。
        XCTAssertEqual(ShortTermReplayMath.directionalDeviation(value: 74, shortReference: 66, baselineMedian: 60), 8)
        XCTAssertEqual(ShortTermReplayMath.directionalDeviation(value: 74, shortReference: 70, baselineMedian: 64), 4)
        XCTAssertEqual(ShortTermReplayMath.directionalDeviation(value: 54, shortReference: 60, baselineMedian: 70), 6)
        XCTAssertEqual(ShortTermReplayMath.directionalDeviation(value: 70, shortReference: 64, baselineMedian: 72), 0)
        XCTAssertEqual(ShortTermReplayMath.directionalDeviation(value: 64, shortReference: 64, baselineMedian: 60), 0)
        XCTAssertEqual(ShortTermReplayMath.directionalDeviation(value: .nan, shortReference: 64, baselineMedian: 60), 0)
    }

    func testShortTermScoreBoundaryAndMADGuard() {
        XCTAssertEqual(ShortTermReplayMath.shortTermScore(distance: 0, mad: 4), 0)
        XCTAssertEqual(ShortTermReplayMath.shortTermScore(distance: 4, mad: 4)!, 100 / (1 + pow(1.4826, 2)), accuracy: 1e-12)
        XCTAssertEqual(ShortTermReplayMath.shortTermScore(distance: 1e200, mad: 4), 100)
        XCTAssertNil(ShortTermReplayMath.shortTermScore(distance: 4, mad: 0))
        XCTAssertNil(ShortTermReplayMath.shortTermScore(distance: 4, mad: -1))
        XCTAssertNil(ShortTermReplayMath.shortTermScore(distance: .infinity, mad: 4))
    }

    func testUpsideArithmeticAndSingleMetricCap() {
        for (gain, raw) in [(5, 78.0), (10, 82.0), (15, 86.0)] {
            XCTAssertEqual(ShortTermReplayMath.metricRawScore(base: 74, shortScore: 80, upsidePoints: gain)!, raw, accuracy: 1e-12)
            XCTAssertEqual(ShortTermReplayMath.cappedMetricScore(raw: raw)!, raw, accuracy: 1e-12)
        }
        XCTAssertEqual(ShortTermReplayMath.metricRawScore(base: 96, shortScore: 100, upsidePoints: 10)!, 106, accuracy: 1e-12)
        XCTAssertEqual(ShortTermReplayMath.cappedMetricScore(raw: 106)!, 100)
        XCTAssertEqual(ShortTermReplayMath.metricRawScore(base: 74, shortScore: nil, upsidePoints: 15)!, 74)
        XCTAssertEqual(ShortTermReplayMath.cappedMetricScore(raw: 100)!, 100)
        XCTAssertEqual(ShortTermReplayMath.cappedMetricScore(raw: 60)!, 60)
        XCTAssertNil(ShortTermReplayMath.metricRawScore(base: .nan, shortScore: nil, upsidePoints: 10))
    }

    func testRejectsUnsupportedSchemaTimeZoneAndRules() {
        XCTAssertThrowsError(try ShortTermReplayEngine.replay(ShortTermReplayInput(schemaVersion: 2, timeZone: ShortTermReplayFixture.zoneID, rulesVersion: "r", observations: []))) {
            XCTAssertEqual($0 as? ShortTermReplayError, .unsupportedSchemaVersion)
        }
        XCTAssertThrowsError(try ShortTermReplayEngine.replay(ShortTermReplayFixture.input(timeZone: nil, rulesVersion: "r"))) {
            XCTAssertEqual($0 as? ShortTermReplayError, .missingTimeZone)
        }
        XCTAssertThrowsError(try ShortTermReplayEngine.replay(ShortTermReplayFixture.input(timeZone: "Mars/Olympus", rulesVersion: "r"))) {
            XCTAssertEqual($0 as? ShortTermReplayError, .invalidTimeZone)
        }
        XCTAssertThrowsError(try ShortTermReplayFixture.input(rulesVersion: "  ").replay()) {
            XCTAssertEqual($0 as? ShortTermReplayError, .emptyRulesVersion)
        }
        XCTAssertNoThrow(try ShortTermReplayFixture.input(timeZone: nil, rulesVersion: "r").replay(timeZoneOverride: ShortTermReplayFixture.zoneID))
    }

    func testCompleteFixtureScoresPreferredWindowsAndPreservesR1() throws {
        let fixture = ShortTermReplayFixture.completeRows()
        let report = try ShortTermReplayFixture.input(rows: fixture).replay()
        // r1 对照不是重写：同一批可见输入直接调用现行引擎应得到相同分档。
        let baseline = fixture.compactMap { row -> BaselineObservation? in
            guard let arrival = row.arrivalAt, row.quality == "accepted" else { return nil }
            return BaselineObservation(id: row.id, metric: row.metric == "heartRate" ? .heartRate : .hrvSDNN, value: row.value, unit: row.unit, sampledAt: row.sampledAt, sampleEndedAt: row.sampleEndedAt ?? row.sampledAt, arrivalAt: arrival, quality: .accepted)
        }
        let oracle = DeviationScoreEngine.assess(observations: baseline, asOf: ShortTermReplayFixture.arrival, calendar: ShortTermReplayFixture.calendar)
        XCTAssertEqual(report.primary.judgmentPointCountForTest, 1)
        XCTAssertEqual(report.primary.rowCount, fixture.count)
        let hr = try XCTUnwrap(report.primary.metrics.first { $0.metric == .heartRate })
        let sdnn = try XCTUnwrap(report.primary.metrics.first { $0.metric == .hrvSDNN })
        XCTAssertEqual(hr.judgmentPointCount, 1)
        XCTAssertEqual(hr.preferredWindowMinutes, 30)
        XCTAssertEqual(sdnn.preferredWindowMinutes, 240)
        for summary in [hr, sdnn] {
            for window in summary.windows {
                XCTAssertEqual(window.judgmentPointCount, 1)
                XCTAssertEqual(window.validZeroShortScoreCount, 0)
                XCTAssertEqual(window.missingReasons.map(\.reason), [.baselineUnavailable, .insufficientReference])
                XCTAssertEqual(window.missingReasons.map(\.count), [0, 1 - (window.thresholdMetCount == 1 ? 1 : 0)])
            }
        }
        let hr15 = try XCTUnwrap(hr.windows.first { $0.windowMinutes == 15 })
        XCTAssertEqual(hr15.thresholdMetCount, 0)
        XCTAssertEqual(hr15.shortTermScoredCount, 0)
        XCTAssertEqual(hr15.missingReasons.first { $0.reason == .insufficientReference }?.count, 1)
        for minutes in [30, 60] {
            let window = try XCTUnwrap(hr.windows.first { $0.windowMinutes == minutes })
            XCTAssertEqual(window.thresholdMetCount, 1)
            XCTAssertEqual(window.shortTermScoredCount, 1)
            XCTAssertEqual(window.referenceCountDistribution.threeOrMore, 1)
        }
        for minutes in [120, 240, 360] {
            let window = try XCTUnwrap(sdnn.windows.first { $0.windowMinutes == minutes })
            XCTAssertEqual(window.thresholdMetCount, 1)
            XCTAssertEqual(window.shortTermScoredCount, 1)
            XCTAssertEqual(window.referenceCountDistribution.threeOrMore, 1)
        }
        XCTAssertEqual(report.primary.composite.judgmentPointCount, 1)
        XCTAssertEqual(report.primary.composite.scoredCount, 1)
        XCTAssertEqual(report.primary.composite.r1ScoredCount, 1)
        XCTAssertEqual(report.primary.composite.r1ScoredRate, 1)
        XCTAssertEqual(report.primary.upside.map(\.upsidePoints), [5, 10, 15])
        XCTAssertEqual(report.primary.candidates.map(\.variant), [.u5, .u10, .u15, .r1])
        let r1Candidate = try XCTUnwrap(report.primary.candidates.last)
        let expectedR1TriggerCount = oracle.band == .obvious ? 1 : 0
        XCTAssertEqual(r1Candidate.existingR1Count, expectedR1TriggerCount)
        XCTAssertEqual(r1Candidate.recoverySignalCount, 0)
        XCTAssertEqual(r1Candidate.totalCount, expectedR1TriggerCount)
        for entry in report.primary.upside {
            XCTAssertEqual(entry.singleMetricScoredCount, 2)
            XCTAssertEqual(entry.compositeScoredCount, 1)
            XCTAssertEqual(entry.compositeScoreDistribution.total, 1)
            // 合成 HR 基线 MAD=2、基础约 91.9；仅 U15 的 HR 单指标原始分超过 100 并被封顶。
            XCTAssertEqual(entry.singleMetricCappedCount, entry.upsidePoints == 15 ? 1 : 0)
            XCTAssertEqual(entry.singleMetricRawScoreOver100Count, entry.upsidePoints == 15 ? 1 : 0)
        }
        XCTAssertNotNil(oracle.score)
        XCTAssertEqual(report.primary.composite.r1ScoredCount, oracle.score == nil ? 0 : 1)
        let r1Distribution = report.primary.composite.r1ScoreDistribution
        XCTAssertEqual(r1Distribution.below60 + r1Distribution.from60ToUnder80 + r1Distribution.atLeast80, 1)
        let bandIndex: Int = oracle.band == .obvious ? 2 : (oracle.band == .mild ? 1 : 0)
        XCTAssertEqual([r1Distribution.below60, r1Distribution.from60ToUnder80, r1Distribution.atLeast80][bandIndex], 1)
    }

    func testSingleSDNNReferenceIsCountedAndStillScored() throws {
        let rows = ShortTermReplayFixture.completeRows().filter { !$0.id.hasPrefix("sdnn-ref-") || $0.id == "sdnn-ref-3" }
        let report = try ShortTermReplayFixture.input(rows: rows).replay()
        let sdnn = try XCTUnwrap(report.primary.metrics.first { $0.metric == .hrvSDNN })
        for window in sdnn.windows {
            XCTAssertEqual(window.thresholdMetCount, 1)
            XCTAssertEqual(window.shortTermScoredCount, 1)
            XCTAssertEqual(window.singleReferenceCount, 1)
            XCTAssertEqual(window.referenceCountDistribution.one, 1)
        }
        for entry in report.primary.upside {
            XCTAssertEqual(entry.singleMetricScoredCount, 2)
        }
    }

    func testHRReadingsInSameFiveMinuteCellDoNotMeetThreshold() throws {
        var rows = ShortTermReplayFixture.completeRows()
        rows.removeAll { $0.id == "hr-ref-3" }
        for index in 0..<8 {
            rows.append(ShortTermReplayFixture.hr("hr-same-cell-\(index)", 70, at: ShortTermReplayFixture.anchor.addingTimeInterval(-25 * 60 + TimeInterval(index * 15))))
        }
        // 11:35 与 11:35:15..11:36:45 大多仍在同一个 5 分钟格，仅 11:40 为第二格。
        let report = try ShortTermReplayFixture.input(rows: rows).replay()
        let hr = try XCTUnwrap(report.primary.metrics.first { $0.metric == .heartRate })
        for minutes in [15, 30] {
            let window = try XCTUnwrap(hr.windows.first { $0.windowMinutes == minutes })
            XCTAssertEqual(window.thresholdMetCount, 0)
            XCTAssertEqual(window.shortTermScoredCount, 0)
            XCTAssertEqual(window.missingReasons.first { $0.reason == .insufficientReference }?.count, 1)
        }
    }

    func testMissingArrivalStaysSeparateAndDoesNotLeakIntoPrimary() throws {
        let complete = ShortTermReplayFixture.completeRows()
        let baselineReport = try ShortTermReplayFixture.input(rows: complete).replay()
        var mixed = complete
        mixed.append(ShortTermReplayFixture.sdnn("sdnn-no-arrival", 999, at: ShortTermReplayFixture.anchor.addingTimeInterval(-60 * 60), arrival: nil))
        let report = try ShortTermReplayFixture.input(rows: mixed).replay()
        XCTAssertEqual(report.accounting.primaryEligibleRowCount, complete.count)
        XCTAssertEqual(report.accounting.missingArrivalRowCount, 1)
        XCTAssertEqual(report.accounting.inputRowCount, complete.count + 1)
        XCTAssertEqual(report.primary.rowCount, complete.count)
        XCTAssertEqual(report.primary.metrics, baselineReport.primary.metrics)
        XCTAssertEqual(report.primary.composite, baselineReport.primary.composite)
        XCTAssertEqual(report.primary.upside, baselineReport.primary.upside)
        XCTAssertEqual(report.primary.candidates, baselineReport.primary.candidates)
        XCTAssertEqual(report.primary.isSimulated, false)
        XCTAssertEqual(report.simulatedMissingArrival.isSimulated, true)
        XCTAssertEqual(report.simulatedMissingArrival.rowCount, 1)
        XCTAssertEqual(report.simulatedMissingArrival.composite.scoredCount, 0)
        // 模拟档仅包含缺失到达时间的行：它在自己的 sampledAt 触发一个无法计分的 SDNN 判定。
        XCTAssertEqual(report.simulatedMissingArrival.metrics.map(\.judgmentPointCount), [0, 1])
    }

    func testSampleArrivingAfterJudgmentIsNotUsedInPrimary() throws {
        let complete = ShortTermReplayFixture.completeRows()
        let baselineReport = try ShortTermReplayFixture.input(rows: complete).replay()
        var withLateRow = complete
        withLateRow.append(ShortTermReplayFixture.hr("hr-late", 999, at: ShortTermReplayFixture.anchor.addingTimeInterval(-5 * 60), arrival: ShortTermReplayFixture.arrival.addingTimeInterval(1)))
        let report = try ShortTermReplayFixture.input(rows: withLateRow).replay()
        XCTAssertEqual(report.primary.metrics, baselineReport.primary.metrics)
        XCTAssertEqual(report.primary.composite, baselineReport.primary.composite)
        XCTAssertEqual(report.primary.upside, baselineReport.primary.upside)
        XCTAssertEqual(report.primary.candidates, baselineReport.primary.candidates)
        // rowCount 是纳入主档的准备行数；晚到行在判定时刻之后，未改变判定分布。
        XCTAssertEqual(report.primary.rowCount, complete.count + 1)
        XCTAssertEqual(report.accounting.primaryEligibleRowCount, complete.count + 1)
    }

    func testRejectedInvalidAndUnitPreflightAreCountedButNotScored() throws {
        var rows = ShortTermReplayFixture.completeRows()
        rows.append(ShortTermReplayObservation(id: "rejected", metric: "heartRate", value: 999, unit: "count/min", sampledAt: ShortTermReplayFixture.anchor, arrivalAt: ShortTermReplayFixture.arrival, quality: "rejected"))
        rows.append(ShortTermReplayObservation(id: "bad-unit", metric: "heartRate", value: 999, unit: "kg", sampledAt: ShortTermReplayFixture.anchor, arrivalAt: ShortTermReplayFixture.arrival, quality: "accepted"))
        rows.append(ShortTermReplayObservation(id: "bad-quality", metric: "heartRate", value: 999, unit: "count/min", sampledAt: ShortTermReplayFixture.anchor, arrivalAt: ShortTermReplayFixture.arrival, quality: "maybe"))
        rows.append(ShortTermReplayObservation(id: "bad-arrival", metric: "heartRate", value: 999, unit: "count/min", sampledAt: ShortTermReplayFixture.anchor, arrivalAt: ShortTermReplayFixture.anchor.addingTimeInterval(-1), quality: "accepted"))
        rows.append(ShortTermReplayObservation(id: "bad-ended", metric: "heartRate", value: 999, unit: "count/min", sampledAt: ShortTermReplayFixture.anchor, sampleEndedAt: ShortTermReplayFixture.anchor.addingTimeInterval(-1), arrivalAt: ShortTermReplayFixture.arrival, quality: "accepted"))
        let report = try ShortTermReplayFixture.input(rows: rows).replay()
        XCTAssertEqual(report.accounting.rejectedRowCount, 1)
        XCTAssertEqual(report.accounting.invalidRowCount, 2)
        XCTAssertEqual(report.accounting.arrivalBeforeSampleRowCount, 1)
        XCTAssertEqual(report.accounting.endedBeforeSampledRowCount, 1)
        XCTAssertEqual(report.accounting.primaryEligibleRowCount, ShortTermReplayFixture.completeRows().count)
        let baselineReport = try ShortTermReplayFixture.input().replay()
        XCTAssertEqual(report.primary.metrics, baselineReport.primary.metrics)
        XCTAssertEqual(report.primary.composite, baselineReport.primary.composite)
    }

    func testPrimaryZeroMADFallsBackToRecentBandMADAndKeepsAvailableBase() throws {
        var rows = ShortTermReplayFixture.completeRows()
        let dayOffsets = [-50, -40, -30, -20, -10]
        // Older constant days make the 30-day cell distribution have MAD=0, while
        // the 7-day recent distribution still has HR MAD=2 and SDNN MAD=4.
        for daysAgo in 9...30 {
            let day = ShortTermReplayFixture.calendar.date(byAdding: .day, value: -daysAgo, to: ShortTermReplayFixture.anchor)!
            for (index, offset) in dayOffsets.enumerated() {
                let when = day.addingTimeInterval(TimeInterval(offset * 60))
                rows.append(ShortTermReplayFixture.hr("hr-old-\(daysAgo)-\(index)", 64, at: when))
                rows.append(ShortTermReplayFixture.sdnn("sdnn-old-\(daysAgo)-\(index)", 48, at: when))
            }
        }
        // Existing recent HR history has only 35 five-minute cells, below its 40-cell
        // threshold. Add four distinct earlier cells on each recent day. The resulting
        // 63 recent HR cells have median 64 and MAD 2; the older constant cells keep
        // the primary HR MAD at zero.
        let recentFillValues: [Double] = [60, 62, 64, 66]
        let recentFillOffsets = [-90, -80, -70, -60]
        for daysAgo in 1...7 {
            let day = ShortTermReplayFixture.calendar.date(byAdding: .day, value: -daysAgo, to: ShortTermReplayFixture.anchor)!
            for (index, offset) in recentFillOffsets.enumerated() {
                let when = day.addingTimeInterval(TimeInterval(offset * 60))
                rows.append(ShortTermReplayFixture.hr("hr-recent-fill-\(daysAgo)-\(index)", recentFillValues[index], at: when))
            }
        }
        let observations: [BaselineObservation] = rows.map { row in
            BaselineObservation(id: row.id, metric: row.metric == "heartRate" ? .heartRate : .hrvSDNN, value: row.value, unit: row.unit, sampledAt: row.sampledAt, sampleEndedAt: row.sampleEndedAt ?? row.sampledAt, arrivalAt: row.arrivalAt!, quality: .accepted)
        }
        let oracle = DeviationScoreEngine.assess(observations: observations, asOf: ShortTermReplayFixture.arrival, calendar: ShortTermReplayFixture.calendar)
        let report = try ShortTermReplayFixture.input(rows: rows).replay()
        let metricCases: [(BaselineMetric, ShortTermReplayMetric, Double, Double, Int)] = [
            (.heartRate, .heartRate, 74, 70, 30),
            (.hrvSDNN, .hrvSDNN, 58, 52, 240),
        ]
        var expectedRawOver100: [Int: Int] = [:]
        for (baselineMetric, replayMetric, value, reference, preferredMinutes) in metricCases {
            let result = try XCTUnwrap(oracle.metricResult(for: baselineMetric))
            let primary = try XCTUnwrap(result.period(.primary))
            let recent = try XCTUnwrap(result.period(.recent))
            XCTAssertNil(primary.selectedWindow)
            XCTAssertNil(primary.score)
            XCTAssertTrue(primary.failures.contains(.zeroMAD))
            XCTAssertTrue(primary.attempts.contains { $0.mad == 0 })
            let recentWindow = try XCTUnwrap(recent.selectedWindow)
            let expectedMedian = try XCTUnwrap(recentWindow.median)
            let expectedMAD = try XCTUnwrap(recentWindow.mad)
            XCTAssertGreaterThan(expectedMAD, 0)
            // Delta is zero for opposite signs; otherwise min of the two distances.
            let delta = value - expectedMedian
            let baselineDelta = value - expectedMedian
            let distance = delta * baselineDelta > 0 ? min(abs(value - reference), abs(baselineDelta)) : 0
            let base = try XCTUnwrap(ShortTermReplayMath.weightedBaseline(recent: recent.score, primary: primary.score))
            XCTAssertEqual(base, recent.score)
            let shortScore = try XCTUnwrap(ShortTermReplayMath.shortTermScore(distance: distance, mad: expectedMAD))
            let metric = try XCTUnwrap(report.primary.metrics.first { $0.metric == replayMetric })
            XCTAssertEqual(metric.judgmentPointCount, 1)
            let preferred = try XCTUnwrap(metric.windows.first { $0.windowMinutes == preferredMinutes })
            XCTAssertEqual(preferred.thresholdMetCount, 1)
            XCTAssertEqual(preferred.shortTermScoredCount, 1)
            XCTAssertEqual(preferred.validZeroShortScoreCount, 0)
            let allThresholdsStopped = metric.windows.first { $0.windowMinutes == 15 }
            if replayMetric == .heartRate {
                XCTAssertEqual(allThresholdsStopped?.shortTermScoredCount, 0)
                XCTAssertEqual(allThresholdsStopped?.missingReasons.first { $0.reason == .insufficientReference }?.count, 1)
                XCTAssertEqual(allThresholdsStopped?.missingReasons.first { $0.reason == .baselineUnavailable }?.count, 0)
            }
            let directional = ShortTermReplayMath.directionalDeviation(value: value, shortReference: reference, baselineMedian: expectedMedian)
            XCTAssertEqual(directional, distance, accuracy: 1e-12)
            for gain in [5, 10, 15] {
                let raw = try XCTUnwrap(ShortTermReplayMath.metricRawScore(base: base, shortScore: shortScore, upsidePoints: gain))
                if raw > 100 { expectedRawOver100[gain, default: 0] += 1 }
            }
        }
        XCTAssertEqual(report.primary.composite.scoredCount, 1)
        XCTAssertEqual(report.primary.composite.r1ScoredCount, 1)
        for entry in report.primary.upside {
            let expected = expectedRawOver100[entry.upsidePoints, default: 0]
            XCTAssertEqual(entry.singleMetricScoredCount, 2)
            XCTAssertEqual(entry.singleMetricRawScoreOver100Count, expected)
            XCTAssertEqual(entry.singleMetricCappedCount, expected)
        }
    }

    func testBothInvalidBaselinesSkipShortTermWithoutInventingBase() throws {
        // Both periods are zero-MAD. Existing assess has no 7/30 score for either
        // metric in that case; replay must not turn the skipped short term into zero.
        var rows: [ShortTermReplayObservation] = []
        let dayOffsets = [-50, -40, -30, -20, -10]
        for daysAgo in 1...30 {
            let day = ShortTermReplayFixture.calendar.date(byAdding: .day, value: -daysAgo, to: ShortTermReplayFixture.anchor)!
            for (index, offset) in dayOffsets.enumerated() {
                let when = day.addingTimeInterval(TimeInterval(offset * 60))
                rows.append(ShortTermReplayFixture.hr("hr-constant-\(daysAgo)-\(index)", 64, at: when))
                rows.append(ShortTermReplayFixture.sdnn("sdnn-constant-\(daysAgo)-\(index)", 48, at: when))
            }
        }
        rows.append(contentsOf: ShortTermReplayFixture.completeRows().filter { $0.sampledAt >= ShortTermReplayFixture.anchor.addingTimeInterval(-120 * 60) })
        let report = try ShortTermReplayFixture.input(rows: rows).replay()
        for metric in report.primary.metrics {
            XCTAssertEqual(metric.judgmentPointCount, 1)
            for window in metric.windows {
                // HR needs three distinct cells; only the 15-minute window has fewer
                // than three fixture references. SDNN needs one reading per window.
                let expectedThreshold = metric.metric == .heartRate && window.windowMinutes == 15 ? 0 : 1
                XCTAssertEqual(window.thresholdMetCount, expectedThreshold)
                XCTAssertEqual(window.shortTermScoredCount, 0)
                XCTAssertEqual(window.validZeroShortScoreCount, 0)
                XCTAssertEqual(window.missingReasons.first { $0.reason == .baselineUnavailable }?.count, 1)
                // Without a usable baseline, baselineUnavailable takes precedence even
                // when the reference threshold is also unmet.
                XCTAssertEqual(window.missingReasons.first { $0.reason == .insufficientReference }?.count, 0)
            }
        }
        XCTAssertEqual(report.primary.composite.scoredCount, 0)
        XCTAssertEqual(report.primary.composite.r1ScoredCount, 0)
        for entry in report.primary.upside {
            XCTAssertEqual(entry.singleMetricScoredCount, 0)
            XCTAssertEqual(entry.compositeScoredCount, 0)
        }
    }

    func testSameReadingResentWithLaterArrivalDoesNotCreateJudgmentOrCandidate() throws {
        let original = ShortTermReplayFixture.completeRows()
        let baseline = try ShortTermReplayFixture.input(rows: original).replay()
        var resent = original
        resent.append(ShortTermReplayFixture.hr("hr-anchor", 74, at: ShortTermReplayFixture.anchor, arrival: ShortTermReplayFixture.arrival.addingTimeInterval(600)))
        let report = try ShortTermReplayFixture.input(rows: resent).replay()
        XCTAssertEqual(report.primary.rowCount, baseline.primary.rowCount + 1)
        XCTAssertEqual(report.primary.metrics, baseline.primary.metrics)
        XCTAssertEqual(report.primary.composite, baseline.primary.composite)
        XCTAssertEqual(report.primary.upside, baseline.primary.upside)
        XCTAssertEqual(report.primary.candidates, baseline.primary.candidates)
        // A later genuine anchor still uses the original reading as history; the later
        // arrival duplicate is not a second reading or a second event.
        let futureSample = ShortTermReplayFixture.anchor.addingTimeInterval(20 * 60)
        let futureArrival = futureSample.addingTimeInterval(60)
        var controlWithFuture = original
        controlWithFuture.append(ShortTermReplayFixture.hr("hr-future-anchor", 76, at: futureSample, arrival: futureArrival))
        resent.append(ShortTermReplayFixture.hr("hr-future-anchor", 76, at: futureSample, arrival: futureArrival))
        let control = try ShortTermReplayFixture.input(rows: controlWithFuture).replay()
        let future = try ShortTermReplayFixture.input(rows: resent).replay()
        XCTAssertGreaterThan(future.primary.composite.judgmentPointCount, baseline.primary.composite.judgmentPointCount)
        XCTAssertEqual(future.primary.rowCount, control.primary.rowCount + 1)
        XCTAssertEqual(future.primary.metrics, control.primary.metrics)
        XCTAssertEqual(future.primary.composite, control.primary.composite)
        XCTAssertEqual(future.primary.upside, control.primary.upside)
        XCTAssertEqual(future.primary.candidates, control.primary.candidates)
    }

    func testActiveConfirmedExclusionsDoNotBecomeShortTermReferences() throws {
        let original = ShortTermReplayFixture.completeRows()
        let baseline = try ShortTermReplayFixture.input(rows: original).replay()
        let baselineSDNN = baseline.primary.metrics.first { $0.metric == .hrvSDNN }
        let underlyingR1 = baseline.primary.composite.r1ScoreDistribution
        for kind in BaselineExclusionKind.allCases {
            let exclusion = ShortTermReplayExclusion(
                id: "private-exclusion-\(kind.rawValue)", kind: kind,
                start: ShortTermReplayFixture.anchor.addingTimeInterval(-30 * 60),
                end: ShortTermReplayFixture.anchor,
                confirmedAt: ShortTermReplayFixture.arrival
            )
            let report = try ShortTermReplayFixture.input(rows: original, exclusions: [exclusion]).replay()
            let hr = try XCTUnwrap(report.primary.metrics.first { $0.metric == .heartRate })
            XCTAssertEqual(hr.judgmentPointCount, 1, "\(kind)")
            for window in hr.windows {
                // All three HR references at -25/-20/-15 minutes are excluded.
                XCTAssertEqual(window.thresholdMetCount, 0, "\(kind)")
                XCTAssertEqual(window.shortTermScoredCount, 0, "\(kind)")
                XCTAssertEqual(window.referenceCountDistribution.zero, 1, "\(kind)")
                XCTAssertEqual(window.missingReasons.first { $0.reason == .insufficientReference }?.count, 1, "\(kind)")
                XCTAssertEqual(window.missingReasons.first { $0.reason == .baselineUnavailable }?.count, 0, "\(kind)")
            }
            XCTAssertEqual(report.primary.activeExclusionCount, 1, "\(kind)")
            XCTAssertEqual(report.primary.metrics.first { $0.metric == .hrvSDNN }, baselineSDNN, "\(kind)")
            XCTAssertEqual(report.primary.composite.scoredCount, 1, "\(kind)")
            XCTAssertEqual(report.primary.composite.r1ScoreDistribution, underlyingR1, "\(kind)")
        }
    }

    func testOnlyExclusionsConfirmedByJudgmentTimeAreAppliedToReferences() throws {
        let original = ShortTermReplayFixture.completeRows()
        let baseline = try ShortTermReplayFixture.input(rows: original).replay()
        let start = ShortTermReplayFixture.anchor.addingTimeInterval(-30 * 60)
        let end = ShortTermReplayFixture.anchor
        // Confirmation arrives one second after the judgment: no retroactive use.
        let futureConfirmed = ShortTermReplayExclusion(id: "future-confirmation", kind: .confirmedExercise, start: start, end: end, confirmedAt: ShortTermReplayFixture.arrival.addingTimeInterval(1))
        let futureReport = try ShortTermReplayFixture.input(rows: original, exclusions: [futureConfirmed]).replay()
        XCTAssertEqual(futureReport.primary.metrics, baseline.primary.metrics)
        XCTAssertEqual(futureReport.primary.composite, baseline.primary.composite)
        XCTAssertEqual(futureReport.primary.upside, baseline.primary.upside)
        XCTAssertEqual(futureReport.primary.activeExclusionCount, 0)
        // Confirmed exactly at the judgment time is inclusive.
        let atJudgment = ShortTermReplayExclusion(id: "at-judgment", kind: .confirmedExercise, start: start, end: end, confirmedAt: ShortTermReplayFixture.arrival)
        let activeReport = try ShortTermReplayFixture.input(rows: original, exclusions: [atJudgment]).replay()
        XCTAssertEqual(activeReport.primary.activeExclusionCount, 1)
        let hr = try XCTUnwrap(activeReport.primary.metrics.first { $0.metric == .heartRate })
        XCTAssertTrue(hr.windows.allSatisfy { $0.shortTermScoredCount == 0 })
        // Malformed interval start > end is never active, even with a past confirmation.
        let malformed = ShortTermReplayExclusion(id: "malformed", kind: .confirmedIllness, start: end, end: start, confirmedAt: ShortTermReplayFixture.arrival)
        let malformedReport = try ShortTermReplayFixture.input(rows: original, exclusions: [malformed]).replay()
        XCTAssertEqual(malformedReport.primary.metrics, baseline.primary.metrics)
        XCTAssertEqual(malformedReport.primary.activeExclusionCount, 0)
    }
}

private extension ShortTermReplayAggregate {
    var judgmentPointCountForTest: Int { composite.judgmentPointCount }
}

extension ShortTermReplayInput {
    func replay(timeZoneOverride: String? = nil) throws -> ShortTermReplayReport {
        try ShortTermReplayEngine.replay(self, timeZoneOverride: timeZoneOverride)
    }
}
