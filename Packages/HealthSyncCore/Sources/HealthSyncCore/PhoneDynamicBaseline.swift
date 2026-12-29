import Foundation

/// 011q-8：随横轴时刻 t 变化的六条分时动态基线（纯函数，不产生任何副作用）。
///
/// 与 011r-1 `DeviationScoreEngine` 的窗口统计和全部入选门槛保持一致，唯一区别是锚点：
/// - 锚点钟点取横轴时刻 `at` 在给定本地日历中的 `minuteOfDay`，不依赖某条当前读数；
/// - 不要求 `at` 存在新鲜读数，也不为任何读数计算 Z、分数或方向；
/// - 历史窗口固定为 `[dayStart - lookback.rawValue 天, dayStart)`，`dayStart` 是 `at` 所在本地自然日零点，
///   严格排除当天及未来；只有 `arrivalAt/sampleEndedAt/sampledAt <= at` 且通过既有清洗规则的样本可见。
///
/// 本枚举只读入参、只返回结果，不读写通知、事件、存储或评估状态。
public enum PhoneDynamicBaseline {
    /// 本实现的规则版本，便于 UI / 报告标注。
    public static let ruleVersion = "011q8-timed-baseline-v1"

    /// 固定指标顺序：心率、SDNN。RMSSD 不使用 SDNN 的基线。
    public static let metrics: [BaselineMetric] = [.heartRate, .hrvSDNN]
    /// 固定窗口顺序：recent（7 天）、primary（30 天）、longTerm（90 天）。
    public static let lookbacks: [BaselineLookback] = [.recent, .primary, .longTerm]

    /// 计算任意时刻 t、指定指标与回顾范围的分时动态基线。
    ///
    /// - Parameters:
    ///   - metric: 仅 `heartRate` / `hrvSDNN` 有三周期候选；其他指标（含 RMSSD）返回不可用、不借用 SDNN。
    ///   - lookback: 7 / 30 / 90 天历史窗口。窗口内按本地钟点取每个 5 分钟格的中位数，再对格中位数取中位数。
    ///   - at: 横轴时刻 t；只使用严格早于 t 所在本地自然日零点的历史，且不要求 t 有当前读数。
    ///   - observations: 原始观察；内部复用 `DeviationScoreEngine.sanitized` 做 asOf 过滤、质量/单位清洗、排序去重。
    ///   - calendar: 本地日历，决定自然日边界与钟点。
    ///   - confirmedExclusions: 已确认排除区间；仅已确认且已开始的生效，运动/生病三周期均排除，睡眠只排除 recent。
    ///   - policy: 与 011r-1 共用的政策（格宽、覆盖率、相对离散度门槛等）。
    /// - Returns: 动态基线点；无达标候选时 `median == nil`、`failures` 非空。
    public static func evaluate(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        at: Date,
        observations: [BaselineObservation],
        calendar: Calendar,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        policy: DeviationScorePolicy = .current
    ) -> PhoneDynamicBaselinePoint {
        let accepted = DeviationScoreEngine.sanitized(observations, asOf: at)
        let exclusions = activeExclusions(confirmedExclusions, at: at)
        let dayStart = calendar.startOfDay(for: at)
        let pool = filteredPool(
            metric: metric,
            lookback: lookback,
            accepted: accepted,
            activeExclusions: exclusions
        )
        // 只把窗口内样本转成 TimedObservation；statistics 本来也只取 [windowStart, dayStart)。
        let start = windowStart(lookback: lookback, dayStart: dayStart, calendar: calendar)
        let timedPool = pool.lazy.filter { $0.sampledAt >= start && $0.sampledAt < dayStart }.map {
            timed($0, calendar: calendar, cellMinutes: max(1, policy.cellMinutes))
        }
        return evaluate(
            metric: metric,
            lookback: lookback,
            at: at,
            dayStart: dayStart,
            pool: Array(timedPool)[...],
            calendar: calendar,
            policy: policy
        )
    }

    /// 一次取齐六条线：`metrics × lookbacks` 的固定顺序
    /// 心率 recent/primary/longTerm，随后 SDNN recent/primary/longTerm。
    ///
    /// 所有线共享同一次清洗、同一组生效排除与同一个 `dayStart`，保证同一 t 跨显示范围一致。
    public static func evaluateAll(
        at: Date,
        observations: [BaselineObservation],
        calendar: Calendar,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        policy: DeviationScorePolicy = .current
    ) -> [PhoneDynamicBaselinePoint] {
        let accepted = DeviationScoreEngine.sanitized(observations, asOf: at)
        let exclusions = activeExclusions(confirmedExclusions, at: at)
        let dayStart = calendar.startOfDay(for: at)
        let cellMinutes = max(1, policy.cellMinutes)
        // 每条观察的本地钟点 / 自然日只算一次，六条线共用；只保留支持指标的观察。
        let timedAccepted = accepted.compactMap { observation -> TimedObservation? in
            guard metrics.contains(observation.metric) else { return nil }
            return timed(observation, calendar: calendar, cellMinutes: cellMinutes)
        }
        var timedByMetric: [BaselineMetric: [TimedObservation]] = [:]
        for timed in timedAccepted { timedByMetric[timed.observation.metric, default: []].append(timed) }
        return evaluateAll(
            at: at,
            dayStart: dayStart,
            timedByMetric: timedByMetric,
            activeExclusions: exclusions,
            calendar: calendar,
            policy: policy
        )
    }

