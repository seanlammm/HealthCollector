import XCTest
import Foundation
@testable import HealthSyncCore

// MARK: - 旧实现参考副本（仅测试用，来自 DEF-011-026 优化前的逐段 DeviationDetector.assess 版本）

private enum ReferencePhoneStatusDayReconstructionBuilder {
    static let defaultMaxEvaluatedSegments = 4096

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

    static func build(
        observations: [BaselineObservation],
        asOf: Date,
        calendar: Calendar = .current,
        baselinePolicy: BaselinePolicy = .candidateV1,
        deviationPolicy: DeviationPolicy = .candidateV1,
        wakeAnchors: [BaselineWakeAnchor] = [],
        confirmedExclusions: [BaselineExcludedInterval] = [],
        evaluationStrideSeconds: TimeInterval = 60,
        maxEvaluatedSegments: Int = ReferencePhoneStatusDayReconstructionBuilder.defaultMaxEvaluatedSegments,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> PhoneStatusDayReconstruction {
        let windowStart = calendar.startOfDay(for: asOf)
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
            let assessment = DeviationDetector.assess(
                observations: observations,
                asOf: midpoint,
                calendar: calendar,
                confirmedExclusions: confirmedExclusions,
                scorePolicy: .current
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

// MARK: - 等价性测试

/// 测试用公历（指定时区），以及固定目标日 2026-04-01 00:00 UTC 起。
private func preparedTestCalendar(_ identifier: String = "UTC") -> Calendar {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(identifier: identifier)!
    return value
}

private func preparedTestTargetDayStart() -> Date {
    Date(timeIntervalSince1970: 1_767_225_600) + 90 * 86_400
}

private struct PreparedEquivalenceScenario {
    let calendar: Calendar
    let targetDayStart: Date
    let targetDayEnd: Date
    let observations: [BaselineObservation]
    let exclusions: [BaselineExcludedInterval]
}

/// 合成场景：historyDays 天 × 每 15 分钟 HR+SDNN（部分有小延迟），目标日有晚间缺段、
/// 延迟到达/延迟结束样本、跨午夜迟到样本、重复 identity、非法值、非计分指标、
/// 五种排除区间及已确认/未来确认/非法区间。
private func makePreparedEquivalenceScenario(
    calendar: Calendar,
    targetDayStart: Date,
    historyDays: Int
) -> PreparedEquivalenceScenario {
    var observations: [BaselineObservation] = []
    let minutes = Array(stride(from: 5, through: 1430, by: 15))
    for back in stride(from: historyDays, through: 1, by: -1) {
        let ds = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -back, to: targetDayStart)!)
        for (index, minute) in minutes.enumerated() {
            let t = ds.addingTimeInterval(Double(minute) * 60)
            let hr = 62 + 14 * sin(Double(back) * 0.19 + Double(minute) / 97.0) + 4 * cos(Double(minute) / 23.0)
            let sd = 44 + 13 * cos(Double(back) * 0.11 + Double(minute) / 131.0) + 3 * sin(Double(minute) / 17.0)
            let delayed = (back + minute) % 13 == 0
            let ended = t.addingTimeInterval(delayed ? 25 : 0)
            let arrival = t.addingTimeInterval(delayed ? 420 : ((back * 3 + index) % 5 == 0 ? 47 : 0))
            observations.append(BaselineObservation(id: "hist-hr-\(back)-\(minute)", metric: .heartRate, value: hr, sampledAt: t, sampleEndedAt: ended, arrivalAt: arrival))
            observations.append(BaselineObservation(id: "hist-sd-\(back)-\(minute)", metric: .hrvSDNN, value: sd, sampledAt: t, sampleEndedAt: ended, arrivalAt: arrival))
        }
    }
    // 目标日上午 09:00–15:00 不采样，覆盖最新样本过期与新鲜度边界。
    let targetMinutes = minutes.filter { !($0 >= 540 && $0 < 900) }
    for minute in targetMinutes {
        let t = targetDayStart.addingTimeInterval(Double(minute) * 60)
        let hr = 63 + 16 * sin(Double(minute) / 83.0) + 5 * sin(Double(minute) / 15.0)
        let sd = 45 + 15 * cos(Double(minute) / 111.0) + 4 * sin(Double(minute) / 19.0)
        var ended = t
        var arrival = t
        if minute % 60 == 20 { ended = t.addingTimeInterval(30); arrival = t.addingTimeInterval(90) }
        if minute % 45 == 5 { arrival = t.addingTimeInterval(600) }
        if minute == 300 { ended = t.addingTimeInterval(1500) }
        observations.append(BaselineObservation(id: "today-hr-\(minute)", metric: .heartRate, value: hr, sampledAt: t, sampleEndedAt: ended, arrivalAt: arrival))
        observations.append(BaselineObservation(id: "today-sd-\(minute)", metric: .hrvSDNN, value: sd, sampledAt: t, sampleEndedAt: ended, arrivalAt: arrival))
    }
    let prevStart = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -1, to: targetDayStart)!)
    observations.append(BaselineObservation(id: "late-prev-hr", metric: .heartRate, value: 77, sampledAt: prevStart.addingTimeInterval(23 * 3600 + 50 * 60), sampleEndedAt: prevStart.addingTimeInterval(23 * 3600 + 55 * 60), arrivalAt: targetDayStart.addingTimeInterval(20 * 60)))
    observations.append(BaselineObservation(id: "future-today-hr", metric: .heartRate, value: 70, sampledAt: targetDayStart.addingTimeInterval(23 * 3600 + 30 * 60), arrivalAt: targetDayStart.addingTimeInterval(24 * 3600 + 30 * 60)))
    // identity 重复：早到达的低值胜出；同刻同到达时原输入顺序靠前者胜出（随后整体反转）。
    let tA = targetDayStart.addingTimeInterval(-2 * 86_400 + 10 * 3600)
    observations.append(BaselineObservation(id: "dupA", metric: .heartRate, value: 71, sampledAt: tA, arrivalAt: tA.addingTimeInterval(100)))
    observations.append(BaselineObservation(id: "dupA", metric: .heartRate, value: 999, sampledAt: tA, arrivalAt: tA.addingTimeInterval(10)))
    observations.append(BaselineObservation(id: "dupA", metric: .heartRate, value: 55, sampledAt: tA.addingTimeInterval(3600), arrivalAt: tA.addingTimeInterval(3600)))
    observations.append(BaselineObservation(id: "dupA", metric: .hrvSDNN, value: 30, sampledAt: tA, arrivalAt: tA))
    let tB = targetDayStart.addingTimeInterval(-3 * 86_400 + 11 * 3600 + 7 * 60)
    observations.append(BaselineObservation(id: "dupB", metric: .heartRate, value: 88, sampledAt: tB, arrivalAt: tB))
    observations.append(BaselineObservation(id: "dupB", metric: .heartRate, value: 23, sampledAt: tB, arrivalAt: tB))
    observations.append(BaselineObservation(id: "shared-time", metric: .heartRate, value: 66, sampledAt: targetDayStart.addingTimeInterval(10 * 3600)))
    observations.append(BaselineObservation(id: "shared-time", metric: .hrvSDNN, value: 31, sampledAt: targetDayStart.addingTimeInterval(10 * 3600)))
    observations.append(BaselineObservation(id: "rejected-hr", metric: .heartRate, value: 180, sampledAt: targetDayStart.addingTimeInterval(12 * 3600), quality: .rejected))
    observations.append(BaselineObservation(id: "nan-hr", metric: .heartRate, value: .nan, sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 60)))
    observations.append(BaselineObservation(id: "inf-sd", metric: .hrvSDNN, value: .infinity, sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 120)))
    observations.append(BaselineObservation(id: "inverted-hr", metric: .heartRate, value: 70, sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 180), sampleEndedAt: targetDayStart.addingTimeInterval(12 * 3600 + 120)))
    observations.append(BaselineObservation(id: "badunit-hr", metric: .heartRate, value: 70, unit: "bogus", sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 240)))
    observations.append(BaselineObservation(id: "resp", metric: .respiratoryRate, value: 15, sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 300)))
    observations.append(BaselineObservation(id: "rmssd", metric: .hrvRMSSD, value: 28, sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 360)))
    observations.append(BaselineObservation(id: "rhr", metric: .restingHeartRate, value: 57, sampledAt: targetDayStart.addingTimeInterval(12 * 3600 + 420)))
    observations.reverse()

    let day = targetDayStart
    func at(_ seconds: Double) -> Date { day.addingTimeInterval(seconds) }
    let exclusions: [BaselineExcludedInterval] = [
        BaselineExcludedInterval(id: "ex-morning-exercise", kind: .confirmedExercise, start: at(2 * 3600), end: at(3 * 3600), confirmedAt: at(4 * 3600)),
        BaselineExcludedInterval(id: "ex-sleep", kind: .confirmedSleep, start: at(-2 * 3600), end: at(6 * 3600), confirmedAt: at(7 * 3600)),
        BaselineExcludedInterval(id: "ex-noon-illness", kind: .confirmedIllness, start: at(12 * 3600), end: at(13 * 3600), confirmedAt: at(-12 * 3600)),
        BaselineExcludedInterval(id: "ex-evening-exercise", kind: .confirmedExercise, start: at(18 * 3600), end: at(19 * 3600), confirmedAt: at(17 * 3600)),
        BaselineExcludedInterval(id: "ex-evening-illness", kind: .confirmedIllness, start: at(20 * 3600), end: at(21 * 3600), confirmedAt: at(21 * 3600 + 1800)),
        BaselineExcludedInterval(id: "bad-inverted", kind: .confirmedIllness, start: at(22 * 3600), end: at(21 * 3600), confirmedAt: at(1800)),
        BaselineExcludedInterval(id: "future-confirm", kind: .confirmedIllness, start: at(22 * 3600), end: at(23 * 3600), confirmedAt: at(25 * 3600)),
        BaselineExcludedInterval(id: "hist-illness", kind: .confirmedIllness, start: at(-12 * 86_400), end: at(-10 * 86_400), confirmedAt: at(-13 * 86_400)),
        BaselineExcludedInterval(id: "hist-exercise", kind: .confirmedExercise, start: at(-3 * 86_400 + 10 * 3600), end: at(-3 * 86_400 + 12 * 3600), confirmedAt: at(-4 * 86_400)),
    ]
    let targetDayEnd = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: targetDayStart)!)
    return PreparedEquivalenceScenario(calendar: calendar, targetDayStart: targetDayStart, targetDayEnd: targetDayEnd, observations: observations, exclusions: exclusions)
}

