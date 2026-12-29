import XCTest
@testable import HealthSyncCore
import Foundation

private final class BaselineEngineTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private var asOf: Date { date(2026, 12, 16, 12, 0) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    private func date(daysAgo: Int, hour: Int, minute: Int = 0) -> Date {
        let shifted = calendar.date(byAdding: .day, value: -daysAgo, to: asOf)!
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: shifted)!
    }

    private func makeObservation(
        id: String,
        metric: BaselineMetric = .heartRate,
        value: Double = 70,
        at: Date,
        unit: String? = nil,
        arrivalAt: Date? = nil,
        sampleEndedAt: Date? = nil,
        quality: BaselineObservationQuality = .accepted,
        issues: [DataQualityIssue] = [],
        activity: BaselineActivityContext = .unknown,
        source: DataQualitySource = DataQualitySource()
    ) -> BaselineObservation {
        BaselineObservation(
            id: id,
            metric: metric,
            value: value,
            unit: unit,
            sampledAt: at,
            sampleEndedAt: sampleEndedAt,
            arrivalAt: arrivalAt,
            source: source,
            activity: activity,
            quality: quality,
            qualityIssues: issues
        )
    }

    private func timeOfDayKey(_ at: Date, policy: BaselinePolicy = .candidateV1) -> BaselineContextKey {
        let context = BaselineEngine.timeContext(
            for: at, calendar: calendar, policy: policy, wakeAnchor: nil, asOf: asOf
        )
        return BaselineContextKey(time: context, activity: nil)
    }

    private func permissivePolicy() -> BaselinePolicy {
        var policy = BaselinePolicy()
        let easy = BaselineMaturityRequirement(
            minimumEffectiveDays: 1, minimumCoverage: 0, minimumSampleCount: 1,
            maximumRelativeDispersion: 1_000
        )
        policy.cautiousRequirement = easy
        policy.gradedRequirement = easy
        policy.stableRequirement = easy
        return policy
    }

    private func isSinceWake(_ context: BaselineContextKey) -> Bool {
        if case .sinceWake = context.time { return true }
        return false
    }

    func testMetricUnitsAndDistributionThresholds() {
        XCTAssertEqual(BaselineMetric.allCases.count, 9)
        XCTAssertEqual(BaselineMetric(dataQualityMetric: .hrvRMSSD), .hrvRMSSD)
        XCTAssertEqual(BaselineMetric.hrvSDNN.dataQualityMetric, .hrvSDNN)
        XCTAssertNil(BaselineMetric.restingHeartRate.dataQualityMetric)
        XCTAssertEqual(BaselineMetric.hrvSDNN.canonicalUnit, "ms")
        XCTAssertEqual(BaselineMetric.heartRate.normalizedUnit("bpm"), "count/min")
        XCTAssertEqual(BaselineMetric.heartRate.normalizedUnit("beats/min"), "count/min")
        XCTAssertEqual(BaselineMetric.hrvSDNN.normalizedUnit("milliseconds"), "ms")
        XCTAssertNil(BaselineMetric.hrvSDNN.normalizedUnit("%"))
        XCTAssertEqual(BaselineMetric.oxygenSaturation.normalizedUnit("percent"), "%")
        XCTAssertNil(BaselineMetric.oxygenSaturation.normalizedUnit("fraction"))
        XCTAssertEqual(BaselineMetric.sleepWristTemperature.normalizedUnit("°C"), "degC")
        XCTAssertEqual(BaselineMetric.sleepDuration.normalizedUnit("minutes"), "min")
        XCTAssertEqual(BaselineMetric.sleepContinuity.normalizedUnit("ratio"), "fraction")
        XCTAssertEqual(BaselineMetric.heartRate.normalizedUnit(""), nil)
        XCTAssertEqual(BaselineMetric.heartRate.normalizedUnit(nil), nil)

        let distribution = BaselineDistribution(values: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])!
        XCTAssertEqual(distribution.sampleCount, 10)
        XCTAssertEqual(distribution.p05, 1.45, accuracy: 0.000_001)
        XCTAssertEqual(distribution.p10, 1.9, accuracy: 0.000_001)
        XCTAssertEqual(distribution.median, 5.5, accuracy: 0.000_001)
        XCTAssertEqual(distribution.p90, 9.1, accuracy: 0.000_001)
        XCTAssertEqual(distribution.p95, 9.55, accuracy: 0.000_001)
        XCTAssertEqual(distribution.mad, 2.5, accuracy: 0.000_001)
        XCTAssertEqual(distribution.relativeDispersion!, 1.4826 * 2.5 / 5.5, accuracy: 0.000_001)
        XCTAssertEqual(distribution.classify(1.9), .similar)
        XCTAssertEqual(distribution.classify(1.899), .mildLower)
        XCTAssertEqual(distribution.classify(1.45), .mildLower)
        XCTAssertEqual(distribution.classify(1.4499), .obviousLower)
        XCTAssertEqual(distribution.classify(9.1), .similar)
        XCTAssertEqual(distribution.classify(9.1001), .mildHigher)
        XCTAssertEqual(distribution.classify(9.55), .mildHigher)
        XCTAssertEqual(distribution.classify(9.5501), .obviousHigher)
        XCTAssertEqual(distribution.classify(5), .similar)
        XCTAssertNil(distribution.classify(Double.nan))
        XCTAssertNil(BaselineDistribution(values: []))
        XCTAssertNil(BaselineDistribution(values: [Double.nan]))
        XCTAssertEqual(BaselineBand.similar.displayName, "与平时相近")
        XCTAssertEqual(BaselineBand.mildLower.displayName, "轻微偏离")
        XCTAssertEqual(BaselineBand.obviousHigher.displayName, "明显偏离")
        XCTAssertEqual(BaselineBand.mildLower.direction, .lower)
        XCTAssertEqual(BaselineBand.mildHigher.direction, .higher)
        XCTAssertEqual(BaselineBand.similar.direction, .within)
    }

    func testColdStartFromExistingHistoryUsesThreeLookbacks() {
        var observations: [BaselineObservation] = []
        // 011r：只用截至昨日（D=今天零点）的完整自然日，不含今日。
        for daysAgo in 1...60 {
            observations.append(makeObservation(
                id: "hr-\(daysAgo)-a", value: 70, at: date(daysAgo: daysAgo, hour: 9, minute: 30)
            ))
            observations.append(makeObservation(
                id: "hr-\(daysAgo)-b", value: 70, at: date(daysAgo: daysAgo, hour: 10, minute: 30)
            ))
        }
        let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        XCTAssertEqual(evaluation.exclusions.acceptedCount, 120)
        XCTAssertEqual(evaluation.exclusions.totalInputCount, 120)
        let context = timeOfDayKey(date(daysAgo: 12, hour: 10))
        let recent = evaluation.sevenDayAllDayVersion(for: .heartRate)!
        let primary = evaluation.version(metric: .heartRate, context: context, lookback: .primary)!
        let longTerm = evaluation.version(metric: .heartRate, context: context, lookback: .longTerm)!
        XCTAssertEqual(recent.sampleCount, 14)
        XCTAssertEqual(primary.sampleCount, 60)
        XCTAssertEqual(longTerm.sampleCount, 120)
        XCTAssertEqual(recent.maturity.effectiveDayCount, 60)
        XCTAssertEqual(recent.maturity.observedDaySpan, 60)
        XCTAssertEqual(recent.maturity.coverage, 1, accuracy: 0.000_001)
        XCTAssertEqual(primary.maturity.phase, .stable)
        XCTAssertEqual(primary.distribution.median, 70, accuracy: 0.000_001)
        XCTAssertEqual(recent.context.time, .allDay)
        XCTAssertNil(evaluation.version(metric: .heartRate, context: context, lookback: .recent))
        XCTAssertEqual(evaluation.versions(metric: .heartRate).count, 3)
        XCTAssertEqual(evaluation.auxiliaryAllDayVersion(for: .heartRate)?.context.time, .allDay)
        XCTAssertEqual(evaluation.auxiliaryAllDayVersion(for: .heartRate)?.lookback, .recent)
        let empty = BaselineEngine.build(observations: [], asOf: asOf, calendar: calendar)
        XCTAssertTrue(empty.versions.isEmpty)
        XCTAssertEqual(empty.exclusions.totalInputCount, 0)
    }

    func testFutureObservationsFutureArrivalsAndFutureWakeAreExcluded() {
        var past: [BaselineObservation] = []
        for offset in 0..<5 {
            past.append(makeObservation(id: "past-\(offset)", value: 70,
                at: date(daysAgo: offset + 1, hour: 10)))
        }
        let futureSample = makeObservation(id: "future-sample", value: 999,
            at: asOf.addingTimeInterval(3_600))
        let futureArrival = makeObservation(id: "future-arrival", value: 999,
            at: date(daysAgo: 1, hour: 10), arrivalAt: asOf.addingTimeInterval(3_600))
        let futureAnchor = BaselineWakeAnchor(
            id: "future-anchor",
            wakeAt: date(daysAgo: 1, hour: 7),
            confirmedAt: asOf.addingTimeInterval(3_600)
        )
        let baseline = BaselineEngine.build(observations: past, asOf: asOf, calendar: calendar)
        let withFuture = BaselineEngine.build(
            observations: past + [futureSample, futureArrival],
            wakeAnchors: [futureAnchor], asOf: asOf, calendar: calendar
        )
        XCTAssertEqual(withFuture.exclusions.futureNotAvailableCount, 2)
        XCTAssertEqual(withFuture.exclusions.acceptedCount, past.count)
        XCTAssertEqual(withFuture.versions.map(\.id), baseline.versions.map(\.id))
        XCTAssertTrue(withFuture.versions.allSatisfy { version in
            version.evidence.allSatisfy { $0.id != "future-sample" && $0.id != "future-arrival" }
        })
        XCTAssertFalse(withFuture.versions.contains { isSinceWake($0.context) })

        // 到了下一个本地日，之前的未来样本已成为昨日数据，可纳入截至昨日的基线。
        let later = asOf.addingTimeInterval(86_400)
        let after = BaselineEngine.build(
            observations: past + [futureSample, futureArrival],
            wakeAnchors: [futureAnchor], asOf: later, calendar: calendar
        )
        XCTAssertTrue(after.versions.contains { isSinceWake($0.context) })
        XCTAssertTrue(after.versions.flatMap(\.evidence).contains { $0.id == "future-sample" })
        XCTAssertTrue(after.exclusions.acceptedCount > withFuture.exclusions.acceptedCount)
    }

    func testTimeOfDayBandsUseTheProvidedLocalCalendar() {
        let at = date(daysAgo: 1, hour: 9, minute: 30)
        let policy = BaselinePolicy.candidateV1
        let morning = BaselineEngine.timeContext(for: at, calendar: calendar, policy: policy,
            wakeAnchor: nil, asOf: asOf)
        XCTAssertEqual(morning, .timeOfDay(policy.timeOfDayBand(minuteOfDay: 9 * 60 + 30)))
        XCTAssertEqual(morning, .timeOfDay(BaselineMinuteBand(startMinute: 540, endMinute: 720)))

        let observations = [
            makeObservation(id: "a", value: 70, at: date(daysAgo: 1, hour: 9, minute: 30)),
            makeObservation(id: "b", value: 71, at: date(daysAgo: 1, hour: 11, minute: 59)),
            makeObservation(id: "c", value: 80, at: date(daysAgo: 1, hour: 12, minute: 0)),
        ]
        let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        let first = BaselineContextKey(time: .timeOfDay(BaselineMinuteBand(startMinute: 540, endMinute: 720)))
        let second = BaselineContextKey(time: .timeOfDay(BaselineMinuteBand(startMinute: 720, endMinute: 900)))
        let firstVersion = evaluation.version(metric: .heartRate, context: first, lookback: .primary)!
        let secondVersion = evaluation.version(metric: .heartRate, context: second, lookback: .primary)!
        XCTAssertEqual(firstVersion.includedSampleIDs, ["a", "b"])
        XCTAssertEqual(secondVersion.includedSampleIDs, ["c"])
        XCTAssertFalse(evaluation.versions.contains { $0.context.activity != nil })

        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let instant = date(2026, 12, 15, 1, 30)
        let shanghaiContext = BaselineEngine.timeContext(
            for: instant, calendar: shanghai, policy: policy, wakeAnchor: nil, asOf: asOf
        )
        XCTAssertEqual(shanghaiContext, .timeOfDay(BaselineMinuteBand(startMinute: 540, endMinute: 720)))
    }

    func testWakeAlignmentUsesElapsedTimeSinceConfirmedWake() {
        // 本测试聚焦晨间对齐与回退；使用放宽成熟度门槛的策略，避免小样本因积累期而弃权。
        let policy = permissivePolicy()
        let anchor = BaselineWakeAnchor(
            id: "wake-d1", wakeAt: date(daysAgo: 1, hour: 7),
            confirmedAt: date(daysAgo: 1, hour: 7, minute: 5)
        )
        XCTAssertTrue(BaselineEngine.isWakeAnchorEligible(anchor, asOf: asOf))
        XCTAssertFalse(BaselineEngine.isWakeAnchorEligible(
            BaselineWakeAnchor(id: "future", wakeAt: anchor.wakeAt, confirmedAt: asOf.addingTimeInterval(1)),
            asOf: asOf))
        XCTAssertFalse(BaselineEngine.isWakeAnchorEligible(
            BaselineWakeAnchor(id: "bad", wakeAt: anchor.wakeAt, confirmedAt: anchor.wakeAt.addingTimeInterval(-1)),
            asOf: asOf))

        let atEight = date(daysAgo: 1, hour: 8)
        XCTAssertEqual(
            BaselineEngine.timeContext(for: atEight, calendar: calendar, policy: policy,
                wakeAnchor: anchor, asOf: asOf),
            .sinceWake(policy.sinceWakeBand(minutesSinceWake: 60))
        )
        XCTAssertEqual(
            BaselineEngine.timeContext(for: date(daysAgo: 1, hour: 9), calendar: calendar, policy: policy,
                wakeAnchor: anchor, asOf: asOf).displayName,
            BaselineTimeContext.sinceWake(policy.sinceWakeBand(minutesSinceWake: 120)).displayName
        )
        XCTAssertEqual(
            BaselineEngine.timeContext(for: date(daysAgo: 1, hour: 6, minute: 59), calendar: calendar,
                policy: policy, wakeAnchor: anchor, asOf: asOf),
            .timeOfDay(policy.timeOfDayBand(minuteOfDay: 6 * 60 + 59))
        )

        let olderAnchor = BaselineWakeAnchor(id: "old", wakeAt: date(daysAgo: 1, hour: 6),
            confirmedAt: date(daysAgo: 1, hour: 6, minute: 5))
        let selected = BaselineEngine.eligibleWakeAnchor(
            for: atEight, from: [olderAnchor, anchor], asOf: asOf, policy: policy
        )
        XCTAssertEqual(selected?.id, "wake-d1")

        let anchors = [
            BaselineWakeAnchor(id: "d1-7", wakeAt: date(daysAgo: 1, hour: 7),
                confirmedAt: date(daysAgo: 1, hour: 7, minute: 5)),
            BaselineWakeAnchor(id: "d2-6", wakeAt: date(daysAgo: 2, hour: 6),
                confirmedAt: date(daysAgo: 2, hour: 6, minute: 5)),
        ]
        let observations = [
            makeObservation(id: "d1-8", at: date(daysAgo: 1, hour: 8)),
            makeObservation(id: "d1-9", at: date(daysAgo: 1, hour: 9)),
            makeObservation(id: "d2-8", at: date(daysAgo: 2, hour: 8)),
        ]
        let evaluation = BaselineEngine.build(
            observations: observations, wakeAnchors: anchors, asOf: asOf, calendar: calendar, policy: policy
        )
        let firstWake = BaselineContextKey(time: .sinceWake(policy.sinceWakeBand(minutesSinceWake: 60)))
        let secondWake = BaselineContextKey(time: .sinceWake(policy.sinceWakeBand(minutesSinceWake: 120)))
        XCTAssertEqual(evaluation.version(metric: .heartRate, context: firstWake)?.includedSampleIDs, ["d1-8"])
        XCTAssertEqual(evaluation.version(metric: .heartRate, context: secondWake)?.includedSampleIDs,
            ["d2-8", "d1-9"])

        let resolution = evaluation.resolve(
            metric: .heartRate, at: date(daysAgo: 1, hour: 8, minute: 15), calendar: calendar,
            confirmedWakeAnchor: anchors[0], lookback: .primary
        )
        XCTAssertEqual(resolution.selectedContext?.time, firstWake.time)
        XCTAssertEqual(resolution.requestedTimeContext, firstWake.time)
        XCTAssertFalse(resolution.isAbstained)
        XCTAssertTrue(resolution.fallbackReasons.contains(.unknownActivity))
        XCTAssertFalse(resolution.fallbackReasons.contains(.wakeAlignmentInsufficient))

        let withoutAnchors = BaselineEngine.build(
            observations: observations, asOf: asOf, calendar: calendar, policy: policy
        )
        let fallback = withoutAnchors.resolve(
            metric: .heartRate, at: date(daysAgo: 1, hour: 8, minute: 15), calendar: calendar,
            confirmedWakeAnchor: anchors[0], lookback: .primary
        )
        XCTAssertFalse(fallback.isAbstained)
        XCTAssertTrue(fallback.fallbackReasons.contains(.wakeAlignmentInsufficient))
        if case .timeOfDay = fallback.selectedContext?.time {} else { XCTFail("应回退到钟点基线") }
    }

    func testActivityContextsRequireEvidenceAndFallbackLowerConfidence() {
        let at = date(daysAgo: 1, hour: 10)
        let observations = [
            makeObservation(id: "low-evidenced", value: 70, at: at,
                activity: .init(level: .low, evidenceSampleIDs: ["steps-1"])),
            makeObservation(id: "typical", value: 71, at: at.addingTimeInterval(300),
                activity: .init(level: .typical)),
            makeObservation(id: "low-unevidenced", value: 72, at: at.addingTimeInterval(600),
                activity: .init(level: .low, evidenceSampleIDs: ["   "])),
        ]
        XCTAssertEqual(observations[2].activity.effectiveLevel, .unknown)
        let policy = permissivePolicy()
        let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar, policy: policy)
        let aggregate = timeOfDayKey(at, policy: policy)
        let low = BaselineContextKey(time: aggregate.time, activity: .low)
        let typical = BaselineContextKey(time: aggregate.time, activity: .typical)
        XCTAssertEqual(evaluation.version(metric: .heartRate, context: aggregate)?.includedSampleIDs.sorted(),
            ["low-evidenced", "low-unevidenced", "typical"])
        XCTAssertEqual(evaluation.version(metric: .heartRate, context: low)?.includedSampleIDs,
            ["low-evidenced"])
        XCTAssertEqual(evaluation.version(metric: .heartRate, context: typical)?.includedSampleIDs,
            ["typical"])
        XCTAssertNil(evaluation.version(metric: .heartRate,
            context: BaselineContextKey(time: aggregate.time, activity: .high)))

        let unknown = evaluation.resolve(
            metric: .heartRate, at: at.addingTimeInterval(120), calendar: calendar, lookback: .primary
        )
        XCTAssertEqual(unknown.selectedContext, aggregate)
        XCTAssertEqual(unknown.confidence, .reduced)
        XCTAssertEqual(unknown.fallbackReasons, [.unknownActivity])

        let highActivity = BaselineActivityContext(level: .high, evidenceSampleIDs: ["workout-1"])
        let fallback = evaluation.resolve(
            metric: .heartRate, at: at.addingTimeInterval(120), calendar: calendar,
            activity: highActivity, lookback: .primary
        )
        XCTAssertEqual(fallback.selectedContext, aggregate)
        XCTAssertEqual(fallback.confidence, .reduced)
        XCTAssertTrue(fallback.fallbackReasons.contains(.activityContextInsufficient))

        let exact = evaluation.resolve(
            metric: .heartRate, at: at.addingTimeInterval(120), calendar: calendar,
            activity: .init(level: .typical), lookback: .primary
        )
        XCTAssertEqual(exact.selectedContext, typical)
        XCTAssertEqual(exact.confidence, .standard)
        XCTAssertTrue(exact.fallbackReasons.isEmpty)
    }

    func testAccumulatingOrMissingBaselineAbstains() {
        let at = date(daysAgo: 1, hour: 10)
        let evaluation = BaselineEngine.build(
            observations: [makeObservation(id: "one", at: at)], asOf: asOf, calendar: calendar
        )
        let result = evaluation.resolve(metric: .heartRate, at: at.addingTimeInterval(60), calendar: calendar)
        XCTAssertTrue(result.isAbstained)
        XCTAssertEqual(result.abstentionReason, .insufficientBaseline)
        XCTAssertEqual(result.confidence, .reduced)
        XCTAssertFalse(result.attemptedContexts.isEmpty)

        let known = evaluation.resolve(
            metric: .heartRate, at: at.addingTimeInterval(60), calendar: calendar,
            activity: .init(level: .low, evidenceSampleIDs: ["step-1"])
        )
        XCTAssertTrue(known.isAbstained)
        XCTAssertEqual(known.attemptedContexts.first?.activity, .low)
        XCTAssertEqual(known.attemptedContexts.last?.activity, nil)

        let future = evaluation.resolve(
            metric: .heartRate, at: asOf.addingTimeInterval(1), calendar: calendar
        )
        XCTAssertTrue(future.isAbstained)
        XCTAssertEqual(future.abstentionReason, .evaluationIsInFuture)
    }

    func testMaturityLadderAtSixSevenFourteenAndThirtyDays() {
        let expected: [(Int, BaselineMaturityPhase)] = [
            (6, .accumulating), (7, .cautious), (13, .cautious), (14, .graded), (29, .graded), (30, .stable),
        ]
        for (days, phase) in expected {
            var observations: [BaselineObservation] = []
            for daysAgo in 1...days {
                for slot in 0..<4 {
                    observations.append(makeObservation(
                        id: "m-\(days)-\(daysAgo)-\(slot)", value: 70,
                        at: date(daysAgo: daysAgo, hour: 10, minute: slot * 15)
                    ))
                }
            }
            let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
            let context = timeOfDayKey(date(daysAgo: 1, hour: 10))
            let version = evaluation.version(metric: .heartRate, context: context, lookback: .primary)!
            XCTAssertEqual(version.maturity.phase, phase, "days=\(days)")
            XCTAssertEqual(version.maturity.effectiveDayCount, days, "days=\(days)")
            XCTAssertEqual(version.maturity.sampleCount, days * 4, "days=\(days)")
        }

        let six = BaselineEngine.build(
            observations: (1...6).flatMap { daysAgo in (0..<4).map { slot in
                makeObservation(id: "s-\(daysAgo)-\(slot)", at: date(daysAgo: daysAgo, hour: 10, minute: slot * 15))
            } },
            asOf: asOf, calendar: calendar
        )
        let sixVersion = six.version(metric: .heartRate,
            context: timeOfDayKey(date(daysAgo: 1, hour: 10)), lookback: .primary)!
        XCTAssertEqual(sixVersion.maturity.unmetGatesForNextPhase, [.effectiveDays])
    }

    func testMaturityGatesCoverageSampleCountAndStabilityIndependently() {
        let context = timeOfDayKey(date(daysAgo: 1, hour: 10))

        var sparse: [BaselineObservation] = []
        for (index, daysAgo) in [80, 70, 60, 50, 40, 30, 20].enumerated() {
            for slot in 0..<4 {
                sparse.append(makeObservation(
                    id: "sparse-\(index)-\(slot)", value: 70,
                    at: date(daysAgo: daysAgo, hour: 10, minute: slot * 15)
                ))
            }
        }
        let sparseEvaluation = BaselineEngine.build(observations: sparse, asOf: asOf, calendar: calendar)
        let sparseVersion = sparseEvaluation.version(metric: .heartRate, context: context, lookback: .longTerm)!
        XCTAssertEqual(sparseVersion.maturity.effectiveDayCount, 7)
        XCTAssertLessThan(sparseVersion.maturity.coverage, 0.5)
        XCTAssertEqual(sparseVersion.maturity.phase, .accumulating)
        XCTAssertTrue(sparseVersion.maturity.unmetGatesForNextPhase.contains(.coverage))
        XCTAssertFalse(sparseVersion.maturity.unmetGatesForNextPhase.contains(.effectiveDays))
        XCTAssertFalse(sparseVersion.maturity.unmetGatesForNextPhase.contains(.sampleCount))

        var fewSamples: [BaselineObservation] = []
        for daysAgo in 1...7 {
            fewSamples.append(makeObservation(id: "few-\(daysAgo)", at: date(daysAgo: daysAgo, hour: 10)))
        }
        let fewEvaluation = BaselineEngine.build(observations: fewSamples, asOf: asOf, calendar: calendar)
        let fewVersion = fewEvaluation.version(metric: .heartRate, context: context, lookback: .primary)!
        XCTAssertEqual(fewVersion.maturity.effectiveDayCount, 7)
        XCTAssertEqual(fewVersion.maturity.sampleCount, 7)
        XCTAssertEqual(fewVersion.maturity.phase, .accumulating)
        XCTAssertTrue(fewVersion.maturity.unmetGatesForNextPhase.contains(.sampleCount))
        XCTAssertFalse(fewVersion.maturity.unmetGatesForNextPhase.contains(.coverage))

        var unstable: [BaselineObservation] = []
        let values = [30.0, 70.0, 110.0, 150.0]
        for daysAgo in 1...7 {
            for slot in 0..<4 {
                unstable.append(makeObservation(
                    id: "unstable-\(daysAgo)-\(slot)", value: values[slot],
                    at: date(daysAgo: daysAgo, hour: 10, minute: slot * 15)
                ))
            }
        }
        let unstableEvaluation = BaselineEngine.build(observations: unstable, asOf: asOf, calendar: calendar)
        let unstableVersion = unstableEvaluation.version(
            metric: .heartRate, context: context, lookback: .primary)!
        XCTAssertGreaterThan(unstableVersion.maturity.relativeDispersion!, 0.5)
        XCTAssertEqual(unstableVersion.maturity.phase, .accumulating)
        XCTAssertTrue(unstableVersion.maturity.unmetGatesForNextPhase.contains(.stability))
        XCTAssertFalse(unstableVersion.maturity.unmetGatesForNextPhase.contains(.effectiveDays))
        XCTAssertFalse(unstableVersion.maturity.unmetGatesForNextPhase.contains(.sampleCount))
    }

    func testMaturityIsIndependentPerMetricAndContext() {
        var observations: [BaselineObservation] = []
        for daysAgo in 1...30 {
            for slot in 0..<4 {
                let activity: BaselineActivityContext = daysAgo <= 7
                    ? .init(level: .low, evidenceSampleIDs: ["steps-\(daysAgo)"])
                    : .unknown
                observations.append(makeObservation(
                    id: "hr-\(daysAgo)-\(slot)", value: 70,
                    at: date(daysAgo: daysAgo, hour: 10, minute: slot * 15),
                    activity: activity
                ))
            }
        }
        for daysAgo in 1...7 {
            for slot in 0..<4 {
                observations.append(makeObservation(
                    id: "sdnn-\(daysAgo)-\(slot)", metric: .hrvSDNN, value: 50,
                    at: date(daysAgo: daysAgo, hour: 10, minute: slot * 15)
                ))
            }
        }
        let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        let base = timeOfDayKey(date(daysAgo: 1, hour: 10))
        let hrAggregate = evaluation.version(metric: .heartRate, context: base, lookback: .primary)!
        let hrLow = evaluation.version(
            metric: .heartRate, context: BaselineContextKey(time: base.time, activity: .low), lookback: .primary)
        let sdnn = evaluation.version(metric: .hrvSDNN, context: base, lookback: .primary)!
        XCTAssertEqual(hrAggregate.maturity.phase, .stable)
        XCTAssertEqual(hrAggregate.maturity.effectiveDayCount, 30)
        XCTAssertEqual(hrLow?.maturity.phase, .cautious)
        XCTAssertEqual(hrLow?.maturity.effectiveDayCount, 7)
        XCTAssertEqual(sdnn.maturity.phase, .cautious)
        XCTAssertEqual(sdnn.maturity.effectiveDayCount, 7)
        XCTAssertTrue(evaluation.versions(metric: .hrvRMSSD).isEmpty)
    }

    func testVersionTraceabilityDeterminismAndRoundTrip() throws {
        let sourcePhone = DataQualitySource(sourceKey: "phone", name: "iPhone",
            bundleIdentifier: "com.example.health", deviceName: "iPhone 15")
        let sourceWatch = DataQualitySource(sourceKey: "watch", name: "Apple Watch")
        let day = date(daysAgo: 2, hour: 10)
        let observations = [
            makeObservation(id: "a", value: 60, at: day, source: sourcePhone),
            makeObservation(id: "b", value: 62, at: day.addingTimeInterval(300), source: sourceWatch),
            makeObservation(id: "c", value: 64, at: day.addingTimeInterval(600),
                arrivalAt: day.addingTimeInterval(1_000), issues: [.lateArrival], source: sourcePhone),
        ]
        let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        let context = timeOfDayKey(day)
        let version = evaluation.version(metric: .heartRate, context: context, lookback: .primary)!
        XCTAssertEqual(version.includedSampleIDs, ["a", "b", "c"])
        XCTAssertEqual(version.sampleCount, 3)
        XCTAssertEqual(version.qualityIssueCounts["lateArrival"], 1)
        XCTAssertEqual(evaluation.exclusions.acceptedQualityIssueCounts["lateArrival"], 1)
        XCTAssertEqual(version.sourceSummaries.count, 2)
        XCTAssertEqual(version.sourceSummaries.first { $0.identityKey == "key:phone" }?.sampleCount, 2)
        XCTAssertEqual(version.sourceSummaries.first { $0.identityKey == "key:watch" }?.sampleCount, 1)
        XCTAssertEqual(version.policy, BaselinePolicy.candidateV1)
        XCTAssertEqual(version.dataAvailableThrough, asOf)
        let todayStart = calendar.startOfDay(for: asOf)
        XCTAssertEqual(version.windowEnd, todayStart)
        XCTAssertEqual(version.windowStart, calendar.date(byAdding: .day, value: -30, to: todayStart)!)
        XCTAssertEqual(version.maturityWindowStart, calendar.date(byAdding: .day, value: -90, to: todayStart)!)
        XCTAssertEqual(evaluation.sevenDayAllDayVersion(for: .heartRate)?.windowStart,
            calendar.date(byAdding: .day, value: -7, to: todayStart))
        XCTAssertTrue(version.id.hasPrefix("baseline-v1-"))
        XCTAssertEqual(version.evidenceFingerprint,
            HealthSyncJSON.sha256Hex(try HealthSyncJSON.encode(version.evidence)))
        XCTAssertEqual(version.evidence.map { $0.id }, ["a", "b", "c"])

        let reordered = BaselineEngine.build(
            observations: observations.reversed(), asOf: asOf, calendar: calendar
        )
        XCTAssertEqual(evaluation, reordered)

        var changed = observations
        changed[1] = makeObservation(id: "b", value: 63, at: day.addingTimeInterval(300), source: sourceWatch)
        let changedEvaluation = BaselineEngine.build(observations: changed, asOf: asOf, calendar: calendar)
        XCTAssertNil(changedEvaluation.version(id: version.id))
        XCTAssertNotEqual(changedEvaluation.versions.first?.id, evaluation.versions.first?.id)

        let data = try HealthSyncJSON.encode(evaluation)
        let decoded = try HealthSyncJSON.decode(BaselineEvaluation.self, from: data)
        XCTAssertEqual(decoded, evaluation)
    }

    func testCompletedDayWindowsIncludeExactStartsAndExcludeTodayForAllThreeLookbacks() {
        let today = calendar.startOfDay(for: asOf)
        let day: TimeInterval = 86_400
        let recentStart = today.addingTimeInterval(-7 * day)
        let primaryStart = today.addingTimeInterval(-30 * day)
        let longTermStart = today.addingTimeInterval(-90 * day)
        let observations = [
            makeObservation(id: "recent-start", at: recentStart),
            makeObservation(id: "recent-before", at: recentStart.addingTimeInterval(-1)),
            makeObservation(id: "primary-start", at: primaryStart),
            makeObservation(id: "primary-before", at: primaryStart.addingTimeInterval(-1)),
            makeObservation(id: "long-term-start", at: longTermStart),
            makeObservation(id: "long-term-before", at: longTermStart.addingTimeInterval(-1)),
            makeObservation(id: "yesterday-last-second", at: today.addingTimeInterval(-1)),
            makeObservation(id: "today-midnight", at: today),
            makeObservation(id: "today-noon", at: today.addingTimeInterval(12 * 3_600)),
        ]
        let evaluation = BaselineEngine.build(
            observations: observations, asOf: asOf, calendar: calendar, policy: permissivePolicy()
        )
        let allEvidence = Set(evaluation.versions.flatMap(\.evidence).map(\.id))
        let sevenDay = evaluation.sevenDayAllDayVersion(for: .heartRate)!
        let primaryEvidence = Set(evaluation.versions
            .filter { $0.metric == .heartRate && $0.lookback == .primary }
            .flatMap(\.evidence).map(\.id))
        let longTermEvidence = Set(evaluation.versions
            .filter { $0.metric == .heartRate && $0.lookback == .longTerm }
            .flatMap(\.evidence).map(\.id))

        XCTAssertTrue(sevenDay.evidence.map(\.id).contains("recent-start"))
        XCTAssertFalse(sevenDay.evidence.map(\.id).contains("recent-before"))
        XCTAssertTrue(primaryEvidence.contains("primary-start"))
        XCTAssertFalse(primaryEvidence.contains("primary-before"))
        XCTAssertTrue(longTermEvidence.contains("long-term-start"))
        XCTAssertFalse(longTermEvidence.contains("long-term-before"))
        XCTAssertTrue(sevenDay.evidence.map(\.id).contains("yesterday-last-second"))
        XCTAssertFalse(allEvidence.contains("today-midnight"))
        XCTAssertFalse(allEvidence.contains("today-noon"))
        XCTAssertTrue(evaluation.exclusions.acceptedCount == observations.count,
                      "今日有效样本仍保留在原始输入与接受计数，只是不进入昨日截至的基线")
        XCTAssertTrue(evaluation.versions.allSatisfy { $0.windowEnd == today })
        XCTAssertEqual(sevenDay.windowStart, recentStart)
        XCTAssertTrue(evaluation.versions.filter { $0.lookback == .recent }
            .allSatisfy { $0.context.time == .allDay })
        let aPrimary = evaluation.versions.first { $0.metric == .heartRate && $0.lookback == .primary }!
        XCTAssertEqual(evaluation.version(metric: .heartRate,
            context: aPrimary.context, lookback: .recent), nil)
        for version in evaluation.versions where version.lookback == .primary {
            XCTAssertEqual(version.windowStart, primaryStart)
        }
        for version in evaluation.versions where version.lookback == .longTerm {
            XCTAssertEqual(version.windowStart, longTermStart)
        }
    }

    func testExclusionCountsPartitionAllInvalidKinds() {
        let at = date(daysAgo: 1, hour: 10)
        let observations = [
            makeObservation(id: "good", value: 70, at: at, unit: "bpm"),
            makeObservation(id: "good-late", value: 71, at: at.addingTimeInterval(60),
                issues: [.lateArrival]),
            makeObservation(id: "future", value: 70, at: asOf.addingTimeInterval(1)),
            makeObservation(id: "rejected", value: 70, at: at, quality: .rejected),
            makeObservation(id: "nan", value: .nan, at: at),
            makeObservation(id: "bad-range", value: 70, at: at,
                sampleEndedAt: at.addingTimeInterval(-1)),
            makeObservation(id: "bad-unit", value: 70, at: at, unit: "%"),
        ]
        let evaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        let summary = evaluation.exclusions
        XCTAssertEqual(summary.totalInputCount, 7)
        XCTAssertEqual(summary.acceptedCount, 2)
        XCTAssertEqual(summary.futureNotAvailableCount, 1)
        XCTAssertEqual(summary.qualityRejectedCount, 1)
        XCTAssertEqual(summary.invalidValueCount, 1)
        XCTAssertEqual(summary.invalidTimeRangeCount, 1)
        XCTAssertEqual(summary.unitMismatchCount, 1)
        XCTAssertEqual(summary.acceptedQualityIssueCounts["lateArrival"], 1)
        XCTAssertEqual(summary.acceptedCount + summary.futureNotAvailableCount
            + summary.qualityRejectedCount + summary.invalidValueCount
            + summary.unitMismatchCount + summary.invalidTimeRangeCount, summary.totalInputCount)
        let evidence = evaluation.versions.flatMap(\.evidence)
        XCTAssertEqual(Set(evidence.map(\.id)), Set(["good", "good-late"]))
        XCTAssertTrue(evidence.allSatisfy { $0.unit == "count/min" })
    }

    func testManualMaturityOverrideIsSeparateAndCanEnableResolution() {
        let at = date(daysAgo: 1, hour: 10)
        let observation = makeObservation(id: "only", at: at)
        let context = timeOfDayKey(at)
        let override = BaselineManualMaturityOverride(
            metric: .heartRate, context: context, phase: .stable, markedAt: asOf, note: "QA 手测开关"
        )
        let automatic = BaselineEngine.build(
            observations: [observation], asOf: asOf, calendar: calendar
        )
        let manual = BaselineEngine.build(
            observations: [observation], asOf: asOf, calendar: calendar,
            manualMaturityOverrides: [override]
        )
        let autoVersion = automatic.version(metric: .heartRate, context: context, lookback: .primary)!
        let manualVersion = manual.version(metric: .heartRate, context: context, lookback: .primary)!
        XCTAssertEqual(autoVersion.effectiveMaturityPhase, .accumulating)
        XCTAssertEqual(autoVersion.maturity.phase, .accumulating)
        XCTAssertEqual(autoVersion.maturitySource, .automatic)
        XCTAssertNil(autoVersion.developerMaturityOverride)
        XCTAssertEqual(manualVersion.maturity.phase, .accumulating)
        XCTAssertEqual(manualVersion.maturitySource, .developerManual)
        XCTAssertEqual(manualVersion.developerMaturityOverride, override)
        XCTAssertEqual(manualVersion.effectiveMaturityPhase, .stable)
        XCTAssertNotEqual(manualVersion.id, autoVersion.id)
        XCTAssertFalse(manual.resolve(metric: .heartRate, at: at.addingTimeInterval(60),
            calendar: calendar).isAbstained)

        let futureOverride = BaselineManualMaturityOverride(
            metric: .heartRate, context: context, phase: .stable,
            markedAt: asOf.addingTimeInterval(1), note: "尚未发生"
        )
        let ignored = BaselineEngine.build(
            observations: [observation], asOf: asOf, calendar: calendar,
            manualMaturityOverrides: [futureOverride]
        )
        XCTAssertEqual(ignored.version(metric: .heartRate, context: context, lookback: .primary)?
            .effectiveMaturityPhase, .accumulating)
    }

    func testVersionLedgerAppendsOnlyNewIDsAndRetainsHistory() {
        let first = BaselineEngine.build(
            observations: [makeObservation(id: "old", at: date(daysAgo: 1, hour: 10))],
            asOf: asOf, calendar: calendar
        )
        let chosen = first.versions.first!
        let context = chosen.context
        let lookback = chosen.lookback
        var ledger = BaselineVersionLedger()
        XCTAssertEqual(ledger.record(first), first.versions.count)
        XCTAssertEqual(ledger.record(first), 0)

        let later = asOf.addingTimeInterval(86_400)
        let second = BaselineEngine.build(
            observations: [makeObservation(id: "old", at: date(daysAgo: 1, hour: 10))],
            asOf: later, calendar: calendar
        )
        XCTAssertGreaterThan(ledger.record(second), 0)
        let history = ledger.history(metric: chosen.metric, context: context, lookback: lookback)
        XCTAssertTrue(history.contains { $0.id == chosen.id })
        XCTAssertEqual(ledger.latest(metric: chosen.metric, context: context, lookback: lookback)?.id,
            history.last?.id)
        XCTAssertNotEqual(ledger.latest(metric: chosen.metric, context: context, lookback: lookback)?.id,
            chosen.id)
    }
}
