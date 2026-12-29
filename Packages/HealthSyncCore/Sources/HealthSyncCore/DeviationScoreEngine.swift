import Foundation

/// 011r-1 六条动态基线 + 综合评分引擎。
///
/// 输入是当时可见的原始观测（sampledAt / sampleEndedAt / arrivalAt 都不晚于 asOf）。
/// 心率与 HRV（只取 SDNN）各自按 7/30/90 天三个周期分别选窗，每个周期按 60→90→120
/// 或 120→150→180 分钟分别重算，首个全部达标的窗口即为该周期结果，缺周期按剩余权重归一。
public enum DeviationScoreEngine {
    public static func assess(
        observations: [BaselineObservation],
        asOf: Date,
        calendar: Calendar = Calendar(identifier: .gregorian),
        confirmedExclusions: [BaselineExcludedInterval] = [],
        policy: DeviationScorePolicy = .current
    ) -> DeviationScoreAssessment {
        let accepted = sanitized(observations, asOf: asOf)
        let activeExclusions = confirmedExclusions.filter {
            $0.confirmedAt <= asOf && $0.start <= $0.end && $0.start <= asOf
        }
        // 011r-1：确认运动从六条基线全部排除；确认生病保持原来全部排除。
        // 确认睡眠沿用既有范围，只从 7 天周期（两条 recent 基线）排除，不扩大至 30/90 天。
        let baselinePools: [BaselineLookback: [BaselineObservation]] = [
            .recent: accepted.filter { observation in
                !activeExclusions.contains { exclusion in
                    exclusion.contains(observation.sampledAt)
                        && (exclusion.kind == .confirmedIllness
                            || exclusion.kind == .confirmedExercise
                            || exclusion.kind == .confirmedSleep)
                }
            },
            .primary: accepted.filter { observation in
                !activeExclusions.contains { exclusion in
                    exclusion.contains(observation.sampledAt)
                        && (exclusion.kind == .confirmedIllness || exclusion.kind == .confirmedExercise)
                }
            },
            .longTerm: accepted.filter { observation in
                !activeExclusions.contains { exclusion in
                    exclusion.contains(observation.sampledAt)
                        && (exclusion.kind == .confirmedIllness || exclusion.kind == .confirmedExercise)
                }
            },
        ]
        let excludedCount = accepted.filter { observation in
            activeExclusions.contains { $0.contains(observation.sampledAt) }
        }.count

        let dayStart = calendar.startOfDay(for: asOf)
        var rawResults: [DeviationScoreMetricResult] = []
        for metric in DeviationScoreMetric.judgmentMetrics {
            rawResults.append(metricResult(
                metric: metric,
                accepted: accepted,
                activeExclusions: activeExclusions,
                baselinePools: baselinePools,
                asOf: asOf,
                dayStart: dayStart,
                calendar: calendar,
                policy: policy
            ))
        }

        return assembledAssessment(
            rawResults: rawResults,
            asOf: asOf,
            calendar: calendar,
            policy: policy,
            excludedObservationCount: excludedCount
        )
    }

    static func assembledAssessment(
        rawResults: [DeviationScoreMetricResult],
        asOf: Date,
        calendar: Calendar,
        policy: DeviationScorePolicy,
        excludedObservationCount: Int
    ) -> DeviationScoreAssessment {
        // 011r-4：心率权重是 1 − HRV 的平滑权重。先等两项都算完，再以 HRV 的
        // 实际采样龄给心率赋值，不能在心率自己的 finalize 中误用 HR 的年龄。
        let weightedResults: [DeviationScoreMetricResult]
        if policy.usesSmoothHRVWeight, let curve = policy.hrvWeightCurve {
            let hrvWeight = rawResults.first { $0.metric == .hrvSDNN }?.ageSeconds
                .map { curve.weight(ageSeconds: $0) }
            weightedResults = rawResults.map { result in
                guard result.metric == .heartRate else { return result }
                let base = hrvWeight.map { 1 - $0 } ?? 0
                let effective = (result.isFresh && result.periodScore != nil && hrvWeight != nil) ? base : nil
                return DeviationScoreMetricResult(
                    metric: result.metric,
                    freshSampleCount: result.freshSampleCount,
                    latestSampleID: result.latestSampleID,
                    latestValue: result.latestValue,
                    latestSampledAt: result.latestSampledAt,
                    ageSeconds: result.ageSeconds,
                    decayFactor: result.decayFactor,
                    isFresh: result.isFresh,
                    unavailableReason: result.unavailableReason,
                    periods: result.periods,
                    availablePeriodWeightSum: result.availablePeriodWeightSum,
                    completeness: result.completeness,
                    periodScore: result.periodScore,
                    band: result.band,
                    direction: result.direction,
                    baseWeight: base,
                    effectiveWeight: effective,
                    normalizedWeight: nil,
                    contribution: nil,
                    finalScore: result.finalScore,
                    shortTerm: result.shortTerm
                )
            }
        } else {
            weightedResults = rawResults
        }
        let rawTotalEffectiveWeight = weightedResults.reduce(0) { $0 + ($1.effectiveWeight ?? 0) }
        // 011r-4 方案五要求心率与 HRV 同时可评分；任一缺失/无效不按剩余权重缩成单项分。
        let bothRequiredMetricsAvailable = !policy.usesSmoothHRVWeight || (
            weightedResults.count == DeviationScoreMetric.judgmentMetrics.count
                && weightedResults.allSatisfy { $0.periodScore != nil && $0.effectiveWeight != nil }
        )
        let hasScore = rawTotalEffectiveWeight > 0 && bothRequiredMetricsAvailable
        let totalEffectiveWeight = hasScore ? rawTotalEffectiveWeight : 0
        var results: [DeviationScoreMetricResult] = []
        for result in weightedResults {
            if !policy.usesSmoothHRVWeight || hasScore {
                results.append(reweight(result, totalEffectiveWeight: totalEffectiveWeight))
            } else {
                // 011r-4：两项不能共同评分时，单指标即使有周期分也不得保留可参与权重。
                // 否则跟踪器会把单独的新鲜 HRV 误当“有效的新判定证据”，界面也会显示虚假的有效权重。
                results.append(DeviationScoreMetricResult(
                    metric: result.metric,
                    freshSampleCount: result.freshSampleCount,
                    latestSampleID: result.latestSampleID,
                    latestValue: result.latestValue,
                    latestSampledAt: result.latestSampledAt,
                    ageSeconds: result.ageSeconds,
                    decayFactor: result.decayFactor,
                    isFresh: result.isFresh,
                    unavailableReason: result.unavailableReason,
                    periods: result.periods,
                    availablePeriodWeightSum: result.availablePeriodWeightSum,
                    completeness: result.completeness,
                    periodScore: result.periodScore,
                    band: result.band,
                    direction: result.direction,
                    baseWeight: result.baseWeight,
                    effectiveWeight: nil,
                    normalizedWeight: nil,
                    contribution: nil,
                    finalScore: result.finalScore,
                    shortTerm: result.shortTerm
                ))
            }
        }

        let available = results.filter { $0.periodScore != nil && $0.effectiveWeight != nil }
        let availableMetrics = hasScore ? available.map(\.metric) : []
        let score: Double? = hasScore
            ? results.reduce(0) { $0 + ($1.contribution ?? 0) }
            : nil
        let band = score.map(DeviationScoreBand.band(forScore:))

        var unavailableReason: DeviationScoreUnavailableReason?
        if score == nil {
            if policy.usesSmoothHRVWeight {
                if results.contains(where: { $0.unavailableReason == .missingReading }) {
                    unavailableReason = .missingReading
                } else if results.contains(where: { $0.unavailableReason == .staleReading }) {
                    unavailableReason = .staleReading
                } else {
                    unavailableReason = .insufficientBaseline
                }
            } else if results.contains(where: { $0.isFresh }) {
                unavailableReason = .insufficientBaseline
            } else if results.contains(where: { $0.latestSampledAt != nil }) {
                unavailableReason = .staleReading
            } else {
                unavailableReason = .missingReading
            }
        }

        let sampleIDs = (hasScore ? available : []).compactMap(\.latestSampleID)
        var windowIDs: [String] = []
        var seenWindowIDs = Set<String>()
        for result in (hasScore ? available : []) {
            for period in result.periods {
                if let window = period.selectedWindow, seenWindowIDs.insert(window.resultID).inserted {
                    windowIDs.append(window.resultID)
                }
            }
        }

        return DeviationScoreAssessment(
            asOf: asOf,
            timeZoneIdentifier: calendar.timeZone.identifier,
            policy: policy,
            metricResults: results,
            score: score,
            band: band,
            direction: hasScore ? combinedDirection(available.map(\.direction)) : nil,
            availableMetrics: availableMetrics,
            totalEffectiveWeight: totalEffectiveWeight,
            unavailableReason: unavailableReason,
            participantSampleIDs: sampleIDs,
            participantWindowIDs: windowIDs,
            excludedObservationCount: excludedObservationCount
        )
    }

