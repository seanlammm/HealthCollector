import XCTest
import HealthSyncCore
@testable import HealthCollector

final class DiagnosticDataTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        utcCalendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testCoverageSummaryUsesStatsDenominatorAndSeparatelyCountsUncoveredGaps() throws {
        let calendar = utcCalendar()
        let asOf = utcDate(2026, 12, 16, 10, 30)
        let startOfDay = calendar.startOfDay(for: asOf)
        let intervals = [
            PhoneStatusObservationInterval(start: startOfDay, end: startOfDay.addingTimeInterval(9 * 3600), status: .similar),
            PhoneStatusObservationInterval(start: startOfDay.addingTimeInterval(9 * 3600 + 900), end: startOfDay.addingTimeInterval(9 * 3600 + 1800), status: .obviousDeviation),
            PhoneStatusObservationInterval(start: startOfDay.addingTimeInterval(10 * 3600), end: startOfDay.addingTimeInterval(10 * 3600 + 900), status: .abstained),
        ]
        let data = try PhoneStatusDataBuilder.assemble(
            asOf: asOf,
            calendar: calendar,
            observations: [],
            intervals: intervals
        )
        let summary = DiagnosticDataBuilder.coverageSummary(from: data, period: .today)
        let stats = data.statistics(for: .today)
        XCTAssertEqual(summary.windowSeconds, 10.5 * 3600, accuracy: 0.5)
        XCTAssertEqual(summary.monitoredSeconds, 33300, accuracy: 0.5)
        XCTAssertEqual(summary.abstainedSeconds, 900, accuracy: 0.5)
        XCTAssertEqual(summary.missingSeconds, 3600, accuracy: 0.5)
        XCTAssertEqual(summary.coverageFraction, 33300.0 / 37800.0, accuracy: 0.0001)
        XCTAssertEqual(summary.gapCount, 3)
        XCTAssertEqual(summary.longestGapSeconds, 1800, accuracy: 0.5)
        XCTAssertEqual(summary.monitoredSeconds, stats.validMonitoredSeconds, accuracy: 0.5)
        XCTAssertEqual(summary.missingSeconds, stats.missingSeconds, accuracy: 0.5)
        XCTAssertEqual(summary.abstainedSeconds, stats.abstainedSeconds, accuracy: 0.5)
    }

    func testLatencyEnergyAndSyncMappingPreserveEmptyAndIncompleteMeanings() {
        let timing = CapabilityProbeTimingSummary(offsetsSeconds: [1, 2, 4])
        let latency = DiagnosticDataBuilder.latencySummary(timing: timing)
        XCTAssertEqual(latency.sampleCount, 3)
        XCTAssertEqual(latency.p50Seconds ?? -1, 2, accuracy: 0.001)
        XCTAssertEqual(latency.maxSeconds ?? -1, 4, accuracy: 0.001)

        let battery = CapabilityProbeBatterySummary(
            pointCount: 20,
            startPercent: 100,
            endPercent: 75,
            minPercent: 70,
            maxPercent: 100,
            dropPercent: 25,
            durationHours: 8,
            percentPointsPerHour: 3.125,
            lowPowerModePointCount: 0,
            note: "only UIDevice sampling"
        )
        let energy = DiagnosticDataBuilder.energySummary(battery: battery)
        XCTAssertEqual(energy.pointCount, 20)
        XCTAssertEqual(energy.startPercent, 100)
        XCTAssertEqual(energy.endPercent, 75)
        XCTAssertEqual(energy.dropPercent, 25)
        XCTAssertEqual(energy.percentPointsPerHour, 3.125)
        XCTAssertEqual(energy.lowPowerModePointCount, 0)
        XCTAssertEqual(DiagnosticDataBuilder.latencySummary(from: nil), .empty)
        XCTAssertEqual(DiagnosticDataBuilder.energySummary(from: nil), .empty)

        let snapshot = ExportWatchSyncSnapshot(
            contractVersion: 1,
            status: "pending",
            pendingBatchCount: 2,
            pendingSampleCount: 5,
            pendingBytes: 200,
            gapCount: 1,
            gapSamples: 3,
            rejectedBatchCount: 1,
            devices: []
        )
        let sync = DiagnosticDataBuilder.syncSummary(from: snapshot)
        XCTAssertFalse(sync.isComplete)
        XCTAssertEqual(sync.pendingBatchCount, 2)
        XCTAssertEqual(sync.pendingSampleCount, 5)
        XCTAssertEqual(sync.pendingBytes, 200)
        XCTAssertEqual(sync.gapCount, 1)
        XCTAssertEqual(sync.gapSamples, 3)
        XCTAssertEqual(sync.rejectedBatchCount, 1)
        XCTAssertEqual(sync.statusReasons, snapshot.statusReasons)
        XCTAssertFalse(sync.statusReasons.isEmpty)
    }

    func testSanitizedReportRetainsAggregatesButNotSampleIdentifiersAndRoundTripsFromFile() throws {
        let data = PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 10, 30))
        let replay = DiagnosticReplayEngine.replay(
            observations: data.observations.map { DiagnosticReplayObservation(observation: $0) },
            scope: .recent90Days,
            now: data.asOf,
            calendar: data.calendar,
            maximumEvaluationCount: 60
        )
        let ledger = DiagnosticExperimentLedger(updatedAt: data.asOf)
        let coverage = DiagnosticDataBuilder.coverageSummary(from: data, period: .today)
        let sync = DiagnosticSyncSummary(isComplete: false, pendingBatchCount: 1)
        let report = DiagnosticDataBuilder.sanitizedReport(
            generatedAt: data.asOf,
            appVersion: DataContract.appVersion,
            data: data,
            replay: replay,
            ledger: ledger,
            probeReport: nil,
            sync: sync,
            coverage: coverage
        )
        XCTAssertTrue(report.containsFixtureData)
        XCTAssertEqual(report.replay.pointCount, replay.points.count)
        XCTAssertEqual(report.replay.triggerEligibleCount, replay.triggerEligibleCount)
        let scoreReport = try XCTUnwrap(data.assessment.scoreReport)
        let scoreSummary = try XCTUnwrap(report.scoreReportSummary)
        XCTAssertEqual(scoreSummary.policyVersion, DeviationScorePolicy.current.policyVersion)
        XCTAssertEqual(scoreSummary.resultVersion, scoreReport.resultVersion)
        XCTAssertEqual(scoreSummary.metricResults.count, 2)
        XCTAssertEqual(scoreSummary.metricResults.flatMap(\.periods).flatMap(\.attempts).count,
                       scoreReport.metricResults.flatMap(\.periods).flatMap(\.attempts).count)
        let exportedWindows = scoreSummary.metricResults.flatMap(\.periods).flatMap(\.attempts)
        XCTAssertTrue(exportedWindows.contains { $0.score != nil })
        XCTAssertTrue(exportedWindows.allSatisfy { !$0.failures.isEmpty || $0.score != nil })
        XCTAssertEqual(scoreSummary.scoringLookbacks, [.recent, .primary], "导出应说明仅 7/30 两条计分基线")
        XCTAssertEqual(scoreSummary.shortTermRule, DeviationScorePolicy.current.shortTermRule)
        XCTAssertEqual(scoreSummary.hrvWeightCurve, DeviationScorePolicy.current.hrvWeightCurve)
        for (fact, original) in zip(scoreSummary.metricResults, scoreReport.metricResults) {
            XCTAssertEqual(fact.finalScore, original.finalScore, "导出应保留含实际短期加分的单指标最终分")
            XCTAssertEqual(fact.shortTerm?.referenceWindowMinutes, original.shortTerm?.referenceWindowMinutes)
            XCTAssertEqual(fact.shortTerm?.referenceCount, original.shortTerm?.referenceCount)
            XCTAssertEqual(fact.shortTerm?.baselineLookback, original.shortTerm?.baselineLookback)
            XCTAssertEqual(fact.shortTerm?.baselineMedian, original.shortTerm?.baselineMedian)
            XCTAssertEqual(fact.shortTerm?.baselineMAD, original.shortTerm?.baselineMAD)
            XCTAssertEqual(fact.shortTerm?.shortTermScore, original.shortTerm?.shortTermScore)
            XCTAssertEqual(fact.shortTerm?.appliedGain, original.shortTerm?.appliedGain)
            XCTAssertEqual(fact.shortTerm?.unavailableReason, original.shortTerm?.unavailableReason)
        }
        XCTAssertTrue(report.baselines.isEmpty, "011r-1 新导出只给六窗依据，不混入旧三基线")
        XCTAssertNil(report.baselineReconciliation, "011r-1 新导出不混入旧 011o 对账")
        XCTAssertEqual(report.judgments.pointCount, replay.points.count)
        XCTAssertEqual(report.judgments.scoreAvailablePointCount,
                       replay.points.filter { $0.scoreReport?.isAvailable == true }.count)
        XCTAssertEqual(report.coverage.monitoredSeconds, coverage.monitoredSeconds)

        let encoded = try HealthSyncJSON.encode(report)
        let text = String(decoding: encoded, as: UTF8.self)
        for id in data.observations.map(\.id) {
            XCTAssertFalse(text.contains(id), "脱敏摘要不应包含样本标识：\(id)")
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["observations"])
        XCTAssertNil(object["timeline"])
        XCTAssertNil(object["ratings"])
        for key in ["latestSampleID", "participantSampleIDs", "participantWindowIDs", "resultID"] {
            XCTAssertFalse(text.contains("\"\(key)\"") , "脱敏评分导出不应包含标识字段：\(key)")
        }
        XCTAssertFalse(text.contains("anchorSampleID"), "短期事实只留采样时刻，不导出参与样本标识")
        XCTAssertTrue(text.contains("\"finalScore\""))
        XCTAssertTrue(text.contains("\"shortTerm\""))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("011i-diagnostic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try DiagnosticDataBuilder.writeSanitizedReport(report, directory: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let readBack = try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: Data(contentsOf: url))
        XCTAssertEqual(readBack, report)
    }
}