private func preparedEquivalenceAsOfPoints(
    _ scenario: PreparedEquivalenceScenario,
    step: Double,
    includeVisibilityBoundaries: Bool = false
) -> [Date] {
    var points: Set<Date> = [scenario.targetDayStart, scenario.targetDayEnd]
    var t = scenario.targetDayStart
    while t <= scenario.targetDayEnd {
        points.insert(t)
        t = t.addingTimeInterval(step)
    }
    guard includeVisibilityBoundaries else { return points.sorted() }
    // 只挑真正改变可见性的时点：采样、延迟结束、延迟到达、排除确认/起止边界 ±1 秒。
    for observation in scenario.observations {
        let candidates = [observation.sampledAt, observation.sampleEndedAt, observation.arrivalAt]
        guard candidates.contains(where: { $0 > scenario.targetDayStart && $0 < scenario.targetDayEnd }) else { continue }
        let changesVisibility = observation.sampledAt != observation.sampleEndedAt
            || observation.sampledAt != observation.arrivalAt
            || observation.sampledAt == scenario.targetDayStart
        if !changesVisibility { continue }
        for base in candidates where base >= scenario.targetDayStart && base <= scenario.targetDayEnd {
            points.insert(base.addingTimeInterval(-1))
            points.insert(base)
            points.insert(base.addingTimeInterval(1))
        }
    }
    for exclusion in scenario.exclusions {
        for base in [exclusion.confirmedAt, exclusion.start, exclusion.end]
        where base >= scenario.targetDayStart && base <= scenario.targetDayEnd {
            points.insert(base.addingTimeInterval(-1))
            points.insert(base)
            points.insert(base.addingTimeInterval(1))
        }
    }
    return points.sorted()
}