    // MARK: - 过滤

    /// 与 BaselineEngine 完全相同的时点/质量/时间/单位过滤与去重口径。
    public static func sanitized(_ observations: [BaselineObservation], asOf: Date) -> [BaselineObservation] {
        var accepted: [BaselineObservation] = []
        for observation in observations {
            if observation.sampledAt > asOf || observation.sampleEndedAt > asOf || observation.arrivalAt > asOf {
                continue
            }
            if observation.quality == .rejected { continue }
            if !observation.value.isFinite { continue }
            if observation.sampleEndedAt < observation.sampledAt { continue }
            guard observation.metric.normalizedUnit(observation.unit) != nil else { continue }
            accepted.append(observation)
        }
        let ordered = accepted.enumerated().sorted { left, right in
            let l = left.element, r = right.element
            if l.sampledAt != r.sampledAt { return l.sampledAt < r.sampledAt }
            if l.arrivalAt != r.arrivalAt { return l.arrivalAt < r.arrivalAt }
            if l.id != r.id { return l.id < r.id }
            return left.offset < right.offset
        }.map(\.element)
        var seen = Set<String>()
        var result: [BaselineObservation] = []
        for observation in ordered {
            let identity = "\(observation.id)|\(observation.metric.rawValue)|\(observation.sampledAt.timeIntervalSince1970)"
            if seen.insert(identity).inserted { result.append(observation) }
        }
        return result
    }

    private static func sampleComesBefore(_ left: BaselineObservation, _ right: BaselineObservation) -> Bool {
        if left.sampledAt != right.sampledAt { return left.sampledAt < right.sampledAt }
        if left.arrivalAt != right.arrivalAt { return left.arrivalAt < right.arrivalAt }
        if left.id != right.id { return left.id < right.id }
        if left.value != right.value { return left.value < right.value }
        return left.unit < right.unit
    }

    // MARK: - 单指标

    private static func metricResult(
        metric: BaselineMetric,
        accepted: [BaselineObservation],
        activeExclusions: [BaselineExcludedInterval] = [],
        baselinePools: [BaselineLookback: [BaselineObservation]],
        asOf: Date,
        dayStart: Date,
        calendar: Calendar,
        policy: DeviationScorePolicy
    ) -> DeviationScoreMetricResult {
        let samples = accepted.filter { $0.metric == metric }.sorted(by: sampleComesBefore)
        let latest = samples.last
        let age = latest.map { asOf.timeIntervalSince($0.sampledAt) }
        let isFresh = age.map { $0 >= 0 && $0 <= policy.freshnessSeconds } ?? false
        let decay = !policy.usesSmoothHRVWeight && isFresh && age != nil
            ? pow(2, -(age! / 3600) / max(policy.decayHalfLifeHours, 0.000_001))
            : nil
        let freshSamples = samples.filter {
            let t = asOf.timeIntervalSince($0.sampledAt)
            return t >= 0 && t <= policy.freshnessSeconds
        }

        let lookbacks = policy.effectiveScoringLookbacks
        var periods: [DeviationScorePeriod] = []

        for lookback in lookbacks {
            let pool = (baselinePools[lookback] ?? []).filter { $0.metric == metric }
            let weight = policy.lookbackWeight(lookback)
            let candidates = DeviationScoreWindowTable.candidates(metric: metric, lookback: lookback)
            var attempts: [DeviationScoreWindow] = []
            if let latest, isFresh || (policy.usesSmoothHRVWeight && metric == .hrvSDNN) {
                for (index, candidate) in candidates.enumerated() {
                    attempts.append(evaluateWindow(
                        metric: metric,
                        lookback: lookback,
                        candidateIndex: index,
                        candidate: candidate,
                        anchor: latest,
                        pool: pool,
                        asOf: asOf,
                        dayStart: dayStart,
                        calendar: calendar,
                        policy: policy
                    ))
                }
            }
            let selectedIndex = attempts.firstIndex { $0.isUsable }
            let selected = selectedIndex.map { attempts[$0] }
            periods.append(DeviationScorePeriod(
                lookback: lookback,
                attempts: attempts,
                selectedIndex: selectedIndex,
                weight: weight,
                normalizedWeight: nil,
                score: selected?.score,
                direction: selected?.direction,
                contribution: nil,
                failures: orderedUnion(attempts.map(\.failures))
            ))
        }

        let shortTerm = rule(metric: metric, latest: latest, periods: periods, accepted: accepted, activeExclusions: activeExclusions, calendar: calendar, policy: policy)
        return finalizeMetricResult(
            metric: metric,
            latest: latest,
            age: age,
            isFresh: isFresh,
            decay: decay,
            freshSampleCount: freshSamples.count,
            periods: periods,
            policy: policy,
            shortTerm: shortTerm
        )
    }

    private static func rule(metric: BaselineMetric, latest: BaselineObservation?, periods: [DeviationScorePeriod], accepted: [BaselineObservation], activeExclusions: [BaselineExcludedInterval], calendar: Calendar, policy: DeviationScorePolicy) -> DeviationScoreShortTermEvaluation? {
        guard policy.usesShortTermChangeScoring, let latest else { return nil }
        return DeviationScoreShortTermCalculator.evaluate(metric: metric, latest: latest, periods: periods, accepted: accepted, calendar: calendar, activeExclusions: activeExclusions, policy: policy)
    }

