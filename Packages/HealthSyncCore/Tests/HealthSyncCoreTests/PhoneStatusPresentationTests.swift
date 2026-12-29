import XCTest
@testable import HealthSyncCore
import Foundation

private final class PhoneStatusPresentationTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    private func hour(_ value: Double) -> TimeInterval { value * 3_600 }

    private func makeEpisode(
        id: String,
        start: Date,
        end: Date?,
        direction: BaselineDirection = .higher,
        band: BaselineBand = .obviousHigher
    ) -> DeviationEpisode {
        DeviationEpisode(
            id: id,
            startedAt: start,
            confirmedAt: start.addingTimeInterval(60),
            direction: direction,
            band: band,
            confirmationBasis: .heartRateOnly,
            lastQualifyingAt: end ?? start,
            lastObservedAt: end ?? start,
            closedAt: end,
            endReason: end == nil ? nil : .recovered,
            qualifyingSampleIDs: ["sample-\(id)"],
            baselineVersionIDs: ["version-\(id)"]
        )
    }

    private func record(
        _ id: UUID = UUID(),
        createdAt: Date,
        occurredAt: Date?,
        stress: SubjectiveRatingLevel,
        physical: SubjectiveRatingLevel? = nil,
        mental: SubjectiveRatingLevel? = nil,
        factors: [SubjectiveFactorKind] = []
    ) -> SubjectiveRatingRecord {
        SubjectiveRatingRecord(
            id: id,
            createdAt: createdAt,
            occurredAt: occurredAt,
            psychologicalStress: stress,
            physicalFatigue: physical,
            mentalFatigue: mental,
            factors: factors.map { SubjectiveFactor(kind: $0) }
        )
    }

    func testCurveRangesUseConfirmedWakeAndDayStartFallback() {
        let reference = date(16, 10, 30)
        XCTAssertEqual(PhoneCurveRange.sixHours.interval(asOf: reference, calendar: calendar).start, date(16, 4, 30))
        let withWake = PhoneCurveRange.allDay.interval(asOf: reference, calendar: calendar, wakeAnchor: date(16, 6, 15))
        XCTAssertEqual(withWake.start, date(16, 6, 15))
        XCTAssertEqual(withWake.end, reference)
        XCTAssertEqual(PhoneCurveRange.allDay.interval(asOf: reference, calendar: calendar).start, date(16, 0, 0))
        let futureWake = PhoneCurveRange.allDay.interval(asOf: reference, calendar: calendar, wakeAnchor: date(16, 11, 0))
        XCTAssertEqual(futureWake.start, date(16, 0, 0))
        XCTAssertEqual(PhoneCurveRange.allCases.map(\.displayName), ["6 小时", "全天"])
    }

    func testCurveRangeLegacyOrIllegalSelectionFallsBackToSixHours() throws {
        XCTAssertEqual(PhoneCurveRange.allCases, [.sixHours, .allDay])
        let decoder = JSONDecoder()
        for legacy in ["\"oneHour\"", "\"threeHours\"", "\"bogus\"", "\"\"", "42", "null"] {
            let decoded = try decoder.decode(PhoneCurveRange.self, from: Data(legacy.utf8))
            XCTAssertEqual(decoded, .sixHours, "旧持久化或非法选择必须回 6 小时：\(legacy)")
        }
        XCTAssertEqual(try decoder.decode(PhoneCurveRange.self, from: Data("\"allDay\"".utf8)), .allDay)
        XCTAssertEqual(try decoder.decode(PhoneCurveRange.self, from: Data("\"sixHours\"".utf8)), .sixHours)
        XCTAssertEqual(PhoneCurveRange.resolved(rawValue: "threeHours"), .sixHours)
        XCTAssertEqual(PhoneCurveRange.resolved(rawValue: nil), .sixHours)
        XCTAssertEqual(PhoneCurveRange.resolved(Optional<PhoneCurveRange>.none), .sixHours)
        XCTAssertEqual(PhoneCurveRange.resolved(.allDay), .allDay)
        let encoded = try JSONEncoder().encode([PhoneCurveRange.sixHours, .allDay])
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "[\"sixHours\",\"allDay\"]")
    }

    func testWindowIndexReadsOnlyItsOwnWindowBoundariesAndNeverBorrowsNeighbours() {
        let reference = date(16, 10, 30)
        let sixHourWindow = PhoneCurveRange.sixHours.interval(asOf: reference, calendar: calendar)
        let observations = [
            BaselineObservation(id: "start", metric: .heartRate, value: 70, sampledAt: sixHourWindow.start),
            BaselineObservation(id: "end", metric: .heartRate, value: 71, sampledAt: sixHourWindow.end),
            BaselineObservation(id: "inside", metric: .heartRate, value: 72, sampledAt: date(16, 8, 0)),
            BaselineObservation(id: "before-start", metric: .heartRate, value: 99, sampledAt: sixHourWindow.start.addingTimeInterval(-1)),
            BaselineObservation(id: "after-end", metric: .heartRate, value: 99, sampledAt: sixHourWindow.end.addingTimeInterval(1)),
            BaselineObservation(id: "sdnn", metric: .hrvSDNN, value: 50, sampledAt: date(16, 8, 0))
        ]
        let index = PhoneCurveWindowIndex(observations: observations, range: .sixHours, asOf: reference, calendar: calendar)
        XCTAssertEqual(index.observations(for: .heartRate).map(\.id), ["start", "inside", "end"])
        XCTAssertEqual(index.observations(for: .heartRate).filter { $0.sampledAt == sixHourWindow.start }.count, 1)
        XCTAssertEqual(index.observations(for: .heartRate).filter { $0.sampledAt == sixHourWindow.end }.count, 1)
        XCTAssertEqual(index.observations(for: .hrvSDNN).map(\.id), ["sdnn"])
        let curve = PhoneMetricCurveBuilder.build(metric: .heartRate, windowIndex: index)
        XCTAssertEqual(curve.points.map(\.id), ["start", "inside", "end"])
        XCTAssertEqual(curve.windowStart, sixHourWindow.start)
        XCTAssertEqual(curve.windowEnd, sixHourWindow.end)
        XCTAssertEqual(Set(curve.points.map(\.id)).count, curve.points.count)

        // 空窗口不能借用邻窗点：所有观测只在 6 小时窗内，全天窗的索引独立构建且返回空。
        let emptyDay = PhoneCurveWindowIndex(
            observations: observations, range: .allDay,
            window: DateInterval(start: date(16, 0, 0), end: date(16, 3, 0))
        )
        XCTAssertTrue(emptyDay.observations(for: .heartRate).isEmpty)
        let emptyCurve = PhoneMetricCurveBuilder.build(metric: .heartRate, windowIndex: emptyDay)
        XCTAssertTrue(emptyCurve.points.isEmpty)
        XCTAssertTrue(emptyCurve.segments.isEmpty)
        XCTAssertNil(emptyCurve.latestPoint)
        // 切换后按所选窗口独立读取：原窗口的索引结果不进入新窗口。
        let laterWindow = PhoneCurveWindowIndex(
            observations: observations, range: .allDay,
            window: DateInterval(start: date(16, 12, 0), end: date(16, 14, 0))
        )
        XCTAssertTrue(PhoneMetricCurveBuilder.build(metric: .heartRate, windowIndex: laterWindow).points.isEmpty)
    }


    func testCurveBreaksOnlyBeyondNineHundredSecondGapAndDoesNotZeroFill() {
        let reference = date(16, 10, 30)
        let p1 = date(16, 9, 40)
        let p2 = date(16, 9, 55)
        let p3 = date(16, 10, 0)
        let p4 = date(16, 10, 15, 1)
        let p5 = p4.addingTimeInterval(180)
        let observations = [
            BaselineObservation(id: "p1", metric: .heartRate, value: 70, sampledAt: p1),
            BaselineObservation(id: "p2", metric: .heartRate, value: 71, sampledAt: p2),
            BaselineObservation(id: "p3", metric: .heartRate, value: 72, sampledAt: p3),
            BaselineObservation(id: "p4", metric: .heartRate, value: 73, sampledAt: p4),
            BaselineObservation(id: "p5", metric: .heartRate, value: 74, sampledAt: p5)
        ]
        let curve = PhoneMetricCurveBuilder.build(
            metric: .heartRate, observations: observations, range: .sixHours,
            asOf: reference, calendar: calendar
        )
        XCTAssertEqual(curve.points.map(\.id), ["p1", "p2", "p3", "p4", "p5"])
        XCTAssertEqual(curve.segments.map(\.count), [3, 2])
        XCTAssertTrue(curve.hasGap)
        XCTAssertEqual(curve.windowStart, date(16, 4, 30))
        XCTAssertEqual(curve.maximumPointGapSeconds, 900, accuracy: 0.001)
        XCTAssertTrue(curve.points.allSatisfy { $0.value > 0 })
        XCTAssertEqual(curve.latestPoint?.value, 74)
    }

    func testCurveUsesOnlyAcceptedCanonicalVisibleSamples() {
        let reference = date(16, 10, 30)
        let inside = reference.addingTimeInterval(-1_800)
        let observations = [
            BaselineObservation(id: "ok", metric: .heartRate, value: 70, sampledAt: inside),
            BaselineObservation(id: "bpm-alias", metric: .heartRate, value: 71, unit: "bpm", sampledAt: inside.addingTimeInterval(60)),
            BaselineObservation(id: "rejected", metric: .heartRate, value: 99, sampledAt: inside, quality: .rejected),
            BaselineObservation(id: "wrong-unit", metric: .heartRate, value: 99, unit: "ms", sampledAt: inside),
            BaselineObservation(id: "nan", metric: .heartRate, value: .nan, sampledAt: inside),
            BaselineObservation(id: "too-old", metric: .heartRate, value: 99, sampledAt: date(16, 4, 29, 59)),
            BaselineObservation(id: "future-arrival", metric: .heartRate, value: 99, sampledAt: inside, arrivalAt: reference.addingTimeInterval(1)),
            BaselineObservation(id: "future-end", metric: .heartRate, value: 99, sampledAt: inside, sampleEndedAt: reference.addingTimeInterval(1)),
            BaselineObservation(id: "future-sampled", metric: .heartRate, value: 99, sampledAt: reference.addingTimeInterval(1))
        ]
        let curve = PhoneMetricCurveBuilder.build(
            metric: .heartRate, observations: observations, range: .sixHours,
            asOf: reference, calendar: calendar
        )
        XCTAssertEqual(curve.points.map(\.id), ["ok", "bpm-alias"])
        XCTAssertEqual(curve.segments.count, 1)
        XCTAssertEqual(curve.points.first?.value, 70)
        XCTAssertEqual(curve.points.last?.value, 71)
    }

    func testPersonalRangeUsesP10AndP90OfARecordedDistribution() {
        let distribution = BaselineDistribution(values: Array(stride(from: 50.0, through: 72.0, by: 2.0)))!
        let range = PhonePersonalRange(distribution: distribution)!
        XCTAssertEqual(range.lower, distribution.p10)
        XCTAssertEqual(range.upper, distribution.p90)
        XCTAssertEqual(range.median, distribution.median)
        XCTAssertEqual(PhonePersonalRange(lower: 90, upper: 50).lower, 50)
    }

    func testPeriodIntervalsAreTodayAndRollingSevenThirtyNinetyDays() {
        let reference = date(16, 10, 30)
        let today = PhoneStatusPeriod.today.interval(asOf: reference, calendar: calendar)
        XCTAssertEqual(today.start, date(16, 0, 0))
        XCTAssertEqual(today.end, reference)
        XCTAssertEqual(PhoneStatusPeriod.allCases.map(\.displayName), ["今天", "7 天", "30 天", "90 天"])
        let expectedSeven = calendar.date(byAdding: .day, value: -6, to: today.start)!
        let expectedThirty = calendar.date(byAdding: .day, value: -29, to: today.start)!
        let expectedNinety = calendar.date(byAdding: .day, value: -89, to: today.start)!
        XCTAssertEqual(PhoneStatusPeriod.sevenDays.interval(asOf: reference, calendar: calendar).start, expectedSeven)
        XCTAssertEqual(PhoneStatusPeriod.thirtyDays.interval(asOf: reference, calendar: calendar).start, expectedThirty)
        XCTAssertEqual(PhoneStatusPeriod.ninetyDays.interval(asOf: reference, calendar: calendar).start, expectedNinety)
        XCTAssertEqual(PhoneStatusPeriod.allCases.map(\.dayCount), [1, 7, 30, 90])
        XCTAssertEqual(PhoneStatusPeriod.allCases.last?.interval(asOf: reference, calendar: calendar).end, reference)
    }

    func testStatusFractionsUseValidMonitoredSecondsAndSeparateAbstainedAndMissingTime() throws {
        let reference = date(16, 10, 0)
        let dayStart = date(16, 0, 0)
        let intervals = [
            PhoneStatusObservationInterval(start: dayStart, end: date(16, 2), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 2), end: date(16, 3), status: .mildDeviation),
            PhoneStatusObservationInterval(start: date(16, 3), end: date(16, 4), status: .obviousDeviation),
            PhoneStatusObservationInterval(start: date(16, 4), end: date(16, 5), status: .abstained),
            PhoneStatusObservationInterval(start: date(16, 9), end: date(16, 11), status: .similar)
        ]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: intervals
        )
        XCTAssertEqual(stats.validMonitoredSeconds, hour(5), accuracy: 0.01)
        XCTAssertEqual(stats.abstainedSeconds, hour(1), accuracy: 0.01)
        XCTAssertEqual(stats.missingSeconds, hour(4), accuracy: 0.01)
        XCTAssertEqual(stats.coverageFraction, 0.5, accuracy: 0.0001)
        XCTAssertEqual(stats.statusSeconds[.similar]!, hour(3), accuracy: 0.01)
        XCTAssertEqual(stats.statusSeconds[.mildDeviation]!, hour(1), accuracy: 0.01)
        XCTAssertEqual(stats.statusSeconds[.obviousDeviation]!, hour(1), accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(stats.fraction(for: .similar)), 0.6, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(stats.fraction(for: .mildDeviation)), 0.2, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(stats.fraction(for: .obviousDeviation)), 0.2, accuracy: 0.0001)
        XCTAssertEqual(stats.statusFractions.values.reduce(0, +), 1, accuracy: 0.0001)
        XCTAssertEqual(Set(stats.statusSeconds.keys), Set(PhoneStatusStatisticsBuilder.monitoringStatuses))
    }

    func testOverlappingStatusIntervalsUseLaterStartWithoutDoubleCounting() throws {
        let reference = date(16, 6, 0)
        let intervals = [
            PhoneStatusObservationInterval(start: date(16, 0), end: date(16, 3), status: .mildDeviation),
            PhoneStatusObservationInterval(start: date(16, 1), end: date(16, 2), status: .obviousDeviation),
            PhoneStatusObservationInterval(start: date(16, 4), end: date(16, 5), status: .similar)
        ]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: intervals
        )
        XCTAssertEqual(stats.validMonitoredSeconds, hour(4), accuracy: 0.01)
        XCTAssertEqual(stats.missingSeconds, hour(2), accuracy: 0.01)
        XCTAssertEqual(stats.seconds(for: .mildDeviation), hour(2), accuracy: 0.01)
        XCTAssertEqual(stats.seconds(for: .obviousDeviation), hour(1), accuracy: 0.01)
        XCTAssertEqual(stats.seconds(for: .similar), hour(1), accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(stats.fraction(for: .mildDeviation)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(stats.fraction(for: .obviousDeviation)), 0.25, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(stats.fraction(for: .similar)), 0.25, accuracy: 0.0001)
    }

    func testZeroValidTimeHasNilFractionAndNilCompletion() {
        let reference = date(16, 10, 0)
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: []
        )
        XCTAssertEqual(stats.validMonitoredSeconds, 0)
        XCTAssertEqual(stats.missingSeconds, hour(10), accuracy: 0.01)
        XCTAssertEqual(stats.coverageFraction, 0)
        XCTAssertEqual(stats.windowEnd.timeIntervalSince(stats.windowStart), hour(10), accuracy: 0.01)
        XCTAssertTrue(stats.statusFractions.isEmpty)
        for status in PhoneStatusStatisticsBuilder.monitoringStatuses {
            XCTAssertNil(stats.fraction(for: status))
            XCTAssertEqual(stats.seconds(for: status), 0)
        }
        XCTAssertNil(stats.completionFraction)
        XCTAssertEqual(stats.ratingCount, 0)
        let atMidnight = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: date(16, 0, 0), calendar: calendar, intervals: []
        )
        XCTAssertEqual(atMidnight.coverageFraction, 0)
        XCTAssertFalse(atMidnight.coverageFraction.isNaN)
        XCTAssertNil(atMidnight.fraction(for: .similar))
    }

    func testDeviationDurationClipsToWindowAndCountsOnlyEpisodesStartedInWindow() {
        let reference = date(16, 10, 0)
        let episodes = [
            makeEpisode(id: "previous", start: date(15, 23, 50), end: date(16, 0, 30)),
            makeEpisode(id: "first", start: date(16, 1, 0), end: date(16, 2, 0)),
            makeEpisode(id: "second", start: date(16, 5, 0), end: date(16, 8, 0)),
            makeEpisode(id: "active", start: date(16, 9, 0), end: nil)
        ]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: [], episodes: episodes
        )
        XCTAssertEqual(stats.deviationEpisodeCount, 3)
        XCTAssertEqual(stats.deviationDurationSeconds, hour(5.5), accuracy: 0.01)
        XCTAssertEqual(stats.deviationEffectiveDurationSeconds, 0)
        XCTAssertEqual(stats.deviationInterruptionDurationSeconds, 0)
    }

    func testDeviationDurationSeparatesEffectiveTimeAndUnionOfInterruptionsWithinWindow() {
        let reference = date(16, 10, 0)
        let intervals = [
            PhoneStatusObservationInterval(start: date(16, 1), end: date(16, 2), status: .obviousDeviation),
            PhoneStatusObservationInterval(start: date(16, 2), end: date(16, 3), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 3), end: date(16, 3, 30), status: .mildDeviation),
            PhoneStatusObservationInterval(start: date(16, 4), end: date(16, 5), status: .abstained)
        ]
        var first = makeEpisode(id: "first", start: date(16, 1), end: date(16, 5))
        first.evidenceInterruptions = [
            DeviationEvidenceInterruption(startedAt: date(15, 23), markedAt: date(15, 23, 30), endedAt: date(16, 0, 30)),
            DeviationEvidenceInterruption(startedAt: date(16, 2), markedAt: date(16, 2, 30), endedAt: date(16, 3))
        ]
        var second = makeEpisode(id: "second", start: date(16, 6), end: nil)
        second.evidenceInterruptions = [
            DeviationEvidenceInterruption(startedAt: date(16, 7), markedAt: date(16, 7, 30), endedAt: date(16, 8)),
            DeviationEvidenceInterruption(startedAt: date(16, 7, 30), markedAt: date(16, 8), endedAt: date(16, 8, 30)),
            DeviationEvidenceInterruption(startedAt: date(16, 9, 30), markedAt: date(16, 10))
        ]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: intervals,
            episodes: [first, second]
        )
        // 有效偏离时长只取有效监测中“明显偏离”的秒数，不能用事件跨度替代。
        XCTAssertEqual(stats.seconds(for: .obviousDeviation), hour(1), accuracy: 0.01)
        XCTAssertEqual(stats.deviationEffectiveDurationSeconds, hour(1), accuracy: 0.01)
        XCTAssertEqual(stats.validMonitoredSeconds, hour(2.5), accuracy: 0.01)
        XCTAssertEqual(stats.abstainedSeconds, hour(1), accuracy: 0.01)
        XCTAssertEqual(stats.missingSeconds, hour(6.5), accuracy: 0.01)
        // 事件跨度为 8 小时；中断区间跨日裁剪、重叠合并、仍在进行的中断只到查看时刻。
        XCTAssertEqual(stats.deviationDurationSeconds, hour(8), accuracy: 0.01)
        XCTAssertEqual(stats.deviationInterruptionDurationSeconds, hour(3.5), accuracy: 0.01)
        XCTAssertEqual(
            stats.validMonitoredSeconds + stats.abstainedSeconds + stats.missingSeconds,
            hour(10), accuracy: 0.01
        )
    }

    func testRatingDistributionsExcludeWithdrawnAndCountConfirmedFactorsOnce() {
        let reference = date(16, 10, 0)
        var withdrawn = record(createdAt: date(16, 3), occurredAt: date(16, 3), stress: .extreme)
        withdrawn.state = .withdrawn
        let records = [
            record(createdAt: date(16, 1), occurredAt: date(16, 1), stress: .moderate, physical: .high, factors: [.work, .work, .unknown, .noObviousFactor, .other]),
            record(createdAt: date(16, 2), occurredAt: date(16, 2), stress: .moderate, physical: .mild, mental: .moderate, factors: [.work, .anxiety]),
            withdrawn,
            record(createdAt: date(16, 4), occurredAt: nil, stress: .none, factors: [.noObviousFactor]),
            record(createdAt: date(16, 11), occurredAt: date(16, 11), stress: .high)
        ]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: [], ratings: records
        )
        XCTAssertEqual(stats.ratingCount, 3)
        XCTAssertEqual(stats.ratingCounts[.moderate], 2)
        XCTAssertEqual(stats.ratingCounts[.none], 1)
        XCTAssertEqual(stats.ratingCounts[.high] ?? 0, 0)
        XCTAssertEqual(stats.ratingCounts[.extreme] ?? 0, 0)
        XCTAssertEqual(stats.physicalFatigueCounts[.high], 1)
        XCTAssertEqual(stats.physicalFatigueCounts[.mild], 1)
        XCTAssertEqual(stats.mentalFatigueCounts[.moderate], 1)
        XCTAssertEqual(stats.confirmedFactorCounts[.work], 2)
        XCTAssertEqual(stats.confirmedFactorCounts[.anxiety], 1)
        XCTAssertEqual(stats.confirmedFactorCounts[.other], 1)
        XCTAssertNil(stats.confirmedFactorCounts[.unknown])
        XCTAssertNil(stats.confirmedFactorCounts[.noObviousFactor])
    }

    func testPromptCompletionFractionAndBaselineChangeCountUseWindowAndAsOf() {
        let reference = date(16, 10, 0)
        let prompts = [
            PhoneStatusPromptCompletion(id: "done", dueAt: date(16, 1), completedAt: date(16, 2)),
            PhoneStatusPromptCompletion(id: "open", dueAt: date(16, 2), completedAt: nil),
            PhoneStatusPromptCompletion(id: "after-as-of", dueAt: date(16, 3), completedAt: date(16, 10, 30)),
            PhoneStatusPromptCompletion(id: "previous-day", dueAt: date(15, 23, 30), completedAt: date(16, 0, 10))
        ]
        let changes = [
            PhoneStatusBaselineChange(at: date(16, 1), metric: .heartRate, summary: "版本 A"),
            PhoneStatusBaselineChange(at: date(16, 2), metric: .heartRate, summary: "版本 B"),
            PhoneStatusBaselineChange(at: date(15, 23, 30), metric: .heartRate, summary: "昨天"),
            PhoneStatusBaselineChange(at: date(16, 11), metric: .heartRate, summary: "之后")
        ]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: [], prompts: prompts, baselineChanges: changes
        )
        XCTAssertEqual(stats.promptCount, 3)
        XCTAssertEqual(stats.completedPromptCount, 1)
        XCTAssertEqual(stats.completionFraction!, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(stats.baselineChangeCount, 2)
    }

    func testSleepAnswersAreSeparateAndExcludedFromScorableCompletionDenominator() {
        let reference = date(16, 10, 0)
        let prompts = [
            PhoneStatusPromptCompletion(id: "sleep", dueAt: date(16, 1), completedAt: nil),
            PhoneStatusPromptCompletion(id: "done", dueAt: date(16, 2), completedAt: date(16, 2, 30)),
            PhoneStatusPromptCompletion(id: "open", dueAt: date(16, 3), completedAt: nil),
            PhoneStatusPromptCompletion(id: "late-sleep", dueAt: date(16, 4), completedAt: nil),
            PhoneStatusPromptCompletion(id: "previous-sleep", dueAt: date(15, 23, 30), completedAt: nil)
        ]
        let sleep = SubjectiveSleepAnswer(
            promptID: "sleep", context: .scheduledPrompt,
            reminderAt: date(16, 1), answeredAt: date(16, 1, 30)
        )
        let previous = SubjectiveSleepAnswer(
            promptID: "previous-sleep", context: .scheduledPrompt,
            reminderAt: date(15, 23, 30), answeredAt: date(15, 23, 40)
        )
        // 回答发生在截止点之后：在 reference 时点的统计和回顾里还不能算已回答。
        let futureAnswer = SubjectiveSleepAnswer(
            promptID: "late-sleep", context: .scheduledPrompt,
            reminderAt: date(16, 4), answeredAt: date(16, 11)
        )
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: [], prompts: prompts,
            sleepAnswers: [sleep, previous, futureAnswer]
        )
        XCTAssertEqual(stats.sleepAnswerCount, 1)
        XCTAssertEqual(stats.promptCount, 3, "睡眠、前一日、截止后回答的提醒都不进入可评分提醒分母")
        XCTAssertEqual(stats.completedPromptCount, 1)
        XCTAssertEqual(stats.completionFraction!, 1.0 / 3.0, accuracy: 0.00001)
        XCTAssertEqual(stats.ratingCount, 0, "睡眠回答绝不伪装成五档数值评分")

        let onlySleep = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: reference, calendar: calendar, intervals: [],
            prompts: [prompts[0]], sleepAnswers: [sleep]
        )
        XCTAssertEqual(onlySleep.sleepAnswerCount, 1)
        XCTAssertEqual(onlySleep.promptCount, 0)
        XCTAssertNil(onlySleep.completionFraction, "分母为 0 时不判定，不写成 0%")
    }

    func testSharedTimelineSelectionUsesOnlyAtOrBeforeTimeAndExpandsFatigueAndFactors() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let episode = makeEpisode(id: "ep1", start: date(16, 1), end: date(16, 3))
        let activity = PhoneTimelineActivitySpan(id: "a1", start: date(16, 0, 30), end: date(16, 1, 30), level: .typical, detail: "已确认活动")
        let first = record(createdAt: date(16, 0, 40), occurredAt: date(16, 0, 40), stress: .moderate, physical: .high, mental: .mild, factors: [.work, .caffeine])
        let second = record(createdAt: date(16, 2, 30), occurredAt: date(16, 2, 30), stress: .extreme)
        let points = [
            PhoneTimelineMetricPoint(id: "hr-1", metric: .heartRate, at: date(16, 1), value: 60),
            PhoneTimelineMetricPoint(id: "hr-2", metric: .heartRate, at: date(16, 3, 30), value: 80),
            PhoneTimelineMetricPoint(id: "hrv-1", metric: .hrvSDNN, at: date(16, 1, 30), value: 40),
            PhoneTimelineMetricPoint(id: "rr-1", metric: .respiratoryRate, at: date(16, 2), value: 18),
            PhoneTimelineMetricPoint(id: "resting-1", metric: .restingHeartRate, at: date(16, 0, 48), value: 55),
            PhoneTimelineMetricPoint(id: "after", metric: .heartRate, at: date(16, 11), value: 99)
        ]
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [episode], ratings: [first, second], activities: [activity], metricPoints: points
        )
        XCTAssertEqual(timeline.metricPoints.count, 5)
        let early = timeline.selection(at: date(16, 1, 12))
        XCTAssertEqual(early.at, date(16, 1, 12))
        XCTAssertEqual(early.deviation?.id, "ep1")
        XCTAssertEqual(early.activity?.id, "a1")
        XCTAssertEqual(early.latestRating?.id, first.id)
        XCTAssertEqual(early.latestRating?.psychologicalStress, .moderate)
        XCTAssertEqual(early.latestRating?.physicalFatigue, .high)
        XCTAssertEqual(early.latestRating?.mentalFatigue, .mild)
        XCTAssertEqual(early.latestRating?.factorNames, ["工作", "咖啡因"])
        XCTAssertEqual(early.reading(for: .heartRate)?.value, 60)
        XCTAssertEqual(early.reading(for: .heartRate)?.ageSeconds ?? -1, 720, accuracy: 0.01)
        XCTAssertEqual(early.reading(for: .heartRate)?.isFresh, true)
        XCTAssertNil(early.reading(for: .hrvSDNN))
        XCTAssertNil(early.reading(for: .respiratoryRate))
        let later = timeline.selection(at: date(16, 3, 30))
        XCTAssertNil(later.deviation)
        XCTAssertNil(later.activity)
        XCTAssertEqual(later.latestRating?.id, second.id)
        XCTAssertEqual(later.reading(for: .heartRate)?.value, 80)
        XCTAssertEqual(later.reading(for: .hrvSDNN)?.value, 40)
        XCTAssertNil(later.reading(for: .respiratoryRate), "呼吸频率只采集，不再进入在线判定/共享时间线")
        XCTAssertEqual(timeline.selection(at: date(15, 12)).at, window.start)
        XCTAssertEqual(timeline.selection(at: date(17, 12)).at, window.end)
    }

    func testSharedTimelineClipsSpansAndFiltersRatingsAndPointsToWindow() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let previous = makeEpisode(id: "previous", start: date(15, 23, 30), end: date(16, 0, 30))
        let later = makeEpisode(id: "later", start: date(16, 11), end: date(16, 12))
        let activity = PhoneTimelineActivitySpan(id: "late-activity", start: date(16, 9), end: date(16, 12), level: .high, detail: "已确认高活动")
        var withdrawn = record(createdAt: date(16, 1), occurredAt: date(16, 1), stress: .moderate)
        withdrawn.state = .withdrawn
        let active = record(createdAt: date(16, 2), occurredAt: date(16, 2), stress: .mild)
        let future = record(createdAt: date(16, 11), occurredAt: date(16, 11), stress: .high)
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [previous, later], ratings: [withdrawn, active, future],
            activities: [activity],
            metricPoints: [
                PhoneTimelineMetricPoint(id: "before", metric: .heartRate, at: date(15, 23), value: 1),
                PhoneTimelineMetricPoint(id: "at-start", metric: .heartRate, at: window.start, value: 2),
                PhoneTimelineMetricPoint(id: "at-end", metric: .heartRate, at: window.end, value: 3),
                PhoneTimelineMetricPoint(id: "after", metric: .heartRate, at: date(16, 10, 1), value: 4)
            ]
        )
        XCTAssertEqual(timeline.deviationSpans.map(\.id), ["previous"])
        XCTAssertEqual(timeline.deviationSpans.first?.start, window.start)
        XCTAssertEqual(timeline.deviationSpans.first?.end, date(16, 0, 30))
        XCTAssertEqual(timeline.activitySpans.first?.end, window.end)
        XCTAssertEqual(timeline.ratingMarkers.map(\.id), [active.id])
        XCTAssertEqual(timeline.metricPoints.map(\.id), ["at-start", "at-end"])
    }

    func testSharedTimelineShowsActiveEpisodeAtItsFirstThresholdInstant() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let active = makeEpisode(id: "active-now", start: window.end, end: nil)
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [active], ratings: [], activities: [], metricPoints: []
        )
        XCTAssertEqual(timeline.deviationSpans.map(\.id), ["active-now"])
        XCTAssertEqual(timeline.deviationSpans.first?.start, window.end)
        XCTAssertEqual(timeline.deviationSpans.first?.end, window.end)
        let current = timeline.selection(at: window.end)
        XCTAssertEqual(current.deviation?.id, "active-now")
        XCTAssertEqual(current.deviation?.label, "\(active.band.displayName) · \(active.direction.displayName)")
        XCTAssertNil(timeline.selection(at: window.end.addingTimeInterval(-1)).deviation, "首次达标前的时刻不能看到事件")
    }

    func testPersonalBandIsClippedToCurrentContextCoverage() {
        let window = DateInterval(start: date(16, 7, 30), end: date(16, 10, 30))
        let range = PhonePersonalRange(lower: 50, upper: 80)
        let context = BaselineContextKey(time: .timeOfDay(BaselineMinuteBand(startMinute: 540, endMinute: 720)))
        let band = PhoneCurvePersonalBandBuilder.build(context: context, range: range, window: window, calendar: calendar)
        XCTAssertEqual(band?.range, range)
        XCTAssertEqual(band?.context, context)
        XCTAssertEqual(band?.intervals, [DateInterval(start: date(16, 9), end: date(16, 10, 30))])
        let activityContext = BaselineContextKey(time: context.time, activity: .typical)
        XCTAssertEqual(
            PhoneCurvePersonalBandBuilder.build(context: activityContext, range: range, window: window, calendar: calendar)?.context,
            activityContext
        )
        let repeated = PhoneCurvePersonalBandBuilder.build(
            context: context, range: range,
            window: DateInterval(start: date(15, 8), end: date(17, 12)), calendar: calendar
        )
        XCTAssertEqual(repeated?.intervals.count, 3)
        XCTAssertEqual(repeated?.intervals.first?.start, date(15, 9))
        XCTAssertEqual(repeated?.intervals.last?.end, date(17, 12))
        XCTAssertNil(PhoneCurvePersonalBandBuilder.build(
            context: BaselineContextKey(time: .timeOfDay(BaselineMinuteBand(startMinute: 720, endMinute: 900))),
            range: range, window: window, calendar: calendar
        ))
        let curve = PhoneMetricCurveBuilder.build(
            metric: .heartRate, observations: [], range: .sixHours, asOf: date(16, 10, 30),
            calendar: calendar, personalBand: band
        )
        XCTAssertEqual(curve.personalBand, band)
        XCTAssertEqual(curve.personalRange, range)
    }

    func testPersonalBandWakeAlignmentRespectsPolicyWindowAndNeedsAnchor() {
        let window = DateInterval(start: date(16, 6), end: date(16, 11))
        let range = PhonePersonalRange(lower: 50, upper: 80)
        let context = BaselineContextKey(time: .sinceWake(BaselineMinuteBand(startMinute: 180, endMinute: 240)))
        let wake = date(16, 6, 15)
        let band = PhoneCurvePersonalBandBuilder.build(
            context: context, range: range, window: window, calendar: calendar, wakeAnchorDate: wake
        )
        XCTAssertEqual(band?.intervals, [DateInterval(start: date(16, 9, 15), end: date(16, 10, 15))])
        XCTAssertNil(PhoneCurvePersonalBandBuilder.build(context: context, range: range, window: window, calendar: calendar))
        XCTAssertNil(PhoneCurvePersonalBandBuilder.build(
            context: context, range: range, window: window, calendar: calendar, wakeAnchorDate: date(15, 6, 15)
        ))
        let fullFirstHour = PhoneCurvePersonalBandBuilder.build(
            context: BaselineContextKey(time: .sinceWake(BaselineMinuteBand(startMinute: 0, endMinute: 60))),
            range: range, window: window, calendar: calendar, wakeAnchorDate: wake
        )
        XCTAssertEqual(fullFirstHour?.intervals, [DateInterval(start: wake, end: date(16, 7, 15))])
    }

    func testSharedTimelineArrivalTimeControlsVisibilityAndSelection() {
        let window = DateInterval(start: date(16, 9), end: date(16, 10))
        let old = PhoneTimelineMetricPoint(id: "old", metric: .heartRate, at: date(16, 9, 10), value: 70)
        let delayed = PhoneTimelineMetricPoint(
            id: "delayed", metric: .heartRate, at: date(16, 9, 20), value: 72, arrivedAt: date(16, 9, 28)
        )
        let unavailable = PhoneTimelineMetricPoint(
            id: "unavailable", metric: .heartRate, at: date(16, 9, 30), value: 74, arrivedAt: date(16, 10, 30)
        )
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [old, delayed, unavailable]
        )
        XCTAssertEqual(timeline.metricPoints.map(\.id), ["old", "delayed"])
        XCTAssertEqual(timeline.selection(at: date(16, 9, 25)).reading(for: .heartRate)?.value, 70)
        XCTAssertEqual(timeline.selection(at: date(16, 9, 28)).reading(for: .heartRate)?.value, 72)
        XCTAssertEqual(timeline.selection(at: date(16, 9, 45)).reading(for: .heartRate)?.value, 72)
    }

    func testSharedTimelineUsesUnifiedFourHourInclusiveFreshnessAndSingleSDNN() {
        let window = DateInterval(start: date(16, 1), end: date(16, 13))
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [],
            metricPoints: [
                PhoneTimelineMetricPoint(id: "hr", metric: .heartRate, at: date(16, 5), value: 70),
                PhoneTimelineMetricPoint(id: "sdnn", metric: .hrvSDNN, at: date(16, 5, 30), value: 45),
                PhoneTimelineMetricPoint(id: "rmssd", metric: .hrvRMSSD, at: date(16, 5, 45), value: 32)
            ]
        )
        let heartBoundary = timeline.selection(at: date(16, 9))
        XCTAssertEqual(heartBoundary.reading(for: .heartRate)?.ageSeconds, 14_400)
        XCTAssertEqual(heartBoundary.reading(for: .heartRate)?.freshnessWindowSeconds, 14_400)
        XCTAssertEqual(heartBoundary.reading(for: .heartRate)?.isFresh, true)
        let heartLate = timeline.selection(at: date(16, 9, 0, 1))
        XCTAssertEqual(heartLate.reading(for: .heartRate)?.isFresh, false)
        XCTAssertEqual(heartLate.reading(for: .heartRate)?.freshnessIssue, "已过期，不参与判定")

        let singleSDNN = timeline.selection(at: date(16, 9, 30))
        XCTAssertEqual(singleSDNN.reading(for: .hrvSDNN)?.freshSampleCount, 1)
        XCTAssertEqual(singleSDNN.reading(for: .hrvSDNN)?.requiredFreshSampleCount, 1)
        XCTAssertEqual(singleSDNN.reading(for: .hrvSDNN)?.isFresh, true)
        XCTAssertNil(singleSDNN.reading(for: .hrvSDNN)?.freshnessIssue)
        let singleSDNNLate = timeline.selection(at: date(16, 9, 30, 1))
        XCTAssertEqual(singleSDNNLate.reading(for: .hrvSDNN)?.isFresh, false)

        let singleRMSSD = timeline.selection(at: date(16, 9, 45))
        XCTAssertEqual(singleRMSSD.reading(for: .hrvRMSSD)?.freshSampleCount, 1)
        XCTAssertEqual(singleRMSSD.reading(for: .hrvRMSSD)?.isFresh, true)
        XCTAssertEqual(timeline.selection(at: date(16, 9, 45, 1)).reading(for: .hrvRMSSD)?.isFresh, false)
    }

    func testSharedTimelineFindsLookbackOutsideShortWindowAndHonorsArrivalTime() {
        let window = DateInterval(start: date(16, 9), end: date(16, 9, 30))
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [],
            metricPoints: [
                PhoneTimelineMetricPoint(id: "outside-window", metric: .heartRate, at: date(16, 6), value: 68),
                PhoneTimelineMetricPoint(
                    id: "delayed-sdnn", metric: .hrvSDNN, at: date(16, 6, 30), value: 42,
                    arrivedAt: date(16, 9, 20)
                ),
                PhoneTimelineMetricPoint(
                    id: "newer-hr", metric: .heartRate, at: date(16, 9, 20), value: 76,
                    arrivedAt: date(16, 9, 25)
                )
            ]
        )
        XCTAssertEqual(timeline.metricPoints.map(\.id), ["newer-hr"],
                       "窗口外的 4 小时检索点不应被当成可视曲线点")
        XCTAssertEqual(timeline.lookbackMetricPoints.map(\.id), ["outside-window", "delayed-sdnn", "newer-hr"])
        let beforeDelay = timeline.selection(at: date(16, 9, 10))
        XCTAssertEqual(beforeDelay.reading(for: .hrvSDNN)?.value, nil)
        XCTAssertEqual(beforeDelay.reading(for: .heartRate)?.value, 68)
        XCTAssertEqual(beforeDelay.reading(for: .heartRate)?.ageSeconds, 11_400)
        XCTAssertEqual(beforeDelay.reading(for: .heartRate)?.isFresh, true)
        let afterDelay = timeline.selection(at: date(16, 9, 20))
        XCTAssertEqual(afterDelay.reading(for: .hrvSDNN)?.value, 42)
        XCTAssertEqual(afterDelay.reading(for: .hrvSDNN)?.isFresh, true)
        XCTAssertEqual(afterDelay.reading(for: .heartRate)?.value, 68)
        let afterNewer = timeline.selection(at: date(16, 9, 25))
        XCTAssertEqual(afterNewer.reading(for: .heartRate)?.value, 76)
        XCTAssertEqual(afterNewer.reading(for: .heartRate)?.at, date(16, 9, 20))
        XCTAssertEqual(afterNewer.reading(for: .hrvSDNN)?.isFresh, true)
        XCTAssertEqual(timeline.selection(at: date(16, 10, 30)).at, window.end,
                       "滑块选择被限制在可视范围内，查询不越过窗口末端")
    }

    func testSharedTimelineCrossMidnightUsesQueryTimeNotBaselineDay() {
        let window = DateInterval(start: date(16, 0), end: date(16, 6))
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [],
            metricPoints: [
                PhoneTimelineMetricPoint(id: "previous-night", metric: .heartRate, at: date(15, 23), value: 64)
            ]
        )
        XCTAssertEqual(timeline.selection(at: date(16, 2, 30)).reading(for: .heartRate)?.isFresh, true)
        XCTAssertEqual(timeline.selection(at: date(16, 3, 0)).reading(for: .heartRate)?.ageSeconds, 14_400)
        XCTAssertEqual(timeline.selection(at: date(16, 3, 1)).reading(for: .heartRate)?.isFresh, false)
    }

    func testSharedTimelineReturnsEverySameTimeRatingAndKeepsRowsIndependent() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let instant = date(16, 2)
        let first = record(
            createdAt: date(16, 4), occurredAt: instant, stress: .mild,
            physical: .high, mental: .moderate, factors: [.work]
        )
        let second = record(
            createdAt: instant.addingTimeInterval(300), occurredAt: instant,
            stress: .extreme, factors: [.caffeine]
        )
        var withdrawn = record(createdAt: instant.addingTimeInterval(60), occurredAt: instant, stress: .moderate)
        withdrawn.state = .withdrawn
        let later = record(createdAt: instant.addingTimeInterval(3600), occurredAt: instant.addingTimeInterval(3600), stress: .moderate)
        let episode = makeEpisode(id: "dev", start: date(16, 1, 30), end: date(16, 3))
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [episode], ratings: [first, second, withdrawn, later],
            activities: [], metricPoints: []
        )
        let group = timeline.ratings(at: instant)
        XCTAssertEqual(group.count, 2, "同一发生时刻的两笔有效自评都要返回，撤回应排除")
        XCTAssertEqual(Set(group.map { $0.id }), Set([first.id, second.id]))
        let selection = timeline.selection(at: instant)
        XCTAssertEqual(selection.deviation?.id, "dev")
        XCTAssertEqual(timeline.coverage(at: instant)?.kind, .missing, "未提供评估区间时视为缺测，但缺测不得遮住另外两行")
        XCTAssertTrue(selection.latestRating.map { group.contains($0) } ?? false, "旧的单一 latestRating 仍保留且不能凭空造出来")
        XCTAssertTrue(timeline.ratings(at: date(16, 4)).isEmpty)
        XCTAssertEqual(timeline.ratings(at: date(16, 3)).count, 1, "不把较早自评跨时点冒充当前自评点")
        XCTAssertEqual(timeline.ratings(at: date(16, 3)).first?.id, later.id)
        XCTAssertEqual(timeline.ratings(at: date(15, 23, 59, 59)).count, 0)
    }

    func testSharedTimelineCoverageBandsKeepMissingInsufficientAndUncomputedDisjoint() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let intervals = [
            PhoneStatusObservationInterval(start: date(16, 0), end: date(16, 1), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 1), end: date(16, 2), status: .abstained),
            PhoneStatusObservationInterval(start: date(16, 2), end: date(16, 3), status: .mildDeviation),
            PhoneStatusObservationInterval(start: date(16, 4), end: date(16, 5), status: .obviousDeviation),
            PhoneStatusObservationInterval(start: date(16, 7), end: date(16, 8), status: .similar)
        ]
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [],
            coverageIntervals: intervals, uncomputedSeconds: 3_600
        )
        XCTAssertEqual(timeline.coverageBands.map(\.kind), [
            .insufficientEvidence, .missing, .missing, .missing, .uncomputed
        ])
        XCTAssertEqual(timeline.coverageBands.map(\.kind.displayName), ["证据不足", "缺测", "缺测", "缺测", "未计算"])
        XCTAssertEqual(timeline.coverageBands.map(\.start), [
            date(16, 1), date(16, 3), date(16, 5), date(16, 8), date(16, 9)
        ])
        XCTAssertEqual(timeline.coverageBands.map(\.end), [
            date(16, 2), date(16, 4), date(16, 7), date(16, 9), date(16, 10)
        ])
        XCTAssertNil(timeline.coverage(at: date(16, 0, 30)), "已正常评估的三档区间不是覆盖带")
        XCTAssertEqual(timeline.coverage(at: date(16, 1))?.kind, .insufficientEvidence)
        XCTAssertNil(timeline.coverage(at: date(16, 2)))
        XCTAssertEqual(timeline.coverage(at: date(16, 3))?.kind, .missing)
        XCTAssertEqual(timeline.coverage(at: date(16, 9, 30))?.kind, .uncomputed)
        XCTAssertEqual(timeline.coverage(at: window.end)?.kind, .uncomputed, "默认滑块停在 asOf=windowEnd，也必须显示末尾未计算/缺测")
        let total = timeline.coverageBands.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        XCTAssertEqual(total, 21_600, accuracy: 0.01)
        for pair in zip(timeline.coverageBands, timeline.coverageBands.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0.end, pair.1.start, "覆盖带不能重叠")
        }
    }

    func testSharedTimelineRetainsEndedInstantDeviationAndCarriesOngoingDayMetadata() throws {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let instant = date(16, 2)
        let instantEpisode = makeEpisode(id: "instant", start: instant, end: instant)
        let instantEvent = PhoneStatusDayDeviationEvent(
            id: "instant", evidenceStartedAt: instant, endedAt: instant,
            windowStart: window.start, windowEnd: window.end, direction: .higher,
            triggerMetrics: [.heartRate, .hrvSDNN], endReason: .recovered, isCarriedIn: false
        )
        let instantTimeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [instantEpisode], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [instantEvent]
        )
        XCTAssertEqual(instantTimeline.deviationSpans.count, 1, "已结束的零宽事件必须是瞬时标记，不能被过滤丢掉")
        let span = instantTimeline.deviationSpans[0]
        XCTAssertTrue(span.isInstant)
        XCTAssertEqual(span.start, instant)
        XCTAssertEqual(span.end, instant)
        XCTAssertEqual(span.dayDeviationEvent, instantEvent)
        XCTAssertEqual(span.dayDeviationEvent?.triggerMetrics, [.heartRate, .hrvSDNN])
        XCTAssertEqual(span.dayDeviationEvent?.spanSeconds, 0)
        XCTAssertEqual(instantTimeline.selection(at: instant).deviation?.id, "instant")
        XCTAssertNil(instantTimeline.selection(at: instant.addingTimeInterval(-1)).deviation)

        let carried = makeEpisode(id: "carried", start: date(15, 23), end: nil)
        let carriedEvent = PhoneStatusDayDeviationEvent(
            id: "carried", evidenceStartedAt: date(15, 23), endedAt: nil,
            windowStart: window.start, windowEnd: window.end, direction: .higher,
            triggerMetrics: nil, endReason: nil, isCarriedIn: true
        )
        let carriedTimeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [carried], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [carriedEvent]
        )
        let carriedSpan = try XCTUnwrap(carriedTimeline.deviationSpans.first)
        XCTAssertEqual(carriedSpan.start, window.start)
        XCTAssertEqual(carriedSpan.end, window.end)
        XCTAssertFalse(carriedSpan.isInstant)
        XCTAssertEqual(carriedSpan.dayDeviationEvent?.isCarriedIn, true)
        XCTAssertEqual(carriedSpan.dayDeviationEvent?.isOngoing, true)
        XCTAssertEqual(carriedSpan.dayDeviationEvent?.evidenceStartedAt, date(15, 23))
        XCTAssertEqual(carriedSpan.dayDeviationEvent?.spanSeconds, 36_000)
        XCTAssertNil(carriedSpan.dayDeviationEvent?.triggerMetrics)
        XCTAssertEqual(carriedTimeline.selection(at: date(16, 5)).deviation?.id, "carried")
    }

    func testSharedTimelineShortWindowClipsEndedDeviationMetadataToDisplayedSpan() throws {
        let dayStart = date(16, 0)
        let asOf = date(16, 10)
        let window = DateInterval(start: date(16, 9), end: asOf)
        let episode = makeEpisode(id: "short-ended", start: date(16, 8, 30), end: date(16, 9, 30))
        let dayEvent = PhoneStatusDayDeviationEvent(
            id: episode.id, evidenceStartedAt: episode.startedAt, endedAt: episode.closedAt,
            windowStart: dayStart, windowEnd: asOf, direction: .higher,
            triggerMetrics: [.heartRate], endReason: .recovered, isCarriedIn: false
        )
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [episode], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [dayEvent]
        )
        let span = try XCTUnwrap(timeline.deviationSpans.first)
        let metadata = try XCTUnwrap(span.dayDeviationEvent)
        XCTAssertEqual(span.start, window.start)
        XCTAssertEqual(span.end, date(16, 9, 30))
        XCTAssertEqual(metadata.windowStart, window.start)
        XCTAssertEqual(metadata.windowEnd, window.end)
        XCTAssertEqual(metadata.clippedStart, span.start)
        XCTAssertEqual(metadata.clippedEnd, span.end)
        XCTAssertEqual(metadata.spanSeconds, 1_800, accuracy: 0.01)
        XCTAssertEqual(metadata.spanSeconds, span.end.timeIntervalSince(span.start), accuracy: 0.01)
        XCTAssertEqual(metadata.evidenceStartedAt, date(16, 8, 30))
        XCTAssertEqual(metadata.triggerMetrics, [.heartRate])
        XCTAssertEqual(metadata.endReason, .recovered)
        XCTAssertFalse(metadata.isOngoing)
        XCTAssertFalse(span.isInstant)
        XCTAssertNotEqual(metadata, dayEvent, "短窗元数据必须是按当前窗口裁剪后的副本")
        XCTAssertEqual(dayEvent.windowEnd, asOf, "原始日级元数据不被修改")
        XCTAssertEqual(dayEvent.spanSeconds, 3_600, accuracy: 0.01)
        XCTAssertEqual(timeline.selection(at: date(16, 9)).deviation?.id, episode.id)
        XCTAssertNil(timeline.selection(at: date(16, 9, 30, 1)).deviation, "结束之后不可选")
        XCTAssertEqual(timeline.selection(at: date(16, 9, 30)).deviation?.id, episode.id)
    }

    func testSharedTimelineShortWindowClipsOngoingAndWindowTruncatedEndedMetadata() throws {
        let dayStart = date(16, 0)
        let asOf = date(16, 11)
        let window = DateInterval(start: date(16, 9), end: date(16, 10))
        let ongoingEpisode = makeEpisode(id: "short-ongoing", start: date(16, 8, 30), end: nil)
        let ongoingEvent = PhoneStatusDayDeviationEvent(
            id: ongoingEpisode.id, evidenceStartedAt: ongoingEpisode.startedAt, endedAt: nil,
            windowStart: dayStart, windowEnd: asOf, direction: .higher,
            triggerMetrics: nil, endReason: nil, isCarriedIn: false
        )
        let ongoingTimeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [ongoingEpisode], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [ongoingEvent]
        )
        let ongoingSpan = try XCTUnwrap(ongoingTimeline.deviationSpans.first)
        let ongoingMetadata = try XCTUnwrap(ongoingSpan.dayDeviationEvent)
        XCTAssertEqual(ongoingSpan.start, window.start)
        XCTAssertEqual(ongoingSpan.end, window.end)
        XCTAssertEqual(ongoingMetadata.clippedStart, window.start)
        XCTAssertEqual(ongoingMetadata.clippedEnd, window.end)
        XCTAssertEqual(ongoingMetadata.spanSeconds, 3_600, accuracy: 0.01)
        XCTAssertTrue(ongoingMetadata.isOngoing)
        XCTAssertEqual(ongoingMetadata.evidenceStartedAt, date(16, 8, 30))
        XCTAssertFalse(ongoingSpan.isInstant)
        XCTAssertEqual(ongoingTimeline.selection(at: asOf).deviation?.id, ongoingEpisode.id)

        let endedEpisode = makeEpisode(id: "short-truncated-ended", start: date(16, 9, 20), end: date(16, 11))
        let endedEvent = PhoneStatusDayDeviationEvent(
            id: endedEpisode.id, evidenceStartedAt: endedEpisode.startedAt, endedAt: endedEpisode.closedAt,
            windowStart: dayStart, windowEnd: asOf, direction: .higher,
            triggerMetrics: [.hrvSDNN], endReason: .recovered, isCarriedIn: false
        )
        let endedTimeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [endedEpisode], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [endedEvent]
        )
        let endedSpan = try XCTUnwrap(endedTimeline.deviationSpans.first)
        let endedMetadata = try XCTUnwrap(endedSpan.dayDeviationEvent)
        XCTAssertEqual(endedSpan.start, date(16, 9, 20))
        XCTAssertEqual(endedSpan.end, window.end)
        XCTAssertEqual(endedMetadata.clippedStart, endedSpan.start)
        XCTAssertEqual(endedMetadata.clippedEnd, endedSpan.end)
        XCTAssertEqual(endedMetadata.spanSeconds, 2_400, accuracy: 0.01)
        XCTAssertEqual(endedMetadata.endedAt, date(16, 11), "原始结束时刻仍保留")
        XCTAssertFalse(endedMetadata.isOngoing)
        XCTAssertFalse(endedSpan.isInstant)
        XCTAssertEqual(endedEvent.spanSeconds, 6_000, accuracy: 0.01)
        XCTAssertEqual(endedTimeline.selection(at: date(16, 10)).deviation?.id, endedEpisode.id)
    }

    func testSharedTimelineShortWindowKeepsCarriedInAndInstantMetadataConsistent() throws {
        let window = DateInterval(start: date(16, 0), end: date(16, 6))
        let carried = makeEpisode(id: "short-carried", start: date(15, 23), end: nil)
        let carriedEvent = PhoneStatusDayDeviationEvent(
            id: carried.id, evidenceStartedAt: date(15, 23), endedAt: nil,
            windowStart: date(16, 0), windowEnd: date(16, 10), direction: .higher,
            triggerMetrics: nil, endReason: nil, isCarriedIn: true
        )
        let carriedTimeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [carried], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [carriedEvent]
        )
        let carriedSpan = try XCTUnwrap(carriedTimeline.deviationSpans.first)
        let carriedMetadata = try XCTUnwrap(carriedSpan.dayDeviationEvent)
        XCTAssertEqual(carriedSpan.start, window.start)
        XCTAssertEqual(carriedSpan.end, window.end)
        XCTAssertEqual(carriedMetadata.windowStart, window.start)
        XCTAssertEqual(carriedMetadata.windowEnd, window.end)
        XCTAssertEqual(carriedMetadata.clippedStart, carriedSpan.start)
        XCTAssertEqual(carriedMetadata.clippedEnd, carriedSpan.end)
        XCTAssertEqual(carriedMetadata.spanSeconds, 21_600, accuracy: 0.01)
        XCTAssertEqual(carriedMetadata.evidenceStartedAt, date(15, 23))
        XCTAssertTrue(carriedMetadata.isCarriedIn)
        XCTAssertTrue(carriedMetadata.isOngoing)
        XCTAssertEqual(carriedEvent.spanSeconds, 36_000, accuracy: 0.01)
        XCTAssertEqual(carriedTimeline.selection(at: date(16, 5)).deviation?.id, carried.id)

        let instant = date(16, 2)
        let instantWindow = DateInterval(start: date(16, 1), end: date(16, 3))
        let instantEpisode = makeEpisode(id: "short-instant", start: instant, end: instant)
        let instantEvent = PhoneStatusDayDeviationEvent(
            id: instantEpisode.id, evidenceStartedAt: instant, endedAt: instant,
            windowStart: date(16, 0), windowEnd: date(16, 10), direction: .higher,
            triggerMetrics: [.heartRate, .hrvSDNN], endReason: .recovered, isCarriedIn: false
        )
        let instantTimeline = PhoneSharedTimelineBuilder.build(
            window: instantWindow, episodes: [instantEpisode], ratings: [], activities: [], metricPoints: [],
            dayDeviationEvents: [instantEvent]
        )
        let instantSpan = try XCTUnwrap(instantTimeline.deviationSpans.first)
        let instantMetadata = try XCTUnwrap(instantSpan.dayDeviationEvent)
        XCTAssertEqual(instantSpan.start, instant)
        XCTAssertEqual(instantSpan.end, instant)
        XCTAssertTrue(instantSpan.isInstant)
        XCTAssertEqual(instantMetadata.windowStart, instantWindow.start)
        XCTAssertEqual(instantMetadata.windowEnd, instantWindow.end)
        XCTAssertEqual(instantMetadata.clippedStart, instant)
        XCTAssertEqual(instantMetadata.clippedEnd, instant)
        XCTAssertEqual(instantMetadata.spanSeconds, 0)
        XCTAssertEqual(instantMetadata.endedAt, instant)
        XCTAssertEqual(instantMetadata.triggerMetrics, [.heartRate, .hrvSDNN])
        XCTAssertEqual(instantTimeline.selection(at: instant).deviation?.id, instantEpisode.id)
    }

    func testSharedTimelineCrossMidnightCoverageDoesNotClassifyUnreconstructedPriorDay() {
        let beforeMidnight = date(21, 18, 30)
        let midnight = date(22, 0)
        let asOf = date(22, 0, 30)
        let window = DateInterval(start: beforeMidnight, end: asOf)
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [],
            coverageIntervals: [
                PhoneStatusObservationInterval(start: midnight, end: asOf, status: .similar)
            ],
            uncomputedSeconds: 0
        )
        XCTAssertEqual(timeline.windowStart, beforeMidnight)
        XCTAssertEqual(timeline.windowEnd, asOf)
        XCTAssertEqual(timeline.coverageDomainStart, midnight)
        XCTAssertTrue(timeline.coverageBands.isEmpty, "昨日未重建时段不产生任何覆盖带")
        XCTAssertFalse(timeline.isCoverageClassified(at: beforeMidnight))
        XCTAssertFalse(timeline.isCoverageClassified(at: date(21, 23)))
        XCTAssertNil(timeline.coverage(at: date(21, 23)), "未纳入重建不等于缺测")
        XCTAssertTrue(timeline.isCoverageClassified(at: midnight))
        XCTAssertNil(timeline.coverage(at: midnight), "当日已计算的正常状态没有覆盖带")
        XCTAssertNil(timeline.coverage(at: asOf))
        XCTAssertEqual(timeline.coverageBands.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }, 0, accuracy: 0.01)
    }

    func testSharedTimelineExplicitCoverageDomainKeepsLeadingGapMissing() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [],
            coverageIntervals: [
                PhoneStatusObservationInterval(start: date(16, 2), end: date(16, 3), status: .similar)
            ],
            coverageDomainStart: date(16, 1)
        )
        XCTAssertEqual(timeline.coverageDomainStart, date(16, 1))
        XCTAssertEqual(timeline.coverageBands.map(\.kind), [.missing, .missing])
        XCTAssertEqual(timeline.coverageBands.map(\.start), [date(16, 1), date(16, 3)])
        XCTAssertEqual(timeline.coverageBands.map(\.end), [date(16, 2), date(16, 10)])
        XCTAssertFalse(timeline.isCoverageClassified(at: date(16, 0, 30)))
        XCTAssertNil(timeline.coverage(at: date(16, 0, 30)), "域外返回 nil，不能读作缺测")
        XCTAssertEqual(timeline.coverage(at: date(16, 1, 30))?.kind, .missing)
        XCTAssertNil(timeline.coverage(at: date(16, 2, 30)))
        XCTAssertEqual(timeline.coverageBands.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }, 28_800, accuracy: 0.01)
    }

    func testSharedTimelineExplicitCoverageDomainKeepsKindsDisjointAndBounded() {
        let window = DateInterval(start: date(16, 0), end: date(16, 10))
        let timeline = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [],
            coverageIntervals: [
                PhoneStatusObservationInterval(start: date(16, 2), end: date(16, 3), status: .similar),
                PhoneStatusObservationInterval(start: date(16, 4), end: date(16, 5), status: .abstained)
            ],
            uncomputedSeconds: 3_600,
            coverageDomainStart: date(16, 2)
        )
        XCTAssertEqual(timeline.coverageDomainStart, date(16, 2))
        XCTAssertEqual(timeline.coverageBands.map(\.kind), [.missing, .insufficientEvidence, .missing, .uncomputed])
        XCTAssertEqual(timeline.coverageBands.map(\.start), [date(16, 3), date(16, 4), date(16, 5), date(16, 9)])
        XCTAssertEqual(timeline.coverageBands.map(\.end), [date(16, 4), date(16, 5), date(16, 9), date(16, 10)])
        XCTAssertEqual(timeline.coverage(at: date(16, 1)).map(\.kind), nil)
        XCTAssertNil(timeline.coverage(at: date(16, 2, 30)))
        XCTAssertEqual(timeline.coverage(at: date(16, 3, 30))?.kind, .missing)
        XCTAssertEqual(timeline.coverage(at: date(16, 4, 30))?.kind, .insufficientEvidence)
        XCTAssertEqual(timeline.coverage(at: date(16, 5, 30))?.kind, .missing)
        XCTAssertEqual(timeline.coverage(at: date(16, 9, 30))?.kind, .uncomputed)
        XCTAssertEqual(timeline.coverage(at: window.end)?.kind, .uncomputed)
        let total = timeline.coverageBands.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        XCTAssertEqual(total, 25_200, accuracy: 0.01)
        for band in timeline.coverageBands {
            XCTAssertGreaterThan(band.end, band.start)
            XCTAssertGreaterThanOrEqual(band.start, timeline.coverageDomainStart)
            XCTAssertLessThanOrEqual(band.end, window.end)
        }
        for pair in zip(timeline.coverageBands, timeline.coverageBands.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0.end, pair.1.start, "覆盖带不能重叠")
        }
    }

    func testSharedTimelineCoverageDomainClampsToWindowAndNeverEmitsOutOfBoundsBands() {
        let window = DateInterval(start: date(16, 9), end: date(16, 10))
        let intervals = [
            PhoneStatusObservationInterval(start: date(16, 9), end: date(16, 9, 20), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 9, 40), end: date(16, 9, 50), status: .abstained)
        ]
        let early = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [],
            coverageIntervals: intervals, uncomputedSeconds: 600,
            coverageDomainStart: date(16, 8)
        )
        XCTAssertEqual(early.coverageDomainStart, window.start, "早于窗口的域起点被夹回窗口起点")
        XCTAssertEqual(early.coverageBands.map(\.kind), [.missing, .insufficientEvidence, .uncomputed])
        XCTAssertEqual(early.coverageBands.map(\.start), [date(16, 9, 20), date(16, 9, 40), date(16, 9, 50)])
        XCTAssertEqual(early.coverageBands.map(\.end), [date(16, 9, 40), date(16, 9, 50), date(16, 10)])
        XCTAssertEqual(early.coverage(at: date(16, 9, 30))?.kind, .missing)
        XCTAssertEqual(early.coverageBands.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }, 2_400, accuracy: 0.01)
        for band in early.coverageBands {
            XCTAssertGreaterThanOrEqual(band.start, window.start)
            XCTAssertLessThanOrEqual(band.end, window.end)
            XCTAssertGreaterThan(band.end, band.start)
        }
        for pair in zip(early.coverageBands, early.coverageBands.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0.end, pair.1.start)
        }

        let late = PhoneSharedTimelineBuilder.build(
            window: window, episodes: [], ratings: [], activities: [], metricPoints: [],
            coverageIntervals: intervals, uncomputedSeconds: 600,
            coverageDomainStart: date(16, 11)
        )
        XCTAssertEqual(late.coverageDomainStart, window.end, "晚于窗口的域起点被夹到窗口末端")
        XCTAssertTrue(late.coverageBands.isEmpty, "空分类域不能产生越界带")
        XCTAssertFalse(late.isCoverageClassified(at: date(16, 9, 30)))
        XCTAssertNil(late.coverage(at: window.end))

        let directEarly = PhoneSharedTimeline(
            windowStart: window.start, windowEnd: window.end, deviationSpans: [], activitySpans: [],
            ratingMarkers: [], metricPoints: [], coverageDomainStart: date(16, 8)
        )
        XCTAssertEqual(directEarly.coverageDomainStart, window.start)
        let directLate = PhoneSharedTimeline(
            windowStart: window.start, windowEnd: window.end, deviationSpans: [], activitySpans: [],
            ratingMarkers: [], metricPoints: [], coverageDomainStart: date(16, 12)
        )
        XCTAssertEqual(directLate.coverageDomainStart, window.end)
        XCTAssertFalse(directLate.isCoverageClassified(at: window.start))
    }

    /// 011r-3 复核修正：详情里的证据中断须按当前窗口裁剪，不能把昨日已结束的中断或
    /// 窗口外的结束时间直接带进今天；查看更早的 asOf 时也不能提前显示尚未发生的标记。
    func testEvidenceInterruptionDetailsClipToWindowAndAsOf() {
        let windowStart = date(16, 0)
        let windowEnd = date(16, 10)
        let event = PhoneStatusDayDeviationEvent(
            id: "history-reconstruction-episode-1", evidenceStartedAt: date(15, 22), endedAt: nil,
            windowStart: windowStart, windowEnd: windowEnd, direction: .higher,
            triggerMetrics: [.heartRate], endReason: nil, isCarriedIn: true,
            source: .historyReconstruction, evidenceInterruptions: [
                DeviationEvidenceInterruption(startedAt: date(15, 23), markedAt: date(15, 23, 30), endedAt: date(15, 23, 45)),
                DeviationEvidenceInterruption(startedAt: date(15, 23, 50), markedAt: date(15, 23, 55), endedAt: date(16, 0, 30)),
                DeviationEvidenceInterruption(startedAt: date(16, 9, 30), markedAt: date(16, 9, 50), endedAt: date(16, 10, 20)),
                DeviationEvidenceInterruption(startedAt: date(16, 9, 40), markedAt: date(16, 9, 45), endedAt: nil),
                DeviationEvidenceInterruption(startedAt: date(16, 10, 30), markedAt: nil, endedAt: date(16, 10, 40)),
                DeviationEvidenceInterruption(startedAt: date(16, 9, 20), markedAt: date(16, 10, 5), endedAt: date(16, 10, 20)),
            ]
        )
        let clipped = event.clippedEvidenceInterruptions()
        XCTAssertEqual(clipped.count, 4, "窗口前已结束和窗口后才开始的段应被排除")
        XCTAssertEqual(clipped.map(\.startedAt), [windowStart, date(16, 9, 30), date(16, 9, 40), date(16, 9, 20)])
        XCTAssertEqual(clipped.map(\.endedAt), [date(16, 0, 30), windowEnd, nil, windowEnd])
        XCTAssertEqual(clipped[0].markedAt, date(15, 23, 55), "原窗口内片段保留已经发生的标记")
        XCTAssertEqual(clipped[1].markedAt, date(16, 9, 50))
        XCTAssertEqual(clipped[2].markedAt, date(16, 9, 45))
        XCTAssertNil(clipped[3].markedAt, "窗口结束前尚未到达的标记不能提前显示")
        XCTAssertEqual(event.evidenceInterruptions?.count, 6, "展示裁剪不破坏原始区间")

        let earlier = event.clippedEvidenceInterruptions(asOf: date(16, 9, 35))
        XCTAssertEqual(earlier.count, 3, "asOf 之后开始的中断不提前显示")
        XCTAssertEqual(earlier.map(\.startedAt), [windowStart, date(16, 9, 30), date(16, 9, 20)])
        XCTAssertEqual(earlier.map(\.endedAt), [date(16, 0, 30), date(16, 9, 35), date(16, 9, 35)])
        XCTAssertNil(earlier[1].markedAt, "尚未到标记时刻")
        XCTAssertNil(earlier[2].markedAt)
    }
}
