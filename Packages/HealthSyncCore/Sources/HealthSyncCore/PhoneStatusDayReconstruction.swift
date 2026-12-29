import Foundation

/// 011h-1：从本地当天 00:00 到本次查看时刻，按各时点当时可见的样本、基线、有效期重建全天状态。
/// 不是把“现在的评估”铺回全天；也绝不把尚未计算的区间记作缺测。
public struct PhoneStatusDayMetricSummary: Codable, Equatable, Sendable {
    public let metric: BaselineMetric
    public let sampleCount: Int
    public let firstValue: Double?
    public let firstSampledAt: Date?
    public let latestValue: Double?
    public let latestSampledAt: Date?
    /// 最近值减首次值；只有一条样本时不判断“变化”。
    public let change: Double?
    public let unit: String

    public init(
        metric: BaselineMetric,
        sampleCount: Int,
        firstValue: Double?,
        firstSampledAt: Date?,
        latestValue: Double?,
        latestSampledAt: Date?,
        change: Double?,
        unit: String
    ) {
        self.metric = metric
        self.sampleCount = sampleCount
        self.firstValue = firstValue
        self.firstSampledAt = firstSampledAt
        self.latestValue = latestValue
        self.latestSampledAt = latestSampledAt
        self.change = change
        self.unit = unit
    }

    public var changeFraction: Double? {
        guard let change, let firstValue, firstValue != 0 else { return nil }
        return change / firstValue
    }
}

/// 当日（按窗口裁剪后的）明显偏离事件。跨日仍持续的事件单列，不混入“当日新开”。
public struct PhoneStatusDayDeviationEvent: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    /// 该事件开始证据的采样时刻（可能早于当天 00:00）。
    public let evidenceStartedAt: Date
    /// 原始结束观察时刻；nil 表示本次查看时刻仍进行中。
    public let endedAt: Date?
    public let windowStart: Date
    public let windowEnd: Date
    public let direction: BaselineDirection
    /// nil 表示没有可对应的急性证据，界面显示“无法核实”，不猜触发指标。
    public let triggerMetrics: [BaselineMetric]?
    public let endReason: DeviationEpisodeEndReason?
    public let isCarriedIn: Bool
    /// 011r-3：实时运行与历史回放各自产生事件；旧记录没有该字段。
    public let source: DeviationEpisodeSource?
    /// 011r-3：证据中断区间（跨日时仍为完整区间，展示与统计须先按窗口裁剪）。
    public let evidenceInterruptions: [DeviationEvidenceInterruption]?

    public init(
        id: String,
        evidenceStartedAt: Date,
        endedAt: Date?,
        windowStart: Date,
        windowEnd: Date,
        direction: BaselineDirection,
        triggerMetrics: [BaselineMetric]?,
        endReason: DeviationEpisodeEndReason?,
        isCarriedIn: Bool,
        source: DeviationEpisodeSource? = nil,
        evidenceInterruptions: [DeviationEvidenceInterruption]? = nil
    ) {
        self.id = id
        self.evidenceStartedAt = evidenceStartedAt
        self.endedAt = endedAt
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.direction = direction
        self.triggerMetrics = triggerMetrics
        self.endReason = endReason
        self.isCarriedIn = isCarriedIn
        self.source = source
        self.evidenceInterruptions = evidenceInterruptions
    }

    public var clippedStart: Date { max(evidenceStartedAt, windowStart) }
    public var clippedEnd: Date { min(endedAt ?? windowEnd, windowEnd) }
    public var spanSeconds: TimeInterval { max(0, clippedEnd.timeIntervalSince(clippedStart)) }
    public var isOngoing: Bool { endedAt == nil }

    /// 011r-3：展示用证据中断按查看窗口裁剪；跨日延续只显示窗口内交集，
    /// 原本仍未结束的中断仍保留无终点，窗口内尚未到达的标记不提前显示。
    public func clippedEvidenceInterruptions(asOf: Date? = nil) -> [DeviationEvidenceInterruption] {
        let upperLimit = max(windowStart, min(asOf ?? windowEnd, windowEnd))
        return (evidenceInterruptions ?? []).compactMap { interruption in
            let start = max(interruption.startedAt, windowStart)
            let upper = min(interruption.endedAt ?? upperLimit, upperLimit)
            guard upper > start else { return nil }
            let clippedEnd = interruption.endedAt == nil ? nil : upper
            let markedAt = interruption.markedAt.flatMap { $0 <= upperLimit ? $0 : nil }
            return DeviationEvidenceInterruption(startedAt: start, markedAt: markedAt, endedAt: clippedEnd)
        }
    }

    /// 011r-3：该事件在窗口内的证据中断并集秒数；尚在标记中的中断计到 asOf（且不越过窗口末端）。
    public func evidenceInterruptionSeconds(asOf: Date) -> TimeInterval {
        let ranges: [(Date, Date)] = (evidenceInterruptions ?? []).compactMap { interruption in
            let start = max(interruption.startedAt, windowStart)
            let end = min(interruption.endedAt ?? min(asOf, windowEnd), windowEnd)
            return end > start ? (start, end) : nil
        }
        let sorted = ranges.sorted { $0.0 < $1.0 }
        guard var currentStart = sorted.first?.0, var currentEnd = sorted.first?.1 else { return 0 }
        var total: TimeInterval = 0
        for (start, end) in sorted.dropFirst() {
            if start <= currentEnd {
                currentEnd = max(currentEnd, end)
            } else {
                total += currentEnd.timeIntervalSince(currentStart)
                currentStart = start
                currentEnd = end
            }
        }
        return total + currentEnd.timeIntervalSince(currentStart)
    }
}