/// 与上面的合成场景相同，但把所有历史样本的 arrivalAt 改到目标日且互不相同
/// （sampledAt 仍在过去）。用于覆盖目标日大量迟到可见性边界触发的增量池更新。
private func makeLateArrivalEquivalenceScenario(
    calendar: Calendar,
    targetDayStart: Date,
    historyDays: Int
) -> PreparedEquivalenceScenario {
    let base = makePreparedEquivalenceScenario(
        calendar: calendar,
        targetDayStart: targetDayStart,
        historyDays: historyDays
    )
    var observations = base.observations
    var historyIndex = 0
    for index in observations.indices where observations[index].sampledAt < targetDayStart {
        historyIndex += 1
        let item = observations[index]
        observations[index] = BaselineObservation(
            id: item.id,
            metric: item.metric,
            value: item.value,
            unit: item.unit,
            sampledAt: item.sampledAt,
            sampleEndedAt: item.sampleEndedAt,
            arrivalAt: targetDayStart.addingTimeInterval(5 + Double(historyIndex - 1) * 8),
            source: item.source,
            activity: item.activity,
            quality: item.quality,
            qualityIssues: item.qualityIssues
        )
    }
    return PreparedEquivalenceScenario(
        calendar: base.calendar,
        targetDayStart: base.targetDayStart,
        targetDayEnd: base.targetDayEnd,
        observations: observations,
        exclusions: base.exclusions
    )
}

// MARK: - 直接 assess 等价性

private struct PreparedRunCoverage {
    var bands: Set<String> = []
    var directions: Set<String> = []
    var reasons: Set<String> = []
    var lookbackHits: Set<String> = []
    var failureKinds: Set<String> = []
}

/// 同一组 asOf 依次调用旧 assess 与 Prepared.assess，要求 DeviationScoreAssessment 完整相等。
@discardableResult
private func assertPreparedMatchesReference(
    _ scenario: PreparedEquivalenceScenario,
    policy: DeviationScorePolicy,
    points: [Date],
    file: StaticString = #filePath,
    line: UInt = #line
) -> PreparedRunCoverage {
    var prepared = DeviationScoreEngine.Prepared(
        observations: scenario.observations,
        calendar: scenario.calendar,
        confirmedExclusions: scenario.exclusions,
        policy: policy
    )
    var coverage = PreparedRunCoverage()
    for asOf in points {
        let reference = DeviationScoreEngine.assess(
            observations: scenario.observations,
            asOf: asOf,
            calendar: scenario.calendar,
            confirmedExclusions: scenario.exclusions,
            policy: policy
        )
        let actual = prepared.assess(asOf: asOf)
        XCTAssertEqual(actual, reference, "Prepared 与参考 assess 不一致 asOf=\(asOf)")
        if let score = reference.score {
            coverage.bands.insert(String(describing: reference.band))
            XCTAssertNotNil(reference.band, "有分数时必有分档 asOf=\(asOf)")
            XCTAssertGreaterThanOrEqual(score, 0, file: file, line: line)
            XCTAssertLessThanOrEqual(score, 100, file: file, line: line)
        } else {
            coverage.bands.insert("nil")
            XCTAssertNil(reference.band, file: file, line: line)
        }
        if let direction = reference.direction {
            coverage.directions.insert(direction.rawValue)
        }
        for metric in reference.metricResults {
            coverage.reasons.insert(metric.unavailableReason?.rawValue ?? "available")
            for period in metric.periods {
                if period.attempts.contains(where: { $0.score != nil }) {
                    coverage.lookbackHits.insert("\(metric.metric.rawValue)-\(period.lookback)")
                }
                for attempt in period.attempts {
                    for failure in attempt.failures {
                        coverage.failureKinds.insert(failure.rawValue)
                    }
                }
            }
        }
    }
    return coverage
}