    static func finalizeMetricResult(
        metric: BaselineMetric,
        latest: BaselineObservation?,
        age: TimeInterval?,
        isFresh: Bool,
        decay: Double?,
        freshSampleCount: Int,
        periods: [DeviationScorePeriod],
        policy: DeviationScorePolicy,
        shortTerm: DeviationScoreShortTermEvaluation? = nil
    ) -> DeviationScoreMetricResult {
        let availablePeriods = periods.filter { policy.effectiveScoringLookbacks.contains($0.lookback) && $0.score != nil }
        let availableWeight = availablePeriods.reduce(0) { $0 + $1.weight }
        let totalPeriodWeight = max(policy.effectiveScoringLookbacks.reduce(0) { $0 + policy.lookbackWeight($1) }, 0.000_001)
        let completeness = min(1, availableWeight / totalPeriodWeight)
        let periodScore: Double? = availableWeight > 0
            ? availablePeriods.reduce(0) { $0 + ($1.score ?? 0) * $1.weight } / availableWeight
            : nil

        let normalizedPeriods = periods.map { period -> DeviationScorePeriod in
            guard policy.effectiveScoringLookbacks.contains(period.lookback), let score = period.score, availableWeight > 0 else { return period }
            let normalized = period.weight / availableWeight
            return DeviationScorePeriod(
                lookback: period.lookback,
                attempts: period.attempts,
                selectedIndex: period.selectedIndex,
                weight: period.weight,
                normalizedWeight: normalized,
                score: score,
                direction: period.direction,
                contribution: normalized * score,
                failures: period.failures
            )
        }

        let finalScore = shortTerm != nil
            ? periodScore.map { min(100, $0 + (shortTerm?.rawGain ?? 0)) }
            : nil
        let band = (finalScore ?? periodScore).map(DeviationScoreBand.band(forScore:))
        let direction = combinedDirection(normalizedPeriods.filter { $0.score != nil }.map(\.direction))
        let baseWeight: Double
        let effectiveWeight: Double?
        if let curve = policy.hrvWeightCurve {
            if metric == .hrvSDNN, let age {
                baseWeight = curve.weight(ageSeconds: age)
                effectiveWeight = periodScore == nil ? nil : baseWeight
            } else if metric == .heartRate {
                // 心率的配对权重取决于 HRV 的实际采样龄，不能拿心率自己的龄算。
                // 单指标 finalize 看不到另一指标；assembledAssessment 会在两项汇合后填入。
                baseWeight = 0
                effectiveWeight = nil
            } else {
                baseWeight = 0
                effectiveWeight = nil
            }
        } else {
            baseWeight = policy.metricWeight(metric)
            effectiveWeight = (isFresh && periodScore != nil) ? baseWeight * (decay ?? 0) : nil
        }

        let unavailableReason: DeviationScoreUnavailableReason?
        if latest == nil {
            unavailableReason = .missingReading
        } else if periodScore == nil {
            unavailableReason = (isFresh || (policy.usesSmoothHRVWeight && metric == .hrvSDNN))
                ? .insufficientBaseline : .staleReading
        } else if isFresh || (policy.usesSmoothHRVWeight && metric == .hrvSDNN) {
            unavailableReason = nil
        } else {
            unavailableReason = .staleReading
        }

        return DeviationScoreMetricResult(
            metric: metric,
            freshSampleCount: freshSampleCount,
            latestSampleID: latest?.id,
            latestValue: latest?.value,
            latestSampledAt: latest?.sampledAt,
            ageSeconds: age,
            decayFactor: policy.usesSmoothHRVWeight ? nil : (isFresh ? decay : nil),
            isFresh: isFresh,
            unavailableReason: unavailableReason,
            periods: normalizedPeriods,
            availablePeriodWeightSum: availableWeight,
            completeness: completeness,
            periodScore: periodScore,
            band: band,
            direction: direction,
            baseWeight: baseWeight,
            effectiveWeight: effectiveWeight,
            normalizedWeight: nil,
            contribution: nil,
            finalScore: finalScore,
            shortTerm: shortTerm
        )
    }

    private static func reweight(
        _ result: DeviationScoreMetricResult,
        totalEffectiveWeight: Double
    ) -> DeviationScoreMetricResult {
        guard let effectiveWeight = result.effectiveWeight,
              let periodScore = result.periodScore,
              totalEffectiveWeight > 0 else { return result }
        let scoring = result.finalScore ?? periodScore
        let normalized = effectiveWeight / totalEffectiveWeight
        return DeviationScoreMetricResult(
            metric: result.metric,
            freshSampleCount: result.freshSampleCount,
            latestSampleID: result.latestSampleID,
            latestValue: result.latestValue,
            latestSampledAt: result.latestSampledAt,
            ageSeconds: result.ageSeconds,
            decayFactor: result.decayFactor,
            isFresh: result.isFresh,
            unavailableReason: result.unavailableReason,
            periods: result.periods,
            availablePeriodWeightSum: result.availablePeriodWeightSum,
            completeness: result.completeness,
            periodScore: result.periodScore,
            band: result.band,
            direction: result.direction,
            baseWeight: result.baseWeight,
            effectiveWeight: effectiveWeight,
            normalizedWeight: normalized,
            contribution: normalized * scoring,
            finalScore: result.finalScore,
            shortTerm: result.shortTerm
        )
    }

    // MARK: - 候选窗口

    static func evaluateWindow(
        metric: BaselineMetric,
        lookback: BaselineLookback,
        candidateIndex: Int,
        candidate: DeviationScoreWindowCandidate,
        anchor: BaselineObservation,
        pool: [BaselineObservation],
        asOf: Date,
        dayStart: Date,
        calendar: Calendar,
        policy: DeviationScorePolicy
    ) -> DeviationScoreWindow {
        let lookbackDays = lookback.rawValue
        let windowStart = calendar.date(byAdding: .day, value: -lookbackDays, to: dayStart)
            ?? dayStart.addingTimeInterval(TimeInterval(-lookbackDays) * 86_400)
        let anchorMinute = minuteOfDay(anchor.sampledAt, calendar: calendar)
        let band = max(1, candidate.bandMinutes)
        let cellMinutes = max(1, policy.cellMinutes)

        var cellValues: [Int: [Double]] = [:]
        var dayValues: [Date: Set<Int>] = [:]
        var validDays = Set<Date>()

        for observation in pool {
            guard observation.sampledAt >= windowStart, observation.sampledAt < dayStart else { continue }
            let minute = minuteOfDay(observation.sampledAt, calendar: calendar)
            // 钟点前后各 band 分钟，左闭右开，跨午夜按 1440 分钟环绕。
            let distance = ((minute - anchorMinute) % 1440 + 1440) % 1440
            let inBand = distance < band || distance >= 1440 - band
            guard inBand else { continue }
            let day = calendar.startOfDay(for: observation.sampledAt)
            let cell = minute / cellMinutes
            let composite = (Int(day.timeIntervalSinceReferenceDate / 86_400) &* 1_000_000) &+ cell
            cellValues[composite, default: []].append(observation.value)
            validDays.insert(day)
            dayValues[day, default: []].insert(cell)
        }

        var cellMedians: [Double] = []
        for key in cellValues.keys.sorted() {
            if let value = median(cellValues[key] ?? []) { cellMedians.append(value) }
        }
        let cellCount = cellValues.count
        let effectiveDayCount = validDays.count
        let earliest = validDays.min()
        let coverageSpan: Int
        if let earliest {
            coverageSpan = max(1, calendar.dateComponents([.day], from: earliest, to: dayStart).day ?? 1)
        } else {
            coverageSpan = 0
        }
        let coverage = coverageSpan > 0 ? Double(effectiveDayCount) / Double(coverageSpan) : 0
        let medianValue = median(cellMedians)
        let madValue: Double? = medianValue.map { m in
            median(cellMedians.map { abs($0 - m) }) ?? 0
        }
        let dispersion: Double? = {
            guard let medianValue, let madValue, medianValue.isFinite, madValue.isFinite else { return nil }
            let absolute = abs(medianValue)
            guard absolute > 0 else { return nil }
            return 1.4826 * madValue / absolute
        }()

        return makeWindow(
            lookback: lookback,
            candidateIndex: candidateIndex,
            candidate: candidate,
            anchor: anchor,
            anchorMinute: anchorMinute,
            windowStart: windowStart,
            dayStart: dayStart,
            effectiveDayCount: effectiveDayCount,
            coverageSpan: coverageSpan,
            coverage: coverage,
            cellCount: cellCount,
            medianValue: medianValue,
            madValue: madValue,
            dispersion: dispersion,
            policy: policy
        )
    }

    static func makeWindow(
        lookback: BaselineLookback,
        candidateIndex: Int,
        candidate: DeviationScoreWindowCandidate,
        anchor: BaselineObservation,
        anchorMinute: Int,
        windowStart: Date,
        dayStart: Date,
        effectiveDayCount: Int,
        coverageSpan: Int,
        coverage: Double,
        cellCount: Int,
        medianValue: Double?,
        madValue: Double?,
        dispersion: Double?,
        policy: DeviationScorePolicy
    ) -> DeviationScoreWindow {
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

        var zScore: Double?
        var score: Double?
        var direction: DeviationScoreDirection?
        if failures.isEmpty, let medianValue, let madValue, madValue > 0 {
            let denominator = 1.4826 * madValue
            let z = (anchor.value - medianValue) / denominator
            if let raw = Self.score(zScore: z) {
                zScore = z
                score = raw
                if z > 0 { direction = .higher } else if z < 0 { direction = .lower } else { direction = .centered }
            } else {
                failures.append(.nonFinite)
            }
        }

        return DeviationScoreWindow(
            lookback: lookback,
            candidateIndex: candidateIndex,
            bandMinutes: candidate.bandMinutes,
            anchorSampledAt: anchor.sampledAt,
            anchorLocalMinute: anchorMinute,
            windowStart: windowStart,
            windowEnd: dayStart,
            effectiveDayCount: effectiveDayCount,
            coverageDaySpan: coverageSpan,
            coverage: coverage,
            cellCount: cellCount,
            median: medianValue,
            mad: madValue,
            relativeDispersion: dispersion,
            latestValue: anchor.value,
            zScore: zScore,
            score: score,
            direction: direction,
            failures: failures
        )
    }