    /// 六条线的共用实现：入参已清洗、按指标分组（组内保持 sanitized 顺序）、已预处理本地时间。
    fileprivate static func evaluateAll(
        at: Date,
        dayStart: Date,
        timedByMetric: [BaselineMetric: [TimedObservation]],
        activeExclusions: [BaselineExcludedInterval],
        calendar: Calendar,
        policy: DeviationScorePolicy
    ) -> [PhoneDynamicBaselinePoint] {
        var points: [PhoneDynamicBaselinePoint] = []
        points.reserveCapacity(metrics.count * lookbacks.count)
        for metric in metrics {
            let metricPool = timedByMetric[metric] ?? []
            for lookback in lookbacks {
                // metricPool 已按 sampledAt 升序（全序首键）。先二分截出 [windowStart, dayStart) 的切片，
                // 再只对窗口内样本应用排除；与先按全池排除再在 statistics 中滤窗口得到同一集合。
                let start = windowStart(lookback: lookback, dayStart: dayStart, calendar: calendar)
                let windowSlice = windowSlice(metricPool, windowStart: start, windowEnd: dayStart)
                let pool: ArraySlice<TimedObservation>
                if activeExclusions.isEmpty {
                    pool = windowSlice
                } else {
                    pool = filteredPool(
                        metric: metric,
                        lookback: lookback,
                        accepted: windowSlice,
                        activeExclusions: activeExclusions
                    )[...]
                }
                points.append(
                    evaluate(
                        metric: metric,
                        lookback: lookback,
                        at: at,
                        dayStart: dayStart,
                        pool: pool,
                        calendar: calendar,
                        policy: policy
                    )
                )
            }
        }
        return points
    }

    // MARK: - 内部实现

    /// 与 `assess` 相同的生效条件：已确认（confirmedAt <= t）、区间有效且已开始（start <= end、start <= t）。
    fileprivate static func activeExclusions(
        _ exclusions: [BaselineExcludedInterval],
        at: Date
    ) -> [BaselineExcludedInterval] {
        exclusions.filter { $0.confirmedAt <= at && $0.start <= $0.end && $0.start <= at }
    }

    /// 与 `assess` 相同的排除池规则：生病/运动对三周期均生效；睡眠只对 recent 生效。
    private static func filteredPool(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        accepted: [BaselineObservation],
        activeExclusions: [BaselineExcludedInterval]
    ) -> [BaselineObservation] {
        accepted.filter { observation in
            guard observation.metric == metric else { return false }
            for exclusion in activeExclusions where exclusion.contains(observation.sampledAt) {
                switch exclusion.kind {
                case .confirmedIllness, .confirmedExercise:
                    return false
                case .confirmedSleep:
                    if lookback == .recent { return false }
                }
            }
            return true
        }
    }

    /// 与上面完全相同的排除池规则，作用于已算好本地钟点/自然日的观察。
    fileprivate static func filteredPool<S: Sequence>(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        accepted: S,
        activeExclusions: [BaselineExcludedInterval]
    ) -> [TimedObservation] where S.Element == TimedObservation {
        accepted.filter { timed in
            let observation = timed.observation
            guard observation.metric == metric else { return false }
            for exclusion in activeExclusions where exclusion.contains(observation.sampledAt) {
                switch exclusion.kind {
                case .confirmedIllness, .confirmedExercise:
                    return false
                case .confirmedSleep:
                    if lookback == .recent { return false }
                }
            }
            return true
        }
    }

    /// 观察 + 与 `calendar` / policy 格宽相关的本地时间缓存。本地自然日与钟点只依赖 sampledAt 和日历。
    fileprivate struct TimedObservation {
        let observation: BaselineObservation
        let minuteOfDay: Int
        let day: Date
        let cellCountKey: Int
    }

    fileprivate static func timed(_ observation: BaselineObservation, calendar: Calendar, cellMinutes: Int) -> TimedObservation {
        let minute = DeviationScoreEngine.minuteOfDay(observation.sampledAt, calendar: calendar)
        let day = calendar.startOfDay(for: observation.sampledAt)
        let cell = minute / cellMinutes
        // 与原 statistics 相同的复合键：日序号 × 1_000_000 + 格序号（溢出回绕行为一致）。
        let composite = (Int(day.timeIntervalSinceReferenceDate / 86_400) &* 1_000_000) &+ cell
        return TimedObservation(observation: observation, minuteOfDay: minute, day: day, cellCountKey: composite)
    }

    /// 与 011r-1 一致的窗口起点：`dayStart - lookback.rawValue 天`（日历计算失败时退回固定秒数）。
    fileprivate static func windowStart(lookback: BaselineLookback, dayStart: Date, calendar: Calendar) -> Date {
        let lookbackDays = lookback.rawValue
        return calendar.date(byAdding: .day, value: -lookbackDays, to: dayStart)
            ?? dayStart.addingTimeInterval(TimeInterval(-lookbackDays) * 86_400)
    }

    /// 钟点带判定：与 anchorMinute 的环绕距离小于 band 或在末尾 band 分钟内（左闭右开，跨午夜 1440 分钟环绕）。
    fileprivate static func minuteInBand(_ minute: Int, anchorMinute: Int, band: Int) -> Bool {
        let distance = ((minute - anchorMinute) % 1440 + 1440) % 1440
        return distance < band || distance >= 1440 - band
    }

