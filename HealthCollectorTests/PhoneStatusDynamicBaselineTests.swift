import XCTest
import HealthSyncCore
@testable import HealthCollector

// 011q8（T-011-23）：动态三周期基线的预计算网格、按选中实际时刻精确补算，
// 以及 PhoneStatusDisplayState 的预派生与评分隔离。
final class PhoneStatusDynamicBaselineTests: XCTestCase {
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private var calendar: Calendar { Self.utc }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func fixture() -> PhoneStatusScreenData {
        PhoneStatusDataBuilder.fixture(asOf: date(2026, 12, 16, 12, 0))
    }

    /// 7 个完整历史日 × 10 个 5 分钟格（当地 10:00–10:45），另有一条到达时间落在所选分钟内、
    /// 但在分钟起点之后才到达的观测。
    private func syntheticObservations() -> [BaselineObservation] {
        let dayStart = calendar.startOfDay(for: date(2026, 12, 16, 0, 0))
        var observations: [BaselineObservation] = []
        for back in 1...7 {
            let day = calendar.date(byAdding: .day, value: -back, to: dayStart)!
            for cell in 0..<10 {
                let sampledAt = day.addingTimeInterval(10 * 3_600 + Double(cell) * 300)
                let value: Double = cell < 5 ? 62 : 64
                observations.append(BaselineObservation(
                    id: "hr-\(back)-\(cell)", metric: .heartRate, value: value,
                    unit: "count/min", sampledAt: sampledAt,
                    activity: BaselineActivityContext(level: .typical)
                ))
            }
        }
        observations.append(BaselineObservation(
            id: "hr-arrived-within-selected-minute", metric: .heartRate, value: 50,
            unit: "count/min", sampledAt: date(2026, 12, 15, 10, 57),
            arrivalAt: date(2026, 12, 16, 10, 15, 30),
            activity: BaselineActivityContext(level: .typical)
        ))
        return observations
    }

    func testEvaluationTimesKeepActualWindowStartAndBothEndpoints() {
        let start = date(2026, 12, 16, 10, 7, 30)
        let end = date(2026, 12, 16, 10, 31, 20)
        let window = DateInterval(start: start, end: end)
        let times = PhoneDynamicBaselineSeriesBuilder.evaluationTimes(in: window, stepMinutes: 15, calendar: calendar)
        XCTAssertEqual(times, [start, date(2026, 12, 16, 10, 22), date(2026, 12, 16, 10, 31)])
        XCTAssertEqual(times.first, start, "首个桶必须保留窗口实际起点，不能改成另一分钟")
        XCTAssertEqual(times.last, date(2026, 12, 16, 10, 31), "结尾分钟单独评估")

        let aligned = DateInterval(start: date(2026, 12, 16, 0, 0), end: date(2026, 12, 16, 12, 0))
        let alignedTimes = PhoneDynamicBaselineSeriesBuilder.evaluationTimes(in: aligned, stepMinutes: 15, calendar: calendar)
        XCTAssertEqual(alignedTimes.count, 49)
        XCTAssertEqual(alignedTimes.first, aligned.start)
        XCTAssertEqual(alignedTimes.last, aligned.end)
        XCTAssertTrue(zip(alignedTimes, alignedTimes.dropFirst()).allSatisfy { $1.timeIntervalSince($0) == 900 })
    }

