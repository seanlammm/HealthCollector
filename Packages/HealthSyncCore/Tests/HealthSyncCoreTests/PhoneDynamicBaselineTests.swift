import XCTest
@testable import HealthSyncCore

/// 011q-8 分时动态基线（011q8-timed-baseline-v1）的 L1 单测。
/// 使用 UTC 固定日历与合成数据；仅在核对时以同 t 新鲜合成读数调用 011r-1 引擎，不把该读数传给动态基线。
final class PhoneDynamicBaselineTests: XCTestCase {
    private let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    // MARK: - 工具

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0,
        _ second: Int = 0,
        calendar: Calendar? = nil
    ) -> Date {
        let calendar = calendar ?? utc
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func dayStart(_ at: Date, calendar: Calendar? = nil) -> Date {
        (calendar ?? utc).startOfDay(for: at)
    }

    private func instant(daysAgo: Int = 0, minuteOfDay: Int, second: Int = 0, start: Date) -> Date {
        start.addingTimeInterval(TimeInterval(-daysAgo) * 86_400 + TimeInterval(minuteOfDay * 60 + second))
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

    /// 以 anchorMinute 为中点、halfWidth 为半宽，每个 5 分钟格取格内一点（桶首 +2 分钟）。
    /// 这样锚点 12:00 的 60/90/120 分钟候选分别恰好覆盖 24/36/48 个整格，方便断言确定性中位数。
    private func alignedMinutes(centeredAt anchorMinute: Int, halfWidth: Int = 120) -> [Int] {
        let firstBucket = (anchorMinute - halfWidth) / 5
        let lastBucket = (anchorMinute + halfWidth) / 5 - 1
        return Array(stride(from: firstBucket * 5 + 2, through: lastBucket * 5 + 2, by: 5))
    }

    /// 每天在 minutes 指定的分钟各放一条读数；value 的参数依次为 daysAgo 数组下标、minutes 数组下标。
    private func denseSeries(
        metric: BaselineMetric,
        daysAgo: [Int],
        start: Date,
        minutes: [Int],
        value: (Int, Int) -> Double
    ) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        result.reserveCapacity(daysAgo.count * minutes.count)
        for (dayIndex, day) in daysAgo.enumerated() {
            for (minuteIndex, minute) in minutes.enumerated() {
                result.append(makeObservation(
                    id: "\(metric.rawValue)-d\(day)-m\(minute)",
                    metric: metric,
                    value: value(dayIndex, minuteIndex),
                    sampledAt: instant(daysAgo: day, minuteOfDay: minute, start: start)
                ))
            }
        }
        return result
    }

    private func alternating(base: Double, spread: Double) -> (Int, Int) -> Double {
        { _, minuteIndex in
            minuteIndex.isMultiple(of: 2) ? base - spread : base + spread
        }
    }

    /// 本地 00:05 锚点的 60 分钟环绕钟点带：24 个互不相同的 5 分钟桶（跨 23:05–00:04）。
    /// 包含环绕后的两个边界分钟 1385 与 64；不含带外的 1384 与 65。
    private var midnightBandMinutes: [Int] {
        Array(stride(from: 1385, through: 1435, by: 5))
            + Array(stride(from: 0, through: 55, by: 5))
            + [64]
    }

    // MARK: - 1. 六条线与 011r-1 引擎逐点一致

    func testRuleIdentityAndEvaluateAllOrder() {
        XCTAssertEqual(PhoneDynamicBaseline.ruleVersion, "011q8-timed-baseline-v1")
        XCTAssertEqual(PhoneDynamicBaseline.metrics, [.heartRate, .hrvSDNN])
        XCTAssertEqual(PhoneDynamicBaseline.lookbacks, [.recent, .primary, .longTerm])

        let at = date(2026, 12, 16, 12)
        let points = PhoneDynamicBaseline.evaluateAll(at: at, observations: [], calendar: utc)
        XCTAssertEqual(points.count, 6)
        XCTAssertEqual(points.map(\.metric), [.heartRate, .heartRate, .heartRate, .hrvSDNN, .hrvSDNN, .hrvSDNN])
        XCTAssertEqual(points.map(\.lookback), [.recent, .primary, .longTerm, .recent, .primary, .longTerm])
        XCTAssertEqual(points.map(\.lookbackDays), [7, 30, 90, 7, 30, 90])
        XCTAssertEqual(points.map(\.at), Array(repeating: at, count: 6))
        XCTAssertTrue(points.allSatisfy { !$0.isAvailable })
    }

    func testSixLinesMatchDeviationScoreEngineWindowStatistics() {
        let calendar = utc
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        let days = Array(1...90)
        let minutes = alignedMinutes(centeredAt: 720)

        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let series = denseSeries(metric: metric, daysAgo: days, start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
            // 动态基线只用纯历史，不传任何当前读数。
            // 参考引擎需要一条同 t 的新鲜合成读数；仅用于对照 selectedWindow 的窗口统计。
            let anchor = makeObservation(id: "anchor-\(metric.rawValue)", metric: metric, value: 60, sampledAt: at)
            // 011r-5 当前正式评分只剩两项；这里固定检查旧三窗口统计仍可回放，不把旧 90 天窗当正式分数。
            let assessment = DeviationScoreEngine.assess(observations: series + [anchor], asOf: at, calendar: calendar, policy: .smoothHRVWeightV1)
            XCTAssertNotNil(assessment.metricResult(for: metric))
            for lookback in BaselineLookback.allCases {
                let point = PhoneDynamicBaseline.evaluate(metric: metric, lookback: lookback, at: at, observations: series, calendar: calendar, policy: .smoothHRVWeightV1)
                guard let window = assessment.metricResult(for: metric)?.period(lookback)?.selectedWindow else {
                    XCTFail("参考引擎未选出窗口：\(metric) \(lookback)")
                    continue
                }
                XCTAssertTrue(point.isAvailable, "\(metric) \(lookback)")
                XCTAssertTrue(point.failures.isEmpty)
                XCTAssertEqual(point.median, window.median)
                XCTAssertEqual(point.bandMinutes, window.bandMinutes)
                XCTAssertEqual(point.windowStart, window.windowStart)
                XCTAssertEqual(point.windowEnd, window.windowEnd)
                XCTAssertEqual(point.effectiveDayCount, window.effectiveDayCount)
                XCTAssertEqual(point.coverageDaySpan, window.coverageDaySpan)
                XCTAssertEqual(point.coverage, window.coverage)
                XCTAssertEqual(point.cellCount, window.cellCount)
                XCTAssertEqual(point.mad, window.mad)
                XCTAssertEqual(point.relativeDispersion, window.relativeDispersion)
                XCTAssertEqual(point.median, 60)
                XCTAssertEqual(point.bandMinutes, DeviationScoreWindowTable.candidates(metric: metric, lookback: lookback).first?.bandMinutes)
                XCTAssertEqual(point.windowEnd, start)
                XCTAssertEqual(point.windowStart, calendar.date(byAdding: .day, value: -lookback.rawValue, to: start))
            }
        }
    }

    // MARK: - 2. 早晚分布不同、同 t 跨范围纯函数一致

    func testMorningAndEveningDifferAndSameTimeIsStableAcrossRanges() {
        let calendar = utc
        let morningAt = date(2026, 12, 16, 8)
        let eveningAt = date(2026, 12, 16, 20)
        let start = dayStart(morningAt)
        let morningMinutes = alignedMinutes(centeredAt: 8 * 60)
        let eveningMinutes = alignedMinutes(centeredAt: 20 * 60)
        let days = Array(1...90)

        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            observations += denseSeries(metric: metric, daysAgo: days, start: start, minutes: morningMinutes, value: alternating(base: 60, spread: 5))
            observations += denseSeries(metric: metric, daysAgo: days, start: start, minutes: eveningMinutes, value: alternating(base: 90, spread: 10))
        }

        let morning = PhoneDynamicBaseline.evaluateAll(at: morningAt, observations: observations, calendar: calendar)
        let evening = PhoneDynamicBaseline.evaluateAll(at: eveningAt, observations: observations, calendar: calendar)
        XCTAssertEqual(morning.count, 6)
        XCTAssertEqual(evening.count, 6)

        for index in 0..<6 {
            XCTAssertTrue(morning[index].isAvailable, "\(morning[index].metric) \(morning[index].lookback)")
            XCTAssertTrue(evening[index].isAvailable, "\(evening[index].metric) \(evening[index].lookback)")
            XCTAssertEqual(morning[index].median, 60)
            XCTAssertEqual(evening[index].median, 90)
            XCTAssertEqual(morning[index].at, morningAt)
            XCTAssertEqual(evening[index].at, eveningAt)
            // 同 t 逐条调用与一次取六线一致：显示范围/调用方式不影响结果。
            let individual = PhoneDynamicBaseline.evaluate(
                metric: morning[index].metric,
                lookback: morning[index].lookback,
                at: morningAt,
                observations: observations,
                calendar: calendar
            )
            XCTAssertEqual(individual, morning[index])
        }

        // 输入顺序打乱、中间查询别的 t 都不改变同 t 的结果（纯函数、无缓存副作用）。
        let reversed = Array(observations.reversed())
        XCTAssertEqual(PhoneDynamicBaseline.evaluateAll(at: morningAt, observations: reversed, calendar: calendar), morning)
        _ = PhoneDynamicBaseline.evaluateAll(at: eveningAt, observations: reversed, calendar: calendar)
        XCTAssertEqual(PhoneDynamicBaseline.evaluateAll(at: morningAt, observations: observations, calendar: calendar), morning)
    }

    // MARK: - 3. 本地自然日窗口、迟到数据与 t 边界

    func testHistoryBoundariesVisibilityAndSanitization() {
        let calendar = utc
        let at = date(2026, 12, 16, 0, 5)
        let start = dayStart(at)
        let windowStart = calendar.date(byAdding: .day, value: -7, to: start)!
        let minutes = midnightBandMinutes
        XCTAssertEqual(minutes.count, 24)

        let base = denseSeries(
            metric: .heartRate,
            daysAgo: Array(1...6),
            start: start,
            minutes: minutes,
            value: alternating(base: 60, spread: 5)
        )
        func evaluate(_ observations: [BaselineObservation]) -> PhoneDynamicBaselinePoint {
            PhoneDynamicBaseline.evaluate(
                metric: .heartRate,
                lookback: .recent,
                at: at,
                observations: observations,
                calendar: calendar
            )
        }

        let basePoint = evaluate(base)
        XCTAssertTrue(basePoint.isAvailable)
        XCTAssertEqual(basePoint.bandMinutes, 60)
        XCTAssertEqual(basePoint.median, 60)
        XCTAssertEqual(basePoint.effectiveDayCount, 6)
        XCTAssertEqual(basePoint.coverageDaySpan, 6)
        XCTAssertEqual(basePoint.cellCount, 144)
        XCTAssertEqual(basePoint.windowStart, windowStart)
        XCTAssertEqual(basePoint.windowEnd, start)

        // 恰好落在 windowStart：纳入；同一格放一低一高得到格中位数 60，保持总体平衡。
        let boundary = [
            makeObservation(id: "boundary-low", value: 55, sampledAt: windowStart),
            makeObservation(id: "boundary-high", value: 65, sampledAt: windowStart)
        ]
        let withBoundary = evaluate(base + boundary)
        XCTAssertTrue(withBoundary.isAvailable)
        XCTAssertEqual(withBoundary.median, 60)
        XCTAssertEqual(withBoundary.effectiveDayCount, 7)
        XCTAssertEqual(withBoundary.coverageDaySpan, 7)
        XCTAssertEqual(withBoundary.coverage, 1.0)
        XCTAssertEqual(withBoundary.cellCount, 145)

        // 早于 windowStart 一秒：即使落在钟点带内也不算。
        let early = makeObservation(id: "early", value: 999, sampledAt: windowStart.addingTimeInterval(-1))
        XCTAssertEqual(evaluate(base + boundary + [early]), withBoundary)

        // 当天（dayStart 00:00 起）以及 t 当时/未来时刻的数据都不进入历史窗口。
        let today = [
            makeObservation(id: "today-midnight", value: 500, sampledAt: start),
            makeObservation(id: "today-later", value: 500, sampledAt: start.addingTimeInterval(300)),
            makeObservation(id: "today-at-t", value: 500, sampledAt: at),
            makeObservation(id: "today-future", value: 500, sampledAt: at.addingTimeInterval(3600))
        ]
        XCTAssertEqual(evaluate(base + boundary + today), withBoundary)

        let arrivalSampledAt = instant(daysAgo: 7, minuteOfDay: 30, start: start)
        // 迟到（arrivalAt > t）不进入窗口。
        let lateArrival = makeObservation(id: "late-arrival", value: 70, sampledAt: arrivalSampledAt, arrivalAt: at.addingTimeInterval(0.001))
        XCTAssertEqual(evaluate(base + boundary + [lateArrival]), withBoundary)

        // arrivalAt == t 恰等于边界，允许进入窗口。
        let onTimeArrival = makeObservation(id: "on-time-arrival", value: 55, sampledAt: arrivalSampledAt, arrivalAt: at)
        let afterArrival = evaluate(base + boundary + [onTimeArrival])
        XCTAssertTrue(afterArrival.isAvailable)
        XCTAssertEqual(afterArrival.effectiveDayCount, 7)
        XCTAssertEqual(afterArrival.cellCount, 146)

        let endedSampledAt = instant(daysAgo: 7, minuteOfDay: 35, start: start)
        // sampleEndedAt > t：测量尚未结束，不可见。
        let lateEnd = makeObservation(id: "late-end", value: 65, sampledAt: endedSampledAt, sampleEndedAt: at.addingTimeInterval(0.001))
        XCTAssertEqual(evaluate(base + boundary + [onTimeArrival, lateEnd]), afterArrival)

        // sampleEndedAt == t 恰等于边界，允许进入窗口。
        let onTimeEnd = makeObservation(id: "on-time-end", value: 65, sampledAt: endedSampledAt, sampleEndedAt: at)
        let full = evaluate(base + boundary + [onTimeArrival, onTimeEnd])
        XCTAssertTrue(full.isAvailable)
        XCTAssertEqual(full.cellCount, 147)
        XCTAssertEqual(full.effectiveDayCount, 7)
        XCTAssertEqual(full.median, 60)

        // 既有清洗规则：拒绝质量、非规范单位、结束早于开始、非有限值、其他指标以及重复 id 都不改变结果。
        let noise = [
            makeObservation(id: "rejected", value: 999, sampledAt: arrivalSampledAt, quality: .rejected),
            makeObservation(id: "bad-unit", value: 999, sampledAt: arrivalSampledAt, unit: "kg"),
            makeObservation(id: "inverted", value: 999, sampledAt: arrivalSampledAt, sampleEndedAt: arrivalSampledAt.addingTimeInterval(-1)),
            makeObservation(id: "non-finite", value: .nan, sampledAt: arrivalSampledAt),
            makeObservation(id: "other-metric", metric: .hrvSDNN, value: 999, sampledAt: arrivalSampledAt),
            makeObservation(id: "boundary-low", value: 65, sampledAt: windowStart)
        ]
        XCTAssertEqual(evaluate(base + boundary + [onTimeArrival, onTimeEnd] + noise), full)
    }

    func testLocalCalendarControlsDayBoundaryAndClock() {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let at = date(2026, 12, 16, 0, 5, calendar: shanghai) // 本地 00:05，即 UTC 前一天 16:05
        let localStart = shanghai.startOfDay(for: at)
        XCTAssertNotEqual(localStart, utc.startOfDay(for: at))

        let minutes = midnightBandMinutes
        let series = denseSeries(
            metric: .heartRate,
            daysAgo: Array(1...7),
            start: localStart,
            minutes: minutes,
            value: alternating(base: 60, spread: 5)
        )
        let localPoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: series, calendar: shanghai)
        XCTAssertTrue(localPoint.isAvailable)
        XCTAssertEqual(localPoint.median, 60)
        XCTAssertEqual(localPoint.bandMinutes, 60)
        XCTAssertEqual(localPoint.cellCount, 7 * minutes.count)
        XCTAssertEqual(localPoint.effectiveDayCount, 7)
        XCTAssertEqual(localPoint.windowEnd, localStart)
        XCTAssertEqual(localPoint.windowStart, shanghai.date(byAdding: .day, value: -7, to: localStart))

        // 同一批数据若误用 UTC 日历，自然日窗口与钟点都不同。
        let utcPoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: series, calendar: utc)
        XCTAssertNotEqual(utcPoint.windowEnd, localPoint.windowEnd)
        XCTAssertNotEqual(utcPoint, localPoint)
    }

    // MARK: - 4. 跨午夜钟点带

    func testMidnightWrappingClockBand() {
        let at = date(2026, 12, 16, 0, 5)
        let start = dayStart(at)
        let minutes = midnightBandMinutes
        let series = denseSeries(
            metric: .heartRate,
            daysAgo: Array(1...7),
            start: start,
            minutes: minutes,
            value: alternating(base: 60, spread: 5)
        )
        // 带外边界：1384 距锚点 1379 分钟、65 距锚点 60 分钟，均不满足左闭右开的 ±60。
        let outside = [1384, 65]
        let poison = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: outside) { _, _ in 1000 }

        let point = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: series + poison, calendar: utc)
        XCTAssertTrue(point.isAvailable)
        XCTAssertEqual(point.bandMinutes, 60)
        XCTAssertEqual(point.median, 60)
        XCTAssertEqual(point.cellCount, 7 * minutes.count)
        XCTAssertEqual(point.effectiveDayCount, 7)
        XCTAssertEqual(point.coverage, 1.0)
        XCTAssertEqual(point.windowStart, utc.date(byAdding: .day, value: -7, to: start))
        XCTAssertEqual(point.windowEnd, start)
    }

    // MARK: - 5. 逐级扩窗、无候选与门槛失败

    func testEachLookbackWidensToFirstPassingCandidate() {
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            for lookback in BaselineLookback.allCases {
                let candidates = DeviationScoreWindowTable.candidates(metric: metric, lookback: lookback)
                XCTAssertEqual(candidates.count, 3, "\(metric) \(lookback)")
                for targetIndex in 1..<candidates.count {
                    let previous = candidates[targetIndex - 1]
                    let target = candidates[targetIndex]
                    // 数据只放在“上一档带外、这一档带内”：更小候选没有任何有效格，只有本档起才达标。
                    let minutes = Array(stride(from: 720 + previous.bandMinutes, to: 720 + target.bandMinutes, by: 5))
                    let cellsPerDay = minutes.count
                    let daysNeeded = max(
                        target.minimumEffectiveDays,
                        Int(ceil(Double(target.minimumCellCount) / Double(cellsPerDay)))
                    )
                    let days = Array(1...daysNeeded)
                    let series = denseSeries(metric: metric, daysAgo: days, start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
                    let point = PhoneDynamicBaseline.evaluate(metric: metric, lookback: lookback, at: at, observations: series, calendar: utc, policy: .smoothHRVWeightV1)
                    let label = "\(metric) \(lookback) band=\(target.bandMinutes)"
                    XCTAssertTrue(point.isAvailable, label)
                    XCTAssertEqual(point.bandMinutes, target.bandMinutes, label)
                    XCTAssertEqual(point.cellCount, daysNeeded * cellsPerDay, label)
                    XCTAssertEqual(point.effectiveDayCount, daysNeeded, label)
                    XCTAssertEqual(point.coverage, 1.0, label)
                    XCTAssertEqual(point.median, 60, label)
                    XCTAssertTrue(point.failures.isEmpty, label)

                    // 同 t 合成读数对照 011r-1：选中同一档、同一中位数；上一档确实无有效格。
                    let anchor = makeObservation(id: "anchor-\(metric.rawValue)", metric: metric, value: 60, sampledAt: at)
                    let assessment = DeviationScoreEngine.assess(observations: series + [anchor], asOf: at, calendar: utc, policy: .smoothHRVWeightV1)
                    let period = assessment.metricResult(for: metric)?.period(lookback)
                    XCTAssertEqual(period?.selectedWindow?.bandMinutes, target.bandMinutes, label)
                    XCTAssertEqual(period?.selectedWindow?.median, 60, label)
                    XCTAssertEqual(period?.selectedWindow?.windowStart, point.windowStart, label)
                    XCTAssertEqual(period?.selectedIndex, targetIndex, label)
                    if let attempts = period?.attempts, attempts.indices.contains(targetIndex - 1) {
                        XCTAssertTrue(attempts[targetIndex - 1].failures.contains(.noValidCells), label)
                    } else {
                        XCTFail("缺少候选尝试记录：\(label)")
                    }
                }
            }
        }
    }

    func testUnavailableDoesNotBorrowAnotherLookbackOrMetric() {
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        let minutes = alignedMinutes(centeredAt: 720)

        // 只有 5 天：HR recent 达标，primary/longTerm 有效日不足，不能借用 recent 的中位数。
        let hrSeries = denseSeries(metric: .heartRate, daysAgo: Array(1...5), start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
        let hrRecent = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: hrSeries, calendar: utc)
        XCTAssertTrue(hrRecent.isAvailable)
        XCTAssertEqual(hrRecent.median, 60)
        for lookback in [BaselineLookback.primary, .longTerm] {
            let point = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: lookback, at: at, observations: hrSeries, calendar: utc)
            XCTAssertFalse(point.isAvailable, "\(lookback)")
            XCTAssertNil(point.median)
            XCTAssertNil(point.bandMinutes)
            XCTAssertTrue(point.failures.contains(.insufficientEffectiveDays))
            XCTAssertEqual(point.windowStart, utc.date(byAdding: .day, value: -lookback.rawValue, to: start))
            XCTAssertEqual(point.windowEnd, start)
        }

        // 只有 SDNN：HR 不能借用 SDNN 的数据；RMSSD 也不能借用 SDNN 的基线。
        let sdnnSeries = denseSeries(metric: .hrvSDNN, daysAgo: Array(1...7), start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
        let sdnnRecent = PhoneDynamicBaseline.evaluate(metric: .hrvSDNN, lookback: .recent, at: at, observations: sdnnSeries, calendar: utc)
        XCTAssertTrue(sdnnRecent.isAvailable)
        XCTAssertEqual(sdnnRecent.median, 60)

        let hrFromSDNNOnly = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: sdnnSeries, calendar: utc)
        XCTAssertFalse(hrFromSDNNOnly.isAvailable)
        XCTAssertNil(hrFromSDNNOnly.median)
        XCTAssertTrue(hrFromSDNNOnly.failures.contains(.noValidCells))

        let rmssd = PhoneDynamicBaseline.evaluate(metric: .hrvRMSSD, lookback: .recent, at: at, observations: sdnnSeries, calendar: utc)
        XCTAssertFalse(rmssd.isAvailable)
        XCTAssertNil(rmssd.median)
        XCTAssertNil(rmssd.bandMinutes)
        XCTAssertNil(rmssd.windowStart)
        XCTAssertNil(rmssd.windowEnd)

        // 六线全量里也绝不把 SDNN 的值填给 HR。
        let all = PhoneDynamicBaseline.evaluateAll(at: at, observations: sdnnSeries, calendar: utc)
        XCTAssertEqual(all.count, 6)
        for point in all.prefix(3) {
            XCTAssertFalse(point.isAvailable)
            XCTAssertNil(point.median)
        }
        for point in all.suffix(3) {
            XCTAssertTrue(point.isAvailable)
            XCTAssertEqual(point.median, 60)
        }
    }

    func testConstantAndZeroMADWindowsAreUnavailable() {
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        let minutes = alignedMinutes(centeredAt: 720)

        // 常量：各档中位数都非零但 MAD == 0，不能当作“平稳”可用基线。
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            let constant = denseSeries(metric: metric, daysAgo: Array(1...90), start: start, minutes: minutes) { _, _ in 60 }
            for lookback in BaselineLookback.allCases {
                let point = PhoneDynamicBaseline.evaluate(metric: metric, lookback: lookback, at: at, observations: constant, calendar: utc)
                XCTAssertFalse(point.isAvailable, "\(metric) \(lookback)")
                XCTAssertNil(point.median)
                XCTAssertNil(point.bandMinutes)
                XCTAssertTrue(point.failures.contains(.zeroMAD), "\(metric) \(lookback)")
                XCTAssertFalse(point.failures.contains(.zeroMedian))
            }
        }

        // 绝大多数格同为 60、少数离群：中位数 60 但 MAD 仍为 0。
        let nearConstant = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: minutes) { _, minuteIndex in
            if minuteIndex < 30 { return 60 }
            return minuteIndex.isMultiple(of: 2) ? 80 : 120
        }
        let point = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: nearConstant, calendar: utc)
        XCTAssertFalse(point.isAvailable)
        XCTAssertNil(point.median)
        XCTAssertEqual(point.failures, [.zeroMAD])
        XCTAssertEqual(point.effectiveDayCount, 7)
        // 无达标候选时统计取最宽的 120 分钟候选：48 格/天 × 7 天。
        XCTAssertEqual(point.cellCount, 336)
    }

    func testFailureReasonsDescribeMissingData() {
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        let minutes = alignedMinutes(centeredAt: 720)

        // 空数据。
        let empty = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: [], calendar: utc)
        XCTAssertFalse(empty.isAvailable)
        XCTAssertNil(empty.median)
        XCTAssertNil(empty.bandMinutes)
        XCTAssertEqual(empty.windowStart, utc.date(byAdding: .day, value: -7, to: start))
        XCTAssertEqual(empty.windowEnd, start)
        XCTAssertEqual(empty.failures, [.noValidCells, .insufficientEffectiveDays, .insufficientCellCount, .insufficientCoverage])
        XCTAssertEqual(empty.cellCount, 0)
        XCTAssertEqual(empty.effectiveDayCount, 0)
        XCTAssertEqual(empty.coverageDaySpan, 0)
        XCTAssertEqual(empty.coverage, 0)

        // 有效日不足：4 天 × 48 格 = 192 格（最宽候选；格数够，天数不够）。
        let fewDays = denseSeries(metric: .heartRate, daysAgo: Array(1...4), start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
        let fewDaysPoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: fewDays, calendar: utc)
        XCTAssertEqual(fewDaysPoint.failures, [.insufficientEffectiveDays])
        XCTAssertEqual(fewDaysPoint.cellCount, 192)
        XCTAssertEqual(fewDaysPoint.effectiveDayCount, 4)

        // 格数不足：7 天每天 1 格 = 7 格；有效日 7 天、覆盖率 1，中位数与 MAD 非零，只有格数不足。
        let sparseValues: [Double] = [40, 50, 60, 60, 60, 70, 80]
        let sparse = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: [722]) { dayIndex, _ in
            sparseValues[dayIndex]
        }
        let sparsePoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: sparse, calendar: utc)
        XCTAssertEqual(sparsePoint.failures, [.insufficientCellCount])
        XCTAssertEqual(sparsePoint.cellCount, 7)
        XCTAssertEqual(sparsePoint.effectiveDayCount, 7)

        // 覆盖率不足：7 个有效日的最早日是 20 天前 → 7/20 = 0.35 < 0.5。
        let coverageSeries = denseSeries(
            metric: .heartRate,
            daysAgo: Array(1...6) + [20],
            start: start,
            minutes: minutes,
            value: alternating(base: 60, spread: 5)
        )
        let coveragePoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .primary, at: at, observations: coverageSeries, calendar: utc)
        XCTAssertEqual(coveragePoint.failures, [.insufficientCoverage])
        XCTAssertEqual(coveragePoint.coverageDaySpan, 20)
        XCTAssertEqual(coveragePoint.effectiveDayCount, 7)
        XCTAssertEqual(coveragePoint.coverage, 7.0 / 20.0)

        // 零中位数：-10/10 交错 → 中位数 0，MAD 10。
        let zeroMedianSeries = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: minutes, value: alternating(base: 0, spread: 10))
        let zeroMedianPoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: zeroMedianSeries, calendar: utc)
        XCTAssertEqual(zeroMedianPoint.failures, [.zeroMedian])

        // 相对离散度过大：10/110 → 中位数 60，MAD 50，1.4826×50/60 > 0.5。
        let dispersedSeries = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: minutes, value: alternating(base: 60, spread: 50))
        let dispersedPoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: dispersedSeries, calendar: utc)
        XCTAssertEqual(dispersedPoint.failures, [.excessiveDispersion])
        XCTAssertEqual(dispersedPoint.cellCount, 336)

        // 非有限中位数（偶数个极大值求平均溢出）与既有引擎一致地失败。
        let hugeSeries = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: minutes) { _, _ in 1e308 }
        let hugePoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: hugeSeries, calendar: utc)
        XCTAssertFalse(hugePoint.isAvailable)
        XCTAssertTrue(hugePoint.failures.contains(.nonFinite))

        // 单个格内个别日子的偶数个极大值求平均溢出：minute/5=140 格原本每天有 702 一个样本，
        // 再补 701/703/704 三个极大值 → 该格 4 个值中位数为 (1e308+1e308)/2 = inf。
        // 于是 cellMedians 含 inf → median(cellMedians) 返回 nil；与既有 evaluateWindow 完全一致：
        // 没有任何门槛 failures（非有限只在 median 非 nil 分支才记 .nonFinite），该候选不可用、不借用其他周期。
        let overflowMinutes = minutes + [701, 703, 704]
        let hugeMinuteSet: Set<Int> = [701, 703, 704]
        let mixedHuge = denseSeries(metric: .heartRate, daysAgo: Array(1...7), start: start, minutes: overflowMinutes) { dayIndex, minuteIndex in
            let minute = overflowMinutes[minuteIndex]
            if dayIndex < 4, hugeMinuteSet.contains(minute) { return 1e308 }
            return 55 + Double(dayIndex) * 2
        }
        let mixedHugePoint = PhoneDynamicBaseline.evaluate(metric: .heartRate, lookback: .recent, at: at, observations: mixedHuge, calendar: utc)
        XCTAssertFalse(mixedHugePoint.isAvailable)
        XCTAssertNil(mixedHugePoint.median)
        XCTAssertNil(mixedHugePoint.bandMinutes)
        XCTAssertEqual(mixedHugePoint.failures, [])
    }

    // MARK: - 6. 已确认排除

    func testConfirmedExclusionsScopeAndTiming() {
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        let minutes = alignedMinutes(centeredAt: 720)

        // 共 10 天，只有 2 天前那天全部为 1000 的离群值。
        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            observations += denseSeries(metric: metric, daysAgo: Array(1...10), start: start, minutes: minutes) { dayIndex, minuteIndex in
                if dayIndex == 1 { return 1000 } // daysAgo 数组下标 1 → 2 天前
                return minuteIndex.isMultiple(of: 2) ? 55 : 65
            }
        }

        let baseline = PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc)
        XCTAssertEqual(baseline.map(\.median), [65, 65, 65, 65, 65, 65])
        XCTAssertTrue(baseline.allSatisfy { $0.isAvailable && $0.failures.isEmpty })

        let exclusionStart = instant(daysAgo: 2, minuteOfDay: 9 * 60, start: start)
        let exclusionEnd = instant(daysAgo: 2, minuteOfDay: 15 * 60, start: start)

        // 睡眠只从 recent 排除：primary/longTerm 结果与无排除完全相同。
        let sleep = BaselineExcludedInterval(id: "sleep", kind: .confirmedSleep, start: exclusionStart, end: exclusionEnd, confirmedAt: at.addingTimeInterval(-3600))
        let withSleep = PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc, confirmedExclusions: [sleep])
        XCTAssertEqual(withSleep.count, 6)
        for index in 0..<6 {
            let point = withSleep[index]
            XCTAssertTrue(point.isAvailable, "sleep \(point.metric) \(point.lookback)")
            if point.lookback == .recent {
                XCTAssertEqual(point.median, 60)
                XCTAssertLessThan(point.cellCount, baseline[index].cellCount)
            } else {
                XCTAssertEqual(point, baseline[index], "睡眠不应影响 30/90 天：\(point.metric)")
            }
        }
        XCTAssertEqual(withSleep[0].cellCount, 144)
        XCTAssertEqual(withSleep[3].cellCount, 288)

        // 运动与生病从全部三个周期排除。
        for kind in [BaselineExclusionKind.confirmedExercise, .confirmedIllness] {
            let exclusion = BaselineExcludedInterval(id: "all-periods-\(kind.rawValue)", kind: kind, start: exclusionStart, end: exclusionEnd, confirmedAt: at.addingTimeInterval(-3600))
            let points = PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc, confirmedExclusions: [exclusion])
            for point in points {
                XCTAssertTrue(point.isAvailable, "\(kind.rawValue) \(point.metric) \(point.lookback)")
                XCTAssertEqual(point.median, 60, "\(kind.rawValue) \(point.metric) \(point.lookback)")
            }
            XCTAssertEqual(points[0].cellCount, 144)
            XCTAssertEqual(points[1].cellCount, 216)
            XCTAssertEqual(points[2].cellCount, 216)
            XCTAssertEqual(points[3].cellCount, 288)
            XCTAssertEqual(points[4].cellCount, 324)
            XCTAssertEqual(points[5].cellCount, 216)
        }

        // confirmedAt > t 的排除不生效。
        let confirmedAfterT = BaselineExcludedInterval(id: "confirmed-after-t", kind: .confirmedExercise, start: exclusionStart, end: exclusionEnd, confirmedAt: at.addingTimeInterval(0.001))
        XCTAssertEqual(PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc, confirmedExclusions: [confirmedAfterT]), baseline)

        // confirmedAt == t 恰等于边界，生效。
        let confirmedAtT = BaselineExcludedInterval(id: "confirmed-at-t", kind: .confirmedExercise, start: exclusionStart, end: exclusionEnd, confirmedAt: at)
        for point in PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc, confirmedExclusions: [confirmedAtT]) {
            XCTAssertTrue(point.isAvailable)
            XCTAssertEqual(point.median, 60)
        }

        // 已确认但尚未开始（start > t）的排除不生效。
        let notStarted = BaselineExcludedInterval(id: "not-started", kind: .confirmedExercise, start: at.addingTimeInterval(60), end: at.addingTimeInterval(3600), confirmedAt: at.addingTimeInterval(-60))
        XCTAssertEqual(PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc, confirmedExclusions: [notStarted]), baseline)

        // 起止倒置（start > end）的区间不生效。
        let inverted = BaselineExcludedInterval(id: "inverted", kind: .confirmedIllness, start: exclusionEnd, end: exclusionStart, confirmedAt: at.addingTimeInterval(-60))
        XCTAssertEqual(PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc, confirmedExclusions: [inverted]), baseline)
    }

    // MARK: - 7. 真实多周期中位数可同可异，不互相误拒

    func testMultiPeriodMediansMayDifferWithoutFalseRejection() {
        let at = date(2026, 12, 16, 12)
        let start = dayStart(at)
        let minutes = alignedMinutes(centeredAt: 720)

        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            observations += denseSeries(metric: metric, daysAgo: Array(1...7), start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
            observations += denseSeries(metric: metric, daysAgo: Array(8...30), start: start, minutes: minutes, value: alternating(base: 75, spread: 5))
            observations += denseSeries(metric: metric, daysAgo: Array(31...90), start: start, minutes: minutes, value: alternating(base: 90, spread: 10))
        }

        let points = PhoneDynamicBaseline.evaluateAll(at: at, observations: observations, calendar: utc)
        XCTAssertEqual(points.count, 6)
        XCTAssertTrue(points.allSatisfy { $0.isAvailable && $0.failures.isEmpty })
        XCTAssertEqual(points.map(\.median), [60, 70, 80, 60, 70, 80])
        XCTAssertEqual(points.map(\.bandMinutes), [60, 60, 60, 120, 90, 60])
        // 同一指标三个周期的中位数互不相同，也都各自可用：没有“必须一致”或跨周期回退的逻辑。
        XCTAssertEqual(points[0].median, 60)
        XCTAssertEqual(points[1].median, 70)
        XCTAssertEqual(points[2].median, 80)
        // 中位数完全相同（同为 60）的六线在 testSixLinesMatchDeviationScoreEngineWindowStatistics 中全部可用，不误拒。
        XCTAssertEqual(points[3].median, 60)
        XCTAssertEqual(points[4].median, 70)
        XCTAssertEqual(points[5].median, 80)
    }

    // MARK: - 8. 时间推进跨日

    func testAdvancingToNextDaySlidesWindowAndAdmitsCompletedDay() {
        let at1 = date(2026, 12, 16, 12)
        let at2 = date(2026, 12, 17, 12)
        let start1 = dayStart(at1)
        let start2 = dayStart(at2)
        XCTAssertEqual(start2.timeIntervalSince(start1), 86_400, accuracy: 0.001)
        let minutes = alignedMinutes(centeredAt: 720)

        var baseObservations: [BaselineObservation] = []
        var futureObservations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            baseObservations += denseSeries(metric: metric, daysAgo: Array(1...14), start: start1, minutes: minutes, value: alternating(base: 60, spread: 5))
            // t1 当天的数据（离群 500）：t1 不可见；到 t2 已成为完整历史日。
            baseObservations += denseSeries(metric: metric, daysAgo: [0], start: start1, minutes: minutes) { _, _ in 500 }
            // t2 当天及以后（未来）的离群数据：两处都不可见。
            futureObservations += denseSeries(metric: metric, daysAgo: [-1], start: start1, minutes: minutes) { _, _ in 500 }
        }
        let observations = baseObservations + futureObservations

        let day1 = PhoneDynamicBaseline.evaluateAll(at: at1, observations: observations, calendar: utc)
        let day2 = PhoneDynamicBaseline.evaluateAll(at: at2, observations: observations, calendar: utc)
        XCTAssertEqual(day1.count, 6)
        XCTAssertEqual(day2.count, 6)
        XCTAssertEqual(day1.map(\.median), [60, 60, 60, 60, 60, 60])
        XCTAssertEqual(day2.map(\.median), [65, 65, 65, 65, 65, 65])

        for index in 0..<6 {
            XCTAssertTrue(day1[index].isAvailable, "day1 \(day1[index].metric) \(day1[index].lookback)")
            XCTAssertTrue(day2[index].isAvailable, "day2 \(day2[index].metric) \(day2[index].lookback)")
            XCTAssertEqual(day1[index].at, at1)
            XCTAssertEqual(day2[index].at, at2)
            XCTAssertEqual(day1[index].windowEnd, start1)
            XCTAssertEqual(day2[index].windowEnd, start2)
            XCTAssertEqual(day1[index].windowStart.map { $0.addingTimeInterval(86_400) }, day2[index].windowStart)
            XCTAssertEqual(day1[index].lookbackDays, day2[index].lookbackDays)
        }
        XCTAssertEqual(day1[0].windowStart, utc.date(byAdding: .day, value: -7, to: start1))
        XCTAssertEqual(day2[0].windowStart, utc.date(byAdding: .day, value: -7, to: start2))
        XCTAssertEqual(day1[0].cellCount, day2[0].cellCount)
        XCTAssertEqual(day1[3].cellCount, day2[3].cellCount)

        // 去掉未来/当天数据不改变两天的结果：同一时刻的可见性只由各自 t 决定。
        let day1WithoutFuture = PhoneDynamicBaseline.evaluateAll(at: at1, observations: baseObservations, calendar: utc)
        let day2WithoutFuture = PhoneDynamicBaseline.evaluateAll(at: at2, observations: baseObservations, calendar: utc)
        XCTAssertEqual(day1, day1WithoutFuture)
        XCTAssertEqual(day2, day2WithoutFuture)
    }
    // MARK: - 8. 可复用 Prepared API 与静态 evaluateAll 逐字段对拍

    func testPreparedMatchesStaticAcrossVisibilityDedupeAndExclusions() {
        let noon = date(2026, 12, 16, 12)
        let start = dayStart(noon)
        let minutes = alignedMinutes(centeredAt: 720)

        var observations: [BaselineObservation] = []
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            observations += denseSeries(metric: metric, daysAgo: Array(1...10), start: start, minutes: minutes, value: alternating(base: 60, spread: 5))
        }
        // 迟到（arrivalAt = noon + 1800）：noon 看不到，12:30 起才进入窗口。
        let lateSampled = instant(daysAgo: 2, minuteOfDay: 12 * 60 + 2, start: start)
        observations.append(makeObservation(id: "late-arrival-parity", value: 80, sampledAt: lateSampled, arrivalAt: noon.addingTimeInterval(1800)))
        // 测量结束晚（sampleEndedAt = noon + 900）：noon 不可见，12:15 起才可见。
        let lateEndedSampled = instant(daysAgo: 3, minuteOfDay: 12 * 60 + 7, start: start)
        observations.append(makeObservation(id: "late-end-parity", value: 80, sampledAt: lateEndedSampled, sampleEndedAt: noon.addingTimeInterval(900), arrivalAt: noon.addingTimeInterval(900)))
        // 同一 id|metric|sampledAt 的重复：较早到达但较晚结束的 A 与较晚到达但已结束的 B 切换可见。
        // 不能在 init 按排序全局预去重选 A：12:30 时只有 B 可见，必须选 B；13:00 两者都可见才回归 A。
        let dedupeSampled = instant(daysAgo: 4, minuteOfDay: 12 * 60 + 12, start: start)
        let duplicateA = makeObservation(id: "dynamic-dedupe-visibility", value: 120, sampledAt: dedupeSampled, sampleEndedAt: noon.addingTimeInterval(3600), arrivalAt: dedupeSampled.addingTimeInterval(60))
        let duplicateB = makeObservation(id: "dynamic-dedupe-visibility", value: 80, sampledAt: dedupeSampled, sampleEndedAt: noon.addingTimeInterval(1800), arrivalAt: noon.addingTimeInterval(1800))
        observations += [duplicateA, duplicateB]
        // 同一身份但较晚到达的重复值 500 必须被去重（不让其进入中位数）。
        let duplicatedExistingID = "\(BaselineMetric.heartRate.rawValue)-d2-m722"
        let existingSampled = instant(daysAgo: 2, minuteOfDay: 722, start: start)
        observations.append(makeObservation(id: duplicatedExistingID, value: 500, sampledAt: existingSampled, arrivalAt: existingSampled.addingTimeInterval(30)))
        // 静态清洗噪声：拒绝质量、非规范单位、倒置时间、非有限值、其他指标（含 RMSSD）与未来样本。
        observations += [
            makeObservation(id: "rejected-parity", value: 999, sampledAt: lateSampled, quality: .rejected),
            makeObservation(id: "bad-unit-parity", value: 999, sampledAt: lateSampled, unit: "kg"),
            makeObservation(id: "inverted-parity", value: 999, sampledAt: lateSampled, sampleEndedAt: lateSampled.addingTimeInterval(-1)),
            makeObservation(id: "nonfinite-parity", value: .nan, sampledAt: lateSampled),
            makeObservation(id: "other-parity", metric: .hrvRMSSD, value: 999, sampledAt: lateSampled),
            makeObservation(id: "future-parity", value: 999, sampledAt: noon.addingTimeInterval(86_400))
        ]

        let prepared = PhoneDynamicBaseline.prepare(observations: observations, calendar: utc)
        let exclusionStart = instant(daysAgo: 2, minuteOfDay: 9 * 60, start: start)
        let exclusionEnd = instant(daysAgo: 2, minuteOfDay: 15 * 60, start: start)
        let exclusions: [BaselineExcludedInterval] = [
            BaselineExcludedInterval(id: "sleep-parity", kind: .confirmedSleep, start: exclusionStart, end: exclusionEnd, confirmedAt: noon.addingTimeInterval(1800)),
            BaselineExcludedInterval(id: "illness-parity", kind: .confirmedIllness, start: exclusionStart, end: exclusionEnd, confirmedAt: noon)
        ]
        let times = [
            noon,
            noon.addingTimeInterval(1),
            noon.addingTimeInterval(600),
            noon.addingTimeInterval(900),
            noon.addingTimeInterval(1800),
            noon.addingTimeInterval(3600),
            date(2026, 12, 17, 12)
        ]
        var snapshots: [[PhoneDynamicBaselinePoint]] = []
        for t in times {
            let expected = PhoneDynamicBaseline.evaluateAll(at: t, observations: observations, calendar: utc, confirmedExclusions: exclusions)
            let actual = prepared.evaluateAll(at: t, confirmedExclusions: exclusions)
            XCTAssertEqual(actual, expected, "六线对拍 t=\(t)")
            snapshots.append(actual)
            // 单线便捷方法逐条对拍（含无候选的 RMSSD 也保持不可用且字段一致）。
            for metric in [BaselineMetric.heartRate, .hrvSDNN, .hrvRMSSD] {
                for lookback in PhoneDynamicBaseline.lookbacks {
                    XCTAssertEqual(
                        prepared.evaluate(metric: metric, lookback: lookback, at: t, confirmedExclusions: exclusions),
                        PhoneDynamicBaseline.evaluate(metric: metric, lookback: lookback, at: t, observations: observations, calendar: utc, confirmedExclusions: exclusions),
                        "单线对拍 \(metric) \(lookback) t=\(t)"
                    )
                }
            }
        }
        // 随 t 推进，生效排除与可见样本改变结果，而不是一份静态预计算。
        let noExclusionAtNoon = prepared.evaluateAll(at: noon)
        XCTAssertEqual(noExclusionAtNoon, PhoneDynamicBaseline.evaluateAll(at: noon, observations: observations, calendar: utc))
        XCTAssertNotEqual(noExclusionAtNoon, snapshots[0], "午间已确认的 illness 应生效")
        XCTAssertNotEqual(snapshots[0], snapshots[3], "12:15 sampleEndedAt==t 的样本应可见")
        let sleepOnly = [exclusions[0]]
        // 睡眠排除在 confirmedAt == t（12:30）起生效；noon 时确认时间晚于 t，不生效。
        XCTAssertEqual(prepared.evaluateAll(at: noon, confirmedExclusions: sleepOnly), PhoneDynamicBaseline.evaluateAll(at: noon, observations: observations, calendar: utc))
        let at1230Sleep = prepared.evaluateAll(at: noon.addingTimeInterval(1800), confirmedExclusions: sleepOnly)
        XCTAssertEqual(at1230Sleep, PhoneDynamicBaseline.evaluateAll(at: noon.addingTimeInterval(1800), observations: observations, calendar: utc, confirmedExclusions: sleepOnly))
        XCTAssertNotEqual(at1230Sleep, prepared.evaluateAll(at: noon.addingTimeInterval(1800)))
        // 去重按当前 t 的可见样本决定：12:30 只剩 B，13:00 两者都可见时按到达顺序选 A。
        let bOnly = observations.filter { !($0.id == "dynamic-dedupe-visibility" && $0.value == 120) }
        let aOnly = observations.filter { !($0.id == "dynamic-dedupe-visibility" && $0.value == 80) }
        XCTAssertEqual(
            snapshots[4],
            PhoneDynamicBaseline.evaluateAll(at: noon.addingTimeInterval(1800), observations: bOnly, calendar: utc, confirmedExclusions: exclusions),
            "12:30 时 A 尚未结束，应按当前可见性选 B"
        )
        XCTAssertEqual(
            snapshots[5],
            PhoneDynamicBaseline.evaluateAll(at: noon.addingTimeInterval(3600), observations: aOnly, calendar: utc, confirmedExclusions: exclusions),
            "13:00 两者都可见时按全序选较早到达的 A"
        )
        // 较晚到达的重复值 500 被去掉，不改变任何结果。
        let duplicateRemoved = observations.filter { !($0.id == duplicatedExistingID && $0.value == 500) }
        XCTAssertEqual(
            snapshots[0],
            PhoneDynamicBaseline.evaluateAll(at: noon, observations: duplicateRemoved, calendar: utc, confirmedExclusions: exclusions)
        )
    }

    func testPreparedEmptyInputAndRepeatedUseAreStable() {
        let at = date(2026, 12, 16, 12)
        let calendar = utc
        let prepared = PhoneDynamicBaseline.prepare(observations: [], calendar: calendar)
        let expected = PhoneDynamicBaseline.evaluateAll(at: at, observations: [], calendar: calendar)
        let first = prepared.evaluateAll(at: at)
        let second = prepared.evaluateAll(at: at)
        XCTAssertEqual(first, expected)
        XCTAssertEqual(second, first)
        XCTAssertEqual(first.map(\.metric), [.heartRate, .heartRate, .heartRate, .hrvSDNN, .hrvSDNN, .hrvSDNN])
        XCTAssertEqual(first.map(\.lookback), [.recent, .primary, .longTerm, .recent, .primary, .longTerm])
        XCTAssertTrue(first.allSatisfy { !$0.isAvailable && $0.median == nil && $0.bandMinutes == nil })
        // 支持的两指标有候选窗，即使没有数据也报历史边界；无候选的指标才连边界都为 nil。
        XCTAssertTrue(first.allSatisfy { $0.windowStart != nil && $0.windowEnd != nil })
        for metric in [BaselineMetric.heartRate, .hrvSDNN] {
            for lookback in PhoneDynamicBaseline.lookbacks {
                XCTAssertEqual(
                    prepared.evaluate(metric: metric, lookback: lookback, at: at),
                    PhoneDynamicBaseline.evaluate(metric: metric, lookback: lookback, at: at, observations: [], calendar: calendar)
                )
            }
        }
    }
}
