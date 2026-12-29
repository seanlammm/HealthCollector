import Foundation

public enum ShortTermReplayError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion
    case missingTimeZone
    case invalidTimeZone
    case emptyRulesVersion
}

/// 011r-2 纯数值规则。公开仅为 L1 边界复核，不参与线上路径。
public enum ShortTermReplayMath {
    /// 7 天(recent) 60%，30 天(primary) 40%；缺一个周期时仅用可得周期，不再归一。
    public static func weightedBaseline(recent: Double?, primary: Double?) -> Double? {
        switch (recent, primary) {
        case let (recent?, primary?) where recent.isFinite && primary.isFinite:
            return 0.6 * recent + 0.4 * primary
        case let (recent?, nil) where recent.isFinite: return recent
        case let (nil, primary?) where primary.isFinite: return primary
        default: return nil
        }
    }

    /// Δ=X−R，基线差=X−B；二者非零同号时 D=min(|Δ|, |X−B|)，否则 0。
    public static func directionalDeviation(value: Double, shortReference: Double, baselineMedian: Double) -> Double {
        guard value.isFinite, shortReference.isFinite, baselineMedian.isFinite else { return 0 }
        let deltaReference = value - shortReference
        let deltaBaseline = value - baselineMedian
        guard deltaReference != 0, deltaBaseline != 0,
              (deltaReference > 0) == (deltaBaseline > 0) else { return 0 }
        return min(abs(deltaReference), abs(deltaBaseline))
    }

    public static func shortTermScore(distance: Double, mad: Double) -> Double? {
        guard distance.isFinite, distance >= 0, mad.isFinite, mad > 0 else { return nil }
        let z = distance / (1.4826 * mad)
        guard z.isFinite else { return nil }
        let squared = z * z
        if !squared.isFinite { return 100 }
        let score = 100 * squared / (1 + squared)
        return score.isFinite ? score : nil
    }

    public static func metricRawScore(base: Double, shortScore: Double?, upsidePoints: Int) -> Double? {
        guard base.isFinite else { return nil }
        guard let shortScore else { return base }
        guard shortScore.isFinite else { return nil }
        let raw = base + Double(upsidePoints) * shortScore / 100
        return raw.isFinite ? raw : nil
    }

    public static func cappedMetricScore(raw: Double?) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        return raw > 100 ? 100 : raw
    }
}

/// 011r-2 候选离线回放。基线金标准直接复用现有 sanitized/assess；本引擎不写任何存储，
/// 不替换线上算法，也不产生通知或真实事件。所有阈值比较只用未舍入 Double。
public struct ShortTermReplayEngine {
    private static let freshnessSeconds: TimeInterval = 4 * 60 * 60
    private static let decayHalfLifeHours = 2.0
    private static let upsidePoints = [5, 10, 15]