final class DeviationPreparedEquivalenceTests: XCTestCase {
    private let utc = preparedTestCalendar("UTC")

    func testPreparedMatchesReferenceAcrossDenseAsOfPoints() {
        let scenario = makePreparedEquivalenceScenario(calendar: utc, targetDayStart: preparedTestTargetDayStart(), historyDays: 20)
        // 密集网格覆盖不同分钟偏移/衰减权重；逐秒可见性边界由阈值、整日与迟到测试单独覆盖。
        let points = preparedEquivalenceAsOfPoints(scenario, step: 1200)
        XCTAssertGreaterThan(points.count, 60)
        let coverage = assertPreparedMatchesReference(scenario, policy: .candidateV1, points: points)
        XCTAssertGreaterThanOrEqual(coverage.bands.count, 3, "应覆盖 nil/低/中高分档: \(coverage.bands)")
        XCTAssertTrue(coverage.directions.contains("higher"), "\(coverage.directions)")
        XCTAssertTrue(coverage.directions.contains("lower"), "\(coverage.directions)")
        XCTAssertTrue(coverage.reasons.contains("staleReading"), "\(coverage.reasons)")
        XCTAssertTrue(coverage.reasons.contains("available"), "\(coverage.reasons)")
        XCTAssertTrue(coverage.lookbackHits.count >= 4, "应命中多个动态窗口: \(coverage.lookbackHits)")
        // 本场景的窗口应可用；zeroMAD/zeroMedian/dispersion 门槛失败由
        // testPreparedMatchesReferenceForZeroMADZeroMedianAndDispersionFailures 单独覆盖。
    }

    func testPreparedMatchesReferenceAcrossNinetyDaysAndCustomPolicy() {
        let scenario = makePreparedEquivalenceScenario(calendar: utc, targetDayStart: preparedTestTargetDayStart(), historyDays: 90)
        // 2 小时间隔覆盖六个 lookback；另补新鲜度耗尽 (nil) 与默认 mild 分档的分钟点，
        // 保持与旧 assess 在分档/不可用语义上的对拍。
        var points = preparedEquivalenceAsOfPoints(scenario, step: 7200)
        points.append(scenario.targetDayStart.addingTimeInterval(125 * 60))
        points.append(scenario.targetDayStart.addingTimeInterval(841 * 60))
        points = Array(Set(points)).sorted()

        let defaultCoverage = assertPreparedMatchesReference(scenario, policy: .candidateV1, points: points)
        XCTAssertEqual(defaultCoverage.lookbackHits.count, 6, "90 天历史应覆盖 HR/SDNN × recent/primary/longTerm: \(defaultCoverage.lookbackHits)")
        XCTAssertGreaterThanOrEqual(defaultCoverage.bands.count, 3, "\(defaultCoverage.bands)")

        let custom = DeviationScorePolicy(
            policyVersion: "011r1-prepared-equivalence-custom",
            cellMinutes: 7,
            minimumCoverage: 0.35,
            maximumRelativeDispersion: 0.7,
            freshnessSeconds: 3600,
            decayHalfLifeHours: 0.75,
            mildThreshold: 45,
            obviousThreshold: 70,
            recentWeight: 0.2,
            primaryWeight: 0.5,
            longTermWeight: 0.3,
            heartRateWeight: 0.7,
            hrvWeight: 0.3
        )
        let customCoverage = assertPreparedMatchesReference(scenario, policy: custom, points: points)
        XCTAssertGreaterThanOrEqual(customCoverage.bands.count, 2, "\(customCoverage.bands)")
        XCTAssertTrue(customCoverage.reasons.contains("staleReading"), "\(customCoverage.reasons)")

        // 空排除、逆序输入也需与参考一致（准备阶段保持原 observation 顺序作为 tie-break）。
        let reversed = PreparedEquivalenceScenario(
            calendar: scenario.calendar,
            targetDayStart: scenario.targetDayStart,
            targetDayEnd: scenario.targetDayEnd,
            observations: scenario.observations.reversed() + scenario.observations,
            exclusions: []
        )
        let subset = stride(from: 0, to: points.count, by: 7).map { points[$0] }
        assertPreparedMatchesReference(reversed, policy: .candidateV1, points: subset)
    }

    func testPreparedSupportsNonMonotonicAsOfQueries() {
        let scenario = makePreparedEquivalenceScenario(calendar: utc, targetDayStart: preparedTestTargetDayStart(), historyDays: 15)
        let ascending = preparedEquivalenceAsOfPoints(scenario, step: 7200)
        var shuffled: [Date] = []
        // 在同一 Prepared 上交错前向、回退与重复 asOf。
        for index in stride(from: 0, to: ascending.count, by: 5) {
            shuffled.append(ascending[index])
        }
        shuffled += Array(ascending.reversed())
        shuffled += Array(ascending.prefix(30))
        shuffled.append(ascending[ascending.count / 2])
        shuffled.append(ascending[0])
        let coverage = assertPreparedMatchesReference(scenario, policy: .candidateV1, points: shuffled)
        XCTAssertTrue(coverage.reasons.contains("available"), "\(coverage.reasons)")
    }

