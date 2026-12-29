import XCTest
@testable import HealthSyncCore

final class DataQualityTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date {
        base.addingTimeInterval(seconds)
    }

    private let watch = DataQualitySource(sourceKey: "watch", name: "Apple Watch", bundleIdentifier: "com.apple.health")
    private let phone = DataQualitySource(sourceKey: "phone", name: "iPhone", bundleIdentifier: "com.apple.health")

    private func sample(
        _ metric: DataQualityMetric = .heartRate,
        id: String = "sample",
        start: TimeInterval = 0,
        end: TimeInterval? = nil,
        value: Double? = 72,
        unit: String? = nil,
        arrival: TimeInterval = 1,
        source: DataQualitySource? = nil,
        status: String = "complete"
    ) -> DataQualitySample {
        DataQualitySample(
            id: id,
            typeIdentifier: metric.typeIdentifier,
            startDate: at(start),
            endDate: at(end ?? start),
            value: value,
            unit: unit ?? metric.canonicalUnit,
            arrivalAt: at(arrival),
            source: source ?? watch,
            payloadStatus: status
        )
    }

    private func reading(
        _ evaluation: DataQualityEvaluation,
        _ metric: DataQualityMetric
    ) -> DataQualityReading {
        evaluation.reading(for: metric)!
    }

    func testMetricIdentifiersAndCanonicalUnitsAreDistinct() {
        XCTAssertEqual(Set(DataQualityMetric.allCases.map(\.typeIdentifier)).count, 4)
        XCTAssertEqual(DataQualityMetric(typeIdentifier: "HKQuantityTypeIdentifierHeartRate"), .heartRate)
        XCTAssertEqual(DataQualityMetric(typeIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"), .hrvSDNN)
        XCTAssertEqual(DataQualityMetric(typeIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"), .hrvRMSSD)
        XCTAssertEqual(DataQualityMetric(typeIdentifier: "HKQuantityTypeIdentifierRespiratoryRate"), .respiratoryRate)
        XCTAssertNil(DataQualityMetric(typeIdentifier: "HKQuantityTypeIdentifierBodyTemperature"))
        XCTAssertEqual(DataQualityMetric.hrvSDNN.canonicalUnit, "ms")
        XCTAssertEqual(DataQualityMetric.hrvRMSSD.canonicalUnit, "ms")
        XCTAssertEqual(DataQualityMetric.heartRate.canonicalUnit, "count/min")
        XCTAssertEqual(DataQualityMetric.respiratoryRate.canonicalUnit, "count/min")
    }

    func testHRVSDNNAndRMSSDAreIndependent() {
        let sdnnOnly = sample(.hrvSDNN, id: "sdnn", value: 42.5, arrival: 1)
        let evaluation = DataQualityEvaluator.evaluate(samples: [sdnnOnly], asOf: at(10))
        let sdnn = reading(evaluation, .hrvSDNN)
        let rmssd = reading(evaluation, .hrvRMSSD)
        XCTAssertEqual(sdnn.state, .fresh)
        XCTAssertEqual(sdnn.value ?? .nan, 42.5, accuracy: 0.0001)
        XCTAssertEqual(sdnn.unit, "ms")
        XCTAssertEqual(rmssd.state, .missing)
        XCTAssertNil(rmssd.value)
        XCTAssertTrue(rmssd.issues.contains(.missing))

        let rmssdOnly = sample(.hrvRMSSD, id: "rmssd", value: 31.25, arrival: 1)
        let second = DataQualityEvaluator.evaluate(samples: [rmssdOnly], asOf: at(10))
        XCTAssertEqual(reading(second, .hrvRMSSD).state, .fresh)
        XCTAssertEqual(reading(second, .hrvRMSSD).value ?? .nan, 31.25, accuracy: 0.0001)
        XCTAssertEqual(reading(second, .hrvSDNN).state, .missing)
        XCTAssertNil(reading(second, .hrvSDNN).value)
    }

    func testMissingMetricsNeverFillZeroOrFallback() {
        let evaluation = DataQualityEvaluator.evaluate(samples: [], asOf: at(0))
        XCTAssertEqual(evaluation.readings.map(\.metric), DataQualityMetric.allCases)
        for reading in evaluation.readings {
            XCTAssertEqual(reading.state, .missing)
            XCTAssertNil(reading.value)
            XCTAssertNil(reading.unit)
            XCTAssertNil(reading.sampledAt)
            XCTAssertTrue(reading.issues.contains(.missing))
        }
    }

    func testFreshnessWindowIsInclusiveAtExactlyFifteenMinutes() {
        let heartRate = sample(.heartRate, id: "hr-boundary", value: 72, arrival: 1)
        let fresh = reading(DataQualityEvaluator.evaluate(samples: [heartRate], asOf: at(900)), .heartRate)
        XCTAssertEqual(fresh.state, .fresh)
        XCTAssertEqual(fresh.ageSeconds ?? .nan, 900, accuracy: 0.0001)
        XCTAssertFalse(fresh.issues.contains(.expired))

        let expired = reading(DataQualityEvaluator.evaluate(samples: [heartRate], asOf: at(900.001)), .heartRate)
        XCTAssertEqual(expired.state, .expired)
        XCTAssertEqual(expired.value ?? .nan, 72, accuracy: 0.0001)
        XCTAssertTrue(expired.issues.contains(.expired))
        XCTAssertGreaterThan(expired.ageSeconds ?? 0, 900)
    }

    func testArrivalBeforeAsOfIsRequiredAndLateArrivalDoesNotResetAge() {
        let late = sample(.heartRate, id: "late", start: 0, value: 70, arrival: 1_200)
        let beforeArrival = reading(DataQualityEvaluator.evaluate(samples: [late], asOf: at(600)), .heartRate)
        XCTAssertEqual(beforeArrival.state, .missing)
        XCTAssertNil(beforeArrival.value)

        let afterArrival = reading(DataQualityEvaluator.evaluate(samples: [late], asOf: at(1_200)), .heartRate)
        XCTAssertEqual(afterArrival.state, .expired)
        XCTAssertEqual(afterArrival.value ?? .nan, 70, accuracy: 0.0001)
        XCTAssertEqual(afterArrival.arrivalAt, at(1_200))
        XCTAssertTrue(afterArrival.issues.contains(.lateArrival))
        XCTAssertTrue(afterArrival.issues.contains(.expired))
    }

    func testDuplicateSameContentCountsOnceAndKeepsEarliestArrival() {
        let first = sample(.heartRate, id: "dupe", start: 0, value: 72, arrival: 5)
        let second = sample(.heartRate, id: "dupe", start: 0, value: 72, arrival: 8)

        let beforeSecondArrival = reading(DataQualityEvaluator.evaluate(samples: [first, second], asOf: at(6)), .heartRate)
        XCTAssertEqual(beforeSecondArrival.state, .fresh)
        XCTAssertEqual(beforeSecondArrival.arrivalAt, at(5))
        XCTAssertFalse(beforeSecondArrival.issues.contains(.duplicateSameContent))

        let afterBoth = reading(DataQualityEvaluator.evaluate(samples: [first, second], asOf: at(10)), .heartRate)
        XCTAssertEqual(afterBoth.state, .fresh)
        XCTAssertEqual(afterBoth.arrivalAt, at(5))
        XCTAssertEqual(afterBoth.sampleID, "dupe")
        XCTAssertTrue(afterBoth.issues.contains(.duplicateSameContent))
    }

    func testConflictingDuplicateBlocksReading() {
        let first = sample(.heartRate, id: "dupe-conflict", start: 0, value: 72, arrival: 5)
        let second = sample(.heartRate, id: "dupe-conflict", start: 0, value: 80, arrival: 5)
        let result = reading(DataQualityEvaluator.evaluate(samples: [first, second], asOf: at(10)), .heartRate)
        XCTAssertEqual(result.state, .conflict)
        XCTAssertNil(result.value)
        XCTAssertTrue(result.issues.contains(.conflictingDuplicate))
        XCTAssertEqual(result.conflictingCandidates.count, 2)
        XCTAssertEqual(Set(result.conflictingCandidates.compactMap(\.value)), [72, 80])
    }

    func testSourceConflictForConcurrentDifferentValues() {
        let left = sample(.heartRate, id: "watch-hr", start: 0, value: 72, arrival: 1, source: watch)
        let right = sample(.heartRate, id: "phone-hr", start: 0, value: 74, arrival: 2, source: phone)
        let result = reading(DataQualityEvaluator.evaluate(samples: [left, right], asOf: at(10)), .heartRate)
        XCTAssertEqual(result.state, .conflict)
        XCTAssertNil(result.value)
        XCTAssertTrue(result.issues.contains(.sourceConflict))
        XCTAssertEqual(result.conflictingCandidates.count, 2)
        XCTAssertEqual(Set(result.conflictingCandidates.map(\.sampleID)), ["watch-hr", "phone-hr"])
    }

    func testSameSourceSuccessiveSamplesAreNotSourceConflict() {
        let first = sample(.heartRate, id: "first", start: 0, value: 70, arrival: 1, source: watch)
        let second = sample(.heartRate, id: "second", start: 30, value: 75, arrival: 31, source: watch)
        let result = reading(DataQualityEvaluator.evaluate(samples: [first, second], asOf: at(40)), .heartRate)
        XCTAssertEqual(result.state, .fresh)
        XCTAssertEqual(result.value ?? .nan, 75, accuracy: 0.0001)
        XCTAssertEqual(result.sampleID, "second")
        XCTAssertFalse(result.issues.contains(.sourceConflict))
    }

    func testSourcesAgreeingAtSameTimeAreNotConflict() {
        let left = sample(.heartRate, id: "watch-hr", start: 0, value: 70, arrival: 1, source: watch)
        let right = sample(.heartRate, id: "phone-hr", start: 0, value: 70, arrival: 2, source: phone)
        let result = reading(DataQualityEvaluator.evaluate(samples: [left, right], asOf: at(10)), .heartRate)
        XCTAssertEqual(result.state, .fresh)
        XCTAssertFalse(result.issues.contains(.sourceConflict))
        XCTAssertEqual(result.value ?? .nan, 70, accuracy: 0.0001)
    }

    func testSourceConflictWindowIgnoresAnOlderDifferentValue() {
        let old = sample(.heartRate, id: "old", start: 0, value: 70, arrival: 1, source: watch)
        let new = sample(.heartRate, id: "new", start: 120, value: 90, arrival: 121, source: phone)
        let result = reading(DataQualityEvaluator.evaluate(samples: [old, new], asOf: at(130)), .heartRate)
        XCTAssertEqual(result.state, .fresh)
        XCTAssertEqual(result.value ?? .nan, 90, accuracy: 0.0001)
        XCTAssertEqual(result.sampleID, "new")
        XCTAssertFalse(result.issues.contains(.sourceConflict))
    }

    func testOutOfOrderArrivalIsFlaggedAndNewestSampleWins() {
        let olderSampleArrivedLast = sample(.heartRate, id: "older-arrived-last", start: 100, value: 70, arrival: 200)
        let newerSampleArrivedFirst = sample(.heartRate, id: "newer-arrived-first", start: 160, value: 80, arrival: 170)
        let result = reading(
            DataQualityEvaluator.evaluate(samples: [olderSampleArrivedLast, newerSampleArrivedFirst], asOf: at(210)),
            .heartRate
        )
        XCTAssertEqual(result.state, .fresh)
        XCTAssertEqual(result.sampleID, "newer-arrived-first")
        XCTAssertEqual(result.value ?? .nan, 80, accuracy: 0.0001)
        XCTAssertTrue(result.issues.contains(.outOfOrderArrival))
    }

    func testNegativeArrivalDelayIsPreservedAndFlaggedWithoutHidingValue() {
        let negative = sample(.heartRate, id: "negative", start: 100, value: 70, arrival: 95)
        let result = reading(DataQualityEvaluator.evaluate(samples: [negative], asOf: at(100)), .heartRate)
        XCTAssertEqual(result.state, .fresh)
        XCTAssertEqual(result.arrivalAt, at(95))
        XCTAssertEqual(result.arrivalDelaySeconds ?? .nan, -5, accuracy: 0.0001)
        XCTAssertTrue(result.issues.contains(.negativeArrivalDelay))
    }

    func testInvalidSamplesAreInvalidNotMissing() {
        struct Case {
            let value: Double?
            let unit: String?
            let end: TimeInterval
            let status: String
            let issue: DataQualityIssue
        }
        let cases: [(String, Case)] = [
            ("nil-value", Case(value: nil, unit: "count/min", end: 0, status: "complete", issue: .invalidValue)),
            ("missing-unit", Case(value: 70, unit: "", end: 0, status: "complete", issue: .missingUnit)),
            ("wrong-unit", Case(value: 70, unit: "s", end: 0, status: "complete", issue: .unsupportedUnit)),
            ("bad-range", Case(value: 70, unit: "count/min", end: -10, status: "complete", issue: .invalidTimeRange)),
            ("partial-payload", Case(value: 70, unit: "count/min", end: 0, status: "partial", issue: .payloadNotComplete)),
        ]
        for (name, item) in cases {
            let candidate = sample(
                .heartRate, id: name, start: 0, end: item.end, value: item.value, unit: item.unit,
                arrival: 1, status: item.status
            )
            let result = reading(DataQualityEvaluator.evaluate(samples: [candidate], asOf: at(10)), .heartRate)
            XCTAssertEqual(result.state, .invalid, name)
            XCTAssertEqual(result.value, item.value, name)
            XCTAssertTrue(result.issues.contains(item.issue), name)
            XCTAssertFalse(result.issues.contains(.missing), name)
        }
    }

    func testReplayAtCheckpointsUsesOnlyDataVisibleThen() {
        let early = sample(.heartRate, id: "early", start: 0, value: 70, arrival: 10)
        let later = sample(.heartRate, id: "later", start: 600, value: 80, arrival: 600)
        let samples = [early, later]

        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: samples, asOf: at(5)), .heartRate).state, .missing)
        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: samples, asOf: at(10)), .heartRate).value ?? .nan, 70, accuracy: 0.0001)
        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: samples, asOf: at(900)), .heartRate).state, .fresh)
        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: [early], asOf: at(900)), .heartRate).state, .fresh)
        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: [early], asOf: at(900.001)), .heartRate).state, .expired)
        let afterLater = reading(DataQualityEvaluator.evaluate(samples: samples, asOf: at(1_000)), .heartRate)
        XCTAssertEqual(afterLater.state, .fresh)
        XCTAssertEqual(afterLater.sampleID, "later")
        XCTAssertEqual(afterLater.value ?? .nan, 80, accuracy: 0.0001)
        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: samples, asOf: at(1_500)), .heartRate).state, .fresh)
        XCTAssertEqual(reading(DataQualityEvaluator.evaluate(samples: samples, asOf: at(1_500.001)), .heartRate).state, .expired)
    }

    func testFreshReadingPreservesProvenanceTimestampsUnitAndAge() {
        let source = DataQualitySource(sourceKey: "watch-key", name: "Apple Watch", bundleIdentifier: "com.apple.health", deviceName: "Series 8")
        let item = sample(.heartRate, id: "hr-1", start: 100, end: 110, value: 72, arrival: 120, source: source)
        let result = reading(DataQualityEvaluator.evaluate(samples: [item], asOf: at(200)), .heartRate)
        XCTAssertEqual(result.state, .fresh)
        XCTAssertEqual(result.value ?? .nan, 72, accuracy: 0.0001)
        XCTAssertEqual(result.unit, "count/min")
        XCTAssertEqual(result.sampledAt, at(100))
        XCTAssertEqual(result.sampleEndedAt, at(110))
        XCTAssertEqual(result.arrivalAt, at(120))
        XCTAssertEqual(result.source, source)
        XCTAssertEqual(result.sampleID, "hr-1")
        XCTAssertEqual(result.ageSeconds ?? .nan, 100, accuracy: 0.0001)
        XCTAssertEqual(result.arrivalDelaySeconds ?? .nan, 20, accuracy: 0.0001)
        XCTAssertTrue(result.issues.contains(.lateArrival))
    }

    func testUnitAliasesAreNormalizedButDoNotCreateSourceConflict() {
        let watchHR = sample(.heartRate, id: "watch", start: 0, value: 70, unit: "bpm", arrival: 1, source: watch)
        let phoneHR = sample(.heartRate, id: "phone", start: 0, value: 70, unit: "count/min", arrival: 2, source: phone)
        let result = reading(DataQualityEvaluator.evaluate(samples: [watchHR, phoneHR], asOf: at(10)), .heartRate)
        XCTAssertEqual(result.state, .fresh)
        XCTAssertEqual(result.unit, "count/min")
    }
}
