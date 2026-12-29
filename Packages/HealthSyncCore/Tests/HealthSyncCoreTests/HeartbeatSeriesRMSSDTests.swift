import XCTest
@testable import HealthSyncCore

final class HeartbeatSeriesRMSSDTests: XCTestCase {
    private func beats(_ times: [Double], gaps: Set<Int> = []) -> [HeartbeatSeriesBeat] {
        times.enumerated().map { index, time in
            HeartbeatSeriesBeat(timeSinceSeriesStart: time, precededByGap: gaps.contains(index))
        }
    }

    func testSimpleSeriesUsesSuccessiveDifferences() {
        let analysis = HeartbeatSeriesRMSSD.analyze(beats: beats([0, 1.0, 2.1, 3.0]))
        XCTAssertEqual(analysis.beatCount, 4)
        XCTAssertEqual(analysis.validIntervalCount, 3)
        XCTAssertEqual(analysis.usedDifferenceCount, 2)
        XCTAssertEqual(analysis.rmssdMilliseconds ?? .nan, 158.113883, accuracy: 0.001)
        XCTAssertTrue(analysis.hasValue)
        XCTAssertEqual(analysis.issues, [])
    }

    func testGapSplitsRunsAndNeverUsesCrossGapDifference() {
        // 兩段各只有 1 個差值；合併兩段會多出 7/2 等跨段間期與錯誤差值。
        let analysis = HeartbeatSeriesRMSSD.analyze(beats: beats([0, 1, 3, 10, 12, 15], gaps: [3]))
        XCTAssertEqual(analysis.gapCount, 1)
        XCTAssertEqual(analysis.validIntervalCount, 4)
        XCTAssertEqual(analysis.usedDifferenceCount, 2)
        XCTAssertEqual(analysis.rmssdMilliseconds ?? .nan, 1_000, accuracy: 0.001)
        XCTAssertTrue(analysis.issues.contains(.gapPresent))
        XCTAssertFalse(analysis.issues.contains(.insufficientIntervals))
    }

    func testFewerThanTwoDifferencesReturnNoValue() {
        let none = HeartbeatSeriesRMSSD.analyze(beats: [])
        XCTAssertEqual(none.beatCount, 0)
        XCTAssertNil(none.rmssdMilliseconds)
        XCTAssertTrue(none.issues.contains(.noBeats))
        XCTAssertTrue(none.issues.contains(.insufficientIntervals))

        let oneBeat = HeartbeatSeriesRMSSD.analyze(beats: beats([0]))
        XCTAssertNil(oneBeat.rmssdMilliseconds)
        XCTAssertTrue(oneBeat.issues.contains(.insufficientIntervals))

        let twoBeats = HeartbeatSeriesRMSSD.analyze(beats: beats([0, 1]))
        XCTAssertEqual(twoBeats.validIntervalCount, 1)
        XCTAssertEqual(twoBeats.usedDifferenceCount, 0)
        XCTAssertNil(twoBeats.rmssdMilliseconds)

        let threeBeats = HeartbeatSeriesRMSSD.analyze(beats: beats([0, 1, 2]))
        XCTAssertEqual(threeBeats.validIntervalCount, 2)
        XCTAssertEqual(threeBeats.usedDifferenceCount, 1)
        XCTAssertNil(threeBeats.rmssdMilliseconds)
        XCTAssertTrue(threeBeats.issues.contains(.insufficientIntervals))
    }

    func testInvalidJSONLinesAndNegativeTimesAreQualityIssues() {
        let jsonl = [
            "{\"timeSinceSeriesStart\":0,\"precededByGap\":false}",
            "{\"timeSinceSeriesStart\":1,\"precededByGap\":false}",
            "not-json",
            "{\"timeSinceSeriesStart\":-5,\"precededByGap\":false}",
            "{\"timeSinceSeriesStart\":2,\"precededByGap\":false}",
        ].joined(separator: "\n")
        let analysis = HeartbeatSeriesRMSSD.analyze(jsonl: jsonl)
        XCTAssertEqual(analysis.beatCount, 3)
        XCTAssertEqual(analysis.invalidRecordCount, 2)
        XCTAssertEqual(analysis.validIntervalCount, 2)
        XCTAssertTrue(analysis.issues.contains(.invalidRecord))
        XCTAssertTrue(analysis.issues.contains(.insufficientIntervals))
    }

    func testOutOfOrderInputIsFlaggedAndSortedBeforeCalculation() {
        let analysis = HeartbeatSeriesRMSSD.analyze(beats: beats([3, 1, 2, 4]))
        XCTAssertEqual(analysis.beatCount, 4)
        XCTAssertEqual(analysis.validIntervalCount, 3)
        XCTAssertEqual(analysis.usedDifferenceCount, 2)
        XCTAssertEqual(analysis.rmssdMilliseconds ?? .nan, 0, accuracy: 0.001)
        XCTAssertTrue(analysis.issues.contains(.outOfOrderTimestamps))
    }

    func testDuplicateTimestampBreaksContinuityInsteadOfCreatingZeroInterval() {
        // sorted: 0,1,2,2,4,7 -> intervals 1,1,0,2,3。invalid 0 interval 前後各自累加。
        let analysis = HeartbeatSeriesRMSSD.analyze(beats: beats([0, 1, 2, 2, 4, 7]))
        XCTAssertEqual(analysis.validIntervalCount, 4)
        XCTAssertEqual(analysis.invalidIntervalCount, 1)
        XCTAssertEqual(analysis.usedDifferenceCount, 2)
        XCTAssertEqual(analysis.rmssdMilliseconds ?? .nan, 707.106781, accuracy: 0.001)
        XCTAssertTrue(analysis.issues.contains(.invalidInterval))
        XCTAssertFalse(analysis.issues.contains(.outOfOrderTimestamps))
    }

    func testNonMonotonicSeriesDoesNotKeepNegativeIntervals() {
        let analysis = HeartbeatSeriesRMSSD.analyze(beats: beats([0, 2, 1, 3, 4]))
        // sorted 0,1,2,3,4 -> intervals 1,1,1,1 -> 3 differences of 0.
        XCTAssertEqual(analysis.validIntervalCount, 4)
        XCTAssertEqual(analysis.invalidIntervalCount, 0)
        XCTAssertEqual(analysis.usedDifferenceCount, 3)
        XCTAssertEqual(analysis.rmssdMilliseconds ?? .nan, 0, accuracy: 0.001)
        XCTAssertTrue(analysis.issues.contains(.outOfOrderTimestamps))
    }
}