public struct PhoneStatusDayReconstruction: Codable, Equatable, Sendable {
    public let windowStart: Date
    public let windowEnd: Date
    public let intervals: [PhoneStatusObservationInterval]
    /// 明确没有完成重建的时长；与缺测、证据不足互斥，不进入三档占比分母。
    public let uncomputedSeconds: TimeInterval
    public let isComplete: Bool
    public let evaluatedSegmentCount: Int
    public let metricSummaries: [PhoneStatusDayMetricSummary]
    public let deviationEvents: [PhoneStatusDayDeviationEvent]
    /// 由当天从零回放产生的事件（供时间线使用）。
    public let episodes: [DeviationEpisode]

    public init(
        windowStart: Date,
        windowEnd: Date,
        intervals: [PhoneStatusObservationInterval],
        uncomputedSeconds: TimeInterval,
        isComplete: Bool,
        evaluatedSegmentCount: Int,
        metricSummaries: [PhoneStatusDayMetricSummary],
        deviationEvents: [PhoneStatusDayDeviationEvent],
        episodes: [DeviationEpisode]
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.intervals = intervals
        self.uncomputedSeconds = uncomputedSeconds
        self.isComplete = isComplete
        self.evaluatedSegmentCount = evaluatedSegmentCount
        self.metricSummaries = metricSummaries
        self.deviationEvents = deviationEvents
        self.episodes = episodes
    }

    public var newObviousEpisodeCount: Int {
        deviationEvents.filter { !$0.isCarriedIn }.count
    }

    public var carriedInEpisodeCount: Int {
        deviationEvents.filter { $0.isCarriedIn }.count
    }

    /// 当日新开明显偏离事件的跨度并集；与有效“明显偏离”状态秒数分开统计。
    public var newEpisodeSpanSeconds: TimeInterval {
        Self.unionSeconds(deviationEvents.filter { !$0.isCarriedIn }.map { ($0.clippedStart, $0.clippedEnd) })
    }

    public var carriedInEpisodeSpanSeconds: TimeInterval {
        Self.unionSeconds(deviationEvents.filter { $0.isCarriedIn }.map { ($0.clippedStart, $0.clippedEnd) })
    }

    private static func unionSeconds(_ ranges: [(Date, Date)]) -> TimeInterval {
        let sorted = ranges.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        guard var currentStart = sorted.first?.0, var currentEnd = sorted.first?.1 else { return 0 }
        var total: TimeInterval = 0
        for (start, end) in sorted.dropFirst() {
            if start <= currentEnd {
                currentEnd = max(currentEnd, end)
            } else {
                total += currentEnd.timeIntervalSince(currentStart)
                currentStart = start
                currentEnd = end
            }
        }
        return total + currentEnd.timeIntervalSince(currentStart)
    }
}