    /// 综合评分曲线：100×Z²/(1+Z²)，按未舍入分数分档。
    public static func score(zScore z: Double) -> Double? {
        guard z.isFinite else { return nil }
        let value = 100 * z * z / (1 + z * z)
        return value.isFinite ? value : nil
    }

    static func minuteOfDay(_ date: Date, calendar: Calendar) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        if let hour = components.hour, let minute = components.minute { return hour * 60 + minute }
        let localSeconds = date.timeIntervalSince1970 + Double(calendar.timeZone.secondsFromGMT(for: date))
        let minutes = Int(floor(localSeconds / 60)) % 1440
        return minutes >= 0 ? minutes : minutes + 1440
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty, values.allSatisfy({ $0.isFinite }) else { return nil }
        let sorted = values.sorted()
        let count = sorted.count
        if count % 2 == 1 { return sorted[count / 2] }
        return (sorted[count / 2 - 1] + sorted[count / 2]) / 2
    }

    /// 与 `median` 完全相同的数值结果，但以原地三路快速选择替代完整排序。
    /// 大库日重建中每个窗口统计都要对数千个格中位数求中位与 MAD，完整排序是主要热点；
    /// 三路划分同时保证大量相等值时仍为线性。
    static func medianInPlace(_ values: inout [Double]) -> Double? {
        values.withUnsafeMutableBufferPointer { buffer -> Double? in
            let count = buffer.count
            guard count > 0, let base = buffer.baseAddress else { return nil }
            for index in 0..<count where !base[index].isFinite { return nil }
            let upperIndex = count / 2
            let upper = selectOrderStatistic(base, k: upperIndex, in: 0..<count)
            if count % 2 == 1 { return upper }
            let lower = selectOrderStatistic(base, k: upperIndex - 1, in: 0..<upperIndex)
            return (lower + upper) / 2
        }
    }

    private static func selectOrderStatistic(
        _ values: UnsafeMutablePointer<Double>,
        k: Int,
        in initialRange: Range<Int>
    ) -> Double {
        var low = initialRange.lowerBound
        var high = initialRange.upperBound - 1
        while low < high {
            let a = values[low]
            let b = values[(low + high) / 2]
            let c = values[high]
            let pivot: Double
            if a < b {
                pivot = b < c ? b : (a < c ? c : a)
            } else {
                pivot = a < c ? a : (b < c ? c : b)
            }
            var less = low
            var index = low
            var greater = high
            while index <= greater {
                let value = values[index]
                if value < pivot {
                    if less != index {
                        let temporary = values[less]
                        values[less] = value
                        values[index] = temporary
                    }
                    less += 1
                    index += 1
                } else if value > pivot {
                    if index != greater {
                        values[index] = values[greater]
                        values[greater] = value
                    }
                    greater -= 1
                } else {
                    index += 1
                }
            }
            if k < less {
                high = less - 1
            } else if k > greater {
                low = greater + 1
            } else {
                return pivot
            }
        }
        return values[low]
    }

    static func orderedUnion(_ lists: [[DeviationScoreFailure]]) -> [DeviationScoreFailure] {
        var seen = Set<DeviationScoreFailure>()
        var result: [DeviationScoreFailure] = []
        for list in lists {
            for item in list where seen.insert(item).inserted { result.append(item) }
        }
        return result
    }

    private static func combinedDirection(_ directions: [DeviationScoreDirection?]) -> DeviationScoreDirection? {
        let values = directions.compactMap { $0 }
        guard !values.isEmpty else { return nil }
        let meaningful = values.filter { $0 != .centered }
        if meaningful.isEmpty { return .centered }
        let unique = Set(meaningful)
        return unique.count == 1 ? unique.first : .mixed
    }
}

// MARK: - 日重建增量评估（同一份数据按评估时点单调推进）

extension DeviationScoreEngine {
    static let lookbackOrder: [BaselineLookback] = [.recent, .primary, .longTerm]

    struct PreparedExclusionRecord {
        let interval: BaselineExcludedInterval
        let activatesAt: Date
        let appliesToBaselinePools: Bool
    }

    struct PreparedWindowStats: Equatable {
        let effectiveDayCount: Int
        let coverageSpan: Int
        let coverage: Double
        let cellCount: Int
        let median: Double?
        let mad: Double?
        let relativeDispersion: Double?
    }

    final class PreparedCellPool {
        /// 追踪一个格中仍被选中的本地日（相对目标日午夜的日历日偏移）。
        /// 旧实现每个格把 Date 反复插入 Set；这里用两个机器字表示 0..<128 天，
        /// 计数/最早日均为常数时间操作。lookback 最大 90 天。
        struct DayMask: Equatable {
            var low: UInt64 = 0
            var high: UInt64 = 0

            mutating func insert(offset: Int) {
                if offset >= 0 && offset < 64 {
                    low |= UInt64(1) << offset
                } else if offset >= 64 && offset < 128 {
                    high |= UInt64(1) << (offset - 64)
                }
            }

            mutating func remove(offset: Int) {
                if offset >= 0 && offset < 64 {
                    low &= ~(UInt64(1) << offset)
                } else if offset >= 64 && offset < 128 {
                    high &= ~(UInt64(1) << (offset - 64))
                }
            }

            mutating func formUnion(_ other: DayMask) {
                low |= other.low
                high |= other.high
            }

            var count: Int {
                low.nonzeroBitCount + high.nonzeroBitCount
            }

            var maximumOffset: Int? {
                if high != 0 { return 64 + 63 - high.leadingZeroBitCount }
                if low != 0 { return 63 - low.leadingZeroBitCount }
                return nil
            }
        }

        struct Entry {
            let minute: Int
            let value: Double
            let day: Date
            let dayOffset: Int
        }

        /// 与旧 evaluateWindow 的 composite key 完全一致：同一个截断到 UTC 日序数的分组内，
        /// 所有实际本地日（DST 可能导致相邻本地日映射到同一序数）的同一 cell 合并取中位。
        struct OrdinalBucket {
            let ordinal: Int
            var fullCellMedian: [Double?]
            var entriesByCell: [[Entry]?]
            var valuesByCell: [[Double]?]
            var dayCountsByCell: [[Int: Int]?]
            var dayMasksByCell: [DayMask]

            init(ordinal: Int, cellCount: Int) {
                self.ordinal = ordinal
                self.fullCellMedian = [Double?](repeating: nil, count: cellCount)
                self.entriesByCell = [[Entry]?](repeating: nil, count: cellCount)
                self.valuesByCell = [[Double]?](repeating: nil, count: cellCount)
                self.dayCountsByCell = [[Int: Int]?](repeating: nil, count: cellCount)
                self.dayMasksByCell = [DayMask](repeating: DayMask(), count: cellCount)
            }
        }

        struct StatsKey: Hashable {
            let bandMinutes: Int
            let anchorMinute: Int
        }

        var buckets: [OrdinalBucket]
        let cellMinutes: Int
        let cellCount: Int
        var statsCache: [StatsKey: PreparedWindowStats] = [:]

        init(buckets: [OrdinalBucket], cellMinutes: Int) {
            self.buckets = buckets
            self.cellMinutes = cellMinutes
            self.cellCount = max(1, (1440 + cellMinutes - 1) / cellMinutes)
        }

