import XCTest
@testable import HealthSyncCore
import Foundation

final class ShortTermReplayReportTests: XCTestCase {
    func testInputDecodingKeepsUnknownArrivalAndCountsMalformedRows() throws {
        let json = """
        {
          "schemaVersion": 1,
          "timeZone": "Asia/Shanghai",
          "rulesVersion": "synthetic",
          "observations": [
            {"id":"missing","metric":"heartRate","value":60,"unit":"count/min","sampledAt":1000},
            {"id":"null-arrival","metric":"hrvSDNN","value":50,"unit":"ms","sampledAt":2000,"arrivalAt":null},
            {"id":"explicit","metric":"heartRate","value":61,"unit":"count/min","sampledAt":3000,"arrivalAt":3005},
            {"id":"bad-value","metric":"heartRate","value":"private-bad","unit":"count/min","sampledAt":4000},
            {"id":"bad-date","metric":"heartRate","value":62,"unit":"count/min","sampledAt":"private-date"}
          ]
        }
        """
        let decoded = try JSONDecoder().decode(ShortTermReplayInput.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.undecodableObservationCount, 2)
        XCTAssertEqual(decoded.observations.map(\.id), ["missing", "null-arrival", "explicit"])
        XCTAssertNil(decoded.observations[0].arrivalAt)
        XCTAssertNil(decoded.observations[1].arrivalAt)
        XCTAssertEqual(decoded.observations[2].arrivalAt, Date(timeIntervalSinceReferenceDate: 3005))
        let report = try ShortTermReplayEngine.replay(decoded)
        XCTAssertEqual(report.accounting.inputRowCount, 5)
        XCTAssertEqual(report.accounting.invalidRowCount, 2)
        XCTAssertEqual(report.accounting.primaryEligibleRowCount, 1)
        XCTAssertEqual(report.accounting.missingArrivalRowCount, 2)
        XCTAssertEqual(report.primary.rowCount, 1)
        XCTAssertEqual(report.simulatedMissingArrival.rowCount, 2)
        let data = try JSONEncoder().encode(report)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("private-bad"))
        XCTAssertFalse(text.contains("private-date"))
        XCTAssertFalse(text.contains("null-arrival"))
    }

    func testReportIsRoundTripCodableStableAndDropsRawRows() throws {
        var rows = ShortTermReplayFixture.completeRows()
        rows.append(ShortTermReplayObservation(id: "private-id-abc", metric: "heartRate", value: 987654.321, unit: "count/min", sampledAt: ShortTermReplayFixture.anchor, arrivalAt: ShortTermReplayFixture.arrival, quality: "accepted"))
        rows.append(ShortTermReplayObservation(id: "private-rejected-id", metric: "hrvSDNN", value: 765432.123, unit: "ms", sampledAt: ShortTermReplayFixture.anchor, arrivalAt: ShortTermReplayFixture.arrival, quality: "rejected"))
        let report = try ShortTermReplayFixture.input(rows: rows).replay()
        XCTAssertEqual(report.accounting.rejectedRowCount, 1)
        XCTAssertEqual(report.accounting.primaryEligibleRowCount, rows.count - 1)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(report)
        let text = String(decoding: data, as: UTF8.self)
        for privateFragment in ["private-id-abc", "private-rejected-id", "987654.321", "765432.123"] {
            XCTAssertFalse(text.contains(privateFragment), "report leaked raw input fragment: \(privateFragment)")
        }
        XCTAssertTrue(text.contains("011r2-short-term-replay-report-v1"))
        XCTAssertTrue(text.contains("primaryObservedArrival"))
        XCTAssertTrue(text.contains("simulatedMissingArrival"))
        let decoded = try JSONDecoder().decode(ShortTermReplayReport.self, from: data)
        XCTAssertEqual(decoded, report)
        let again = try encoder.encode(decoded)
        XCTAssertEqual(again, data)
    }

    func testReversingInputRowsDoesNotChangeReport() throws {
        var rows = ShortTermReplayFixture.completeRows()
        let secondAnchor = ShortTermReplayFixture.hr("hr-anchor-additional", 70, at: ShortTermReplayFixture.anchor.addingTimeInterval(-100))
        rows.append(secondAnchor)
        let forward = try ShortTermReplayFixture.input(rows: rows).replay()
        let reverse = try ShortTermReplayFixture.input(rows: rows.reversed()).replay()
        XCTAssertEqual(forward, reverse)
        XCTAssertEqual(forward.primary.upside, reverse.primary.upside)
        XCTAssertEqual(forward.primary.candidates, reverse.primary.candidates)
    }

    func testReportDecodesMissingArrivalAsNullNotSampleTime() throws {
        let report = try ShortTermReplayFixture.input(rows: [ShortTermReplayFixture.hr("only", 60, at: ShortTermReplayFixture.anchor, arrival: nil)]).replay()
        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(ShortTermReplayReport.self, from: data)
        XCTAssertEqual(decoded.accounting.missingArrivalRowCount, 1)
        XCTAssertEqual(decoded.primary.rowCount, 0)
        XCTAssertEqual(decoded.simulatedMissingArrival.rowCount, 1)
        XCTAssertEqual(decoded.primary.metrics.map(\.judgmentPointCount), [0, 0])
        XCTAssertTrue(decoded.simulatedMissingArrival.isSimulated)
        XCTAssertFalse(decoded.primary.isSimulated)
    }

    func testRatesAreNilForZeroDenominator() throws {
        let report = try ShortTermReplayEngine.replay(ShortTermReplayInput(timeZone: ShortTermReplayFixture.zoneID, rulesVersion: "r", observations: []))
        XCTAssertEqual(report.accounting.inputRowCount, 0)
        XCTAssertNil(report.primary.composite.scoredRate)
        XCTAssertNil(report.primary.composite.r1ScoredRate)
        for entry in report.primary.upside {
            XCTAssertEqual(entry.singleMetricScoredCount, 0)
            XCTAssertNil(entry.singleMetricCapRate)
            XCTAssertEqual(entry.compositeScoreDistribution.total, 0)
            XCTAssertEqual(entry.threshold60CrossingCount, 0)
            XCTAssertEqual(entry.threshold80CrossingCount, 0)
        }
        for metric in report.primary.metrics {
            XCTAssertEqual(metric.judgmentPointCount, 0)
            for window in metric.windows {
                XCTAssertNil(window.thresholdMetRate)
                XCTAssertEqual(window.referenceCountDistribution.total, 0)
                XCTAssertTrue(window.missingReasons.allSatisfy { $0.rate == nil })
            }
        }
    }
}