    public static func replay(
        _ input: ShortTermReplayInput,
        timeZoneOverride: String? = nil
    ) throws -> ShortTermReplayReport {
        guard input.schemaVersion == 1 else { throw ShortTermReplayError.unsupportedSchemaVersion }
        guard !input.rulesVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ShortTermReplayError.emptyRulesVersion
        }
        guard let zoneID = timeZoneOverride ?? input.timeZone else { throw ShortTermReplayError.missingTimeZone }
        guard let timeZone = TimeZone(identifier: zoneID) else { throw ShortTermReplayError.invalidTimeZone }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let prepared = prepare(input)
        let exclusions = input.confirmedExclusions.map {
            BaselineExcludedInterval(id: $0.id, kind: $0.kind, start: $0.start, end: $0.end, confirmedAt: $0.confirmedAt)
        }
        let primary = aggregate(rows: prepared.primary, mode: .primaryObservedArrival, exclusions: exclusions, calendar: calendar)
        let simulated = aggregate(rows: prepared.missingArrivalSimulation, mode: .simulatedMissingArrival, exclusions: exclusions, calendar: calendar)
        let accounting = ShortTermReplayAccounting(
            inputRowCount: input.observations.count + input.undecodableObservationCount,
            primaryEligibleRowCount: prepared.primary.count,
            missingArrivalRowCount: prepared.missingArrivalSimulation.count,
            rejectedRowCount: prepared.rejected,
            arrivalBeforeSampleRowCount: prepared.arrivalBeforeSample,
            endedBeforeSampledRowCount: prepared.endedBeforeSampled,
            invalidRowCount: prepared.invalid + input.undecodableObservationCount
        )
        return ShortTermReplayReport(
            reportVersion: "011r2-short-term-replay-report-v1",
            inputSchemaVersion: input.schemaVersion,
            rulesVersion: input.rulesVersion,
            timeZoneIdentifier: timeZone.identifier,
            accounting: accounting,
            primary: primary,
            simulatedMissingArrival: simulated
        )
    }

    // MARK: - 输入分流（不输出原始行）

    private struct PreparedRow {
        let observation: BaselineObservation
        let eligibleAt: Date
        let metric: ShortTermReplayMetric
    }

    private struct PreparedInput {
        var primary: [PreparedRow] = []
        var missingArrivalSimulation: [PreparedRow] = []
        var rejected = 0
        var arrivalBeforeSample = 0
        var endedBeforeSampled = 0
        var invalid = 0
    }

    private static func prepare(_ input: ShortTermReplayInput) -> PreparedInput {
        var output = PreparedInput()
        for row in input.observations {
            let quality = row.quality ?? "accepted"
            guard quality == "accepted" || quality == "rejected" else {
                output.invalid += 1
                continue
            }
            if quality == "rejected" {
                output.rejected += 1
                continue
            }
            guard let metric = ShortTermReplayMetric(rawValue: row.metric),
                  let normalizedUnit = metric.baselineMetric.normalizedUnit(row.unit),
                  row.value.isFinite else {
                output.invalid += 1
                continue
            }
            let ended = row.sampleEndedAt ?? row.sampledAt
            guard ended >= row.sampledAt else {
                output.endedBeforeSampled += 1
                continue
            }
            if let arrival = row.arrivalAt, arrival < row.sampledAt {
                output.arrivalBeforeSample += 1
                continue
            }
            let arrival = row.arrivalAt ?? row.sampledAt
            let observation = BaselineObservation(
                id: row.id,
                metric: metric.baselineMetric,
                value: row.value,
                unit: normalizedUnit,
                sampledAt: row.sampledAt,
                sampleEndedAt: ended,
                arrivalAt: arrival,
                quality: .accepted
            )
            let prepared = PreparedRow(
                observation: observation,
                eligibleAt: max(arrival, ended),
                metric: metric
            )
            if row.arrivalAt == nil {
                output.missingArrivalSimulation.append(prepared)
            } else {
                output.primary.append(prepared)
            }
        }
        return output
    }

    // MARK: - 评估结构（仅内存，不进入报告 JSON）

    private struct WindowEvaluation {
        let referenceCount: Int
        let thresholdMet: Bool
        let hasBaseline: Bool
        let shortScore: Double?
    }

    private struct MetricEvaluation {
        let metric: ShortTermReplayMetric
        let base: Double?
        let isFresh: Bool
        let decay: Double?
        let windows: [Int: WindowEvaluation]
    }

    private struct SinglePoint {
        let time: Date
        let metric: ShortTermReplayMetric
        let evaluation: MetricEvaluation
    }

    private struct CompositePoint {
        let time: Date
        let baseOverall: Double?
        let r1Score: Double?
        let r1Band: DeviationScoreBand?
        let finals: [Int: Double]
        let compositeScored: Bool
    }

    private struct AnchorKey: Equatable {
        let sampledAt: Date
        let id: String
        init(_ observation: BaselineObservation) {
            sampledAt = observation.sampledAt
            id = observation.id
        }
    }

    // MARK: - 事件与聚合

    private static func aggregate(
        rows inputRows: [PreparedRow],
        mode: ShortTermReplayEvaluationMode,
        exclusions: [BaselineExcludedInterval],
        calendar: Calendar
    ) -> ShortTermReplayAggregate {
        let ordered = inputRows.sorted {
            if $0.eligibleAt != $1.eligibleAt { return $0.eligibleAt < $1.eligibleAt }
            if $0.observation.sampledAt != $1.observation.sampledAt { return $0.observation.sampledAt < $1.observation.sampledAt }
            return $0.observation.id < $1.observation.id
        }
        var visible: [BaselineObservation] = []
        var previousAnchors: [ShortTermReplayMetric: AnchorKey] = [:]
        var singlePoints: [SinglePoint] = []
        var compositePoints: [CompositePoint] = []
        var cursor = 0

        while cursor < ordered.count {
            let time = ordered[cursor].eligibleAt
            while cursor < ordered.count, ordered[cursor].eligibleAt == time {
                visible.append(ordered[cursor].observation)
                cursor += 1
            }
            let canonical = DeviationScoreEngine.sanitized(visible, asOf: time)
            var latest: [ShortTermReplayMetric: BaselineObservation] = [:]
            for metric in ShortTermReplayMetric.allCases {
                if let sample = canonical.last(where: { $0.metric == metric.baselineMetric }) {
                    latest[metric] = sample
                }
            }
            var newJudgments: [ShortTermReplayMetric] = []
            for metric in ShortTermReplayMetric.allCases {
                let current = latest[metric]
                let old = previousAnchors[metric]
                let currentKey = current.map(AnchorKey.init)
                previousAnchors[metric] = currentKey
                guard let sample = current, currentKey != old else { continue }
                let age = time.timeIntervalSince(sample.sampledAt)
                if age >= 0, age <= freshnessSeconds {
                    newJudgments.append(metric)
                }
            }
            guard !newJudgments.isEmpty else { continue }

            // 011r-2 候选单项实验保留固定规则评估；r1 对照必须使用现行线上评分，
            // 同一批可见输入才能与现行引擎得到相同分档。
            let assessment = DeviationScoreEngine.assess(
                observations: visible,
                asOf: time,
                calendar: calendar,
                confirmedExclusions: exclusions,
                policy: .candidateV1
            )
            let r1Assessment = DeviationScoreEngine.assess(
                observations: visible,
                asOf: time,
                calendar: calendar,
                confirmedExclusions: exclusions,
                policy: .current
            )
            var evaluations: [ShortTermReplayMetric: MetricEvaluation] = [:]
            for metric in ShortTermReplayMetric.allCases {
                guard let anchor = latest[metric] else { continue }
                evaluations[metric] = evaluateMetric(
                    metric: metric,
                    assessment: assessment,
                    canonical: canonical,
                    anchor: anchor,
                    calendar: calendar,
                    exclusions: exclusions
                )
            }
            for metric in newJudgments {
                if let evaluation = evaluations[metric] {
                    singlePoints.append(SinglePoint(time: time, metric: metric, evaluation: evaluation))
                }
            }

            var usedWeight = 0.0
            var weightedBase = 0.0
            var weightedFinals: [Int: Double] = [:]
            for gain in upsidePoints { weightedFinals[gain] = 0.0 }
            var scored = false
            for metric in ShortTermReplayMetric.allCases {
                guard let evaluation = evaluations[metric], evaluation.isFresh,
                      let base = evaluation.base, let decay = evaluation.decay else { continue }
                let weight = DeviationScorePolicy.candidateV1.metricWeight(metric.baselineMetric) * decay
                guard weight > 0, weight.isFinite else { continue }
                usedWeight += weight
                weightedBase += weight * base
                for gain in upsidePoints {
                    weightedFinals[gain, default: 0] += weight * metricScore(base: base, evaluation: evaluation, gain: gain).final
                }
            }
            let finals: [Int: Double]
            let baseOverall: Double?
            if usedWeight > 0, usedWeight.isFinite {
                scored = true
                baseOverall = weightedBase / usedWeight
                finals = weightedFinals.mapValues { $0 / usedWeight }
            } else {
                baseOverall = nil
                finals = [:]
            }
            compositePoints.append(CompositePoint(
                time: time,
                baseOverall: baseOverall,
                r1Score: r1Assessment.score,
                r1Band: r1Assessment.band,
                finals: finals,
                compositeScored: scored
            ))
        }

        let activeAtEndCount: Int
        if let lastTime = compositePoints.last?.time {
            activeAtEndCount = exclusions.filter { $0.confirmedAt <= lastTime && $0.start <= lastTime && $0.start <= $0.end }.count
        } else {
            activeAtEndCount = 0
        }
        let metrics = ShortTermReplayMetric.allCases.map { metric in
            summarizeMetric(metric, points: singlePoints.filter { $0.metric == metric })
        }
        let compositeSummary = summarizeComposite(compositePoints)
        let upside = upsidePoints.map { summarizeUpside(gain: $0, single: singlePoints, composite: compositePoints) }
        let candidates = summarizeCandidates(compositePoints)
        return ShortTermReplayAggregate(
            mode: mode,
            isSimulated: mode == .simulatedMissingArrival,
            rowCount: inputRows.count,
            activeExclusionCount: activeAtEndCount,
            metrics: metrics,
            composite: compositeSummary,
            upside: upside,
            candidates: candidates
        )
    }

    // MARK: - 短期评估（仅首选窗进入主分数，其余窗仅汇总）

    private static func evaluateMetric(
        metric: ShortTermReplayMetric,
        assessment: DeviationScoreAssessment,
        canonical: [BaselineObservation],
        anchor: BaselineObservation,
        calendar: Calendar,
        exclusions: [BaselineExcludedInterval]
    ) -> MetricEvaluation {
        guard let result = assessment.metricResult(for: metric.baselineMetric) else {
            return MetricEvaluation(metric: metric, base: nil, isFresh: false, decay: nil, windows: [:])
        }
        let base = ShortTermReplayMath.weightedBaseline(
            recent: result.period(.recent)?.score,
            primary: result.period(.primary)?.score
        )
        // B and MAD are an atomic pair. A primary window is usable only when both values
        // are finite and MAD is positive; otherwise try the complete recent pair.
        let candidates = [result.period(.primary)?.selectedWindow, result.period(.recent)?.selectedWindow].compactMap { $0 }
        let baselineWindow = candidates.first { window in
            guard let median = window.median, let mad = window.mad else { return false }
            return median.isFinite && mad.isFinite && mad > 0
        }
        let baselineMedian = baselineWindow?.median
        let mad = baselineWindow?.mad
        let hasBaseline = baselineWindow != nil
        // Exclusions become knowable at confirmation time A. Follow the same active-interval
        // admission as assess(), and exclude all confirmed context from acute references.
        let activeExclusions = exclusions.filter {
            $0.confirmedAt <= assessment.asOf && $0.start <= $0.end && $0.start <= assessment.asOf
        }
        let samples = canonical.filter { sample in
            sample.metric == metric.baselineMetric
                && sample.sampledAt >= anchor.sampledAt.addingTimeInterval(-360 * 60)
                && sample.sampledAt < anchor.sampledAt
                && !activeExclusions.contains(where: { exclusion in exclusion.contains(sample.sampledAt) })
        }
        var windows: [Int: WindowEvaluation] = [:]
        for minutes in metric.windowMinutes {
            let lower = anchor.sampledAt.addingTimeInterval(-Double(minutes * 60))
            let inWindow = samples.filter { $0.sampledAt >= lower && $0.sampledAt < anchor.sampledAt }
            let reference: Double
            let referenceCount: Int
            if metric == .heartRate {
                let grouped = Dictionary(grouping: inWindow) { sample -> HeartRateCellKey in
                    let dayStart = calendar.startOfDay(for: sample.sampledAt)
                    let index = Int(floor(sample.sampledAt.timeIntervalSince(dayStart) / 300.0))
                    return HeartRateCellKey(dayStart: dayStart, index: index)
                }
                let cellMedians = grouped.values.map { median($0.map(\.value)) }.sorted()
                referenceCount = cellMedians.count
                reference = median(cellMedians)
            } else {
                let values = inWindow.map(\.value).sorted()
                referenceCount = values.count
                reference = median(values)
            }
            let thresholdMet = metric == .heartRate ? referenceCount >= 3 : referenceCount >= 1
            var shortScore: Double?
            if hasBaseline, thresholdMet, let baselineMedian, let mad {
                let d = ShortTermReplayMath.directionalDeviation(
                    value: anchor.value, shortReference: reference, baselineMedian: baselineMedian
                )
                shortScore = ShortTermReplayMath.shortTermScore(distance: d, mad: mad)
            }
            windows[minutes] = WindowEvaluation(
                referenceCount: referenceCount,
                thresholdMet: thresholdMet,
                hasBaseline: hasBaseline,
                shortScore: shortScore
            )
        }
        return MetricEvaluation(
            metric: metric,
            base: base,
            isFresh: result.isFresh,
            decay: result.decayFactor,
            windows: windows
        )
    }

    private struct HeartRateCellKey: Hashable {
        let dayStart: Date
        let index: Int
    }

    private struct MetricScore {
        let raw: Double
        let final: Double
    }

    private static func metricScore(base: Double, evaluation: MetricEvaluation, gain: Int) -> MetricScore {
        let preferred = evaluation.windows[evaluation.metric.preferredWindowMinutes]
        let raw = ShortTermReplayMath.metricRawScore(base: base, shortScore: preferred?.shortScore, upsidePoints: gain) ?? base
        let final = ShortTermReplayMath.cappedMetricScore(raw: raw) ?? base
        return MetricScore(raw: raw, final: final)
    }

    // MARK: - 汇总

    private static func summarizeMetric(_ metric: ShortTermReplayMetric, points: [SinglePoint]) -> ShortTermReplayMetricSummary {
        let total = points.count
        let windows = metric.windowMinutes.map { minutes -> ShortTermReplayWindowSummary in
            var thresholdMet = 0
            var scored = 0
            var validZero = 0
            var baselineUnavailable = 0
            var insufficient = 0
            var zero = 0, one = 0, two = 0, threePlus = 0
            var singleReference = 0
            for point in points {
                guard let window = point.evaluation.windows[minutes] else { continue }
                if window.thresholdMet { thresholdMet += 1 }
                if window.referenceCount == 0 { zero += 1 }
                else if window.referenceCount == 1 { one += 1 }
                else if window.referenceCount == 2 { two += 1 }
                else { threePlus += 1 }
                if metric == .hrvSDNN, window.referenceCount == 1 { singleReference += 1 }
                if let short = window.shortScore {
                    scored += 1
                    if short == 0 { validZero += 1 }
                } else if window.hasBaseline, !window.thresholdMet {
                    insufficient += 1
                } else {
                    baselineUnavailable += 1
                }
            }
            let reasons = [
                ShortTermReplayReasonCount(reason: .baselineUnavailable, count: baselineUnavailable, rate: rate(baselineUnavailable, total)),
                ShortTermReplayReasonCount(reason: .insufficientReference, count: insufficient, rate: rate(insufficient, total)),
            ]
            return ShortTermReplayWindowSummary(
                windowMinutes: minutes,
                isPreferred: minutes == metric.preferredWindowMinutes,
                judgmentPointCount: total,
                thresholdMetCount: thresholdMet,
                thresholdMetRate: rate(thresholdMet, total),
                shortTermScoredCount: scored,
                validZeroShortScoreCount: validZero,
                missingReasons: reasons,
                referenceCountDistribution: .init(zero: zero, one: one, two: two, threeOrMore: threePlus, total: total),
                singleReferenceCount: singleReference
            )
        }
        return ShortTermReplayMetricSummary(metric: metric, preferredWindowMinutes: metric.preferredWindowMinutes, judgmentPointCount: total, windows: windows)
    }

    private static func summarizeComposite(_ points: [CompositePoint]) -> ShortTermReplayCompositeSummary {
        let total = points.count
        var r1Below = 0, r1Mid = 0, r1High = 0, r1Scored = 0
        for point in points {
            if let score = point.r1Score {
                r1Scored += 1
                if score >= 80 { r1High += 1 }
                else if score >= 60 { r1Mid += 1 }
                else { r1Below += 1 }
            }
        }
        let scored = points.filter { $0.compositeScored }.count
        return ShortTermReplayCompositeSummary(
            judgmentPointCount: total,
            scoredCount: scored,
            scoredRate: rate(scored, total),
            r1ScoredCount: r1Scored,
            r1ScoredRate: rate(r1Scored, total),
            r1ScoreDistribution: .init(below60: r1Below, from60ToUnder80: r1Mid, atLeast80: r1High, total: r1Scored)
        )
    }

    private static func summarizeUpside(gain: Int, single: [SinglePoint], composite: [CompositePoint]) -> ShortTermReplayUpsideSummary {
        var singleScored = 0, capped = 0, rawOver100 = 0
        for point in single {
            guard let base = point.evaluation.base else { continue }
            singleScored += 1
            let result = metricScore(base: base, evaluation: point.evaluation, gain: gain)
            if result.raw > 100 { rawOver100 += 1 }
            if result.raw > 100 && result.final == 100 { capped += 1 }
        }
        var below = 0, mid = 0, high = 0, scored = 0
        var crossed60 = 0, crossed80 = 0
        for point in composite {
            guard let final = point.finals[gain] else { continue }
            scored += 1
            if final >= 80 { high += 1 }
            else if final >= 60 { mid += 1 }
            else { below += 1 }
            if let base = point.baseOverall {
                if base < 60, final >= 60 { crossed60 += 1 }
                if base < 80, final >= 80 { crossed80 += 1 }
            }
        }
        return ShortTermReplayUpsideSummary(
            upsidePoints: gain,
            singleMetricScoredCount: singleScored,
            singleMetricCappedCount: capped,
            singleMetricRawScoreOver100Count: rawOver100,
            singleMetricCapRate: rate(capped, singleScored),
            compositeScoredCount: scored,
            compositeScoreDistribution: .init(below60: below, from60ToUnder80: mid, atLeast80: high, total: scored),
            threshold60CrossingCount: crossed60,
            threshold80CrossingCount: crossed80
        )
    }

    private static func summarizeCandidates(_ points: [CompositePoint]) -> [ShortTermReplayCandidateSummary] {
        var output: [ShortTermReplayCandidateSummary] = []
        for gain in upsidePoints {
            var crossing = 0, sustained = 0, recovery = 0
            var active = false
            for point in points {
                guard let score = point.finals[gain] else {
                    active = false
                    continue
                }
                if score >= 80 {
                    if !active {
                        if let base = point.baseOverall, base >= 80 { sustained += 1 }
                        else { crossing += 1 }
                    }
                    active = true
                } else {
                    if active, score < 60 { recovery += 1 }
                    active = false
                }
            }
            let variant: ShortTermReplayCandidateVariant = gain == 5 ? .u5 : (gain == 10 ? .u10 : .u15)
            output.append(ShortTermReplayCandidateSummary(
                variant: variant,
                shortTermCrossingCount: crossing,
                sustainedBaseCount: sustained,
                existingR1Count: 0,
                recoverySignalCount: recovery,
                totalCount: crossing + sustained + recovery
            ))
        }
        var existingR1 = 0, r1Recovery = 0
        var active = false
        for point in points {
            guard let score = point.r1Score, let band = point.r1Band else {
                active = false
                continue
            }
            if band == .obvious {
                if !active { existingR1 += 1 }
                active = true
            } else {
                if active, score < 60 { r1Recovery += 1 }
                active = false
            }
        }
        output.append(ShortTermReplayCandidateSummary(
            variant: .r1,
            shortTermCrossingCount: 0,
            sustainedBaseCount: 0,
            existingR1Count: existingR1,
            recoverySignalCount: r1Recovery,
            totalCount: existingR1 + r1Recovery
        ))
        return output
    }

    private static func rate(_ count: Int, _ total: Int) -> Double? {
        guard total > 0 else { return nil }
        return Double(count) / Double(total)
    }

    private static func median(_ sortedValues: [Double]) -> Double {
        guard !sortedValues.isEmpty else { return .nan }
        let middle = sortedValues.count / 2
        if sortedValues.count.isMultiple(of: 2) {
            return (sortedValues[middle - 1] + sortedValues[middle]) / 2
        }
        return sortedValues[middle]
    }
}