        private static func medianOfSorted(_ values: [Double]) -> Double? {
            let count = values.count
            guard count > 0 else { return nil }
            if count.isMultiple(of: 2) {
                return (values[count / 2 - 1] + values[count / 2]) / 2
            }
            return values[count / 2]
        }

        private static func entryComesBefore(_ left: Entry, _ right: Entry) -> Bool {
            if left.minute != right.minute { return left.minute < right.minute }
            if left.value != right.value { return left.value < right.value }
            return left.day < right.day
        }

        private func bucketIndex(forOrdinal ordinal: Int) -> Int? {
            var low = 0
            var high = buckets.count
            while low < high {
                let mid = (low + high) / 2
                if buckets[mid].ordinal < ordinal { low = mid + 1 } else { high = mid }
            }
            return low < buckets.count && buckets[low].ordinal == ordinal ? low : nil
        }

        /// 历史样本在目标日迟到可见时，只更新对应 ordinal/cell 的桶，避免每个可见性
        /// 边界重新扫描整个指标的全部 entries。统计缓存保守清空，下次按需重算。
        func update(entry: Entry, ordinal: Int, cell: Int, adding: Bool) {
            var index = bucketIndex(forOrdinal: ordinal)
            if adding {
                if index == nil {
                    var low = 0
                    var high = buckets.count
                    while low < high {
                        let mid = (low + high) / 2
                        if buckets[mid].ordinal < ordinal { low = mid + 1 } else { high = mid }
                    }
                    buckets.insert(
                        OrdinalBucket(
                            ordinal: ordinal,
                            cellCount: cellCount
                        ),
                        at: low
                    )
                    index = low
                }
            }
            guard let index else { return }

            if adding {
                var entries = buckets[index].entriesByCell[cell] ?? []
                var low = 0
                var high = entries.count
                while low < high {
                    let mid = (low + high) / 2
                    if PreparedCellPool.entryComesBefore(entries[mid], entry) { low = mid + 1 } else { high = mid }
                }
                entries.insert(entry, at: low)
                buckets[index].entriesByCell[cell] = entries

                var values = buckets[index].valuesByCell[cell] ?? []
                var valueLow = 0
                var valueHigh = values.count
                while valueLow < valueHigh {
                    let mid = (valueLow + valueHigh) / 2
                    if values[mid] < entry.value { valueLow = mid + 1 } else { valueHigh = mid }
                }
                values.insert(entry.value, at: valueLow)
                buckets[index].valuesByCell[cell] = values
                buckets[index].fullCellMedian[cell] = PreparedCellPool.medianOfSorted(values)

                var counts = buckets[index].dayCountsByCell[cell] ?? [:]
                counts[entry.dayOffset, default: 0] += 1
                buckets[index].dayCountsByCell[cell] = counts
                buckets[index].dayMasksByCell[cell].insert(offset: entry.dayOffset)
            } else {
                guard var entries = buckets[index].entriesByCell[cell] else { return }
                guard let entryIndex = entries.firstIndex(where: {
                    $0.minute == entry.minute && $0.value == entry.value && $0.day == entry.day
                }) else { return }
                entries.remove(at: entryIndex)
                var values = buckets[index].valuesByCell[cell] ?? []
                if let valueIndex = values.firstIndex(of: entry.value) {
                    values.remove(at: valueIndex)
                }
                var counts = buckets[index].dayCountsByCell[cell] ?? [:]
                let oldCount = counts[entry.dayOffset] ?? 0
                if oldCount <= 1 {
                    counts.removeValue(forKey: entry.dayOffset)
                    buckets[index].dayMasksByCell[cell].remove(offset: entry.dayOffset)
                } else {
                    counts[entry.dayOffset] = oldCount - 1
                }
                if entries.isEmpty {
                    buckets[index].entriesByCell[cell] = nil
                    buckets[index].valuesByCell[cell] = nil
                    buckets[index].fullCellMedian[cell] = nil
                    buckets[index].dayCountsByCell[cell] = nil
                    buckets[index].dayMasksByCell[cell] = DayMask()
                } else {
                    buckets[index].entriesByCell[cell] = entries
                    buckets[index].valuesByCell[cell] = values
                    buckets[index].fullCellMedian[cell] = PreparedCellPool.medianOfSorted(values)
                    buckets[index].dayCountsByCell[cell] = counts
                }
                if buckets[index].entriesByCell.allSatisfy({ $0 == nil }) {
                    buckets.remove(at: index)
                }
            }
            statsCache.removeAll(keepingCapacity: true)
        }
    }

    /// 增量评估器：与 `DeviationScoreEngine.assess(asOf:)` 逐字段等价，但只在观测实际
    /// 可见、排除生效或日界线变化时更新状态；同一批观测下每段的窗口统计按
    /// (anchorMinute, bandMinutes) 缓存，时钟衰减仍按传入的 asOf 精确重算。
    struct Prepared {
        struct Fenwick {
            let count: Int
            var tree: [Int]

            init(count: Int) {
                self.count = count
                self.tree = [Int](repeating: 0, count: count + 1)
            }

            mutating func add(_ index: Int, _ delta: Int) {
                var i = index + 1
                while i <= count {
                    tree[i] += delta
                    i += i & -i
                }
            }

            func prefixCount(_ length: Int) -> Int {
                var i = min(max(length, 0), count)
                var sum = 0
                while i > 0 {
                    sum += tree[i]
                    i -= i & -i
                }
                return sum
            }

            func rangeCount(_ lower: Int, _ upper: Int) -> Int {
                guard upper > lower else { return 0 }
                return prefixCount(upper) - prefixCount(lower)
            }

            func total() -> Int { prefixCount(count) }

            /// 1-based 第 k 个活跃位置的 0-based 下标（要求 k >= 1 且不超过总数）。
            func kth(_ k: Int) -> Int {
                var idx = 0
                var bit = 1
                while (bit << 1) <= count { bit <<= 1 }
                var remaining = k
                while bit > 0 {
                    let next = idx + bit
                    if next <= count && tree[next] < remaining {
                        idx = next
                        remaining -= tree[next]
                    }
                    bit >>= 1
                }
                return idx
            }

            mutating func reset() {
                tree = [Int](repeating: 0, count: count + 1)
            }
        }

        private let observations: [BaselineObservation]
        private let calendar: Calendar
        private let policy: DeviationScorePolicy

        private let entryObservationIndex: [Int]
        private let entryVisibleAt: [Date]
        private let entryIdentity: [String]
        private let entrySampledAt: [Date]
        private let visibilityOrder: [Int]

        private let judgmentMetrics: [BaselineMetric]
        private let entryMetricSlot: [Int]
        private let entryMetricPosition: [Int]
        private let metricEntryIndices: [[Int]]
        private let metricSampledAt: [[Date]]

        private let exclusionRecords: [PreparedExclusionRecord]
        private var nextExclusion = 0
        private var activeExclusionIntervals: [BaselineExcludedInterval] = []
        private var mergedAllExclusions: [(start: Date, end: Date)] = []
        private var mergedSevereExclusions: [(start: Date, end: Date)] = []

        private var identityWinner: [String: Int] = [:]
        private var entryIsActive: [Bool]
        private var globalFenwick: Fenwick
        private var metricFenwicks: [Fenwick]
        private var visibilityPointer = 0

        private var lastAdvancedAsOf: Date?
        private var currentDayStart: Date?
        private var lookbackWindowStarts: [Date] = []

        private var poolDirty: [Bool]
        private var poolIndexes: [PreparedCellPool?]