    func testPreparedMatchesReferenceAcrossDaylightSavingTransitions() {
        let calendar = preparedTestCalendar("America/Los_Angeles")
        for (month, day) in [(3, 8), (11, 1)] {
            let calendarDay = calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
            let targetDayStart = calendar.startOfDay(for: calendarDay)
            let scenario = makePreparedEquivalenceScenario(calendar: calendar, targetDayStart: targetDayStart, historyDays: 9)
            XCTAssertLessThanOrEqual(scenario.targetDayEnd.timeIntervalSince(scenario.targetDayStart), 25 * 3600)
            XCTAssertGreaterThanOrEqual(scenario.targetDayEnd.timeIntervalSince(scenario.targetDayStart), 23 * 3600)
            let points = preparedEquivalenceAsOfPoints(scenario, step: 7200)
            let coverage = assertPreparedMatchesReference(scenario, policy: .candidateV1, points: points)
            XCTAssertTrue(coverage.reasons.contains("available"), "DST 场景应有可用评估: \(coverage.reasons)")
        }
    }

    /// 2026 年 DST 之后的目标日对拍：Europe/London 春季切换后本地日序数回归
    /// 旧 evaluateWindow 的截断 composite key 会把相邻本地日同 cell 混合；
    /// Australia/Sydney 始终为正偏移，用于确认该不变式在全年正偏移时区同样成立。
    func testPreparedMatchesReferenceAfterDaylightSavingTransitions() {
        let cases: [(zone: String, month: Int, day: Int)] = [
            ("Europe/London", 3, 30),
            ("Europe/London", 3, 31),
            ("Europe/London", 10, 26),
            ("Australia/Sydney", 4, 6),
            ("Australia/Sydney", 10, 5),
        ]
        for item in cases {
            let calendar = preparedTestCalendar(item.zone)
            let calendarDay = calendar.date(from: DateComponents(year: 2026, month: item.month, day: item.day, hour: 12))!
            let targetDayStart = calendar.startOfDay(for: calendarDay)
            let scenario = makePreparedEquivalenceScenario(calendar: calendar, targetDayStart: targetDayStart, historyDays: 12)
            let points = preparedEquivalenceAsOfPoints(scenario, step: 10800)
            let coverage = assertPreparedMatchesReference(scenario, policy: .candidateV1, points: points)
            XCTAssertTrue(coverage.reasons.contains("available"), "\(item.zone) \(item.month)-\(item.day) 应有可用评估: \(coverage.reasons)")
        }
    }

    // MARK: 阈值、衰减与新鲜度边界

    /// 每天 09:30 起 8 个 5 分钟格交替 50/70：M=60、MAD=10，1.4826×MAD=14.826。
    private func thresholdHistory(days: Int = 5) -> [BaselineObservation] {
        let targetDay = preparedTestTargetDayStart()
        var result: [BaselineObservation] = []
        for back in 1...days {
            let dayStart = calendar_daysBack(utc, targetDay, back)
            for cell in 0..<8 {
                let at = dayStart.addingTimeInterval(Double(9 * 3600 + 30 * 60 + cell * 5 * 60))
                result.append(BaselineObservation(
                    id: "threshold-hr-\(back)-\(cell)",
                    metric: .heartRate,
                    value: cell.isMultiple(of: 2) ? 50 : 70,
                    sampledAt: at
                ))
            }
        }
        return result
    }

