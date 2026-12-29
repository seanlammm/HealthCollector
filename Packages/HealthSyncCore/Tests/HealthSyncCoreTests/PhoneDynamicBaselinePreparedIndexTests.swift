import XCTest
@testable import HealthSyncCore

/// 011q-9：PhoneDynamicBaselinePrepared 预索引路径 vs 旧静态逐条路径的逐字段对拍。
/// 期望值来自 PhoneDynamicBaseline.evaluateAll/evaluate（仍逐条扫描并按格聚合），不是预索引自身的再实现。
final class PhoneDynamicBaselinePreparedIndexTests: XCTestCase {
    private let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private let losAngeles: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    private let gooseBay: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Goose_Bay")!
        return calendar
    }()

    // MARK: - Helpers

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0, calendar: Calendar? = nil) -> Date {
        let calendar = calendar ?? utc
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func instant(daysAgo: Int, minuteOfDay: Int, second: Int = 0, start: Date, calendar: Calendar? = nil) -> Date {
        let calendar = calendar ?? utc
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: start)!
        return day.addingTimeInterval(TimeInterval(minuteOfDay * 60 + second))
    }

    private func makeObservation(
        id: String,
        metric: BaselineMetric = .heartRate,
        value: Double,
        sampledAt: Date,
        sampleEndedAt: Date? = nil,
        arrivalAt: Date? = nil,
        unit: String? = nil,
        quality: BaselineObservationQuality = .accepted
    ) -> BaselineObservation {
        BaselineObservation(
            id: id,
            metric: metric,
            value: value,
            unit: unit,
            sampledAt: sampledAt,
            sampleEndedAt: sampleEndedAt,
            arrivalAt: arrivalAt,
            quality: quality
        )
    }

    private func waveValue(base: Double, day: Int, minute: Int, spread: Double = 9) -> Double {
        let pattern: [Double] = [-1.0, -0.35, 0.1, 0.55, 0.9, 0.25, -0.6]
        let index = abs(day * 3 + minute / 5) % pattern.count
        return base + spread * pattern[index] + Double(minute % 7) * 0.1
    }

    /// 对每个 t 对拍六线 evaluateAll；singleLineTimes 额外对拍逐线 Prepared.evaluate（旧的逐条路径）与静态 evaluate。
    @discardableResult
    private func assertIndexedMatchesStatic(
        _ observations: [BaselineObservation],
        calendar: Calendar,
        exclusions: [BaselineExcludedInterval] = [],
        policy: DeviationScorePolicy = .candidateV1,
        at times: [Date],
        singleLineTimes: [Date] = [],
        expectIndexed: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> PhoneDynamicBaselinePrepared {
        let prepared = PhoneDynamicBaseline.prepare(observations: observations, calendar: calendar, policy: policy)
        XCTAssertEqual(prepared.usesCellIndex, expectIndexed, "预索引路径标记与预期不符", file: file, line: line)
        for t in times {
            let expected = PhoneDynamicBaseline.evaluateAll(at: t, observations: observations, calendar: calendar, confirmedExclusions: exclusions, policy: policy)
            let actual = prepared.evaluateAll(at: t, confirmedExclusions: exclusions)
            XCTAssertEqual(actual, expected, "六线对拍 t=\(t) t所在时区 \(calendar.timeZone.identifier)", file: file, line: line)
        }
        for t in singleLineTimes {
            for metric in [BaselineMetric.heartRate, .hrvSDNN, .hrvRMSSD] {
                for lookback in PhoneDynamicBaseline.lookbacks {
                    XCTAssertEqual(
                        prepared.evaluate(metric: metric, lookback: lookback, at: t, confirmedExclusions: exclusions),
                        PhoneDynamicBaseline.evaluate(metric: metric, lookback: lookback, at: t, observations: observations, calendar: calendar, confirmedExclusions: exclusions, policy: policy),
                        "单线对拍 metric=\(metric) lookback=\(lookback) t=\(t)",
                        file: file, line: line
                    )
                }
            }
        }
        return prepared
    }

    // MARK: - 1. 整日 15 分钟网格 + 多日边界

    func testIndexedGridMatchesStaticAcrossFullDayAndBoundaries() {
        let base = date(2026, 12, 16, 0, 0)
        var extraMinutes = Array(stride(from: 0, through: 1439, by: 17))
        extraMinutes += [0, 59, 60, 64, 65, 714, 715, 719, 720, 721, 725, 1430, 1435, 1439]
        let minutes = Set(extraMinutes).sorted()
        var observations: [BaselineObservation] = []
        observations.reserveCapacity(20 * minutes.count * 2 + 16)
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let baseValue: Double = metric == .heartRate ? 62 : 52
            for day in 1...20 {
                for minute in minutes {
                    let sampled = instant(daysAgo: day, minuteOfDay: minute, start: base)
                    observations.append(makeObservation(
                        id: "grid-\(metric.rawValue)-d\(day)-m\(minute)",
                        metric: metric,
                        value: waveValue(base: baseValue, day: day, minute: minute),
                        sampledAt: sampled,
                        sampleEndedAt: sampled.addingTimeInterval(30),
                        arrivalAt: sampled.addingTimeInterval(90)
                    ))
                }
            }
        }
        // 迟到到达：12:00 之前不可见，+6h 起可见。
        let lateArrivalSampled = instant(daysAgo: 2, minuteOfDay: 12 * 60 + 3, start: base)
        observations.append(makeObservation(id: "grid-late-arrival", value: 115, sampledAt: lateArrivalSampled, arrivalAt: base.addingTimeInterval(6 * 3600)))
        // sampleEndedAt 晚 +9h：+9h 起可见。
        let lateEndedSampled = instant(daysAgo: 3, minuteOfDay: 12 * 60 + 7, start: base)
        observations.append(makeObservation(id: "grid-late-ended", value: 118, sampledAt: lateEndedSampled, sampleEndedAt: base.addingTimeInterval(9 * 3600), arrivalAt: base.addingTimeInterval(9 * 3600)))
        // 重复身份 A/B：+6h 只有 B 可见，+11h 起 A 与 B 都可见并回到规范首位的 A。
        let dedupeSampled = instant(daysAgo: 4, minuteOfDay: 12 * 60 + 12, start: base)
        observations.append(makeObservation(id: "grid-dup", value: 125, sampledAt: dedupeSampled, sampleEndedAt: base.addingTimeInterval(11 * 3600), arrivalAt: dedupeSampled.addingTimeInterval(60)))
        observations.append(makeObservation(id: "grid-dup", value: 45, sampledAt: dedupeSampled, sampleEndedAt: base.addingTimeInterval(11 * 3600), arrivalAt: base.addingTimeInterval(5 * 3600)))
        // 与既有格子样本同身份的迟到重复（值 500），必须在任意可见时刻被去重。
        let duplicateExistingSampled = instant(daysAgo: 2, minuteOfDay: 720, start: base)
        observations.append(makeObservation(
            id: "grid-\(BaselineMetric.heartRate.rawValue)-d2-m720",
            value: 500,
            sampledAt: duplicateExistingSampled,
            sampleEndedAt: duplicateExistingSampled.addingTimeInterval(30),
            arrivalAt: duplicateExistingSampled.addingTimeInterval(300)
        ))
        // 静态清洗噪声。
        observations += [
            makeObservation(id: "grid-rejected", value: 999, sampledAt: lateArrivalSampled, quality: .rejected),
            makeObservation(id: "grid-bad-unit", value: 999, sampledAt: lateArrivalSampled, unit: "kg"),
            makeObservation(id: "grid-inverted", value: 999, sampledAt: lateArrivalSampled, sampleEndedAt: lateArrivalSampled.addingTimeInterval(-1)),
            makeObservation(id: "grid-nonfinite", value: .nan, sampledAt: lateArrivalSampled),
            makeObservation(id: "grid-rmssd", metric: .hrvRMSSD, value: 999, sampledAt: lateArrivalSampled),
            makeObservation(id: "grid-future", value: 999, sampledAt: base.addingTimeInterval(86_400))
        ]
        let exclusions: [BaselineExcludedInterval] = [
            BaselineExcludedInterval(id: "grid-sleep", kind: .confirmedSleep, start: instant(daysAgo: 1, minuteOfDay: 0, start: base), end: instant(daysAgo: 1, minuteOfDay: 7 * 60, start: base), confirmedAt: base.addingTimeInterval(1500)),
            BaselineExcludedInterval(id: "grid-exercise", kind: .confirmedExercise, start: instant(daysAgo: 2, minuteOfDay: 9 * 60 + 10, start: base), end: instant(daysAgo: 2, minuteOfDay: 10 * 60 + 40, start: base), confirmedAt: base.addingTimeInterval(6 * 3600)),
            BaselineExcludedInterval(id: "grid-illness", kind: .confirmedIllness, start: instant(daysAgo: 5, minuteOfDay: 600, start: base), end: instant(daysAgo: 5, minuteOfDay: 720, start: base), confirmedAt: base.addingTimeInterval(12 * 3600)),
            BaselineExcludedInterval(id: "grid-not-yet-confirmed", kind: .confirmedIllness, start: instant(daysAgo: 6, minuteOfDay: 600, start: base), end: instant(daysAgo: 6, minuteOfDay: 1200, start: base), confirmedAt: base.addingTimeInterval(2 * 86_400))
        ]
        var times = (0..<96).map { base.addingTimeInterval(Double($0 * 900)) }
        times += [
            base.addingTimeInterval(13),
            base.addingTimeInterval(59),
            base.addingTimeInterval(3599),
            times[37].addingTimeInterval(13),
            times[80].addingTimeInterval(901),
            date(2026, 12, 17, 0, 0),
            date(2026, 12, 17, 0, 5),
            date(2026, 12, 17, 12, 0)
        ]
        let prepared = assertIndexedMatchesStatic(
            observations,
            calendar: utc,
            exclusions: exclusions,
            at: times,
            singleLineTimes: [base, base.addingTimeInterval(6 * 3600), base.addingTimeInterval(11 * 3600), date(2026, 12, 17, 12, 0)]
        )
        // 非退化：随 t 变化且未退化为全不可用。
        let atMidday = prepared.evaluateAll(at: base.addingTimeInterval(12 * 3600), confirmedExclusions: exclusions)
        let atNextNoon = prepared.evaluateAll(at: date(2026, 12, 17, 12, 0), confirmedExclusions: exclusions)
        XCTAssertTrue(atMidday.contains { $0.isAvailable })
        XCTAssertNotEqual(atMidday, atNextNoon)
    }

    // MARK: - 2. 自定义格宽（含非整除 7/15 与 0 下限）

    func testIndexedMatchesStaticWithCustomCellMinutes() {
        let base = date(2026, 12, 16, 0, 0)
        let minutes = Set(Array(stride(from: 0, through: 1439, by: 13)) + [0, 59, 60, 64, 65, 719, 720, 721, 1439]).sorted()
        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let baseValue: Double = metric == .heartRate ? 61 : 53
            for day in 1...10 {
                for minute in minutes {
                    let sampled = instant(daysAgo: day, minuteOfDay: minute, start: base)
                    observations.append(makeObservation(
                        id: "cell-\(metric.rawValue)-d\(day)-m\(minute)",
                        metric: metric,
                        value: waveValue(base: baseValue, day: day, minute: minute),
                        sampledAt: sampled
                    ))
                }
            }
        }
        let exclusions: [BaselineExcludedInterval] = [
            BaselineExcludedInterval(id: "cell-sleep", kind: .confirmedSleep, start: instant(daysAgo: 1, minuteOfDay: 0, start: base), end: instant(daysAgo: 1, minuteOfDay: 300, start: base), confirmedAt: base.addingTimeInterval(2 * 3600))
        ]
        for cellMinutes in [0, 1, 7, 15, 2000, Int.max - 1000, Int.max] {
            let policy = DeviationScorePolicy(cellMinutes: cellMinutes)
            let times = [
                base,
                base.addingTimeInterval(65 * 60),
                base.addingTimeInterval(719 * 60 + 59),
                base.addingTimeInterval(12 * 3600),
                base.addingTimeInterval(1439 * 60 + 30),
                date(2026, 12, 17, 0, 0),
                date(2026, 12, 17, 12, 17)
            ]
            assertIndexedMatchesStatic(observations, calendar: utc, exclusions: exclusions, policy: policy, at: times)
        }
    }

    // MARK: - 3. 跨午夜钟点带、重复身份可见性切换、迟到/结束较晚

    func testIndexedMidnightWrapLateArrivalAndDuplicateVisibility() {
        let base = date(2026, 12, 16, 0, 0)
        let minutes = [1385, 1386, 1389, 1390, 1395, 1400, 1425, 1430, 1435, 1438, 1439, 0, 2, 4, 5, 30, 58, 59, 60, 64, 65, 66, 120]
        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let baseValue: Double = metric == .heartRate ? 62 : 52
            for day in 1...10 {
                for minute in minutes {
                    let sampled = instant(daysAgo: day, minuteOfDay: minute, start: base)
                    observations.append(makeObservation(
                        id: "mid-\(metric.rawValue)-d\(day)-m\(minute)",
                        metric: metric,
                        value: waveValue(base: baseValue, day: day, minute: minute)
                        , sampledAt: sampled
                    ))
                }
            }
        }
        let dedupeSampled = instant(daysAgo: 4, minuteOfDay: 1390, start: base)
        observations.append(makeObservation(id: "mid-dup", value: 220, sampledAt: dedupeSampled, sampleEndedAt: base.addingTimeInterval(11 * 3600), arrivalAt: dedupeSampled.addingTimeInterval(60)))
        observations.append(makeObservation(id: "mid-dup", value: 40, sampledAt: dedupeSampled, sampleEndedAt: base.addingTimeInterval(11 * 3600), arrivalAt: base.addingTimeInterval(5 * 3600)))
        let lateArrivalSampled = instant(daysAgo: 2, minuteOfDay: 1395, start: base)
        observations.append(makeObservation(id: "mid-late-arrival", value: 140, sampledAt: lateArrivalSampled, arrivalAt: base.addingTimeInterval(8 * 3600)))
        let lateEndedSampled = instant(daysAgo: 3, minuteOfDay: 2, start: base)
        observations.append(makeObservation(id: "mid-late-ended", value: 141, sampledAt: lateEndedSampled, sampleEndedAt: base.addingTimeInterval(9 * 3600), arrivalAt: lateEndedSampled))
        let times: [Date] = [
            base.addingTimeInterval(5 * 3600 - 1),
            base.addingTimeInterval(5 * 3600),
            base.addingTimeInterval(6 * 3600),
            base.addingTimeInterval(8 * 3600 - 1),
            base.addingTimeInterval(8 * 3600),
            base.addingTimeInterval(9 * 3600 - 1),
            base.addingTimeInterval(9 * 3600),
            base.addingTimeInterval(11 * 3600 - 1),
            base.addingTimeInterval(11 * 3600),
            base.addingTimeInterval(12 * 3600),
            base.addingTimeInterval(20 * 3600),
            base.addingTimeInterval(1439 * 60 + 59),
            date(2026, 12, 17, 0, 5),
            date(2026, 12, 18, 23, 55)
        ]
        assertIndexedMatchesStatic(observations, calendar: utc, at: times, singleLineTimes: [base.addingTimeInterval(6 * 3600), base.addingTimeInterval(12 * 3600)])
    }

    // MARK: - 4. 确认排除生效时刻与闭区间端点

    func testIndexedMatchesStaticAtExclusionBoundaries() {
        let base = date(2026, 12, 16, 0, 0)
        let minutes = Set(Array(stride(from: 0, through: 1439, by: 11)) + [599, 600, 601, 610, 620, 719, 720, 721, 0, 1439]).sorted()
        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let baseValue: Double = metric == .heartRate ? 63 : 51
            for day in 1...14 {
                for minute in minutes {
                    let sampled = instant(daysAgo: day, minuteOfDay: minute, start: base)
                    observations.append(makeObservation(
                        id: "ex-\(metric.rawValue)-d\(day)-m\(minute)",
                        metric: metric,
                        value: waveValue(base: baseValue, day: day, minute: minute),
                        sampledAt: sampled
                    ))
                }
            }
        }
        let exclusions: [BaselineExcludedInterval] = [
            BaselineExcludedInterval(id: "ex-illness", kind: .confirmedIllness, start: instant(daysAgo: 4, minuteOfDay: 600, start: base), end: instant(daysAgo: 4, minuteOfDay: 720, start: base), confirmedAt: base.addingTimeInterval(5 * 3600)),
            BaselineExcludedInterval(id: "ex-exercise", kind: .confirmedExercise, start: instant(daysAgo: 2, minuteOfDay: 600, start: base), end: instant(daysAgo: 2, minuteOfDay: 700, start: base), confirmedAt: base.addingTimeInterval(10 * 3600)),
            BaselineExcludedInterval(id: "ex-sleep", kind: .confirmedSleep, start: instant(daysAgo: 1, minuteOfDay: 0, start: base), end: instant(daysAgo: 1, minuteOfDay: 1439, start: base), confirmedAt: base.addingTimeInterval(12 * 3600)),
            BaselineExcludedInterval(id: "ex-invalid-order", kind: .confirmedIllness, start: base.addingTimeInterval(-3600), end: base.addingTimeInterval(-7200), confirmedAt: base.addingTimeInterval(-86_400))
        ]
        let offsets: [(TimeInterval, String)] = [
            (0, "00:00"),
            (5 * 3600 - 1, "04:59:59"),
            (5 * 3600, "05:00"),
            (5 * 3600 + 1, "05:00:01"),
            (10 * 3600 - 1, "09:59:59"),
            (10 * 3600, "10:00"),
            (10 * 3600 + 1, "10:00:01"),
            (12 * 3600 - 1, "11:59:59"),
            (12 * 3600, "12:00"),
            (12 * 3600 + 1, "12:00:01"),
            (720 * 60, "12:00 整分"),
            (23 * 3600 + 59 * 60, "23:59")
        ]
        let times = offsets.map { base.addingTimeInterval($0.0) }
        let prepared = assertIndexedMatchesStatic(observations, calendar: utc, exclusions: exclusions, at: times)
        // 确认时刻之前不生效；之后生效（用同一组排除区间即可体现）。
        let atBefore = prepared.evaluateAll(at: base.addingTimeInterval(5 * 3600 - 1), confirmedExclusions: exclusions)
        let atAfter = prepared.evaluateAll(at: base.addingTimeInterval(5 * 3600 + 1), confirmedExclusions: exclusions)
        XCTAssertNotEqual(atBefore, atAfter, "illness 在 confirmedAt 前后必须改变六线结果")
        XCTAssertEqual(atAfter, prepared.evaluateAll(at: base.addingTimeInterval(5 * 3600 + 1), confirmedExclusions: Array(exclusions.prefix(1))))
    }

    // MARK: - 5. 夏令时 23h/25h 本地日

    func testIndexedMatchesStaticAcrossDSTSpringAndFallDays() {
        let cases: [(year: Int, month: Int, day: Int)] = [(2026, 3, 8), (2026, 11, 1)]
        for item in cases {
            let dayStart = date(item.year, item.month, item.day, calendar: losAngeles)
            var observations: [BaselineObservation] = []
            // 包含夏令时日当天与前 10 天；分钟按本地日历加，跨过 23h/25h 日。
            for dayBack in 0...10 {
                let localDay = losAngeles.date(byAdding: .day, value: -dayBack, to: dayStart)!
                for minuteStep in stride(from: 0, through: 1439, by: 23) {
                    let sampled = losAngeles.date(byAdding: .minute, value: minuteStep, to: localDay)!
                    for metric in [BaselineMetric.heartRate, .hrvSDNN] {
                        let baseValue: Double = metric == .heartRate ? 60 : 50
                        observations.append(makeObservation(
                            id: "dst-\(item.month)-\(item.day)-\(dayBack)-\(minuteStep)-\(metric.rawValue)",
                            metric: metric,
                            value: waveValue(base: baseValue, day: dayBack, minute: minuteStep),
                            sampledAt: sampled
                        ))
                    }
                }
            }
            // 以绝对小时步进覆盖 spring 23h 与 fall 25h 日（含回拨的重复钟点）。
            var times: [Date] = []
            for hour in 0...25 { times.append(dayStart.addingTimeInterval(Double(hour) * 3600)) }
            times.append(losAngeles.date(byAdding: .day, value: 1, to: dayStart)!.addingTimeInterval(300))
            times.append(losAngeles.date(byAdding: .day, value: 1, to: dayStart)!.addingTimeInterval(12 * 3600))
            assertIndexedMatchesStatic(observations, calendar: losAngeles, at: times)
        }
    }

    // MARK: - 5b. 本地日期回拨桥接（同一本地日/格在时间顺序中重复出现）必须回退且等价

    func testGooseBayRollbackBridgeFallsBackAndMatchesStatic() throws {
        // America/Goose_Bay 2010-11-07：本地 00:00:59 ADT 回拨到 11-06 23:01 AST，
        // 随后 00:00 再次出现。较早的 11-07 00:00 样本、11-06 23:30 样本、较晚的 11-07 00:00 样本
        // 按 sampledAt 排序后本地日倒退再前进；旧路径按 cellCountKey 合并两批 11-07 00:00 样本。
        var observations: [BaselineObservation] = []
        for (index, day) in [2, 3, 4, 5, 6].enumerated() {
            // 11-06 23:30 的第二次出现（AST）在 03:30Z，位于较早的 11-07 00:00 样本之后；
            // 不能用 Calendar.date(from:) 取 11-06 23:30（它会选回拨前的 ADT 一次）。
            let sampled = day == 6 ? date(2010, 11, 7, 3, 30, 0) : date(2010, 11, day, 23, 30, calendar: gooseBay)
            observations.append(makeObservation(
                id: "goose-prev-\(day)",
                metric: .hrvSDNN,
                value: Double(50 + index * 2),
                sampledAt: sampled
            ))
        }
        let earlyNov7 = [10, 30].map { date(2010, 11, 7, 3, 0, $0) } // UTC = 本地 11-07 00:00:xx ADT
        for (index, sampled) in earlyNov7.enumerated() {
            observations.append(makeObservation(
                id: "goose-early-\(index)",
                metric: .hrvSDNN,
                value: 70,
                sampledAt: sampled
            ))
        }
        let lateNov7 = [10, 30].map { date(2010, 11, 7, 4, 0, $0) } // UTC = 本地 11-07 00:00:xx AST
        for (index, sampled) in lateNov7.enumerated() {
            observations.append(makeObservation(
                id: "goose-late-\(index)",
                metric: .hrvSDNN,
                value: 50,
                sampledAt: sampled
            ))
        }
        let anchor = date(2010, 11, 8, 0, 0, calendar: gooseBay)
        let expected = PhoneDynamicBaseline.evaluateAll(
            at: anchor, observations: observations, calendar: gooseBay
        )
        let sdnnRecent = try XCTUnwrap(expected.first { $0.metric == .hrvSDNN && $0.lookback == .recent })
        // 静态路径把两批 11-07 00:00 样本合为同一格：6 个有效日/6 格，不足 SDNN recent 首档的 7 格。
        // 修复前预索引拆成两个 PreparedCell，会把格数算成 7 并错误判为可用。
        XCTAssertNil(sdnnRecent.median)
        XCTAssertEqual(sdnnRecent.effectiveDayCount, 6)
        XCTAssertEqual(sdnnRecent.cellCount, 6)
        XCTAssertEqual(sdnnRecent.failures, [.insufficientCellCount])
        let times = [
            date(2010, 11, 7, 3, 0, 30), // 回拨前 00:00:30 ADT
            date(2010, 11, 7, 3, 1, 0), // 回拨后 11-06 23:01 AST
            date(2010, 11, 7, 3, 30, 0), // 11-06 23:30 AST
            date(2010, 11, 7, 4, 0, 30), // 11-07 00:00:30 AST（同一本地日第二次出现）
            date(2010, 11, 7, 4, 5, 0),
            date(2010, 11, 7, 16, 0, 0),
            anchor,
            date(2010, 11, 8, 16, 0, 0),
            date(2010, 11, 9, 4, 0, 0)
        ]
        let prepared = assertIndexedMatchesStatic(
            observations, calendar: gooseBay, at: times, singleLineTimes: [anchor], expectIndexed: false
        )
        XCTAssertFalse(prepared.usesCellIndex, "本地日期回拨导致同一格键重复时必须回退旧路径")
        XCTAssertEqual(prepared.evaluateAll(at: anchor), expected)
    }

    // MARK: - 6. 确定性随机输入（同身份重复、迟到、排除、可变 policy）

    private struct LCG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
        mutating func double() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
    }

    func testIndexedMatchesStaticOnDeterministicRandomInputs() {
        let base = date(2026, 12, 16, 0, 0)
        for seed in 0..<5 {
            var rng = LCG(state: 0x9E3779B97F4A7C15 &+ UInt64(seed) * 7919)
            let cellChoices = [1, 5, 7, 15]
            let coverages = [0.5, 0.65, 0.8]
            let dispersions = [0.5, 0.2, 0.08]
            let policy = DeviationScorePolicy(
                cellMinutes: cellChoices[seed % cellChoices.count],
                minimumCoverage: coverages[seed % coverages.count],
                maximumRelativeDispersion: dispersions[seed % dispersions.count]
            )
            var observations: [BaselineObservation] = []
            for day in 1...12 {
                var minutes = Set<Int>()
                while minutes.count < 42 { minutes.insert(rng.int(1440)) }
                for extra in [0, 59, 60, 65, 714, 715, 720, 1439] { minutes.insert(extra) }
                for minute in minutes.sorted() {
                    let roll = rng.int(10)
                    let metric: BaselineMetric = roll == 0 ? .hrvSDNN : (roll == 1 ? .hrvRMSSD : .heartRate)
                    let baseValue: Double = metric == .hrvSDNN ? 52 : (metric == .heartRate ? 64 : 33)
                    let sampled = base.addingTimeInterval(TimeInterval(-day * 86_400 + minute * 60 + rng.int(4) * 15))
                    let endedExtra = rng.int(4) == 0 ? rng.int(3600) : 0
                    let arrivalExtra = rng.int(3) == 0 ? rng.int(40_000) : 0
                    observations.append(makeObservation(
                        id: "fuzz\(seed)-d\(day)-m\(minute)-\(metric.rawValue)",
                        metric: metric,
                        value: baseValue + rng.double() * 10 - 5,
                        sampledAt: sampled,
                        sampleEndedAt: sampled.addingTimeInterval(TimeInterval(endedExtra)),
                        arrivalAt: sampled.addingTimeInterval(TimeInterval(arrivalExtra))
                    ))
                }
            }
            // 同身份重复：id/metric/sampledAt 完全相同，值与可见时刻不同。
            let snapshotCount = observations.count
            for _ in 0..<18 {
                let original = observations[rng.int(snapshotCount)]
                observations.append(makeObservation(
                    id: original.id,
                    metric: original.metric,
                    value: original.value + rng.double() * 50 - 25,
                    sampledAt: original.sampledAt,
                    sampleEndedAt: original.sampleEndedAt.addingTimeInterval(TimeInterval(rng.int(7200))),
                    arrivalAt: original.sampledAt.addingTimeInterval(TimeInterval(rng.int(80_000)))
                ))
            }
            // 迟到到达与晚结束的独立样本。
            for k in 0..<12 {
                let sampled = base.addingTimeInterval(TimeInterval(-rng.int(10) * 86_400 - rng.int(1440) * 60))
                let metric: BaselineMetric = rng.int(2) == 0 ? .hrvSDNN : .heartRate
                observations.append(makeObservation(
                    id: "fuzz-late-\(seed)-\(k)",
                    metric: metric,
                    value: (metric == .hrvSDNN ? 52 : 64) + rng.double() * 30 - 15,
                    sampledAt: sampled,
                    sampleEndedAt: sampled.addingTimeInterval(TimeInterval(rng.int(3000))),
                    arrivalAt: sampled.addingTimeInterval(TimeInterval(rng.int(200_000)))
                ))
            }
            if seed == 0 {
                let noiseDate = base.addingTimeInterval(-3 * 86_400)
                observations += [
                    makeObservation(id: "fuzz-rejected", value: 999, sampledAt: noiseDate, quality: .rejected),
                    makeObservation(id: "fuzz-bad-unit", value: 999, sampledAt: noiseDate, unit: "kg"),
                    makeObservation(id: "fuzz-inverted", value: 999, sampledAt: noiseDate, sampleEndedAt: noiseDate.addingTimeInterval(-1)),
                    makeObservation(id: "fuzz-nonfinite", value: .nan, sampledAt: noiseDate),
                    makeObservation(id: "fuzz-future", value: 999, sampledAt: base.addingTimeInterval(86_400 * 30))
                ]
            }
            let kinds: [BaselineExclusionKind] = [.confirmedIllness, .confirmedExercise, .confirmedSleep]
            var exclusions: [BaselineExcludedInterval] = []
            for i in 0..<10 {
                let start = base.addingTimeInterval(TimeInterval(-rng.int(12) * 86_400 - rng.int(86400)))
                let end = start.addingTimeInterval(TimeInterval(rng.int(20_000)))
                let confirmedAt = start.addingTimeInterval(TimeInterval(rng.int(3 * 86_400)) - 20_000)
                exclusions.append(BaselineExcludedInterval(
                    id: "fuzz-ex-\(seed)-\(i)",
                    kind: kinds[rng.int(3)],
                    start: start,
                    end: end,
                    confirmedAt: confirmedAt
                ))
            }
            exclusions.append(BaselineExcludedInterval(id: "fuzz-invalid-\(seed)", kind: .confirmedIllness, start: base.addingTimeInterval(-3600), end: base.addingTimeInterval(-7200), confirmedAt: base.addingTimeInterval(-86_400)))
            var times = (0..<26).map { _ in base.addingTimeInterval(TimeInterval(rng.int(13 * 86_400))) }
            for exclusion in exclusions.prefix(4) {
                times += [exclusion.confirmedAt.addingTimeInterval(-1), exclusion.confirmedAt, exclusion.start, exclusion.end, exclusion.end.addingTimeInterval(1)]
            }
            assertIndexedMatchesStatic(observations, calendar: utc, exclusions: exclusions, policy: policy, at: times)
        }
    }
}