        init(
            observations: [BaselineObservation],
            calendar: Calendar = Calendar(identifier: .gregorian),
            confirmedExclusions: [BaselineExcludedInterval] = [],
            policy: DeviationScorePolicy = .current
        ) {
            self.observations = observations
            self.calendar = calendar
            self.policy = policy

            var acceptedObservationIndex: [Int] = []
            var acceptedVisibleAt: [Date] = []
            var acceptedIdentity: [String] = []
            for (offset, observation) in observations.enumerated() {
                if observation.quality == .rejected { continue }
                if !observation.value.isFinite { continue }
                if observation.sampleEndedAt < observation.sampledAt { continue }
                guard observation.metric.normalizedUnit(observation.unit) != nil else { continue }
                acceptedObservationIndex.append(offset)
                acceptedVisibleAt.append(max(observation.sampledAt, max(observation.sampleEndedAt, observation.arrivalAt)))
                acceptedIdentity.append("\(observation.id)|\(observation.metric.rawValue)|\(observation.sampledAt.timeIntervalSince1970)")
            }
            var sortedPositions = Array(acceptedObservationIndex.indices)
            sortedPositions.sort { left, right in
                let l = observations[acceptedObservationIndex[left]]
                let r = observations[acceptedObservationIndex[right]]
                if l.sampledAt != r.sampledAt { return l.sampledAt < r.sampledAt }
                if l.arrivalAt != r.arrivalAt { return l.arrivalAt < r.arrivalAt }
                if l.id != r.id { return l.id < r.id }
                return acceptedObservationIndex[left] < acceptedObservationIndex[right]
            }
            let sortedObservationIndex = sortedPositions.map { acceptedObservationIndex[$0] }
            let sortedVisibleAt = sortedPositions.map { acceptedVisibleAt[$0] }
            let sortedIdentity = sortedPositions.map { acceptedIdentity[$0] }
            self.entryObservationIndex = sortedObservationIndex
            self.entryVisibleAt = sortedVisibleAt
            self.entryIdentity = sortedIdentity
            self.entrySampledAt = sortedObservationIndex.map { observations[$0].sampledAt }

            var visibility = Array(sortedObservationIndex.indices)
            visibility.sort { left, right in
                if sortedVisibleAt[left] != sortedVisibleAt[right] { return sortedVisibleAt[left] < sortedVisibleAt[right] }
                return left < right
            }
            self.visibilityOrder = visibility

            let slots = DeviationScoreMetric.judgmentMetrics
            self.judgmentMetrics = slots
            var slotOf = [Int](repeating: -1, count: sortedObservationIndex.count)
            var positionOf = [Int](repeating: -1, count: sortedObservationIndex.count)
            var perSlot: [[Int]] = []
            for (slot, metric) in slots.enumerated() {
                var positions: [Int] = []
                for entry in sortedObservationIndex.indices where observations[sortedObservationIndex[entry]].metric == metric {
                    positions.append(entry)
                }
                for (position, entry) in positions.enumerated() {
                    slotOf[entry] = slot
                    positionOf[entry] = position
                }
                perSlot.append(positions)
            }
            self.entryMetricSlot = slotOf
            self.entryMetricPosition = positionOf
            self.metricEntryIndices = perSlot
            self.metricSampledAt = perSlot.map { positions in positions.map { observations[sortedObservationIndex[$0]].sampledAt } }

            self.entryIsActive = [Bool](repeating: false, count: sortedObservationIndex.count)
            self.globalFenwick = Fenwick(count: sortedObservationIndex.count)
            self.metricFenwicks = perSlot.map { Fenwick(count: $0.count) }

            let records = confirmedExclusions.compactMap { interval -> PreparedExclusionRecord? in
                guard interval.start <= interval.end else { return nil }
                let activatesAt = max(interval.confirmedAt, interval.start)
                let applies = interval.kind == .confirmedIllness || interval.kind == .confirmedExercise
                return PreparedExclusionRecord(interval: interval, activatesAt: activatesAt, appliesToBaselinePools: applies)
            }.sorted { left, right in
                if left.activatesAt != right.activatesAt { return left.activatesAt < right.activatesAt }
                return left.interval.id < right.interval.id
            }
            self.exclusionRecords = records
            self.identityWinner = [:]
            self.poolDirty = [Bool](repeating: true, count: slots.count * 3)
            self.poolIndexes = [PreparedCellPool?](repeating: nil, count: slots.count * 3)
        }

        mutating func assess(asOf: Date) -> DeviationScoreAssessment {
            advance(to: asOf)
            let dayStart = currentDayStart ?? calendar.startOfDay(for: asOf)
            var rawResults: [DeviationScoreMetricResult] = []
            rawResults.reserveCapacity(judgmentMetrics.count)
            for slot in judgmentMetrics.indices {
                rawResults.append(preparedMetricResult(slot: slot, asOf: asOf, dayStart: dayStart))
            }
            return DeviationScoreEngine.assembledAssessment(
                rawResults: rawResults,
                asOf: asOf,
                calendar: calendar,
                policy: policy,
                excludedObservationCount: excludedObservationCount()
            )
        }

        private mutating func advance(to asOf: Date) {
            if let last = lastAdvancedAsOf, asOf < last {
                resetDynamicState()
            }
            lastAdvancedAsOf = asOf

            let dayStart = calendar.startOfDay(for: asOf)
            if currentDayStart != dayStart {
                currentDayStart = dayStart
                lookbackWindowStarts = DeviationScoreEngine.lookbackOrder.map { lookback in
                    calendar.date(byAdding: .day, value: -lookback.rawValue, to: dayStart)
                        ?? dayStart.addingTimeInterval(TimeInterval(-lookback.rawValue) * 86_400)
                }
                invalidateAllPools()
            }

            var exclusionChanged = false
            while nextExclusion < exclusionRecords.count, exclusionRecords[nextExclusion].activatesAt <= asOf {
                activeExclusionIntervals.append(exclusionRecords[nextExclusion].interval)
                nextExclusion += 1
                exclusionChanged = true
            }
            if exclusionChanged {
                rebuildMergedExclusions()
                invalidateAllPools()
            }

            while visibilityPointer < visibilityOrder.count {
                let entry = visibilityOrder[visibilityPointer]
                if entryVisibleAt[entry] > asOf { break }
                visibilityPointer += 1
                activateEntry(entry)
            }
        }

        private mutating func resetDynamicState() {
            visibilityPointer = 0
            identityWinner.removeAll(keepingCapacity: true)
            for index in entryIsActive.indices { entryIsActive[index] = false }
            globalFenwick.reset()
            for index in metricFenwicks.indices { metricFenwicks[index].reset() }
            nextExclusion = 0
            activeExclusionIntervals.removeAll(keepingCapacity: true)
            mergedAllExclusions.removeAll(keepingCapacity: true)
            mergedSevereExclusions.removeAll(keepingCapacity: true)
            invalidateAllPools()
        }

        private mutating func invalidateAllPools() {
            for index in poolDirty.indices { poolDirty[index] = true }
            for index in poolIndexes.indices { poolIndexes[index] = nil }
        }

        private mutating func rebuildMergedExclusions() {
            mergedAllExclusions = Prepared.mergeExclusions(activeExclusionIntervals)
            mergedSevereExclusions = Prepared.mergeExclusions(activeExclusionIntervals.filter {
                $0.kind == .confirmedIllness || $0.kind == .confirmedExercise
            })
        }

        private static func mergeExclusions(_ intervals: [BaselineExcludedInterval]) -> [(start: Date, end: Date)] {
            let sorted = intervals.map { (start: $0.start, end: $0.end) }.sorted { left, right in
                if left.start != right.start { return left.start < right.start }
                return left.end < right.end
            }
            var merged: [(start: Date, end: Date)] = []
            for item in sorted {
                if let last = merged.last, item.start <= last.end {
                    merged[merged.count - 1].end = max(last.end, item.end)
                } else {
                    merged.append(item)
                }
            }
            return merged
        }

        private static func contains(_ date: Date, in intervals: [(start: Date, end: Date)]) -> Bool {
            var low = 0
            var high = intervals.count
            while low < high {
                let mid = (low + high) / 2
                if intervals[mid].start <= date { low = mid + 1 } else { high = mid }
            }
            guard low > 0 else { return false }
            return date <= intervals[low - 1].end
        }