    private func calendar_daysBack(_ calendar: Calendar, _ day: Date, _ days: Int) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: -days, to: day)!)
    }

    func testPreparedMatchesReferenceAtThresholdDecayAndFreshnessBoundaries() {
        let history = thresholdHistory()
        let anchorTime = preparedTestTargetDayStart().addingTimeInterval(9 * 3600 + 30 * 60)
        let zValues: [Double] = [
            3, -3, 2, -2,
            sqrt(1.5) - 0.0001, -(sqrt(1.5) - 0.0001),
            sqrt(1.5), -sqrt(1.5),
            1.0, -1.0, 0.0,
        ]
        let offsets: [TimeInterval] = [0, 1800, 3600, 7200, 14_400, 14_401]
        var observed = Set<String>()
        for z in zValues {
            let value = 60 + z * 1.4826 * 10
            let anchor = BaselineObservation(id: "threshold-anchor-\(z)", metric: .heartRate, value: value, sampledAt: anchorTime)
            let observations = history + [anchor]
            var prepared = DeviationScoreEngine.Prepared(observations: observations, calendar: utc, confirmedExclusions: [], policy: .candidateV1)
            for offset in offsets {
                let asOf = anchorTime.addingTimeInterval(offset)
                let reference = DeviationScoreEngine.assess(observations: observations, asOf: asOf, calendar: utc, confirmedExclusions: [], policy: .candidateV1)
                let actual = prepared.assess(asOf: asOf)
                XCTAssertEqual(actual, reference, "阈值夹具不一致 z=\(z) offset=\(offset)")
                let metric = actual.metricResults.first { $0.metric == .heartRate }
                XCTAssertNotNil(metric)
                if offset <= 14_400 {
                    XCTAssertEqual(metric?.isFresh, true)
                    XCTAssertEqual(metric?.latestSampleID, anchor.id)
                    XCTAssertEqual(metric?.latestSampleID == anchor.id, true)
                    let age = offset
                    let expectedDecay = pow(2, -(age / 3600) / 2)
                    XCTAssertEqual(metric?.decayFactor ?? .nan, expectedDecay, accuracy: 1e-12)
                    let periodScore = metric?.periodScore
                    XCTAssertNotNil(periodScore)
                    let rawScore = 100 * z * z / (1 + z * z)
                    XCTAssertEqual(periodScore ?? .nan, rawScore, accuracy: 1e-9)
                    let expectedBand: DeviationScoreBand
                    if rawScore >= 80 - 1e-9 { expectedBand = .obvious }
                    else if rawScore >= 60 - 1e-9 { expectedBand = .mild }
                    else { expectedBand = .similar }
                    XCTAssertEqual(metric?.band, expectedBand, "z=\(z) score=\(rawScore)")
                    XCTAssertEqual(actual.band, expectedBand)
                    let expectedDirection: DeviationScoreDirection = z > 0 ? .higher : (z < 0 ? .lower : .centered)
                    XCTAssertEqual(metric?.direction, expectedDirection)
                    observed.insert("\(expectedBand)")
                } else {
                    XCTAssertEqual(metric?.isFresh, false)
                    XCTAssertNil(metric?.decayFactor)
                    XCTAssertNil(metric?.periodScore)
                    XCTAssertEqual(metric?.unavailableReason, .staleReading)
                    XCTAssertNil(actual.score)
                    XCTAssertNil(actual.band)
                }
            }
        }
        XCTAssertEqual(observed, ["similar", "mild", "obvious"])
    }

    func testPreparedMatchesReferenceForZeroMADZeroMedianAndDispersionFailures() {
        let targetDay = preparedTestTargetDayStart()
        let anchorTime = targetDay.addingTimeInterval(9 * 3600 + 30 * 60)
        func makeHistory(values: [Double]) -> [BaselineObservation] {
            var out: [BaselineObservation] = []
            for back in 1...5 {
                let dayStart = calendar_daysBack(utc, targetDay, back)
                for (index, value) in values.enumerated() {
                    out.append(BaselineObservation(
                        id: "failure-hr-\(back)-\(index)",
                        metric: .heartRate,
                        value: value,
                        sampledAt: dayStart.addingTimeInterval(Double(9 * 3600 + 30 * 60 + index * 5 * 60))
                    ))
                }
            }
            return out
        }
        let cases: [(name: String, history: [BaselineObservation], expectedFailure: DeviationScoreFailure)] = [
            ("zeroMAD", makeHistory(values: Array(repeating: 60, count: 8)), .zeroMAD),
            ("zeroMedian", makeHistory(values: [ -10, 10, -10, 10, -10, 10, -10, 10 ]), .zeroMedian),
            // 大 MAD 小中位 → 相对离散度超过默认 0.5。
            ("excessiveDispersion", makeHistory(values: [ 1, 200, 2, 210, 1, 190, 2, 200 ]), .excessiveDispersion),
        ]
        for testCase in cases {
            let anchor = BaselineObservation(id: "failure-anchor-\(testCase.name)", metric: .heartRate, value: 77, sampledAt: anchorTime)
            let observations = testCase.history + [anchor]
            var prepared = DeviationScoreEngine.Prepared(observations: observations, calendar: utc, confirmedExclusions: [], policy: .candidateV1)
            for offset in [0.0, 3600, 14_400, 20_000] {
                let asOf = anchorTime.addingTimeInterval(offset)
                let reference = DeviationScoreEngine.assess(observations: observations, asOf: asOf, calendar: utc, confirmedExclusions: [], policy: .candidateV1)
                let actual = prepared.assess(asOf: asOf)
                XCTAssertEqual(actual, reference, "失败门槛夹具不一致 \(testCase.name) offset=\(offset)")
                let metric = actual.metricResults.first { $0.metric == .heartRate }
                let recent = metric?.period(.recent)
                XCTAssertNotNil(recent)
                if offset <= 14_400 {
                    let firstAttempt = recent?.attempts.first
                    XCTAssertNotNil(firstAttempt)
                    XCTAssertTrue(firstAttempt?.failures.contains(testCase.expectedFailure) ?? false, "\(testCase.name): \(String(describing: firstAttempt?.failures))")
                    XCTAssertNil(firstAttempt?.score)
                    XCTAssertNil(metric?.periodScore)
                    if testCase.expectedFailure == .zeroMAD {
                        XCTAssertEqual(firstAttempt?.mad, 0)
                        XCTAssertEqual(firstAttempt?.median, 60)
                    }
                    if testCase.expectedFailure == .zeroMedian {
                        XCTAssertEqual(firstAttempt?.median, 0)
                        XCTAssertEqual(firstAttempt?.mad, 10)
                    }
                    if testCase.expectedFailure == .excessiveDispersion {
                        XCTAssertGreaterThan(firstAttempt?.relativeDispersion ?? 0, 0.5)
                    }
                }
            }
        }
    }

    // MARK: 整日 build 等价（含限制、步长、取消）

    private final class CancelCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let cancelAt: Int
        init(cancelAt: Int) { self.cancelAt = cancelAt }
        func shouldCancel() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count >= cancelAt
        }
    }

    func testWholeDayBuildMatchesReferenceIncludingLimitsStrideAndCancellation() {
        let scenario = makePreparedEquivalenceScenario(calendar: utc, targetDayStart: preparedTestTargetDayStart(), historyDays: 5)
        let asOf = scenario.targetDayStart.addingTimeInterval(18 * 3600)
        let expected = ReferencePhoneStatusDayReconstructionBuilder.build(
            observations: scenario.observations,
            asOf: asOf,
            calendar: utc,
            wakeAnchors: [],
            confirmedExclusions: scenario.exclusions,
            evaluationStrideSeconds: 60,
            maxEvaluatedSegments: 4096,
            shouldCancel: { false }
        )
        let actual = PhoneStatusDayReconstructionBuilder.build(
            observations: scenario.observations,
            asOf: asOf,
            calendar: utc,
            wakeAnchors: [],
            confirmedExclusions: scenario.exclusions,
            evaluationStrideSeconds: 60,
            maxEvaluatedSegments: 4096,
            shouldCancel: { false }
        )
        XCTAssertEqual(actual, expected, "整日默认 build 不一致")
        XCTAssertEqual(actual.evaluatedSegmentCount, 1080)
        XCTAssertTrue(actual.isComplete)
        XCTAssertEqual(actual.uncomputedSeconds, 0)
        XCTAssertGreaterThan(actual.intervals.count, 0)

        let limited = ReferencePhoneStatusDayReconstructionBuilder.build(
            observations: scenario.observations,
            asOf: asOf,
            calendar: utc,
            wakeAnchors: [],
            confirmedExclusions: scenario.exclusions,
            evaluationStrideSeconds: 300,
            maxEvaluatedSegments: 20,
            shouldCancel: { false }
        )
        let limitedActual = PhoneStatusDayReconstructionBuilder.build(
            observations: scenario.observations,
            asOf: asOf,
            calendar: utc,
            wakeAnchors: [],
            confirmedExclusions: scenario.exclusions,
            evaluationStrideSeconds: 300,
            maxEvaluatedSegments: 20,
            shouldCancel: { false }
        )
        XCTAssertEqual(limitedActual, limited, "限段/步长 build 不一致")
        XCTAssertEqual(limitedActual.evaluatedSegmentCount, 20)
        XCTAssertFalse(limitedActual.isComplete)
        XCTAssertGreaterThan(limitedActual.uncomputedSeconds, 0)

        // 取消：第 1/2/3/4 次调用（准备阶段）或首次循环检查即取消 → 丢弃全部输出；
        // 第 5 次调用（已评估第一段后）取消 → 同样返回 discardedCancelled。
        for cancelAt in [1, 2, 3, 4, 5] {
            let refCounter = CancelCounter(cancelAt: cancelAt)
            let newCounter = CancelCounter(cancelAt: cancelAt)
            let refCancelled = ReferencePhoneStatusDayReconstructionBuilder.build(
                observations: scenario.observations,
                asOf: asOf,
                calendar: utc,
                wakeAnchors: [],
                confirmedExclusions: scenario.exclusions,
                shouldCancel: { refCounter.shouldCancel() }
            )
            let newCancelled = PhoneStatusDayReconstructionBuilder.build(
                observations: scenario.observations,
                asOf: asOf,
                calendar: utc,
                wakeAnchors: [],
                confirmedExclusions: scenario.exclusions,
                shouldCancel: { newCounter.shouldCancel() }
            )
            XCTAssertEqual(newCancelled, refCancelled, "取消阈值 \(cancelAt) 的输出不一致")
            XCTAssertFalse(newCancelled.isComplete)
            XCTAssertEqual(newCancelled.intervals.count, 0)
            XCTAssertEqual(newCancelled.evaluatedSegmentCount, 0)
        }
    }


    // 历史样本在目标日按各不相同的到达时刻可见：验证已建好的窗口池按条目增量更新、
    // 排除区间生效后重建，以及整日 build 的逐段输出仍与旧 assess 完全一致。
    func testPreparedAndWholeDayMatchReferenceWithHistoricallySampledLateArrivals() {
        let targetDayStart = preparedTestTargetDayStart()
        let scenario = makeLateArrivalEquivalenceScenario(
            calendar: utc,
            targetDayStart: targetDayStart,
            historyDays: 10
        )
        let lateObservations = scenario.observations.filter { $0.sampledAt < targetDayStart }
        XCTAssertGreaterThan(lateObservations.count, 1_900)
        XCTAssertEqual(
            Set(lateObservations.map { $0.arrivalAt }).count,
            lateObservations.count,
            "历史样本应在目标日拥有互不相同的到达时刻"
        )
        XCTAssertTrue(lateObservations.allSatisfy {
            $0.arrivalAt >= targetDayStart && $0.arrivalAt < scenario.targetDayEnd
        })

        var points: Set<Date> = [targetDayStart, targetDayStart.addingTimeInterval(1)]
        for minute in stride(from: 0, through: 480, by: 5) {
            for delta in [-1.0, 0.0, 1.0] {
                points.insert(targetDayStart.addingTimeInterval(Double(minute) * 60 + delta))
            }
        }
        let sortedPoints = points.filter { $0 >= targetDayStart }.sorted()
        let coverage = assertPreparedMatchesReference(scenario, policy: .candidateV1, points: sortedPoints)
        XCTAssertTrue(coverage.reasons.contains("available"), "\(coverage.reasons)")
        XCTAssertFalse(coverage.failureKinds.isEmpty)

        let asOf = targetDayStart.addingTimeInterval(8 * 3600)
        let expected = ReferencePhoneStatusDayReconstructionBuilder.build(
            observations: scenario.observations,
            asOf: asOf,
            calendar: utc,
            wakeAnchors: [],
            confirmedExclusions: scenario.exclusions,
            evaluationStrideSeconds: 60,
            maxEvaluatedSegments: 160,
            shouldCancel: { false }
        )
        let actual = PhoneStatusDayReconstructionBuilder.build(
            observations: scenario.observations,
            asOf: asOf,
            calendar: utc,
            wakeAnchors: [],
            confirmedExclusions: scenario.exclusions,
            evaluationStrideSeconds: 60,
            maxEvaluatedSegments: 160,
            shouldCancel: { false }
        )
        XCTAssertEqual(actual, expected, "迟到历史样本场景整日 build 不一致")
        XCTAssertEqual(actual.evaluatedSegmentCount, 160)
        XCTAssertFalse(actual.isComplete)
        XCTAssertGreaterThan(actual.intervals.count, 0)
    }

    // MARK: 合成 330k 性能探针（默认跳过）

    /// 仅在 HEALTHSYNC_RECON_PERF=1 时运行：约 330,545 条、90 天，测量完整默认日重建耗时。
    func testSyntheticLargeLibraryReconstructionPerformanceProbe() throws {
        guard ProcessInfo.processInfo.environment["HEALTHSYNC_RECON_PERF"] == "1" else {
            throw XCTSkip("设置 HEALTHSYNC_RECON_PERF=1 后运行 330k 合成性能探针")
        }
        let calendar = utc
        let targetDayStart = preparedTestTargetDayStart()
        let asOf = targetDayStart.addingTimeInterval(22 * 3600)
        let total: Int = 330_545
        var observations: [BaselineObservation] = []
        observations.reserveCapacity(total)
        let start = targetDayStart.addingTimeInterval(-90 * 86_400)
        let span = asOf.timeIntervalSince(start)
        let step = span / Double(total)
        for index in 0..<total {
            let sampledAt = start.addingTimeInterval(Double(index) * step)
            let isHR = index.isMultiple(of: 2)
            let metric: BaselineMetric = isHR ? .heartRate : .hrvSDNN
            let base: Double = isHR ? 68 : 45
            let amplitude: Double = isHR ? 9 : 8
            let value = base + amplitude * sin(Double(index) * 0.017) + 2.5 * cos(Double(index) * 0.113)
            let delayedArrival = index % 97 == 0 ? sampledAt.addingTimeInterval(240) : sampledAt
            let delayedEnd = index % 131 == 0 ? sampledAt.addingTimeInterval(15) : sampledAt
            observations.append(BaselineObservation(
                id: "perf-\(index)",
                metric: metric,
                value: value,
                sampledAt: sampledAt,
                sampleEndedAt: delayedEnd,
                arrivalAt: delayedArrival
            ))
        }
        var excluded: [BaselineExcludedInterval] = []
        for dayIndex in stride(from: 1, through: 90, by: 9) {
            let day = targetDayStart.addingTimeInterval(Double(-dayIndex) * 86_400)
            excluded.append(BaselineExcludedInterval(
                id: "perf-ex-\(dayIndex)",
                kind: .confirmedExercise,
                start: day.addingTimeInterval(Double(18 * 3600)),
                end: day.addingTimeInterval(Double(19 * 3600)),
                confirmedAt: day.addingTimeInterval(Double(20 * 3600))
            ))
        }
        excluded.append(BaselineExcludedInterval(
            id: "perf-ex-today",
            kind: .confirmedSleep,
            start: targetDayStart,
            end: targetDayStart.addingTimeInterval(Double(6 * 3600)),
            confirmedAt: targetDayStart.addingTimeInterval(Double(7 * 3600))
        ))
        let clock = Date()
        let rebuilt = PhoneStatusDayReconstructionBuilder.build(
            observations: observations,
            asOf: asOf,
            calendar: calendar,
            confirmedExclusions: excluded
        )
        let elapsed = Date().timeIntervalSince(clock)
        print(String(format: "HEALTHSYNC_RECON_PERF observations=%d segments=%d intervals=%d complete=%@ elapsedSeconds=%.3f", observations.count, rebuilt.evaluatedSegmentCount, rebuilt.intervals.count, rebuilt.isComplete ? "true" : "false", elapsed))
        XCTAssertTrue(rebuilt.isComplete)
        XCTAssertEqual(rebuilt.evaluatedSegmentCount, 1320)
        XCTAssertEqual(rebuilt.intervals.count, 1320)
    }

}