public enum PhoneStatusDayReconstructionBuilder {
    public static let defaultMaxEvaluatedSegments = 4096

    /// 把本地当天从 00:00 到查看时刻切成对齐的 60 秒网格（另加基线输入变化时点），
    /// 对每段中点作一次当时判定。网格与样本量无关，避免 33 万条样本时按事件边界
    /// 爆炸到数千个分段；急性样本仍按各中点当时的有效期、到达时间与基线重建。
    /// 基线输入（迟到输入、已确认排除、唤醒锚点）改变时重建，其余分段复用并推进 asOf。
    /// 缺测口径：没有新鲜合格的急性读数（旧版只有 noFreshAcuteMetric；011r-1 区分过期/缺测/基线不足）。
    static func isMissingAcute(_ reason: DeviationAbstentionReason?) -> Bool {
        switch reason {
        case .noFreshAcuteMetric, .staleReading, .missingReading: return true
        default: return false
        }
    }

    public static func build(
        observations: [BaselineObservation],
        asOf: Date,
        calendar: Calendar = .current,
        baselinePolicy: BaselinePolicy = .candidateV1,
        deviationPolicy: DeviationPolicy = .candidateV1,
        wakeAnchors: [BaselineWakeAnchor] = [],
        confirmedExclusions: [BaselineExcludedInterval] = [],
        scorePolicy: DeviationScorePolicy = .current,
        evaluationStrideSeconds: TimeInterval = 60,
        maxEvaluatedSegments: Int = PhoneStatusDayReconstructionBuilder.defaultMaxEvaluatedSegments,
        /// T-011-11 (DEF-011-003)：每日回顾查看历史自然日时，指定窗口起点；nil 沿用「当天 00:00 到 asOf」。
        dayStart: Date? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> PhoneStatusDayReconstruction {
        let windowStart = dayStart ?? calendar.startOfDay(for: asOf)
        let windowEnd = asOf
        let emptySummaries = DeviationDetector.dailyReviewSummaryMetrics.map { metric in
            PhoneStatusDayMetricSummary(
                metric: metric, sampleCount: 0,
                firstValue: nil, firstSampledAt: nil,
                latestValue: nil, latestSampledAt: nil,
                change: nil, unit: metric.canonicalUnit
            )
        }
        guard windowEnd > windowStart else {
            return PhoneStatusDayReconstruction(
                windowStart: windowStart, windowEnd: windowEnd, intervals: [],
                uncomputedSeconds: 0, isComplete: true, evaluatedSegmentCount: 0,
                metricSummaries: emptySummaries, deviationEvents: [], episodes: []
            )
        }
        func discardedCancelled() -> PhoneStatusDayReconstruction {
            PhoneStatusDayReconstruction(
                windowStart: windowStart, windowEnd: windowEnd, intervals: [],
                uncomputedSeconds: windowEnd.timeIntervalSince(windowStart), isComplete: false,
                evaluatedSegmentCount: 0, metricSummaries: emptySummaries,
                deviationEvents: [], episodes: []
            )
        }
        if shouldCancel() { return discardedCancelled() }

        let acuteMetrics = Set(DeviationDetector.dailyReviewSummaryMetrics)
        let usableAcute = observations.filter { observation in
            acuteMetrics.contains(observation.metric)
                && observation.quality == .accepted && observation.value.isFinite
                && observation.sampleEndedAt >= observation.sampledAt
                && observation.metric.normalizedUnit(observation.unit) == observation.metric.canonicalUnit
        }
        let usableBaseline = observations.filter { observation in
            observation.quality == .accepted && observation.value.isFinite
                && observation.sampleEndedAt >= observation.sampledAt
                && observation.metric.normalizedUnit(observation.unit) != nil
        }
        let maxFreshness = DeviationDetector.dailyReviewSummaryMetrics
            .map { deviationPolicy.freshnessWindowSeconds(for: $0) }.max() ?? 0
        // 011h-1：只有查看窗口开始前一个有效期内的急性样本才会参与任意时点判定。
        // 先把 90 天历史缩到这个小时级小池，避免每个分段反复扫描全部 33 万条样本。
        let acutePool = usableAcute.filter {
            $0.sampledAt >= windowStart.addingTimeInterval(-maxFreshness) && $0.sampledAt <= windowEnd
        }.sorted(by: DeviationDetector.sampleComesBefore)
        if shouldCancel() { return discardedCancelled() }

        let stride = max(1, evaluationStrideSeconds)
        var boundaries: Set<Date> = [windowStart]
        var gridCursor = windowStart.addingTimeInterval(stride)
        while gridCursor < windowEnd {
            boundaries.insert(gridCursor)
            gridCursor = gridCursor.addingTimeInterval(stride)
        }
        var baselineBoundaries: Set<Date> = []
        for observation in usableBaseline where observation.sampledAt < windowStart {
            let visibleAt = max(observation.sampledAt, max(observation.sampleEndedAt, observation.arrivalAt))
            if visibleAt > windowStart && visibleAt < windowEnd {
                boundaries.insert(visibleAt)
                baselineBoundaries.insert(visibleAt)
            }
        }
        for exclusion in confirmedExclusions {
            let at = exclusion.confirmedAt
            if at > windowStart && at < windowEnd {
                boundaries.insert(at)
                baselineBoundaries.insert(at)
            }
        }
        for anchor in wakeAnchors {
            for at in [anchor.confirmedAt, anchor.wakeAt] where at > windowStart && at < windowEnd {
                boundaries.insert(at)
                baselineBoundaries.insert(at)
            }
        }
        if shouldCancel() { return discardedCancelled() }

        let ordered = boundaries.sorted()
        let limit = max(1, maxEvaluatedSegments)
        var tracker = DeviationEpisodeTracker(source: .historyReconstruction)
        var intervals: [PhoneStatusObservationInterval] = []
        var evaluated = 0
        var stoppedAt = windowEnd
        var didHitLimit = false
        // DEF-011-026：分段评估共用同一份观测快照。Prepared 只在观测/排除实际可见或
        // 日界线变化时推进状态，窗口统计按（分钟锚点, band）缓存；每段仍以各自的
        // midpoint 重算新鲜度、衰减权重与分档，输出与逐段全量 assess 等价。
        // 延后到首个待评估段且通过取消检查后再构建，取消时不支付排序/索引成本。
        var prepared: DeviationScoreEngine.Prepared?

        for index in 0..<ordered.count {
            if shouldCancel() { return discardedCancelled() }
            let boundary = ordered[index]
            guard boundary < windowEnd else { break }
            let nextBoundary = index + 1 < ordered.count ? ordered[index + 1] : windowEnd
            guard nextBoundary > boundary else { continue }
            if evaluated >= limit {
                didHitLimit = true
                stoppedAt = boundary
                break
            }
            let midpoint = boundary.addingTimeInterval(nextBoundary.timeIntervalSince(boundary) / 2)
            // 011r-1：每个分段按当时的已到达观测重算六项动态基线与综合分。
            // 之前已确认的运动排除区间只在其 confirmedAt <= midpoint 时生效。
            if prepared == nil {
                prepared = DeviationScoreEngine.Prepared(
                    observations: observations,
                    calendar: calendar,
                    confirmedExclusions: confirmedExclusions,
                    policy: scorePolicy
                )
            }
            let assessment = DeviationDetector.assessment(
                from: prepared!.assess(asOf: midpoint),
                evaluationAsOf: midpoint
            )
            _ = tracker.consume(assessment)
            evaluated += 1
            if assessment.status != .abstained || !isMissingAcute(assessment.abstentionReason) {
                intervals.append(PhoneStatusObservationInterval(start: boundary, end: nextBoundary, status: assessment.status))
            } else {
                // 无新鲜急性证据的早段是缺测；保留既有口径：紧邻查看时刻的 15 分钟仍记
                // “证据不足”，而不是把查看前刚评估过的这段时间也并入缺测。
                let immediateStart = windowEnd.addingTimeInterval(-deviationPolicy.immediateWindowSeconds)
                let abstainedStart = max(boundary, immediateStart)
                if abstainedStart < nextBoundary {
                    intervals.append(PhoneStatusObservationInterval(
                        start: abstainedStart, end: nextBoundary, status: .abstained
                    ))
                }
            }
        }
        if shouldCancel() { return discardedCancelled() }

        let uncomputed = didHitLimit ? max(0, windowEnd.timeIntervalSince(stoppedAt)) : 0
        // 到达分段上限后不再推算剩余时间：汇总和事件都只到最后一个已计算边界，
        // 未计算部分单列，不能被误显示为缺测，也不能把最后观察到的进行中事件拖到查看时刻。
        let evaluatedEnd = didHitLimit ? stoppedAt : windowEnd
        let metricSummaries = makeMetricSummaries(from: acutePool, windowStart: windowStart, windowEnd: evaluatedEnd)
        // 011h-2：瞬时事件（起止同为一点）仍要作为标记出现在共同时间线，
        // 不能用严格大于把已结束的零宽事件静默吞掉。时长口径仍为 0。
        let events = makeDeviationEvents(from: tracker.episodes, observations: observations, windowStart: windowStart, windowEnd: evaluatedEnd)
        return PhoneStatusDayReconstruction(
            windowStart: windowStart,
            windowEnd: windowEnd,
            intervals: intervals,
            uncomputedSeconds: uncomputed,
            isComplete: !didHitLimit,
            evaluatedSegmentCount: evaluated,
            metricSummaries: metricSummaries,
            deviationEvents: events,
            episodes: tracker.episodes
        )
    }

    private static func makeMetricSummaries(
        from observations: [BaselineObservation],
        windowStart: Date,
        windowEnd: Date
    ) -> [PhoneStatusDayMetricSummary] {
        DeviationDetector.dailyReviewSummaryMetrics.map { metric in
            let candidates = observations.filter { observation in
                observation.metric == metric && observation.quality == .accepted && observation.value.isFinite
                    && observation.sampledAt >= windowStart && observation.sampledAt <= windowEnd
                    && observation.sampleEndedAt <= windowEnd && observation.arrivalAt <= windowEnd
                    && observation.sampleEndedAt >= observation.sampledAt
                    && observation.metric.normalizedUnit(observation.unit) == observation.metric.canonicalUnit
            }.sorted { lhs, rhs in
                if lhs.sampledAt != rhs.sampledAt { return lhs.sampledAt < rhs.sampledAt }
                if lhs.arrivalAt != rhs.arrivalAt { return lhs.arrivalAt < rhs.arrivalAt }
                if lhs.id != rhs.id { return lhs.id < rhs.id }
                if lhs.value != rhs.value { return lhs.value < rhs.value }
                return lhs.unit < rhs.unit
            }
            var seen = Set<String>()
            let samples = candidates.filter { seen.insert($0.id).inserted }
            let first = samples.first
            let last = samples.last
            return PhoneStatusDayMetricSummary(
                metric: metric,
                sampleCount: samples.count,
                firstValue: first?.value,
                firstSampledAt: first?.sampledAt,
                latestValue: last?.value,
                latestSampledAt: last?.sampledAt,
                change: samples.count >= 2 ? ((last?.value ?? 0) - (first?.value ?? 0)) : nil,
                unit: metric.canonicalUnit
            )
        }
    }

    private static func makeDeviationEvents(
        from episodes: [DeviationEpisode],
        observations: [BaselineObservation],
        windowStart: Date,
        windowEnd: Date
    ) -> [PhoneStatusDayDeviationEvent] {
        var metricBySampleID: [String: BaselineMetric] = [:]
        for observation in observations where metricBySampleID[observation.id] == nil {
            if DeviationDetector.acuteJudgmentMetrics.contains(observation.metric) {
                metricBySampleID[observation.id] = observation.metric
            }
        }
        return episodes.map { episode in
            let found = Set(episode.qualifyingSampleIDs.compactMap { metricBySampleID[$0] })
            let ordered = DeviationDetector.acuteJudgmentMetrics.filter { found.contains($0) }
            return PhoneStatusDayDeviationEvent(
                id: episode.id,
                evidenceStartedAt: episode.startedAt,
                endedAt: episode.closedAt,
                windowStart: windowStart,
                windowEnd: windowEnd,
                direction: episode.direction,
                triggerMetrics: ordered.isEmpty ? nil : ordered,
                endReason: episode.endReason,
                isCarriedIn: episode.startedAt < windowStart,
                source: episode.source,
                evidenceInterruptions: episode.evidenceInterruptions
            )
        }
    }
}