        private mutating func activateEntry(_ entry: Int) {
            let identity = entryIdentity[entry]
            if let winner = identityWinner[identity] {
                if entry >= winner { return }
                identityWinner[identity] = entry
                setEntryActive(winner, false)
                setEntryActive(entry, true)
            } else {
                identityWinner[identity] = entry
                setEntryActive(entry, true)
            }
        }

        private mutating func setEntryActive(_ entry: Int, _ active: Bool) {
            if entryIsActive[entry] == active { return }
            entryIsActive[entry] = active
            let delta = active ? 1 : -1
            globalFenwick.add(entry, delta)
            let slot = entryMetricSlot[entry]
            if slot >= 0 {
                let position = entryMetricPosition[entry]
                metricFenwicks[slot].add(position, delta)
                let sampledAt = entrySampledAt[entry]
                if let dayStart = currentDayStart, sampledAt < dayStart {
                    let day = calendar.startOfDay(for: sampledAt)
                    let minute = DeviationScoreEngine.minuteOfDay(sampledAt, calendar: calendar)
                    let ordinal = Int(day.timeIntervalSinceReferenceDate / 86_400)
                    let cell = minute / max(1, policy.cellMinutes)
                    let dayOffset = calendar.dateComponents([.day], from: day, to: dayStart).day ?? 0
                    let poolEntry = PreparedCellPool.Entry(
                        minute: minute,
                        value: observations[entryObservationIndex[entry]].value,
                        day: day,
                        dayOffset: dayOffset
                    )
                    for lookbackIndex in DeviationScoreEngine.lookbackOrder.indices
                    where sampledAt >= lookbackWindowStarts[lookbackIndex] {
                        let excluded = lookbackIndex == 0 ? mergedAllExclusions : mergedSevereExclusions
                        if !excluded.isEmpty, Prepared.contains(sampledAt, in: excluded) { continue }
                        let poolIndex = slot * 3 + lookbackIndex
                        if let pool = poolIndexes[poolIndex], !poolDirty[poolIndex] {
                            pool.update(entry: poolEntry, ordinal: ordinal, cell: cell, adding: active)
                        }
                    }
                }
            }
        }

        private func lowerBoundSampledAt(_ date: Date) -> Int {
            var low = 0
            var high = entrySampledAt.count
            while low < high {
                let mid = (low + high) / 2
                if entrySampledAt[mid] < date { low = mid + 1 } else { high = mid }
            }
            return low
        }

        private func upperBoundSampledAt(_ date: Date) -> Int {
            var low = 0
            var high = entrySampledAt.count
            while low < high {
                let mid = (low + high) / 2
                if entrySampledAt[mid] <= date { low = mid + 1 } else { high = mid }
            }
            return low
        }

        private func excludedObservationCount() -> Int {
            let merged = mergedAllExclusions
            guard !merged.isEmpty else { return 0 }
            var count = 0
            for interval in merged {
                let lower = lowerBoundSampledAt(interval.start)
                let upper = upperBoundSampledAt(interval.end)
                if upper > lower {
                    count += globalFenwick.rangeCount(lower, upper)
                }
            }
            return count
        }

        private func buildCellPool(slot: Int, lookbackIndex: Int) -> PreparedCellPool {
            let dayStart = currentDayStart ?? Date.distantPast
            let windowStart = lookbackWindowStarts[lookbackIndex]
            let excluded = lookbackIndex == 0 ? mergedAllExclusions : mergedSevereExclusions
            let cellMinutes = max(1, policy.cellMinutes)
            let cellCount = max(1, (1440 + cellMinutes - 1) / cellMinutes)
            var byOrdinal: [Int: [Int: [(minute: Int, value: Double, day: Date)]]] = [:]
            for entry in metricEntryIndices[slot] where entryIsActive[entry] {
                let observation = observations[entryObservationIndex[entry]]
                let sampledAt = observation.sampledAt
                guard sampledAt >= windowStart, sampledAt < dayStart else { continue }
                if !excluded.isEmpty, Prepared.contains(sampledAt, in: excluded) { continue }
                let day = calendar.startOfDay(for: sampledAt)
                let minute = DeviationScoreEngine.minuteOfDay(sampledAt, calendar: calendar)
                // 旧实现以这个截断后的日序数拼 composite key；正 UTC 偏移的 DST 后，
                // 相邻本地日会共享同一序数，不能仅按实际本地日分桶。
                let ordinal = Int(day.timeIntervalSinceReferenceDate / 86_400)
                byOrdinal[ordinal, default: [:]][minute / cellMinutes, default: []].append((minute, observation.value, day))
            }
            var dayOffsets: [Date: Int] = [:]
            let buckets = byOrdinal.keys.sorted().map { ordinal -> PreparedCellPool.OrdinalBucket in
                let cells = byOrdinal[ordinal] ?? [:]
                var bucket = PreparedCellPool.OrdinalBucket(ordinal: ordinal, cellCount: cellCount)
                for (cell, values) in cells {
                    let sortedEntries = values.sorted { left, right in
                        if left.minute != right.minute { return left.minute < right.minute }
                        if left.value != right.value { return left.value < right.value }
                        return left.day < right.day
                    }
                    let entries = sortedEntries.map { item -> PreparedCellPool.Entry in
                        let dayOffset: Int
                        if let cached = dayOffsets[item.day] {
                            dayOffset = cached
                        } else {
                            dayOffset = calendar.dateComponents([.day], from: item.day, to: dayStart).day ?? 0
                            dayOffsets[item.day] = dayOffset
                        }
                        return PreparedCellPool.Entry(
                            minute: item.minute,
                            value: item.value,
                            day: item.day,
                            dayOffset: dayOffset
                        )
                    }
                    bucket.entriesByCell[cell] = entries
                    var sortedValues = entries.map { $0.value }
                    sortedValues.sort()
                    bucket.valuesByCell[cell] = sortedValues
                    var counts: [Int: Int] = [:]
                    var mask = PreparedCellPool.DayMask()
                    for entry in entries {
                        counts[entry.dayOffset, default: 0] += 1
                        mask.insert(offset: entry.dayOffset)
                    }
                    bucket.dayCountsByCell[cell] = counts
                    bucket.dayMasksByCell[cell] = mask
                    bucket.fullCellMedian[cell] = DeviationScoreEngine.median(sortedValues)
                }
                return bucket
            }
            return PreparedCellPool(buckets: buckets, cellMinutes: cellMinutes)
        }

        private mutating func ensurePool(slot: Int, lookbackIndex: Int) -> PreparedCellPool {
            let index = slot * 3 + lookbackIndex
            if poolDirty[index] || poolIndexes[index] == nil {
                poolIndexes[index] = buildCellPool(slot: slot, lookbackIndex: lookbackIndex)
                poolDirty[index] = false
            }
            return poolIndexes[index]!
        }

        private mutating func windowStats(
            pool: PreparedCellPool,
            bandMinutes: Int,
            anchorMinute: Int,
            dayStart: Date
        ) -> PreparedWindowStats {
            let key = PreparedCellPool.StatsKey(bandMinutes: bandMinutes, anchorMinute: anchorMinute)
            if let cached = pool.statsCache[key] { return cached }
            let stats = computeWindowStats(pool: pool, bandMinutes: bandMinutes, anchorMinute: anchorMinute, dayStart: dayStart)
            pool.statsCache[key] = stats
            return stats
        }