    /// 二分找首个 `sampledAt >= date` 的位置；入参数组须按 sampledAt 非降序（sanitized 顺序的子序列满足）。
    fileprivate static func lowerBound(_ pool: [TimedObservation], sampledAt date: Date) -> Int {
        var low = 0
        var high = pool.count
        while low < high {
            let mid = low + (high - low) / 2
            if pool[mid].observation.sampledAt < date { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// 返回 `sampledAt ∈ [windowStart, windowEnd)` 的连续切片（不复制元素）。
    fileprivate static func windowSlice(_ pool: [TimedObservation], windowStart: Date, windowEnd: Date) -> ArraySlice<TimedObservation> {
        let lower = lowerBound(pool, sampledAt: windowStart)
        let upper = lowerBound(pool, sampledAt: windowEnd)
        return pool[lower..<upper]
    }

    fileprivate static func evaluate(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        at: Date,
        dayStart: Date,
        pool: ArraySlice<TimedObservation>,
        calendar: Calendar,
        policy: DeviationScorePolicy
    ) -> PhoneDynamicBaselinePoint {
        let candidates = DeviationScoreWindowTable.candidates(metric: metric, lookback: lookback)
        guard !candidates.isEmpty else {
            // 仅 heartRate / hrvSDNN 有候选；其他指标（含 RMSSD）明确不可用，不套用 SDNN 也不回退。
            return PhoneDynamicBaselinePoint(
                metric: metric,
                lookback: lookback,
                at: at,
                median: nil,
                mad: nil,
                relativeDispersion: nil,
                windowStart: nil,
                windowEnd: nil,
                bandMinutes: nil,
                effectiveDayCount: 0,
                coverageDaySpan: 0,
                coverage: 0,
                cellCount: 0,
                failures: []
            )
        }

        let windowEnd = dayStart
        let windowStart = windowStart(lookback: lookback, dayStart: dayStart, calendar: calendar)
        let anchorMinute = DeviationScoreEngine.minuteOfDay(at, calendar: calendar)
        let cellMinutes = max(1, policy.cellMinutes)
        return evaluateUsingAttempts(
            metric: metric,
            lookback: lookback,
            at: at,
            windowStart: windowStart,
            windowEnd: windowEnd,
            candidates: candidates
        ) { index, candidate in
            statistics(
                candidateIndex: index,
                candidate: candidate,
                anchorMinute: anchorMinute,
                pool: pool,
                windowStart: windowStart,
                windowEnd: windowEnd,
                calendar: calendar,
                cellMinutes: cellMinutes,
                policy: policy
            )
        }
    }

    /// 无候选指标的不可用结果：与旧实现逐字段一致（窗口边界与钟点带均为 nil）。
    fileprivate static func unavailablePoint(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        at: Date
    ) -> PhoneDynamicBaselinePoint {
        PhoneDynamicBaselinePoint(
            metric: metric,
            lookback: lookback,
            at: at,
            median: nil,
            mad: nil,
            relativeDispersion: nil,
            windowStart: nil,
            windowEnd: nil,
            bandMinutes: nil,
            effectiveDayCount: 0,
            coverageDaySpan: 0,
            coverage: 0,
            cellCount: 0,
            failures: []
        )
    }

    /// 选窗循环：按候选顺序尝试，首个全部门槛达标（failures 为空且中位数存在）的候选即选中；
    /// 后续更宽候选不再计算，也不借用其他周期。全部失败时 median 为 nil，统计取最宽（最后）候选的
    /// 尝试范围，failures 按候选顺序去重合并。静态逐条路径与 Prepared 预索引路径共用本函数。
    fileprivate static func evaluateUsingAttempts(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        at: Date,
        windowStart: Date,
        windowEnd: Date,
        candidates: [DeviationScoreWindowCandidate],
        attemptFor: (Int, DeviationScoreWindowCandidate) -> Attempt
    ) -> PhoneDynamicBaselinePoint {
        var attempts: [Attempt] = []
        attempts.reserveCapacity(candidates.count)
        for (index, candidate) in candidates.enumerated() {
            let attempt = attemptFor(index, candidate)
            // 首个全部门槛达标（failures 为空且中位数存在）的候选即选中；后续更宽候选不再计算，
            // 也不借用其他周期。达标结果的字段只来自这一个候选。
            if attempt.failures.isEmpty && attempt.median != nil {
                return PhoneDynamicBaselinePoint(
                    metric: metric,
                    lookback: lookback,
                    at: at,
                    median: attempt.median,
                    mad: attempt.mad,
                    relativeDispersion: attempt.relativeDispersion,
                    windowStart: windowStart,
                    windowEnd: windowEnd,
                    bandMinutes: attempt.bandMinutes,
                    effectiveDayCount: attempt.effectiveDayCount,
                    coverageDaySpan: attempt.coverageDaySpan,
                    coverage: attempt.coverage,
                    cellCount: attempt.cellCount,
                    failures: []
                )
            }
            attempts.append(attempt)
        }

        // 无达标候选：median 为 nil；统计取最宽（最后）候选的尝试范围，failures 按候选顺序去重合并，
        // 让 UI 能说明是格数不足、有效日不足、覆盖不足、零 MAD 还是离散度过大。
        let widest = attempts[attempts.count - 1]
        var failures: [DeviationScoreFailure] = []
        var seen = Set<DeviationScoreFailure>()
        for attempt in attempts {
            for failure in attempt.failures where seen.insert(failure).inserted {
                failures.append(failure)
            }
        }
        return PhoneDynamicBaselinePoint(
            metric: metric,
            lookback: lookback,
            at: at,
            median: nil,
            mad: nil,
            relativeDispersion: nil,
            windowStart: windowStart,
            windowEnd: windowEnd,
            bandMinutes: nil,
            effectiveDayCount: widest.effectiveDayCount,
            coverageDaySpan: widest.coverageDaySpan,
            coverage: widest.coverage,
            cellCount: widest.cellCount,
            failures: failures
        )
    }

    /// 单个候选窗口的统计与门槛结果，与 `DeviationScoreEngine.evaluateWindow` 的选窗前半段逐项一致；
    /// 刻意不计算依赖 anchor value 的 Z / 分数 / 方向，也不把 anchor 的 nonFinite 计入基线门槛。
    fileprivate struct Attempt {
        let candidateIndex: Int
        let bandMinutes: Int
        let effectiveDayCount: Int
        let coverageDaySpan: Int
        let coverage: Double
        let cellCount: Int
        let median: Double?
        let mad: Double?
        let relativeDispersion: Double?
        let failures: [DeviationScoreFailure]
    }

    private static func statistics(
        candidateIndex: Int,
        candidate: DeviationScoreWindowCandidate,
        anchorMinute: Int,
        pool: ArraySlice<TimedObservation>,
        windowStart: Date,
        windowEnd: Date,
        calendar: Calendar,
        cellMinutes: Int,
        policy: DeviationScorePolicy
    ) -> Attempt {
        let band = max(1, candidate.bandMinutes)
        var cellValues: [Int: [Double]] = [:]
        var validDays = Set<Date>()

        for observation in pool {
            guard observation.observation.sampledAt >= windowStart, observation.observation.sampledAt < windowEnd else { continue }
            let minute = observation.minuteOfDay
            // 钟点前后各 band 分钟，左闭右开，跨午夜按 1440 分钟环绕（与 evaluateWindow 完全一致）。
            let distance = ((minute - anchorMinute) % 1440 + 1440) % 1440
            let inBand = distance < band || distance >= 1440 - band
            guard inBand else { continue }
            cellValues[observation.cellCountKey, default: []].append(observation.observation.value)
            validDays.insert(observation.day)
        }

        var cellMedians: [Double] = []
        for key in cellValues.keys.sorted() {
            if let value = DeviationScoreEngine.median(cellValues[key] ?? []) { cellMedians.append(value) }
        }
        return makeAttempt(
            candidateIndex: candidateIndex,
            candidate: candidate,
            cellMedians: cellMedians,
            cellCount: cellValues.count,
            validDays: validDays,
            windowEnd: windowEnd,
            calendar: calendar,
            policy: policy
        )
    }

    /// 由已聚合的格中位数（每格一个中位数）、格数与有效日计算候选尝试结果。
    /// 静态逐条路径与 Prepared 预索引路径共用同一套覆盖/中位数/MAD/离散度/失败原因口径，避免两套实现漂移。
    fileprivate static func makeAttempt(
        candidateIndex: Int,
        candidate: DeviationScoreWindowCandidate,
        cellMedians: [Double],
        cellCount: Int,
        validDays: Set<Date>,
        windowEnd: Date,
        calendar: Calendar,
        policy: DeviationScorePolicy
    ) -> Attempt {
        let band = max(1, candidate.bandMinutes)
        let effectiveDayCount = validDays.count
        let earliest = validDays.min()
        let coverageSpan: Int
        if let earliest {
            coverageSpan = max(1, calendar.dateComponents([.day], from: earliest, to: windowEnd).day ?? 1)
        } else {
            coverageSpan = 0
        }
        let coverage = coverageSpan > 0 ? Double(effectiveDayCount) / Double(coverageSpan) : 0
        let medianValue = DeviationScoreEngine.median(cellMedians)
        let madValue: Double? = medianValue.map { m in
            DeviationScoreEngine.median(cellMedians.map { abs($0 - m) }) ?? 0
        }
        let dispersion: Double? = {
            guard let medianValue, let madValue, medianValue.isFinite, madValue.isFinite else { return nil }
            let absolute = abs(medianValue)
            guard absolute > 0 else { return nil }
            return 1.4826 * madValue / absolute
        }()

        var failures: [DeviationScoreFailure] = []
        if cellCount == 0 { failures.append(.noValidCells) }
        if effectiveDayCount < candidate.minimumEffectiveDays { failures.append(.insufficientEffectiveDays) }
        if cellCount < candidate.minimumCellCount { failures.append(.insufficientCellCount) }
        if coverage < policy.minimumCoverage { failures.append(.insufficientCoverage) }
        if let medianValue {
            if !medianValue.isFinite || !(madValue?.isFinite ?? true) { failures.append(.nonFinite) }
            if medianValue == 0 { failures.append(.zeroMedian) }
        }
        if let madValue, madValue == 0 { failures.append(.zeroMAD) }
        if let dispersion, dispersion > policy.maximumRelativeDispersion { failures.append(.excessiveDispersion) }

        return Attempt(
            candidateIndex: candidateIndex,
            bandMinutes: band,
            effectiveDayCount: effectiveDayCount,
            coverageDaySpan: coverageSpan,
            coverage: coverage,
            cellCount: cellCount,
            median: medianValue,
            mad: madValue,
            relativeDispersion: dispersion,
            failures: failures
        )
    }
}

/// 某一时刻、指标、回顾范围的分时动态基线结果。纯值类型，可直接用于 UI 绘制或测试断言。
public struct PhoneDynamicBaselinePoint: Equatable, Sendable {
    /// 指标；仅 `heartRate` / `hrvSDNN` 支持，其他指标见 `isAvailable == false`。
    public let metric: BaselineMetric
    /// 回顾范围（recent / primary / longTerm）。
    public let lookback: BaselineLookback
    /// 请求的动态基线时刻 t（原样回传）。
    public let at: Date
    /// 选中候选的钟点带中位数（先每 5 分钟格取中位数，再对格中位数取中位数）；不可用时为 nil。
    public let median: Double?
    /// 选中候选格中位数的 MAD（与 011r-1 相同口径）；仅作诊断，不参与评分。
    public let mad: Double?
    /// 选中候选的相对离散度 `1.4826 × MAD / |中位数|`；仅作诊断，不参与评分。
    public let relativeDispersion: Double?
    /// 实际历史窗口起点：`dayStart - lookback.rawValue 天`（当地日历）；不支持指标为 nil。
    public let windowStart: Date?
    /// 实际历史窗口终点：t 所在本地自然日零点（严格早于当天，不含当天）。
    public let windowEnd: Date?
    /// 实际选中的候选半宽（分钟）；不可用时为 nil。
    public let bandMinutes: Int?
    /// 选中候选（不可用时为最宽尝试候选）的有效天数。
    public let effectiveDayCount: Int
    /// 覆盖跨度：最早有效日到 `dayStart` 的自然日数；无有效日为 0。
    public let coverageDaySpan: Int
    /// 覆盖率 `effectiveDayCount / coverageDaySpan`；无有效日为 0。
    public let coverage: Double
    /// 窗口内有效格数（不足 5 分钟也算 1 格内的读数），不是读数条数。
    public let cellCount: Int
    /// 全部候选均未达标时的门槛失败原因（按候选顺序去重合并）；达标时为空。
    public let failures: [DeviationScoreFailure]

    public init(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        at: Date,
        median: Double?,
        mad: Double? = nil,
        relativeDispersion: Double? = nil,
        windowStart: Date?,
        windowEnd: Date?,
        bandMinutes: Int?,
        effectiveDayCount: Int,
        coverageDaySpan: Int,
        coverage: Double,
        cellCount: Int,
        failures: [DeviationScoreFailure]
    ) {
        self.metric = metric
        self.lookback = lookback
        self.at = at
        self.median = median
        self.mad = mad
        self.relativeDispersion = relativeDispersion
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.bandMinutes = bandMinutes
        self.effectiveDayCount = effectiveDayCount
        self.coverageDaySpan = coverageDaySpan
        self.coverage = coverage
        self.cellCount = cellCount
        self.failures = failures
    }

    /// 中位数存在且没有任何失败门槛才算可用；UI 此时才应画实线，否则断线并可解释原因。
    public var isAvailable: Bool {
        median != nil && failures.isEmpty
    }

    /// 回顾天数（recent=7、primary=30、longTerm=90）的便捷访问。
    public var lookbackDays: Int { lookback.rawValue }
}

/// 可复用的分时动态基线准备结果（纯值，无副作用）。
///
/// 相同 `observations / calendar / policy` 只需构建一次：`init` 完成静态清洗（质量、有限值、时间顺序、单位、仅支持指标）
/// 与一次规范化排序，并缓存每条观察的本地钟点、自然日与格键；之后对任意时刻 `at` 调用 `evaluateAll(at:)` 只做
/// 可见性过滤（`sampledAt / sampleEndedAt / arrivalAt <= at`，保序）与原口径去重，再复用与静态 `evaluateAll` 完全相同的
/// 选窗统计。可见性与生效排除仍随 `at` 变化，所以不会全局预去重或预应用排除。
///
/// 结果与 `PhoneDynamicBaseline.evaluateAll(at:observations:calendar:confirmedExclusions:policy:)` 在相同输入、相同 `at` 下逐字段相等；
/// 旧静态 API 保持不变。若观察集合本身在 `at` 之间变化（如新增读数），应重新 `init` 或继续用静态 API。
public struct PhoneDynamicBaselinePrepared: Sendable {
    public let calendar: Calendar
    public let policy: DeviationScorePolicy
    private let entries: [PreparedEntry]
    /// 仅静态身份重复的条目需要每次 `at` 参与去重判断；唯一身份可直接跳过集合哈希。
    private let duplicateIdentities: Set<String>
    /// 每次 `at` 只扫描钟点带覆盖的 5 分钟格（细胞），而不是整窗观测。
    /// 极端输入（格键跨日碰撞、同一格键重复出现如本地日期回拨、槽内采样时间非单调）会自动回退旧的逐条扫描路径，结果不变。
    let usesCellIndex: Bool
    private let cellSlotCount: Int
    private let cellSlots: [BaselineMetric: [[PreparedCell]]]

    private struct PreparedEntry: Sendable {
        let timed: PhoneDynamicBaseline.TimedObservation
        let dedupeIdentity: String
        /// max(sampledAt, sampleEndedAt, arrivalAt)：三者都不晚于 at 等价于该值不晚于 at。
        let visibleAt: Date
    }

    private struct PreparedCell: Sendable {
        let day: Date
        let cellIndex: Int
        /// 规范全序（sampledAt → arrivalAt → id → 原始下标）下同一格条目在 `entries` 中的下标，升序。
        let entryRanks: [Int]
        let minSampledAt: Date
        let maxSampledAt: Date
        let hasDuplicates: Bool
    }

    private struct CellOwnerKey: Hashable {
        let metric: BaselineMetric
        let cellKey: Int
    }

    private struct CellOwner {
        let day: Date
        let cellIndex: Int
    }

    /// 当前 `at` 生效的排除区间合并结果；只用于判断 `contains(sampledAt)`，与逐条 `exclusion.contains` 等价。
    private struct ExclusionSet: Sendable {
        struct Interval: Sendable {
            let start: Date
            let end: Date
        }

        let intervals: [Interval]

        init(_ active: [BaselineExcludedInterval], includeSleep: Bool) {
            var ranges: [(start: Date, end: Date)] = []
            ranges.reserveCapacity(active.count)
            for exclusion in active {
                if exclusion.kind == .confirmedSleep && !includeSleep { continue }
                ranges.append((exclusion.start, exclusion.end))
            }
            ranges.sort { left, right in
                if left.start != right.start { return left.start < right.start }
                return left.end < right.end
            }
            var merged: [Interval] = []
            merged.reserveCapacity(ranges.count)
            for range in ranges {
                if let last = merged.last, range.start <= last.end {
                    if range.end > last.end {
                        merged[merged.count - 1] = Interval(start: last.start, end: range.end)
                    }
                } else {
                    merged.append(Interval(start: range.start, end: range.end))
                }
            }
            self.intervals = merged
        }

        var isEmpty: Bool { intervals.isEmpty }

        func contains(_ date: Date) -> Bool {
            var low = 0
            var high = intervals.count
            // 第一个 start > date 的位置；它前一个区间拥有最大的 start <= date。
            while low < high {
                let mid = low + (high - low) / 2
                if intervals[mid].start <= date { low = mid + 1 } else { high = mid }
            }
            guard low > 0 else { return false }
            return date <= intervals[low - 1].end
        }
    }

    /// - Parameters:
    ///   - observations: 原始观察集合；内部只保留会可能参与分时基线的样本（心率 / SDNN、静态有效、单位可规范化）。
    ///   - calendar: 决定本地自然日与钟点的日历（与静态 API 相同）。
    ///   - policy: 与 011r-1 共用的政策；`cellMinutes` 决定预计算的格键。
    public init(
        observations: [BaselineObservation],
        calendar: Calendar,
        policy: DeviationScorePolicy = .current
    ) {
        self.calendar = calendar
        self.policy = policy
        let cellMinutes = max(1, policy.cellMinutes)
        var indexed: [(offset: Int, timed: PhoneDynamicBaseline.TimedObservation, identity: String)] = []
        indexed.reserveCapacity(observations.count)
        for (offset, observation) in observations.enumerated() {
            // 与 DeviationScoreEngine.sanitized 相同的静态清洗；时点可见性留给每次 evaluateAll(at:)。
            guard observation.quality != .rejected,
                  observation.value.isFinite,
                  observation.sampleEndedAt >= observation.sampledAt,
                  observation.metric.normalizedUnit(observation.unit) != nil,
                  PhoneDynamicBaseline.metrics.contains(observation.metric)
            else { continue }
            let timed = PhoneDynamicBaseline.timed(observation, calendar: calendar, cellMinutes: cellMinutes)
            // 与 sanitized 相同的去重身份（同一 id + 指标 + sampledAt 只保留排序后首个可见样本）。
            let identity = "\(observation.id)|\(observation.metric.rawValue)|\(observation.sampledAt.timeIntervalSince1970)"
            indexed.append((offset: offset, timed: timed, identity: identity))
        }
        // 与 DeviationScoreEngine.sanitized 相同的全序：sampledAt → arrivalAt → id → 原始下标。
        indexed.sort { left, right in
            let l = left.timed.observation, r = right.timed.observation
            if l.sampledAt != r.sampledAt { return l.sampledAt < r.sampledAt }
            if l.arrivalAt != r.arrivalAt { return l.arrivalAt < r.arrivalAt }
            if l.id != r.id { return l.id < r.id }
            return left.offset < right.offset
        }
        var identityCounts: [String: Int] = [:]
        for item in indexed { identityCounts[item.identity, default: 0] += 1 }
        var duplicateIdentities = Set<String>()
        for (identity, count) in identityCounts where count > 1 {
            duplicateIdentities.insert(identity)
        }
        var entries: [PreparedEntry] = []
        entries.reserveCapacity(indexed.count)
        for item in indexed {
            let observation = item.timed.observation
            entries.append(PreparedEntry(
                timed: item.timed,
                dedupeIdentity: item.identity,
                visibleAt: max(observation.sampledAt, max(observation.sampleEndedAt, observation.arrivalAt))
            ))
        }
        self.entries = entries
        self.duplicateIdentities = duplicateIdentities

        // 预索引：按 (指标, 本地自然日, minuteOfDay / cellMinutes) 分组，组内保持规范全序。
        // 避免 `1440 + cellMinutes - 1` 在极端 cellMinutes 下整数溢出；结果等于 ceil(1440 / cellMinutes)。
        let slotCount = cellMinutes >= 1440 ? 1 : (1439 / cellMinutes) + 1
        self.cellSlotCount = slotCount
        var valid = true
        var built: [BaselineMetric: [[PreparedCell]]] = [:]
        for metric in PhoneDynamicBaseline.metrics {
            built[metric] = Array(repeating: [], count: slotCount)
        }
        // 全序按 sampledAt 升序，因此同一指标内本地自然日连续；先按指标收集 rank，再按日切槽。
        // 这样预索引只做线性扫描，避免对 33 万条样本逐条做字典哈希。
        var heartRateRanks: [Int] = []
        var sdnnRanks: [Int] = []
        heartRateRanks.reserveCapacity(entries.count)
        sdnnRanks.reserveCapacity(entries.count)
        for rank in entries.indices {
            let metric = entries[rank].timed.observation.metric
            if metric == .heartRate { heartRateRanks.append(rank) }
            else if metric == .hrvSDNN { sdnnRanks.append(rank) }
        }
        var owners: [CellOwnerKey: CellOwner] = [:]
        for (metric, ranks) in [(BaselineMetric.heartRate, heartRateRanks), (.hrvSDNN, sdnnRanks)] {
            var dayBegin = 0
            while dayBegin < ranks.count {
                let day = entries[ranks[dayBegin]].timed.day
                var dayEnd = dayBegin + 1
                while dayEnd < ranks.count, entries[ranks[dayEnd]].timed.day == day { dayEnd += 1 }
                var daySlots = Array(repeating: [Int](), count: slotCount)
                for index in dayBegin..<dayEnd {
                    let rank = ranks[index]
                    let entry = entries[rank]
                    let cellIndex = entry.timed.minuteOfDay / cellMinutes
                    daySlots[cellIndex].append(rank)
                }
                if valid {
                    for cellIndex in 0..<slotCount {
                        let cellRanks = daySlots[cellIndex]
                        guard let first = cellRanks.first, let last = cellRanks.last else { continue }
                        // 旧实现按 cellCountKey 聚合；若跨日碰撞（极早日期）或同日碰撞，逐格索引不等价，回退。
                        // 同格内条目的 cellCountKey 由 (day, 格号) 唯一决定，只需逐格校验（而非逐条）。
                        let ownerKey = CellOwnerKey(metric: metric, cellKey: entries[first].timed.cellCountKey)
                        if owners[ownerKey] != nil {
                            // 同一格键只能出现一次。除跨日碰撞外，America/Goose_Bay 2010-11-07 这类
                            // 回拨桥接会让本地日期倒退后再出现同一天同一格；旧实现按 cellCountKey 合并
                            // 这两批样本，预索引若拆成两个 PreparedCell 就会改变 CellCount，必须整体回退。
                            valid = false
                        } else {
                            owners[ownerKey] = CellOwner(day: day, cellIndex: cellIndex)
                        }
                        let cell = PreparedCell(
                            day: day,
                            cellIndex: cellIndex,
                            entryRanks: cellRanks,
                            minSampledAt: entries[first].timed.observation.sampledAt,
                            maxSampledAt: entries[last].timed.observation.sampledAt,
                            hasDuplicates: duplicateIdentities.isEmpty ? false : cellRanks.contains { duplicateIdentities.contains(entries[$0].dedupeIdentity) }
                        )
                        built[metric]![cellIndex].append(cell)
                    }
                }
                dayBegin = dayEnd
            }
        }
        if valid {
            for metric in PhoneDynamicBaseline.metrics {
                var slots = built[metric] ?? []
                for slot in 0..<slots.count {
                    var cells = slots[slot]
                    cells.sort { left, right in
                        if left.minSampledAt != right.minSampledAt { return left.minSampledAt < right.minSampledAt }
                        return left.maxSampledAt < right.maxSampledAt
                    }
                    if cells.count > 1 {
                        for index in 1..<cells.count where cells[index].maxSampledAt < cells[index - 1].maxSampledAt {
                            valid = false
                            break
                        }
                    }
                    slots[slot] = cells
                }
                built[metric] = slots
            }
        }
        if valid {
            self.cellSlots = built
        } else {
            self.cellSlots = [:]
        }
        self.usesCellIndex = valid
    }

    /// 某一时刻六条线；顺序、字段与静态 `PhoneDynamicBaseline.evaluateAll` 完全一致。
    ///
    /// - Parameters:
    ///   - at: 横轴时刻 t；仅使用三个时点都不晚于 t 的样本，历史窗口仍为 `[dayStart - N 天, dayStart)`。
    ///   - confirmedExclusions: 已确认排除；每次调用按 `t` 重新求生效区间（确认时间与开始时间均不晚于 t）。
    public func evaluateAll(
        at: Date,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) -> [PhoneDynamicBaselinePoint] {
        let active = PhoneDynamicBaseline.activeExclusions(confirmedExclusions, at: at)
        let dayStart = calendar.startOfDay(for: at)
        // 预索引路径与旧逐条路径都按当前 at 重新判定可见性、去重与生效排除；不跨 at 复用结果。
        if usesCellIndex {
            return evaluateAllIndexed(at: at, dayStart: dayStart, activeExclusions: active)
        }
        return PhoneDynamicBaseline.evaluateAll(
            at: at,
            dayStart: dayStart,
            timedByMetric: eligibleByMetric(at: at),
            activeExclusions: active,
            calendar: calendar,
            policy: policy
        )
    }

    /// 预索引路径：六条线的选窗、覆盖、中位数/MAD、失败原因由共用的 evaluateUsingAttempts / makeAttempt 决定，
    /// 这里只负责按当前 at 从受钟点带与窗口约束的格中算出「每格中位数」和有效日，和旧 statistics 的 cellValues 等价。
    private func evaluateAllIndexed(
        at: Date,
        dayStart: Date,
        activeExclusions: [BaselineExcludedInterval]
    ) -> [PhoneDynamicBaselinePoint] {
        let cellMinutes = max(1, policy.cellMinutes)
        let anchorMinute = DeviationScoreEngine.minuteOfDay(at, calendar: calendar)
        let allKinds = ExclusionSet(activeExclusions, includeSleep: true)
        let withoutSleep = ExclusionSet(activeExclusions, includeSleep: false)
        var points: [PhoneDynamicBaselinePoint] = []
        points.reserveCapacity(PhoneDynamicBaseline.metrics.count * PhoneDynamicBaseline.lookbacks.count)
        for metric in PhoneDynamicBaseline.metrics {
            let slots = cellSlots[metric] ?? []
            for lookback in PhoneDynamicBaseline.lookbacks {
                let candidates = DeviationScoreWindowTable.candidates(metric: metric, lookback: lookback)
                guard !candidates.isEmpty else {
                    points.append(PhoneDynamicBaseline.unavailablePoint(metric: metric, lookback: lookback, at: at))
                    continue
                }
                let windowEnd = dayStart
                let windowStart = PhoneDynamicBaseline.windowStart(lookback: lookback, dayStart: dayStart, calendar: calendar)
                let exclusionSet = lookback == .recent ? allKinds : withoutSleep
                let point = PhoneDynamicBaseline.evaluateUsingAttempts(
                    metric: metric,
                    lookback: lookback,
                    at: at,
                    windowStart: windowStart,
                    windowEnd: windowEnd,
                    candidates: candidates
                ) { index, candidate in
                    cellAttempt(
                        candidateIndex: index,
                        candidate: candidate,
                        anchorMinute: anchorMinute,
                        windowStart: windowStart,
                        windowEnd: windowEnd,
                        at: at,
                        entries: entries,
                        slots: slots,
                        slotCount: cellSlotCount,
                        cellMinutes: cellMinutes,
                        exclusion: exclusionSet
                    )
                }
                points.append(point)
            }
        }
        return points
    }

    /// 对一个候选钟点带：只访问与带相交且与 [windowStart, windowEnd) 有交集的格。
    /// 每格：按规范全序遍历格内条目 → 当前 at 可见性 → 重复身份首可见去重 → 窗口 → 生效排除 → 精确分钟带（边界格），
    /// 对该格留下的值取中位数（与原 cellValues[cellCountKey] 的中位数一致）。
    private func cellAttempt(
        candidateIndex: Int,
        candidate: DeviationScoreWindowCandidate,
        anchorMinute: Int,
        windowStart: Date,
        windowEnd: Date,
        at: Date,
        entries: [PreparedEntry],
        slots: [[PreparedCell]],
        slotCount: Int,
        cellMinutes: Int,
        exclusion: ExclusionSet
    ) -> PhoneDynamicBaseline.Attempt {
        let band = max(1, candidate.bandMinutes)
        var contributions: [(day: Date, median: Double?)] = []
        let scannedSlots = min(slotCount, slots.count)
        for slot in 0..<scannedSlots {
            let slotCells = slots[slot]
            if slotCells.isEmpty { continue }
            let slotStartMinute = slot * cellMinutes
            let slotEndMinute = min(1440, slotStartMinute + cellMinutes)
            // 该格覆盖的分钟范围是否与钟点带有交集 / 是否完全落在带内。
            // 注意带边界可能切进 5 分钟格（如精确秒时刻或自定义 cellMinutes），边界格须逐条按 minuteOfDay 判定，
            // 不能直接使用整格中位数。
            var anyInBand = false
            var fullInBand = true
            var minute = slotStartMinute
            while minute < slotEndMinute {
                if PhoneDynamicBaseline.minuteInBand(minute, anchorMinute: anchorMinute, band: band) {
                    anyInBand = true
                } else {
                    fullInBand = false
                }
                minute += 1
            }
            if !anyInBand { continue }
            // 槽内细胞按 minSampledAt 升序且 maxSampledAt 非降（init 已验证）：二分首个 maxSampledAt >= windowStart。
            var low = 0
            var high = slotCells.count
            while low < high {
                let mid = low + (high - low) / 2
                if slotCells[mid].maxSampledAt < windowStart { low = mid + 1 } else { high = mid }
            }
            var index = low
            while index < slotCells.count {
                let cell = slotCells[index]
                if cell.minSampledAt >= windowEnd { break }
                index += 1
                let fullWindow = cell.minSampledAt >= windowStart && cell.maxSampledAt < windowEnd
                var values: [Double] = []
                values.reserveCapacity(cell.entryRanks.count)
                var seenIdentities: Set<String>? = cell.hasDuplicates ? [] : nil
                for rank in cell.entryRanks {
                    let entry = entries[rank]
                    guard entry.visibleAt <= at else { continue }
                    if seenIdentities != nil, !seenIdentities!.insert(entry.dedupeIdentity).inserted { continue }
                    let observation = entry.timed.observation
                    if !fullWindow, observation.sampledAt < windowStart || observation.sampledAt >= windowEnd { continue }
                    if !exclusion.isEmpty, exclusion.contains(observation.sampledAt) { continue }
                    if !fullInBand, !PhoneDynamicBaseline.minuteInBand(entry.timed.minuteOfDay, anchorMinute: anchorMinute, band: band) { continue }
                    values.append(observation.value)
                }
                if values.isEmpty { continue }
                contributions.append((day: cell.day, median: DeviationScoreEngine.median(values)))
            }
        }
        let cellCount = contributions.count
        var validDays = Set<Date>()
        validDays.reserveCapacity(cellCount)
        var cellMedians: [Double] = []
        cellMedians.reserveCapacity(cellCount)
        for contribution in contributions {
            validDays.insert(contribution.day)
            if let median = contribution.median { cellMedians.append(median) }
        }
        return PhoneDynamicBaseline.makeAttempt(
            candidateIndex: candidateIndex,
            candidate: candidate,
            cellMedians: cellMedians,
            cellCount: cellCount,
            validDays: validDays,
            windowEnd: windowEnd,
            calendar: calendar,
            policy: policy
        )
    }

    /// 某一时刻单条线；结果与静态 `PhoneDynamicBaseline.evaluate(metric:lookback:at:observations:calendar:confirmedExclusions:policy:)` 完全一致。
    /// 保留旧的逐条扫描路径（单条线的既有测试/调用不依赖预索引）。
    public func evaluate(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        at: Date,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) -> PhoneDynamicBaselinePoint {
        let active = PhoneDynamicBaseline.activeExclusions(confirmedExclusions, at: at)
        let dayStart = calendar.startOfDay(for: at)
        let metricPool = eligibleByMetric(at: at)[metric] ?? []
        let start = PhoneDynamicBaseline.windowStart(lookback: lookback, dayStart: dayStart, calendar: calendar)
        let windowSlice = PhoneDynamicBaseline.windowSlice(metricPool, windowStart: start, windowEnd: dayStart)
        let pool: ArraySlice<PhoneDynamicBaseline.TimedObservation>
        if active.isEmpty {
            pool = windowSlice
        } else {
            pool = PhoneDynamicBaseline.filteredPool(
                metric: metric,
                lookback: lookback,
                accepted: windowSlice,
                activeExclusions: active
            )[...]
        }
        return PhoneDynamicBaseline.evaluate(
            metric: metric,
            lookback: lookback,
            at: at,
            dayStart: dayStart,
            pool: pool,
            calendar: calendar,
            policy: policy
        )
    }

    /// 按原 sanitized 顺序过滤可见性并去重，同时按指标分组（组内保持全序）：逐条以当前 `at` 判定三个时点，
    /// 不能全局预去重；只有静态身份重复的条目才需要查 `seen`。
    private func eligibleByMetric(at: Date) -> [BaselineMetric: [PhoneDynamicBaseline.TimedObservation]] {
        var seen = Set<String>()
        seen.reserveCapacity(duplicateIdentities.count)
        var grouped: [BaselineMetric: [PhoneDynamicBaseline.TimedObservation]] = [:]
        for entry in entries {
            let observation = entry.timed.observation
            guard observation.sampledAt <= at,
                  observation.sampleEndedAt <= at,
                  observation.arrivalAt <= at
            else { continue }
            if !duplicateIdentities.isEmpty, duplicateIdentities.contains(entry.dedupeIdentity) {
                if !seen.insert(entry.dedupeIdentity).inserted { continue }
            }
            grouped[observation.metric, default: []].append(entry.timed)
        }
        return grouped
    }
}

extension PhoneDynamicBaseline {
    /// 构建可复用的准备结果：静态清洗与排序只做一次，之后可对多个 `at` 反复求六条线。
    public static func prepare(
        observations: [BaselineObservation],
        calendar: Calendar,
        policy: DeviationScorePolicy = .current
    ) -> PhoneDynamicBaselinePrepared {
        PhoneDynamicBaselinePrepared(observations: observations, calendar: calendar, policy: policy)
    }
}