    func testExactSelectedSecondIncludesAnObservationArrivingLaterInTheSameMinute() throws {
        let observations = syntheticObservations()
        let selected = date(2026, 12, 16, 10, 15, 30)
        let minuteStart = date(2026, 12, 16, 10, 15, 0)
        let minuteBucket = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
            metric: .heartRate, at: minuteStart, observations: observations,
            calendar: calendar, confirmedExclusions: []
        )
        let exactBucket = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
            metric: .heartRate, at: selected, observations: observations,
            calendar: calendar, confirmedExclusions: []
        )
        let minuteRecent = try XCTUnwrap(minuteBucket.point(for: .recent))
        let exactRecent = try XCTUnwrap(exactBucket.point(for: .recent))
        XCTAssertTrue(minuteRecent.isAvailable, "合成 7 日窗口应满足 7 天近期规则：\(minuteRecent.failures.map(\.displayName))")
        XCTAssertTrue(exactRecent.isAvailable, "精确到秒的窗口应同样合格：\(exactRecent.failures.map(\.displayName))")
        XCTAssertEqual(minuteRecent.cellCount, 70)
        XCTAssertEqual(exactRecent.cellCount, minuteRecent.cellCount + 1, "10:15:30 到达的观测只能进入所选实际时刻")
        XCTAssertNotEqual(exactRecent.median, minuteRecent.median, "新增一格应改变所选时刻的中位数")
        XCTAssertEqual(exactBucket.evaluationAt, selected)
        XCTAssertEqual(exactBucket.minuteStart, minuteStart)
        XCTAssertEqual(exactRecent.at, selected)
        XCTAssertEqual(
            exactRecent,
            PhoneDynamicBaseline.evaluate(
                metric: .heartRate, lookback: .recent, at: selected,
                observations: observations, calendar: calendar, confirmedExclusions: []
            )
        )
    }

    func testBuilderGridAndExactSelectionMatchCoreAndUnavailablePeriodsHaveNoMedian() throws {
        let observations = syntheticObservations()
        let selected = date(2026, 12, 16, 10, 15, 30)
        let window = DateInterval(start: selected.addingTimeInterval(-6 * 3_600), end: selected)
        let built = try XCTUnwrap(PhoneDynamicBaselineSeriesBuilder.buildSeries(
            window: window, observations: observations, calendar: calendar,
            confirmedExclusions: [], stepMinutes: 15
        ))
        XCTAssertEqual(Set(built.keys), [.heartRate, .hrvSDNN])
        let expectedTimes = PhoneDynamicBaselineSeriesBuilder.evaluationTimes(
            in: window, stepMinutes: 15, calendar: calendar
        )
        let heartRate = try XCTUnwrap(built[.heartRate])
        XCTAssertEqual(heartRate.metric, .heartRate)
        XCTAssertEqual(heartRate.windowStart, window.start)
        XCTAssertEqual(heartRate.windowEnd, window.end)
        XCTAssertEqual(heartRate.stepMinutes, 15)
        XCTAssertEqual(heartRate.buckets.map(\.evaluationAt), expectedTimes)
        XCTAssertNil(heartRate.bucket(exactlyAt: selected), "非网格时刻不得拿邻近桶冒充精确值")
        let containing = try XCTUnwrap(heartRate.bucket(containing: selected, calendar: calendar))
        XCTAssertEqual(containing.minuteStart, date(2026, 12, 16, 10, 15))
        XCTAssertEqual(containing.evaluationAt, date(2026, 12, 16, 10, 15))
        for bucket in heartRate.buckets {
            for point in bucket.points {
                XCTAssertEqual(
                    point,
                    PhoneDynamicBaseline.evaluate(
                        metric: point.metric, lookback: point.lookback, at: bucket.evaluationAt,
                        observations: observations, calendar: calendar, confirmedExclusions: []
                    )
                )
            }
        }
        let exact = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
            metric: .heartRate, at: selected, observations: observations,
            calendar: calendar, confirmedExclusions: []
        )
        XCTAssertEqual(exact.evaluationAt, selected)
        XCTAssertEqual(exact.minuteStart, date(2026, 12, 16, 10, 15))
        XCTAssertEqual(exact.points.count, 3)
        XCTAssertEqual(
            exact.point(for: .recent),
            PhoneDynamicBaseline.evaluate(
                metric: .heartRate, lookback: .recent, at: selected,
                observations: observations, calendar: calendar, confirmedExclusions: []
            )
        )
        let sdnnExact = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
            metric: .hrvSDNN, at: selected, observations: observations,
            calendar: calendar, confirmedExclusions: []
        )
        XCTAssertEqual(
            sdnnExact.point(for: .longTerm),
            PhoneDynamicBaseline.evaluate(
                metric: .hrvSDNN, lookback: .longTerm, at: selected,
                observations: observations, calendar: calendar, confirmedExclusions: []
            )
        )
        XCTAssertEqual(sdnnExact.point(for: .longTerm)?.isAvailable, false)
        XCTAssertFalse(sdnnExact.point(for: .longTerm)?.failures.isEmpty ?? true)

        let empty = try XCTUnwrap(PhoneDynamicBaselineSeriesBuilder.buildSeries(
            window: window, observations: [], calendar: calendar,
            confirmedExclusions: [], stepMinutes: 15
        ))
        for metric in PhoneDynamicBaseline.metrics {
            let series = try XCTUnwrap(empty[metric])
            XCTAssertEqual(series.buckets.map(\.evaluationAt), expectedTimes)
            XCTAssertTrue(series.availableMedians.isEmpty, "无合格窗不得产生中位数 0 或任何补值")
            for bucket in series.buckets {
                for point in bucket.points {
                    XCTAssertNil(point.median)
                    XCTAssertFalse(point.isAvailable)
                    XCTAssertFalse(point.failures.isEmpty)
                }
            }
        }
    }

    // Prepared 只是复用静态清洗/排序/钟点缓存；结果必须与旧静态 Core 逐字段相等。
    // 覆盖到达时间刚好跨过所选时刻、重复身份、确认排除尚未生效/已生效，以及网格与精确秒两条 UI 路径。
    func testPreparedBackedBuilderAndExactEvaluationMatchStaticCoreAcrossVisibilityAndExclusions() throws {
        let observations = syntheticObservations()
        let selected = date(2026, 12, 16, 10, 15, 30)
        let exclusion = BaselineExcludedInterval(
            id: "prepared-exclusion", kind: .confirmedExercise,
            start: date(2026, 12, 14, 0, 0), end: date(2026, 12, 16, 10, 0),
            confirmedAt: date(2026, 12, 15, 12, 0)
        )
        let exclusions = [exclusion]
        let prepared = PhoneDynamicBaseline.prepare(observations: observations, calendar: calendar)
        let times = [
            date(2026, 12, 15, 12, 0),
            date(2026, 12, 16, 10, 0),
            date(2026, 12, 16, 10, 15),
            selected,
            date(2026, 12, 16, 10, 16)
        ]
        for at in times {
            let staticPoints = PhoneDynamicBaseline.evaluateAll(
                at: at, observations: observations, calendar: calendar, confirmedExclusions: exclusions
            )
            XCTAssertEqual(
                prepared.evaluateAll(at: at, confirmedExclusions: exclusions), staticPoints,
                "Prepared 与静态 evaluateAll 必须逐字段一致：\(at)"
            )
        }
        let window = DateInterval(start: selected.addingTimeInterval(-3 * 3_600), end: selected)
        let built = try XCTUnwrap(PhoneDynamicBaselineSeriesBuilder.buildSeries(
            window: window, observations: observations, calendar: calendar,
            confirmedExclusions: exclusions, stepMinutes: 15
        ))
        let gridTimes = PhoneDynamicBaselineSeriesBuilder.evaluationTimes(in: window, stepMinutes: 15, calendar: calendar)
        for metric in PhoneDynamicBaseline.metrics {
            let series = try XCTUnwrap(built[metric])
            XCTAssertEqual(series.buckets.map(\.evaluationAt), gridTimes)
            for bucket in series.buckets {
                XCTAssertEqual(
                    bucket.points,
                    prepared.evaluateAll(at: bucket.evaluationAt, confirmedExclusions: exclusions).filter { $0.metric == metric },
                    "预计算网格必须使用同一份 Prepared 且与 Core 一致：\(metric) at \(bucket.evaluationAt)"
                )
                for point in bucket.points {
                    XCTAssertEqual(
                        point,
                        PhoneDynamicBaseline.evaluate(
                            metric: metric, lookback: point.lookback, at: bucket.evaluationAt,
                            observations: observations, calendar: calendar, confirmedExclusions: exclusions
                        ), "旧静态 Core 对照：\(metric) \(point.lookback) at \(bucket.evaluationAt)"
                    )
                }
            }
            let exact = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
                metric: metric, at: selected, observations: observations,
                calendar: calendar, confirmedExclusions: exclusions
            )
            XCTAssertEqual(exact.evaluationAt, selected)
            XCTAssertEqual(
                exact.points,
                prepared.evaluateAll(at: selected, confirmedExclusions: exclusions).filter { $0.metric == metric },
                "精确秒补算走 Prepared，仍只对所选实际时刻求值：\(metric)"
            )
            for point in exact.points {
                XCTAssertEqual(
                    point,
                    PhoneDynamicBaseline.evaluate(
                        metric: metric, lookback: point.lookback, at: selected,
                        observations: observations, calendar: calendar, confirmedExclusions: exclusions
                    )
                )
            }
        }
    }

    @MainActor
    func testDisplayStatePrecomputesTimedBaselinesWithoutChangingScoreOrCurves() throws {
        let data = fixture()
        let reportBefore = data.assessment.scoreReport
        let assessmentBefore = data.assessment
        let observationsBefore = data.observations
        let evaluationBefore = data.evaluation
        var states: [PhoneCurveRange: PhoneStatusDisplayState] = [:]
        for range in [PhoneCurveRange.sixHours, .allDay] {
            let state = try XCTUnwrap(PhoneStatusDisplayState.buildIfNotCancelled(data: data, range: range))
            states[range] = state
            XCTAssertNotNil(state.dynamicPrepared, "网格与后续精确秒选点应共享同一只读准备索引")
            let window = range.interval(asOf: data.asOf, calendar: data.calendar, wakeAnchor: data.wakeAnchorDate)
            for metric in PhoneDynamicBaseline.metrics {
                let series = try XCTUnwrap(state.dynamicBaseline(for: metric), "\(range) \(metric) 应有预派生动态系列")
                XCTAssertEqual(series.metric, metric)
                XCTAssertEqual(series.windowStart, window.start)
                XCTAssertEqual(series.windowEnd, window.end)
                XCTAssertEqual(series.stepMinutes, PhoneDynamicBaselineSeriesBuilder.defaultStepMinutes)
                let expectedTimes = PhoneDynamicBaselineSeriesBuilder.evaluationTimes(
                    in: window, stepMinutes: series.stepMinutes, calendar: data.calendar
                )
                XCTAssertEqual(series.buckets.map(\.evaluationAt), expectedTimes)
                XCTAssertGreaterThan(series.buckets.count, 1)
                for bucket in series.buckets {
                    for point in bucket.points {
                        XCTAssertEqual(
                            point,
                            PhoneDynamicBaseline.evaluate(
                                metric: point.metric, lookback: point.lookback, at: bucket.evaluationAt,
                                observations: data.observations, calendar: data.calendar,
                                confirmedExclusions: data.confirmedExclusions
                            )
                        )
                    }
                }
            }
            XCTAssertNil(state.dynamicBaseline(for: .hrvRMSSD), "RMSSD 不套用三周期动态基线")
            XCTAssertNil(state.dynamicBaseline(for: .respiratoryRate), "只有 HR/SDNN 有动态三周期基线")
            for metric in PhoneSharedTimeline.visibleMetrics {
                XCTAssertEqual(state.curve(for: metric), data.curve(metric: metric, range: range))
            }
            for metric in BaselineMetric.allCases {
                XCTAssertEqual(state.latestObservation(for: metric), data.assessmentMetric(metric))
            }
        }

        let sixHours = try XCTUnwrap(states[.sixHours])
        let allDay = try XCTUnwrap(states[.allDay])
        let selected = data.asOf.addingTimeInterval(-37 * 60 - 23)
        let sixHR = try XCTUnwrap(sixHours.dynamicBaseline(for: .heartRate))
        XCTAssertNil(sixHR.bucket(exactlyAt: selected), "选中时刻故意不落在 15 分钟网格上")
        for metric in PhoneDynamicBaseline.metrics {
            let exactWithoutPrepared = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
                metric: metric, at: selected, observations: data.observations,
                calendar: data.calendar, confirmedExclusions: data.confirmedExclusions
            )
            let exact = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
                metric: metric, at: selected, observations: data.observations,
                calendar: data.calendar, confirmedExclusions: data.confirmedExclusions,
                prepared: try XCTUnwrap(sixHours.dynamicPrepared)
            )
            XCTAssertEqual(exact, exactWithoutPrepared, "复用网格建立的索引不得改变非网格秒的可见性、排除或数值")
            XCTAssertEqual(exact.evaluationAt, selected)
            for lookback in PhoneDynamicBaseline.lookbacks {
                XCTAssertEqual(
                    exact.point(for: lookback),
                    PhoneDynamicBaseline.evaluate(
                        metric: metric, lookback: lookback, at: selected,
                        observations: data.observations, calendar: data.calendar,
                        confirmedExclusions: data.confirmedExclusions
                    )
                )
            }
        }
        let sixSeries = try XCTUnwrap(sixHours.dynamicBaseline(for: .heartRate))
        let daySeries = try XCTUnwrap(allDay.dynamicBaseline(for: .heartRate))
        let shared = try XCTUnwrap(sixSeries.buckets.first {
            $0.evaluationAt > sixSeries.windowStart && daySeries.bucket(exactlyAt: $0.evaluationAt) != nil
        }?.evaluationAt, "两窗口共同覆盖网格时刻")
        XCTAssertEqual(
            sixSeries.bucket(exactlyAt: shared)?.points,
            daySeries.bucket(exactlyAt: shared)?.points,
            "同一本地时刻在不同显示范围中的三周期基线必须一致"
        )
        XCTAssertEqual(data.assessment.scoreReport, reportBefore)
        XCTAssertEqual(data.assessment, assessmentBefore)
        XCTAssertEqual(data.observations, observationsBefore)
        XCTAssertEqual(data.evaluation, evaluationBefore)
    }

    // 011q-9：Builder 整网格与精确秒路径经 Prepared 预索引后，必须与旧静态 Core 在所有时刻逐字段一致。
    // 覆盖跨午夜钟点带、同身份重复按可见性切换、迟到到达/晚结束、三类确认排除定时生效。
    func testSeriesBuilderGridAndExactBucketMatchStaticCoreAcrossMidnightDuplicateArrivalAndExclusions() throws {
        let base = date(2026, 12, 17, 0, 0)
        let minutes = [0, 5, 10, 20, 30, 45, 59, 1370, 1380, 1390, 1400, 1410, 1420, 1425, 1430, 1435, 1438, 1439]
        let pattern: [Double] = [-3.0, 2.0, 4.5, -1.5, 0.5]
        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let baseValue: Double = metric == .heartRate ? 62 : 52
            for back in 1...8 {
                let day = calendar.date(byAdding: .day, value: -back, to: base)!
                for (index, minute) in minutes.enumerated() {
                    let sampledAt = day.addingTimeInterval(Double(minute * 60))
                    observations.append(BaselineObservation(
                        id: "mid-\(metric.rawValue)-\(back)-\(minute)", metric: metric,
                        value: baseValue + pattern[(back + index) % pattern.count],
                        unit: metric == .heartRate ? "count/min" : "ms",
                        sampledAt: sampledAt,
                        sampleEndedAt: sampledAt.addingTimeInterval(10),
                        arrivalAt: sampledAt.addingTimeInterval(20),
                        activity: BaselineActivityContext(level: .typical)
                    ))
                }
            }
        }
        // 同身份重复 A/B：A 规范排序在前（更早到达）但 00:03:30 才结束；B 23:52:30 到达、23:57 已结束。
        // 00:00 只有 B 可见；00:03:30 起 A、B 都可见，必须回到 A。
        let dupSampled = base.addingTimeInterval(-8 * 60)
        observations.append(BaselineObservation(
            id: "mid-duplicate", metric: .heartRate, value: 210, unit: "count/min",
            sampledAt: dupSampled, sampleEndedAt: base.addingTimeInterval(210),
            arrivalAt: dupSampled.addingTimeInterval(10), activity: BaselineActivityContext(level: .typical)
        ))
        observations.append(BaselineObservation(
            id: "mid-duplicate", metric: .heartRate, value: 40, unit: "count/min",
            sampledAt: dupSampled, sampleEndedAt: dupSampled.addingTimeInterval(300),
            arrivalAt: dupSampled.addingTimeInterval(30), activity: BaselineActivityContext(level: .typical)
        ))
        // 到达时刻恰为所选精确秒：00:00 与 00:07 网格时刻不可见，00:03:30 精确点可见。
        observations.append(BaselineObservation(
            id: "mid-late-arrival", metric: .heartRate, value: 150, unit: "count/min",
            sampledAt: date(2026, 12, 16, 23, 56), arrivalAt: base.addingTimeInterval(210),
            activity: BaselineActivityContext(level: .typical)
        ))
        // 测量结束时刻恰为所选精确秒：同样只在 00:03:30 及之后可见。
        observations.append(BaselineObservation(
            id: "mid-late-ended", metric: .hrvSDNN, value: 88, unit: "ms",
            sampledAt: date(2026, 12, 15, 23, 58),
            sampleEndedAt: base.addingTimeInterval(210), arrivalAt: date(2026, 12, 15, 23, 58),
            activity: BaselineActivityContext(level: .typical)
        ))
        let exclusions: [BaselineExcludedInterval] = [
            BaselineExcludedInterval(
                id: "mid-exercise", kind: .confirmedExercise,
                start: base.addingTimeInterval(-20 * 60), end: base.addingTimeInterval(-1),
                confirmedAt: base
            ),
            BaselineExcludedInterval(
                id: "mid-sleep", kind: .confirmedSleep,
                start: date(2026, 12, 15, 0, 0), end: date(2026, 12, 15, 0, 30),
                confirmedAt: date(2026, 12, 16, 23, 30)
            ),
            BaselineExcludedInterval(
                id: "mid-illness", kind: .confirmedIllness,
                start: date(2026, 12, 14, 0, 0), end: date(2026, 12, 14, 0, 20),
                confirmedAt: base.addingTimeInterval(300)
            )
        ]
        let window = DateInterval(start: date(2026, 12, 16, 22, 0), end: date(2026, 12, 17, 0, 7, 30))
        let built = try XCTUnwrap(PhoneDynamicBaselineSeriesBuilder.buildSeries(
            window: window, observations: observations, calendar: calendar,
            confirmedExclusions: exclusions, stepMinutes: 15
        ))
        let expectedTimes = PhoneDynamicBaselineSeriesBuilder.evaluationTimes(in: window, stepMinutes: 15, calendar: calendar)
        XCTAssertTrue(expectedTimes.contains(base), "网格必须包含跨午夜的 00:00")
        XCTAssertTrue(expectedTimes.contains(base.addingTimeInterval(420)), "网格必须包含窗口尾分钟")
        for metric in PhoneDynamicBaseline.metrics {
            let series = try XCTUnwrap(built[metric])
            XCTAssertEqual(series.buckets.map(\.evaluationAt), expectedTimes)
            for bucket in series.buckets {
                let staticPoints = PhoneDynamicBaseline.evaluateAll(
                    at: bucket.evaluationAt, observations: observations, calendar: calendar, confirmedExclusions: exclusions
                ).filter { $0.metric == metric }
                XCTAssertEqual(bucket.points, staticPoints, "网格六线对拍 \(metric) at \(bucket.evaluationAt)")
                for point in bucket.points {
                    XCTAssertEqual(
                        point,
                        PhoneDynamicBaseline.evaluate(
                            metric: metric, lookback: point.lookback, at: bucket.evaluationAt,
                            observations: observations, calendar: calendar, confirmedExclusions: exclusions
                        ), "旧静态单线对拍 \(metric) \(point.lookback) at \(bucket.evaluationAt)"
                    )
                }
            }
        }
        let selected = base.addingTimeInterval(210)
        XCTAssertNil(built[.heartRate]?.bucket(exactlyAt: selected), "精确秒不在 15 分钟网格上，不得拿邻近桶冒充")
        var exactBuckets: [BaselineMetric: PhoneDynamicBaselineBucket] = [:]
        for metric in PhoneDynamicBaseline.metrics {
            let exact = PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
                metric: metric, at: selected, observations: observations,
                calendar: calendar, confirmedExclusions: exclusions
            )
            exactBuckets[metric] = exact
            XCTAssertEqual(exact.evaluationAt, selected)
            XCTAssertEqual(exact.minuteStart, date(2026, 12, 17, 0, 3))
            XCTAssertEqual(
                exact.points,
                PhoneDynamicBaseline.evaluateAll(
                    at: selected, observations: observations, calendar: calendar, confirmedExclusions: exclusions
                ).filter { $0.metric == metric },
                "精确秒对拍 \(metric)"
            )
            for point in exact.points {
                XCTAssertEqual(
                    point,
                    PhoneDynamicBaseline.evaluate(
                        metric: metric, lookback: point.lookback, at: selected,
                        observations: observations, calendar: calendar, confirmedExclusions: exclusions
                    )
                )
            }
        }
        // 敏感度：午夜桶与精确秒桶都可用；不含排除时午夜结果不同；00:00 与 00:03:30 的重复身份/迟到可见性确实改变近期点。
        let midnight = try XCTUnwrap(built[.heartRate]?.bucket(exactlyAt: base))
        XCTAssertTrue(midnight.points.contains { $0.isAvailable })
        let withoutExclusions = PhoneDynamicBaseline.evaluateAll(
            at: base, observations: observations, calendar: calendar, confirmedExclusions: []
        ).filter { $0.metric == .heartRate }
        XCTAssertNotEqual(midnight.points, withoutExclusions, "23:40 起已确认运动必须在 00:00 生效")
        let exactHRRecent = try XCTUnwrap(exactBuckets[.heartRate]?.point(for: .recent))
        let midnightHRRecent = try XCTUnwrap(midnight.point(for: .recent))
        XCTAssertTrue(exactHRRecent.isAvailable && midnightHRRecent.isAvailable)
        XCTAssertNotEqual(exactHRRecent, midnightHRRecent, "重复身份由 B 切回 A 且迟到到达/晚结束样本在精确秒可见")
        let midnightSDNN = try XCTUnwrap(built[.hrvSDNN]?.bucket(exactlyAt: base))
        XCTAssertNotEqual(exactBuckets[.hrvSDNN]?.point(for: .recent), midnightSDNN.point(for: .recent), "SDNN 晚结束样本在精确秒才可见")
    }
}