        private func computeWindowStats(
            pool: PreparedCellPool,
            bandMinutes: Int,
            anchorMinute: Int,
            dayStart: Date
        ) -> PreparedWindowStats {
            let band = max(1, bandMinutes)
            let cellMinutes = pool.cellMinutes
            let width = band * 2
            var intervals: [(Int, Int)] = []
            if width >= 1440 {
                intervals = [(0, 1440)]
            } else {
                let lower = ((anchorMinute - band) % 1440 + 1440) % 1440
                if lower + width <= 1440 {
                    intervals = [(lower, lower + width)]
                } else {
                    intervals = [(lower, 1440), (0, lower + width - 1440)]
                }
            }

            var cellMedians: [Double] = []
            var validDays = PreparedCellPool.DayMask()
            for bucket in pool.buckets {
                for (lower, upper) in intervals where upper > lower {
                    let firstCell = lower / cellMinutes
                    let lastCell = (upper - 1) / cellMinutes
                    for cell in firstCell...lastCell {
                        guard let entries = bucket.entriesByCell[cell] else { continue }
                        let cellStart = cell * cellMinutes
                        let cellEnd = min(1440, (cell + 1) * cellMinutes)
                        let medianValue: Double?
                        if lower <= cellStart && cellEnd <= upper {
                            medianValue = bucket.fullCellMedian[cell]
                            validDays.formUnion(bucket.dayMasksByCell[cell])
                        } else {
                            var low = 0
                            var high = entries.count
                            while low < high {
                                let mid = (low + high) / 2
                                if entries[mid].minute < lower { low = mid + 1 } else { high = mid }
                            }
                            var first = low
                            var end = entries.count
                            while first < end {
                                let mid = (first + end) / 2
                                if entries[mid].minute < upper { first = mid + 1 } else { end = mid }
                            }
                            var values: [Double] = []
                            values.reserveCapacity(first - low)
                            var index = low
                            while index < first {
                                values.append(entries[index].value)
                                validDays.insert(offset: entries[index].dayOffset)
                                index += 1
                            }
                            medianValue = DeviationScoreEngine.median(values)
                        }
                        if let medianValue {
                            cellMedians.append(medianValue)
                        }
                    }
                }
            }
            let effectiveDayCount = validDays.count
            // dayOffset 就是 calendar.dateComponents([.day], from: day, to: dayStart).day，
            // 因而最早有效日对应的跨度就是最大偏移（非零时至少为 1）。
            let coverageSpan = validDays.maximumOffset.map { max(1, $0) } ?? 0
            let coverage = coverageSpan > 0 ? Double(effectiveDayCount) / Double(coverageSpan) : 0
            let medianValue = DeviationScoreEngine.medianInPlace(&cellMedians)
            let madValue: Double? = medianValue.map { m in
                for index in cellMedians.indices {
                    cellMedians[index] = abs(cellMedians[index] - m)
                }
                return DeviationScoreEngine.medianInPlace(&cellMedians) ?? 0
            }
            let dispersion: Double? = {
                guard let medianValue, let madValue, medianValue.isFinite, madValue.isFinite else { return nil }
                let absolute = abs(medianValue)
                guard absolute > 0 else { return nil }
                return 1.4826 * madValue / absolute
            }()
            return PreparedWindowStats(
                effectiveDayCount: effectiveDayCount,
                coverageSpan: coverageSpan,
                coverage: coverage,
                cellCount: cellMedians.count,
                median: medianValue,
                mad: madValue,
                relativeDispersion: dispersion
            )
        }

        private mutating func preparedMetricResult(slot: Int, asOf: Date, dayStart: Date) -> DeviationScoreMetricResult {
            let metric = judgmentMetrics[slot]
            let entries = metricEntryIndices[slot]
            let fenwick = metricFenwicks[slot]
            let total = fenwick.total()
            var latest: BaselineObservation?
            if total > 0 {
                let position = fenwick.kth(total)
                latest = observations[entryObservationIndex[entries[position]]]
            }
            let age = latest.map { asOf.timeIntervalSince($0.sampledAt) }
            let isFresh = age.map { $0 >= 0 && $0 <= policy.freshnessSeconds } ?? false
            let decay: Double? = !policy.usesSmoothHRVWeight && isFresh && age != nil
                ? pow(2, -(age! / 3600) / max(policy.decayHalfLifeHours, 0.000_001))
                : nil

            let sampledAts = metricSampledAt[slot]
            var low = 0
            var high = sampledAts.count
            while low < high {
                let mid = (low + high) / 2
                if asOf.timeIntervalSince(sampledAts[mid]) <= policy.freshnessSeconds {
                    high = mid
                } else {
                    low = mid + 1
                }
            }
            let freshSampleCount = total - fenwick.prefixCount(low)

            let anchorMinute = latest.map { DeviationScoreEngine.minuteOfDay($0.sampledAt, calendar: calendar) }
            var periods: [DeviationScorePeriod] = []
            periods.reserveCapacity(DeviationScoreEngine.lookbackOrder.count)
            for (lookbackIndex, lookback) in DeviationScoreEngine.lookbackOrder.enumerated() {
                guard policy.effectiveScoringLookbacks.contains(lookback) else { continue }
                let weight = policy.lookbackWeight(lookback)
                let candidates = DeviationScoreWindowTable.candidates(metric: metric, lookback: lookback)
                var attempts: [DeviationScoreWindow] = []
                if let latest, isFresh || (policy.usesSmoothHRVWeight && metric == .hrvSDNN), let anchorMinute {
                    let pool = ensurePool(slot: slot, lookbackIndex: lookbackIndex)
                    attempts.reserveCapacity(candidates.count)
                    for (index, candidate) in candidates.enumerated() {
                        let stats = windowStats(
                            pool: pool,
                            bandMinutes: candidate.bandMinutes,
                            anchorMinute: anchorMinute,
                            dayStart: dayStart
                        )
                        attempts.append(DeviationScoreEngine.makeWindow(
                            lookback: lookback,
                            candidateIndex: index,
                            candidate: candidate,
                            anchor: latest,
                            anchorMinute: anchorMinute,
                            windowStart: lookbackWindowStarts[lookbackIndex],
                            dayStart: dayStart,
                            effectiveDayCount: stats.effectiveDayCount,
                            coverageSpan: stats.coverageSpan,
                            coverage: stats.coverage,
                            cellCount: stats.cellCount,
                            medianValue: stats.median,
                            madValue: stats.mad,
                            dispersion: stats.relativeDispersion,
                            policy: policy
                        ))
                    }
                }
                let selectedIndex = attempts.firstIndex { $0.isUsable }
                let selected = selectedIndex.map { attempts[$0] }
                periods.append(DeviationScorePeriod(
                    lookback: lookback,
                    attempts: attempts,
                    selectedIndex: selectedIndex,
                    weight: weight,
                    normalizedWeight: nil,
                    score: selected?.score,
                    direction: selected?.direction,
                    contribution: nil,
                    failures: DeviationScoreEngine.orderedUnion(attempts.map(\.failures))
                ))
            }

            var shortTerm: DeviationScoreShortTermEvaluation?
            if policy.usesShortTermChangeScoring, let latest, let rule = policy.shortTermRule {
                let windowMinutes = metric == .heartRate ? rule.heartRateWindowMinutes : rule.hrvWindowMinutes
                let lower = latest.sampledAt.addingTimeInterval(-Double(windowMinutes) * 60)
                var from = 0
                var end = sampledAts.count
                while from < end {
                    let mid = (from + end) / 2
                    if sampledAts[mid] < lower { from = mid + 1 } else { end = mid }
                }
                var to = from
                end = sampledAts.count
                while to < end {
                    let mid = (to + end) / 2
                    if sampledAts[mid] < latest.sampledAt { to = mid + 1 } else { end = mid }
                }
                var accepted: [BaselineObservation] = []
                accepted.reserveCapacity(to - from)
                for position in from..<to {
                    let entry = entries[position]
                    if entryIsActive[entry] {
                        accepted.append(observations[entryObservationIndex[entry]])
                    }
                }
                shortTerm = DeviationScoreShortTermCalculator.evaluate(
                    metric: metric,
                    latest: latest,
                    periods: periods,
                    accepted: accepted,
                    calendar: calendar,
                    activeExclusions: activeExclusionIntervals,
                    policy: policy
                )
            }
            return DeviationScoreEngine.finalizeMetricResult(
                metric: metric,
                latest: latest,
                age: age,
                isFresh: isFresh,
                decay: decay,
                freshSampleCount: freshSampleCount,
                periods: periods,
                policy: policy,
                shortTerm: shortTerm
            )
        }
    }
}
