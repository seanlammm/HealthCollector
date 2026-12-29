import Foundation

/// 011i 的离线历史回放。逐时点只让 BaselineEngine / DeviationDetector 看见截至该时点
/// 已结束且已到达的观测；不读通知中心、不调度通知、不写评分或原判。
public enum DiagnosticReplayEngine {
    public static let defaultMaximumEvaluationCount = 240

    public static func chooseEvaluationTimes(
        for observations: [DiagnosticReplayObservation],
        scope: DiagnosticReplayHistoryScope = .recent90Days,
        now: Date,
        calendar: Calendar = .current,
        maximumEvaluationCount: Int = defaultMaximumEvaluationCount
    ) -> DiagnosticReplayTimeSelection {
        let normalized = normalize(observations).filter { $0.sampledAt <= now }
        let recentStart = scope.windowStart(now: now, calendar: calendar)
        let windowStart = recentStart ?? normalized.map(\.sampledAt).min() ?? now
        let relevant = normalized.filter { $0.sampledAt >= windowStart }
        return makeTimeSelection(
            from: relevant,
            windowStart: windowStart,
            now: now,
            maximumEvaluationCount: maximumEvaluationCount
        )
    }

    public static func replay(
        observations: [DiagnosticReplayObservation],
        scope: DiagnosticReplayHistoryScope = .recent90Days,
        now: Date,
        evaluationTimes: [Date]? = nil,
        calendar: Calendar = .current,
        baselinePolicy: BaselinePolicy = .candidateV1,
        deviationPolicy: DeviationPolicy = .candidateV1,
        wakeAnchors: [BaselineWakeAnchor] = [],
        confirmedExclusions: [BaselineExcludedInterval] = [],
        maximumEvaluationCount: Int = defaultMaximumEvaluationCount,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> DiagnosticReplayResult {
        let normalizedAll = normalize(observations).filter { $0.sampledAt <= now }
        let recentStart = scope.windowStart(now: now, calendar: calendar)
        let windowStart = recentStart ?? normalizedAll.map(\.sampledAt).min() ?? now
        let relevant = normalizedAll.filter { $0.sampledAt >= windowStart }
        // 011r：90 天长期基线按 [D−90, D) 取数。回放的展示范围仍是最近 90 天，
        // 但基线输入需要再向前取一个长期窗口（起点的完整自然日窗口）；
        // 否则最新回放点也会比同一时点的实时评估少 D−90 一整天。
        // 仅用于 BaselineEngine / 偏差评估的输入，不改变候选评估时点和 windowStart。
        let baselineHistory: [BaselineObservation]
        if let recentStart {
            let warmupStart = baselineHistoryStart(before: recentStart, policy: baselinePolicy, calendar: calendar)
            baselineHistory = normalizedAll.filter { $0.sampledAt >= warmupStart }
        } else {
            baselineHistory = relevant
        }

        let selection: DiagnosticReplayTimeSelection
        if let evaluationTimes {
            var seen = Set<Date>()
            let bounded = evaluationTimes.filter { $0 >= windowStart && $0 <= now }
            let times = bounded.filter { seen.insert($0).inserted }.sorted()
            selection = DiagnosticReplayTimeSelection(
                times: times,
                candidateCount: bounded.count,
                wasDownsampled: false
            )
        } else {
            selection = makeTimeSelection(
                from: relevant,
                windowStart: windowStart,
                now: now,
                maximumEvaluationCount: maximumEvaluationCount
            )
        }
        func cancelledReplayResult() -> DiagnosticReplayResult {
            DiagnosticReplayResult(
                scope: scope, windowStart: windowStart, windowEnd: now, points: [],
                episodeCount: 0, statusCounts: [:], triggerEligibleCount: 0,
                imputedArrivalTimeCount: 0, wasDownsampled: selection.wasDownsampled,
                sideEffects: .none,
                deviationPolicyVersion: DeviationScorePolicy.current.policyVersion,
                baselinePolicyVersion: DeviationScorePolicy.sixWindowBaselinePolicyVersion,
                isExperiment: false,
                limitations: ["回放已取消，未形成结论。"],
                acuteFreshnessSeconds: DeviationScorePolicy.current.freshnessSeconds
            )
        }
        if shouldCancel() { return cancelledReplayResult() }

        // DEF-011-007：每个时点的可见窗口与基线彼此独立；只有事件 tracker 需要按时间顺序。
        // 先并行算出每个时点的判定，再严格按 selection.times 顺序 consume，输出与先前相同。
        let times = selection.times
        var assessments = [DeviationAssessment?](repeating: nil, count: times.count)
        let assessmentsLock = NSLock()
        let evaluateTime: (Int) -> Void = { index in
            guard !shouldCancel() else { return }
            let at = times[index]
            let visibleInScope = relevant.filter {
                $0.sampledAt <= at && $0.sampleEndedAt <= at && $0.arrivalAt <= at
            }
            let visible = baselineHistory.filter {
                $0.sampledAt <= at && $0.sampleEndedAt <= at && $0.arrivalAt <= at
            }
            // 011r-1：回放与在线共用同一套六项动态基线 + 综合评分引擎，
            // 只喂给它在 at 时点已结束且已到达的观测；确认区间同理只在已确认时生效。
            let assessment = DeviationDetector.assess(
                observations: visible,
                asOf: at,
                calendar: calendar,
                confirmedExclusions: confirmedExclusions,
                scorePolicy: .current
            )
            assessmentsLock.lock()
            assessments[index] = assessment
            assessmentsLock.unlock()
        }
        let outerWorkers = min(max(1, ProcessInfo.processInfo.activeProcessorCount), max(1, times.count))
        let evaluateWorker: (Int) -> Void = { worker in
            var index = worker
            while index < times.count {
                if shouldCancel() { break }
                evaluateTime(index)
                index += outerWorkers
            }
        }
        if outerWorkers == 1 {
            evaluateWorker(0)
        } else if !times.isEmpty {
            DispatchQueue.concurrentPerform(iterations: outerWorkers, execute: evaluateWorker)
        }
        if shouldCancel() { return cancelledReplayResult() }
        var tracker = DeviationEpisodeTracker()
        var points: [DiagnosticReplayPoint] = []
        points.reserveCapacity(times.count)
        for index in times.indices {
            guard let assessment = assessments[index] else { continue }
            _ = tracker.consume(assessment)
            points.append(makePoint(
                assessment: assessment,
                baselinePolicyVersion: DeviationScorePolicy.sixWindowBaselinePolicyVersion
            ))
        }
        if shouldCancel() { return cancelledReplayResult() }

        var counts: [String: Int] = [:]
        for point in points { counts[point.status.rawValue, default: 0] += 1 }
        let imputedCount = observations.filter {
            !$0.arrivalTimeAvailable && $0.observation.sampledAt <= now && $0.observation.sampledAt >= windowStart
        }.count
        let isExperiment = false
        var limitations: [String] = [
            "逐时点只使用当时已结束且已到达的观测；没有使用未来数据。",
            "离线回放只读：未触发通知，未生成待办，未覆盖当时判定，未新建主观评分。"
        ]
        if imputedCount > 0 {
            limitations.append("有 \(imputedCount) 条观测缺少到达时间，回放用采样时间模拟到达（模拟限制）。")
        }
        if selection.wasDownsampled {
            limitations.append("候选时点 \(selection.candidateCount) 个，均匀抽取 \(selection.times.count) 个；没有逐时点全量回放。")
        }

        // 011w：固定输入清单和规则指纹；排序后的规范化编码保证哈希不依赖输入顺序。
        let includedWrappers = observations.filter { $0.observation.sampledAt <= now }
        let normalizedIncluded = normalize(includedWrappers)
        // JSONEncoder 的配置与编码是独立条目，330k 条逐条按相同规范 JSON 取 SHA-256 后排序。
        // 复用每线程编码器并分块并行，字节与排序前的摘要语义保持不变（输入顺序仍不影响版本）。
        let includedCount = includedWrappers.count
        let digestWorkers = min(max(1, ProcessInfo.processInfo.activeProcessorCount), max(1, includedCount))
        let digestChunkSize = max(1, (includedCount + digestWorkers - 1) / digestWorkers)
        let digestLock = NSLock()
        var digestParts: [String] = []
        digestParts.reserveCapacity(includedCount)
        let digestWork: (Int) -> Void = { worker in
            let start = worker * digestChunkSize
            let end = min(includedCount, start + digestChunkSize)
            guard start < end else { return }
            let encoder = HealthSyncJSON.encoder()
            var local: [String] = []
            local.reserveCapacity(end - start)
            for index in start..<end {
                if shouldCancel() { return }
                let envelope = ReplayObservationDigestEnvelope(
                    arrivalTimeAvailable: includedWrappers[index].arrivalTimeAvailable,
                    observation: normalizedIncluded[index]
                )
                let digest = (try? encoder.encode(envelope)).map { HealthSyncJSON.sha256Hex($0) } ?? ""
                local.append(digest)
            }
            digestLock.lock()
            digestParts.append(contentsOf: local)
            digestLock.unlock()
        }
        if includedCount > 0 {
            DispatchQueue.concurrentPerform(iterations: digestWorkers, execute: digestWork)
        }
        if shouldCancel() { return cancelledReplayResult() }
        let observationDigests = digestParts.sorted()
        let sortedAnchors = wakeAnchors.sorted {
            if $0.wakeAt != $1.wakeAt { return $0.wakeAt < $1.wakeAt }
            if $0.confirmedAt != $1.confirmedAt { return $0.confirmedAt < $1.confirmedAt }
            return $0.id < $1.id
        }
        // 运动/睡眠/生病排除也改变规则输入；按规范化次序编码，不依赖调用方传入顺序。
        let canonicalExclusions = canonicalConfirmedExclusions(confirmedExclusions)
        let inputRules = ReplayRuleDigest(
            scorePolicy: .current,
            confirmedExclusions: canonicalExclusions
        )
        let rulesFingerprint = "replay-rules-v1-" + String(
            HealthSyncJSON.sha256Hex((try? HealthSyncJSON.encode(inputRules)) ?? Data()).prefix(24)
        )
        let inputPayload = ReplayInputDigest(
            schemaVersion: 1,
            scope: scope,
            windowStart: windowStart,
            windowEnd: now,
            timeZoneIdentifier: calendar.timeZone.identifier,
            scorePolicy: .current,
            confirmedExclusions: canonicalExclusions,
            wakeAnchors: sortedAnchors,
            evaluationTimes: selection.times,
            candidateEvaluationTimeCount: selection.candidateCount,
            wasDownsampled: selection.wasDownsampled,
            observationDigests: observationDigests,
            futureSampledObservationCount: observations.filter { $0.observation.sampledAt > now }.count
        )
        let inputVersion = "replay-input-v1-" + String(
            HealthSyncJSON.sha256Hex((try? HealthSyncJSON.encode(inputPayload)) ?? Data()).prefix(24)
        )
        var metricCounts: [String: Int] = [:]
        for observation in normalizedAll { metricCounts[observation.metric.rawValue, default: 0] += 1 }
        let inputManifest = DiagnosticReplayInputManifest(
            observationCount: normalizedAll.count,
            metricCounts: metricCounts,
            recordedArrivalTimeCount: includedWrappers.filter(\.arrivalTimeAvailable).count,
            simulatedArrivalTimeCount: includedWrappers.filter { !$0.arrivalTimeAvailable }.count,
            acceptedQualityCount: normalizedAll.filter { $0.quality == .accepted }.count,
            rejectedQualityCount: normalizedAll.filter { $0.quality == .rejected }.count,
            ignoredFutureSampledCount: observations.filter { $0.observation.sampledAt > now }.count,
            wakeAnchorCount: wakeAnchors.count,
            candidateEvaluationTimeCount: selection.candidateCount,
            evaluatedTimeCount: selection.times.count,
            wasDownsampled: selection.wasDownsampled,
            baselineHistoryObservationCount: baselineHistory.count,
            confirmedExclusionCount: confirmedExclusions.count
        )

        return DiagnosticReplayResult(
            scope: scope,
            windowStart: windowStart,
            windowEnd: now,
            points: points,
            episodeCount: tracker.episodes.count,
            statusCounts: counts,
            triggerEligibleCount: points.filter(\.isTriggerEligible).count,
            imputedArrivalTimeCount: imputedCount,
            wasDownsampled: selection.wasDownsampled,
            sideEffects: .none,
            deviationPolicyVersion: DeviationScorePolicy.current.policyVersion,
            baselinePolicyVersion: DeviationScorePolicy.sixWindowBaselinePolicyVersion,
            isExperiment: isExperiment,
            limitations: limitations,
            inputVersion: inputVersion,
            inputManifest: inputManifest,
            ruleFingerprint: rulesFingerprint,
            acuteFreshnessSeconds: DeviationScorePolicy.current.freshnessSeconds
        )
    }

    /// 只保留 DeviationDetector 在该时点会读的基线情境：7 天全天，以及各指标最新合格样本
    /// 的钟点情境；若采用唤醒锚点，再加锚点有效的起床后情境与其钟点回退。
    /// 只裁剪版本集合，不改变版本内容、指纹或回退顺序。
    private static func requiredBaselineContexts(
        freshByMetric: [BaselineMetric: [BaselineObservation]],
        anchor: BaselineWakeAnchor?,
        asOf: Date,
        calendar: Calendar,
        policy: BaselinePolicy
    ) -> Set<BaselineContextKey> {
        var contexts: Set<BaselineContextKey> = [
            BaselineContextKey(time: .allDay, activity: nil)
        ]
        let anchorEligible = anchor.map { BaselineEngine.isWakeAnchorEligible($0, asOf: asOf) } ?? false
        for metric in DeviationDetector.acuteJudgmentMetrics {
            guard let latest = freshByMetric[metric]?.last else { continue }
            let components = calendar.dateComponents([.hour, .minute], from: latest.sampledAt)
            let minute: Int = {
                if let hour = components.hour, let minute = components.minute { return hour * 60 + minute }
                let localSeconds = latest.sampledAt.timeIntervalSince1970
                    + Double(calendar.timeZone.secondsFromGMT(for: latest.sampledAt))
                let m = Int(floor(localSeconds / 60)) % 1440
                return m >= 0 ? m : m + 1440
            }()
            contexts.insert(BaselineContextKey(
                time: .timeOfDay(policy.timeOfDayBand(minuteOfDay: minute)), activity: nil
            ))
            if anchorEligible, let anchor {
                let elapsed = latest.sampledAt.timeIntervalSince(anchor.wakeAt)
                if elapsed >= 0, elapsed < policy.morningAlignmentWindowSeconds {
                    contexts.insert(BaselineContextKey(
                        time: .sinceWake(policy.sinceWakeBand(
                            minutesSinceWake: Int(floor(elapsed / 60))
                        )),
                        activity: nil
                    ))
                }
            }
        }
        return contexts
    }

    private static func normalize(_ wrappers: [DiagnosticReplayObservation]) -> [BaselineObservation] {
        wrappers.map { wrapper in
            guard !wrapper.arrivalTimeAvailable else { return wrapper.observation }
            let original = wrapper.observation
            return BaselineObservation(
                id: original.id,
                metric: original.metric,
                value: original.value,
                unit: original.unit,
                sampledAt: original.sampledAt,
                sampleEndedAt: original.sampleEndedAt,
                arrivalAt: original.sampledAt,
                source: original.source,
                activity: original.activity,
                quality: original.quality,
                qualityIssues: original.qualityIssues
            )
        }
    }

    /// 011r：recent90Days 的 windowStart 是展示起点；从它再往前取
    /// max(90 天长期窗口, 基线成熟度历史) 天，保证该范围内任一时点的长期基线有完整输入。
    private static func baselineHistoryStart(
        before windowStart: Date,
        policy: BaselinePolicy,
        calendar: Calendar
    ) -> Date {
        let days = max(BaselineLookback.longTerm.rawValue, max(1, policy.maturityHistoryDays))
        return calendar.date(byAdding: .day, value: -days, to: windowStart)
            ?? windowStart.addingTimeInterval(-TimeInterval(days) * 86_400)
    }

    private static func makeTimeSelection(
        from observations: [BaselineObservation],
        windowStart: Date,
        now: Date,
        maximumEvaluationCount: Int
    ) -> DiagnosticReplayTimeSelection {
        var candidates = Set<Date>()
        for observation in observations {
            candidates.insert(observation.sampledAt)
            candidates.insert(observation.arrivalAt)
        }
        candidates.insert(now)
        let sorted = candidates.filter { $0 >= windowStart && $0 <= now }.sorted()
        guard !sorted.isEmpty else {
            return DiagnosticReplayTimeSelection(times: [], candidateCount: 0, wasDownsampled: false)
        }
        let limit = max(1, maximumEvaluationCount)
        guard sorted.count > limit else {
            return DiagnosticReplayTimeSelection(times: sorted, candidateCount: sorted.count, wasDownsampled: false)
        }
        var selected: [Date] = []
        if limit == 1 {
            selected = [sorted[sorted.count - 1]]
        } else {
            for index in 0..<limit {
                let sourceIndex = Int((Double(index) * Double(sorted.count - 1) / Double(limit - 1)).rounded())
                selected.append(sorted[sourceIndex])
            }
            var seen = Set<Date>()
            selected = selected.filter { seen.insert($0).inserted }
        }
        return DiagnosticReplayTimeSelection(times: selected, candidateCount: sorted.count, wasDownsampled: true)
    }

    private static func makePoint(
        assessment: DeviationAssessment,
        baselinePolicyVersion: String
    ) -> DiagnosticReplayPoint {
        DiagnosticReplayPoint(
            at: assessment.asOf,
            status: assessment.status,
            band: assessment.band,
            direction: assessment.band?.direction,
            isTriggerEligible: assessment.isTriggerEligible,
            confirmationBasis: assessment.confirmationBasis,
            supportingMetrics: assessment.supportingMetrics,
            abstentionReason: assessment.abstentionReason,
            qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [],
            latestHeartRateSampleID: assessment.heartRateMetricResult?.latestSampleID,
            latestHeartRateSampledAt: assessment.latestHeartRateSampledAt,
            confidence: assessment.confidence,
            maturityPhase: assessment.maturityPhase,
            maturitySource: assessment.maturitySource,
            requiredSampleCount: assessment.requiredSampleCount,
            requiredSpanSeconds: assessment.requiredSpanSeconds,
            policyVersion: assessment.policyVersion,
            baselinePolicyVersion: baselinePolicyVersion,
            jointDecision: assessment.jointDecision,
            acuteFreshnessSeconds: assessment.acuteFreshnessSeconds,
            scoreReport: assessment.scoreReport
        )
    }

    private static func canonicalConfirmedExclusions(
        _ exclusions: [BaselineExcludedInterval]
    ) -> [BaselineExcludedInterval] {
        exclusions.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            if lhs.end != rhs.end { return lhs.end < rhs.end }
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            if lhs.confirmedAt != rhs.confirmedAt { return lhs.confirmedAt < rhs.confirmedAt }
            return lhs.id < rhs.id
        }
    }
}

private struct ReplayObservationDigestEnvelope: Encodable {
    let arrivalTimeAvailable: Bool
    let observation: BaselineObservation
}

private struct ReplayRuleDigest: Encodable {
    let scorePolicy: DeviationScorePolicy
    let confirmedExclusions: [BaselineExcludedInterval]
}

private struct ReplayInputDigest: Encodable {
    let schemaVersion: Int
    let scope: DiagnosticReplayHistoryScope
    let windowStart: Date
    let windowEnd: Date
    let timeZoneIdentifier: String
    let scorePolicy: DeviationScorePolicy
    let confirmedExclusions: [BaselineExcludedInterval]
    let wakeAnchors: [BaselineWakeAnchor]
    let evaluationTimes: [Date]
    let candidateEvaluationTimeCount: Int
    let wasDownsampled: Bool
    let observationDigests: [String]
    let futureSampledObservationCount: Int
}
