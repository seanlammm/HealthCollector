import Foundation

public enum BaselineEngine {
    private static let versionIDPrefix = "baseline-v1-"

    /// 分组键必须包含指标：同一时间情境下的心率与 HRV 不能混入同一分布。
    private struct BaselineGroupKey: Hashable {
        let metric: BaselineMetric
        let context: BaselineContextKey
    }

    /// 回放时，只承认在 asOf 前已确认、且不早于所报起床时间的有效性。
    public static func isWakeAnchorEligible(_ anchor: BaselineWakeAnchor, asOf: Date) -> Bool {
        anchor.confirmedAt <= asOf && anchor.confirmedAt >= anchor.wakeAt && anchor.wakeAt <= asOf
    }

    /// 取匹配时间窗内 wakeAt 最新的一条已确认锚点；同一时间的锚点按确认时间、id 收敛。
    public static func eligibleWakeAnchor(
        for date: Date,
        from anchors: [BaselineWakeAnchor],
        asOf: Date,
        policy: BaselinePolicy
    ) -> BaselineWakeAnchor? {
        let window = policy.morningAlignmentWindowSeconds
        return anchors
            .filter { anchor in
                guard isWakeAnchorEligible(anchor, asOf: asOf) else { return false }
                let elapsed = date.timeIntervalSince(anchor.wakeAt)
                return elapsed >= 0 && elapsed < window
            }
            .max { left, right in
                if left.wakeAt != right.wakeAt { return left.wakeAt < right.wakeAt }
                if left.confirmedAt != right.confirmedAt { return left.confirmedAt < right.confirmedAt }
                return left.id < right.id
            }
    }

    private static func minuteOfDay(for date: Date, calendar: Calendar) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        if let hour = components.hour, let minute = components.minute {
            return hour * 60 + minute
        }
        let localSeconds = date.timeIntervalSince1970 + Double(calendar.timeZone.secondsFromGMT(for: date))
        let minutes = Int(floor(localSeconds / 60)) % 1440
        return minutes >= 0 ? minutes : minutes + 1440
    }

    /// 纯规则时间情境：若给定锚点在当前回放时点有效且样本落在晨间窗内，优先用起床后分钟带，
    /// 否则回退到本地钟点带。活动是否已知不影响时间分组。
    public static func timeContext(
        for date: Date,
        calendar: Calendar,
        policy: BaselinePolicy,
        wakeAnchor: BaselineWakeAnchor?,
        asOf: Date
    ) -> BaselineTimeContext {
        let timeOfDay = BaselineTimeContext.timeOfDay(
            policy.timeOfDayBand(minuteOfDay: minuteOfDay(for: date, calendar: calendar))
        )
        guard let anchor = wakeAnchor, isWakeAnchorEligible(anchor, asOf: asOf) else {
            return timeOfDay
        }
        let elapsed = date.timeIntervalSince(anchor.wakeAt)
        guard elapsed >= 0, elapsed < policy.morningAlignmentWindowSeconds else {
            return timeOfDay
        }
        let minutes = Int(floor(elapsed / 60))
        return .sinceWake(policy.sinceWakeBand(minutesSinceWake: minutes))
    }

    private static func windowStart(
        for lookback: BaselineLookback,
        asOf: Date,
        calendar: Calendar
    ) -> Date {
        let startOfDay = calendar.startOfDay(for: asOf)
        // 011r：截至昨天完整本地自然日，[D-N, D)。
        let days = -lookback.rawValue
        return calendar.date(byAdding: .day, value: days, to: startOfDay)
            ?? startOfDay.addingTimeInterval(TimeInterval(days) * 86_400)
    }

    private static func maturityWindowStart(asOf: Date, calendar: Calendar, policy: BaselinePolicy) -> Date {
        let startOfDay = calendar.startOfDay(for: asOf)
        let days = -max(1, policy.maturityHistoryDays)
        return calendar.date(byAdding: .day, value: days, to: startOfDay)
            ?? startOfDay.addingTimeInterval(TimeInterval(days) * 86_400)
    }

    private static func requirement(
        for phase: BaselineMaturityPhase,
        policy: BaselinePolicy
    ) -> BaselineMaturityRequirement? {
        switch phase {
        case .cautious: return policy.cautiousRequirement
        case .graded: return policy.gradedRequirement
        case .stable: return policy.stableRequirement
        case .accumulating: return nil
        }
    }

    private static func passes(
        requirement: BaselineMaturityRequirement,
        effectiveDayCount: Int,
        coverage: Double,
        sampleCount: Int,
        relativeDispersion: Double?
    ) -> Bool {
        guard effectiveDayCount >= requirement.minimumEffectiveDays,
              coverage >= requirement.minimumCoverage,
              sampleCount >= requirement.minimumSampleCount else { return false }
        guard let relativeDispersion, relativeDispersion.isFinite else { return false }
        return relativeDispersion <= requirement.maximumRelativeDispersion
    }

    private static func unmetGates(
        for phase: BaselineMaturityPhase,
        policy: BaselinePolicy,
        effectiveDayCount: Int,
        coverage: Double,
        sampleCount: Int,
        relativeDispersion: Double?
    ) -> [BaselineMaturityGate] {
        guard let next = phase.next, let requirement = requirement(for: next, policy: policy) else {
            return []
        }
        var gates: [BaselineMaturityGate] = []
        if effectiveDayCount < requirement.minimumEffectiveDays { gates.append(.effectiveDays) }
        if coverage < requirement.minimumCoverage { gates.append(.coverage) }
        if sampleCount < requirement.minimumSampleCount { gates.append(.sampleCount) }
        if relativeDispersion == nil || !(relativeDispersion! <= requirement.maximumRelativeDispersion) {
            gates.append(.stability)
        }
        return gates
    }

    private static func maturityAssessment(
        observations: [BaselineObservation],
        windowEnd: Date,
        calendar: Calendar,
        policy: BaselinePolicy,
        distribution: BaselineDistribution
    ) -> BaselineMaturityAssessment {
        let distinctDays = Set(observations.map { calendar.startOfDay(for: $0.sampledAt) })
        let effectiveDayCount = distinctDays.count
        let observedDaySpan: Int
        if let earliest = distinctDays.min() {
            let start = calendar.startOfDay(for: earliest)
            let end = calendar.startOfDay(for: windowEnd)
            let difference = calendar.dateComponents([.day], from: start, to: end).day ?? 0
            // 窗口右端是 D 的零点且不含 D，所以跨度是日差而不是日差 + 1。
            observedDaySpan = max(1, difference)
        } else {
            observedDaySpan = 1
        }
        let coverage = Double(effectiveDayCount) / Double(observedDaySpan)
        let sampleCount = observations.count
        let relativeDispersion = distribution.relativeDispersion

        var phase: BaselineMaturityPhase = .accumulating
        let ladder: [(BaselineMaturityPhase, BaselineMaturityRequirement)] = [
            (.stable, policy.stableRequirement),
            (.graded, policy.gradedRequirement),
            (.cautious, policy.cautiousRequirement),
        ]
        for (candidate, requirement) in ladder {
            if passes(
                requirement: requirement,
                effectiveDayCount: effectiveDayCount,
                coverage: coverage,
                sampleCount: sampleCount,
                relativeDispersion: relativeDispersion
            ) {
                phase = candidate
                break
            }
        }
        let unmet = unmetGates(
            for: phase,
            policy: policy,
            effectiveDayCount: effectiveDayCount,
            coverage: coverage,
            sampleCount: sampleCount,
            relativeDispersion: relativeDispersion
        )
        return BaselineMaturityAssessment(
            phase: phase,
            effectiveDayCount: effectiveDayCount,
            observedDaySpan: observedDaySpan,
            coverage: coverage,
            sampleCount: sampleCount,
            relativeDispersion: relativeDispersion,
            unmetGatesForNextPhase: unmet
        )
    }

    private static func evidence(
        from observations: [BaselineObservation],
        metric: BaselineMetric
    ) -> [BaselineEvidenceSample] {
        observations.map { observation in
            BaselineEvidenceSample(
                id: observation.id,
                value: observation.value,
                unit: metric.normalizedUnit(observation.unit) ?? observation.unit,
                sampledAt: observation.sampledAt,
                sampleEndedAt: observation.sampleEndedAt,
                arrivalAt: observation.arrivalAt,
                source: observation.source,
                activityLevel: observation.activity.effectiveLevel,
                activityEvidenceSampleIDs: observation.activity.evidenceSampleIDs,
                qualityIssues: observation.qualityIssues
            )
        }
    }

    private static func sortedEvidence(_ evidence: [BaselineEvidenceSample]) -> [BaselineEvidenceSample] {
        evidence.sorted { left, right in
            if left.sampledAt != right.sampledAt { return left.sampledAt < right.sampledAt }
            if left.arrivalAt != right.arrivalAt { return left.arrivalAt < right.arrivalAt }
            if left.id != right.id { return left.id < right.id }
            if left.value != right.value { return left.value < right.value }
            return left.unit < right.unit
        }
    }

    private static func sourceSummaries(
        from evidence: [BaselineEvidenceSample]
    ) -> [BaselineSourceSummary] {
        var grouped: [String: [BaselineEvidenceSample]] = [:]
        for sample in evidence {
            grouped[sample.source.identityKey, default: []].append(sample)
        }
        return grouped.map { identityKey, samples in
            BaselineSourceSummary(
                identityKey: identityKey,
                displayName: samples.first?.source.displayName ?? identityKey,
                sampleCount: samples.count,
                earliestSampledAt: samples.map(\.sampledAt).min() ?? samples[0].sampledAt,
                latestSampledAt: samples.map(\.sampledAt).max() ?? samples[0].sampledAt
            )
        }.sorted { $0.identityKey < $1.identityKey }
    }

    private static func issueCounts(from evidence: [BaselineEvidenceSample]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for sample in evidence {
            for issue in sample.qualityIssues {
                counts[issue.rawValue, default: 0] += 1
            }
        }
        return counts
    }

    private static func issueCounts(from observations: [BaselineObservation]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for observation in observations {
            for issue in observation.qualityIssues {
                counts[issue.rawValue, default: 0] += 1
            }
        }
        return counts
    }

    private static func timeSortKey(_ time: BaselineTimeContext) -> String {
        switch time {
        case .timeOfDay(let band):
            return String(format: "0:%05d:%05d", band.startMinute, band.endMinute)
        case .sinceWake(let band):
            return String(format: "1:%05d:%05d", band.startMinute, band.endMinute)
        case .allDay:
            return "2:00000:00000"
        }
    }

    private static func sortedVersions(_ versions: [BaselineVersion]) -> [BaselineVersion] {
        versions.sorted { left, right in
            if left.metric.order != right.metric.order { return left.metric.order < right.metric.order }
            let leftTime = timeSortKey(left.context.time)
            let rightTime = timeSortKey(right.context.time)
            if leftTime != rightTime { return leftTime < rightTime }
            let leftActivity = left.context.activity?.rawValue ?? "~"
            let rightActivity = right.context.activity?.rawValue ?? "~"
            if leftActivity != rightActivity { return leftActivity < rightActivity }
            if left.lookback.rawValue != right.lookback.rawValue {
                return left.lookback.rawValue < right.lookback.rawValue
            }
            return left.id < right.id
        }
    }

    /// 用 asOf 时点可见的原始观测从零构建基线。先按内容算稳定 ID，再排序版本。
    public static func build(
        observations: [BaselineObservation],
        wakeAnchors: [BaselineWakeAnchor] = [],
        asOf: Date,
        calendar: Calendar = Calendar(identifier: .gregorian),
        policy: BaselinePolicy = .candidateV1,
        manualMaturityOverrides: [BaselineManualMaturityOverride] = [],
        confirmedExclusions: [BaselineExcludedInterval] = [],
        requiredMetrics: Set<BaselineMetric>? = nil,
        requiredContexts: Set<BaselineContextKey>? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> BaselineEvaluation {
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }
        var futureNotAvailable = 0
        var qualityRejected = 0
        var invalidValue = 0
        var unitMismatch = 0
        var invalidTimeRange = 0
        var accepted: [BaselineObservation] = []

        for (index, observation) in observations.enumerated() {
            if index.isMultiple(of: 2048), shouldCancel() {
                return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
            }
            if observation.sampledAt > asOf || observation.sampleEndedAt > asOf || observation.arrivalAt > asOf {
                futureNotAvailable += 1
                continue
            }
            if observation.quality == .rejected {
                qualityRejected += 1
                continue
            }
            if !observation.value.isFinite {
                invalidValue += 1
                continue
            }
            if observation.sampleEndedAt < observation.sampledAt {
                invalidTimeRange += 1
                continue
            }
            guard observation.metric.normalizedUnit(observation.unit) != nil else {
                unitMismatch += 1
                continue
            }
            accepted.append(observation)
        }
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }

        // 011o：统一去重口径。被去掉的身份只计一次，不删除原始数据；
        // 先按采样时间/到达时间排序，再以同一样本身份（id+指标+采样时点）收敛。
        let orderedAccepted = accepted.enumerated().sorted { left, right in
            let l = left.element, r = right.element
            if l.sampledAt != r.sampledAt { return l.sampledAt < r.sampledAt }
            if l.arrivalAt != r.arrivalAt { return l.arrivalAt < r.arrivalAt }
            if l.id != r.id { return l.id < r.id }
            return left.offset < right.offset
        }.map(\.element)
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }
        var seenIdentities = Set<String>()
        var deduplicated: [BaselineObservation] = []
        var duplicateCount = 0
        for observation in orderedAccepted {
            let identity = "\(observation.id)|\(observation.metric.rawValue)|\(observation.sampledAt.timeIntervalSince1970)"
            if seenIdentities.insert(identity).inserted {
                deduplicated.append(observation)
            } else {
                duplicateCount += 1
            }
        }
        accepted = deduplicated
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }

        // 只有已确认且在 asOf 前已确认的排除区间生效。活动排除仅用于 7 天全天组；
        // 已确认生病单列排除；30 天同时段与 90 天长期从不按活动过滤。
        let activeExclusions = confirmedExclusions.filter {
            $0.confirmedAt <= asOf && $0.start <= $0.end && $0.start <= asOf
        }
        var confirmedIllnessExcludedCount = 0
        let eligibleForDaily = accepted.filter { observation in
            if activeExclusions.contains(where: { $0.kind == .confirmedIllness && $0.contains(observation.sampledAt) }) {
                confirmedIllnessExcludedCount += 1
                return false
            }
            return true
        }
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }

        let maturityStart = maturityWindowStart(asOf: asOf, calendar: calendar, policy: policy)
        let windowEnd = calendar.startOfDay(for: asOf)
        let maturityEnd = windowEnd
        var groups: [BaselineGroupKey: [BaselineObservation]] = [:]
        for observation in eligibleForDaily {
            if let requiredMetrics, !requiredMetrics.contains(observation.metric) { continue }
            let timeOfDay = BaselineTimeContext.timeOfDay(
                policy.timeOfDayBand(minuteOfDay: minuteOfDay(for: observation.sampledAt, calendar: calendar))
            )
            let level = observation.activity.effectiveLevel
            let dayKey = BaselineGroupKey(
                metric: observation.metric,
                context: BaselineContextKey(time: timeOfDay, activity: nil)
            )
            if requiredContexts == nil || requiredContexts!.contains(dayKey.context) {
                groups[dayKey, default: []].append(observation)
            }
            if level != .unknown {
                let activityKey = BaselineGroupKey(
                    metric: observation.metric,
                    context: BaselineContextKey(time: timeOfDay, activity: level)
                )
                if requiredContexts == nil || requiredContexts!.contains(activityKey.context) {
                    groups[activityKey, default: []].append(observation)
                }
            }
            if let anchor = eligibleWakeAnchor(
                for: observation.sampledAt,
                from: wakeAnchors,
                asOf: asOf,
                policy: policy
            ) {
                let elapsed = observation.sampledAt.timeIntervalSince(anchor.wakeAt)
                let minutes = Int(floor(elapsed / 60))
                let wakeTime = BaselineTimeContext.sinceWake(policy.sinceWakeBand(minutesSinceWake: minutes))
                let wakeKey = BaselineGroupKey(
                    metric: observation.metric,
                    context: BaselineContextKey(time: wakeTime, activity: nil)
                )
                if requiredContexts == nil || requiredContexts!.contains(wakeKey.context) {
                    groups[wakeKey, default: []].append(observation)
                }
                if level != .unknown {
                    let wakeActivityKey = BaselineGroupKey(
                        metric: observation.metric,
                        context: BaselineContextKey(time: wakeTime, activity: level)
                    )
                    if requiredContexts == nil || requiredContexts!.contains(wakeActivityKey.context) {
                        groups[wakeActivityKey, default: []].append(observation)
                    }
                }
            }
        }
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }

        // 7 天全天独立基线：截至昨天的完整窗口；仅排除已确认运动、睡眠时段。
        // 这里不读取 activity.level，也不根据未知/高活动推断过滤；历史活动未知仍保留。
        for observation in eligibleForDaily {
            if let requiredMetrics, !requiredMetrics.contains(observation.metric) { continue }
            let excludedAsActivity = activeExclusions.contains {
                ($0.kind == .confirmedExercise || $0.kind == .confirmedSleep)
                    && $0.contains(observation.sampledAt)
            }
            guard !excludedAsActivity else { continue }
            let key = BaselineGroupKey(
                metric: observation.metric,
                context: BaselineContextKey(time: .allDay, activity: nil)
            )
            if requiredContexts == nil || requiredContexts!.contains(key.context) {
                groups[key, default: []].append(observation)
            }
        }
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }

        let groupEntries = Array(groups)
        let buildGroup: (BaselineGroupKey, [BaselineObservation]) -> [BaselineVersion] = { groupKey, allWindowObservations in
            var versions: [BaselineVersion] = []
            if shouldCancel() { return versions }
            let context = groupKey.context
            let metric = groupKey.metric
            let maturityObservations = allWindowObservations.filter {
                $0.sampledAt >= maturityStart && $0.sampledAt < maturityEnd
            }
            guard !maturityObservations.isEmpty,
                  let maturityDistribution = BaselineDistribution(values: maturityObservations.map(\.value)) else {
                return versions
            }
            let maturity = maturityAssessment(
                observations: maturityObservations,
                windowEnd: windowEnd,
                calendar: calendar,
                policy: policy,
                distribution: maturityDistribution
            )
            let override = manualMaturityOverrides
                .enumerated()
                .filter { $0.element.metric == metric }
                .map(\.element)
                .filter { $0.context == context && $0.markedAt <= asOf }
                .sorted { $0.markedAt < $1.markedAt }
                .last
            // 三项独立基线：7 天=全天；30 天与 90 天用相同的请求时间情境。
            let lookbacks: [BaselineLookback] = context.time == .allDay ? [.recent] : [.primary, .longTerm]
            for lookback in lookbacks {
                if shouldCancel() { return versions }
                let start = windowStart(for: lookback, asOf: asOf, calendar: calendar)
                let filtered = allWindowObservations.filter { $0.sampledAt >= start && $0.sampledAt < windowEnd }
                guard !filtered.isEmpty, let distribution = BaselineDistribution(values: filtered.map(\.value)) else {
                    continue
                }
                let sortedObservations = filtered.sorted { left, right in
                    if left.sampledAt != right.sampledAt { return left.sampledAt < right.sampledAt }
                    if left.arrivalAt != right.arrivalAt { return left.arrivalAt < right.arrivalAt }
                    if left.id != right.id { return left.id < right.id }
                    if left.value != right.value { return left.value < right.value }
                    return left.unit < right.unit
                }
                let samples = sortedEvidence(evidence(from: sortedObservations, metric: metric))
                if shouldCancel() { return versions }
                let fingerprint = HealthSyncJSON.sha256Hex(try! HealthSyncJSON.encode(samples))
                let summaries = sourceSummaries(from: samples)
                let issues = issueCounts(from: samples)
                var version = BaselineVersion(
                    id: "",
                    metric: metric,
                    context: context,
                    lookback: lookback,
                    evaluatedAt: asOf,
                    dataAvailableThrough: asOf,
                    windowStart: start,
                    windowEnd: windowEnd,
                    maturityWindowStart: maturityStart,
                    distribution: distribution,
                    maturity: maturity,
                    developerMaturityOverride: override,
                    qualityIssueCounts: issues,
                    sourceSummaries: summaries,
                    evidence: samples,
                    evidenceFingerprint: fingerprint,
                    policy: policy
                )
                let digest = HealthSyncJSON.sha256Hex(try! HealthSyncJSON.encode(version))
                if shouldCancel() { return versions }
                version.id = versionIDPrefix + String(digest.prefix(24))
                versions.append(version)
            }

            return versions
        }
        let groupLock = NSLock()
        var versions: [BaselineVersion] = []
        let collectGroup: (Int) -> Void = { index in
            if shouldCancel() { return }
            let entry = groupEntries[index]
            let built = buildGroup(entry.key, entry.value)
            if shouldCancel() { return }
            groupLock.lock()
            versions.append(contentsOf: built)
            groupLock.unlock()
        }
        // 011h-1：330k 样本会产出大量版本与证据；每组的 JSON 规范化、SHA-256 与版本摘要互相独立，
        // 并行后仍由 sortedVersions 统一排序，输出与串行路径一致。
        if groupEntries.count > 1 {
            DispatchQueue.concurrentPerform(iterations: groupEntries.count, execute: collectGroup)
        } else {
            for index in groupEntries.indices { collectGroup(index) }
        }
        if shouldCancel() {
            return discardedCancelledEvaluation(asOf: asOf, calendar: calendar, policy: policy)
        }

        let acceptedIssueCounts = issueCounts(from: accepted)
        let exclusions = BaselineExclusionSummary(
            totalInputCount: observations.count,
            acceptedCount: accepted.count,
            duplicateCount: duplicateCount,
            confirmedIllnessExcludedCount: confirmedIllnessExcludedCount,
            futureNotAvailableCount: futureNotAvailable,
            qualityRejectedCount: qualityRejected,
            invalidValueCount: invalidValue,
            unitMismatchCount: unitMismatch,
            invalidTimeRangeCount: invalidTimeRange,
            acceptedQualityIssueCounts: acceptedIssueCounts
        )
        return BaselineEvaluation(
            schemaVersion: 1,
            asOf: asOf,
            timeZoneIdentifier: calendar.timeZone.identifier,
            timeZoneOffsetSeconds: calendar.timeZone.secondsFromGMT(for: asOf),
            policy: policy,
            exclusions: exclusions,
            versions: sortedVersions(versions)
        )
    }

    /// 初始诊断读取取消时返回的空占位；调用方先检查取消旗标并丢弃，不能当作有效基线。
    private static func discardedCancelledEvaluation(
        asOf: Date, calendar: Calendar, policy: BaselinePolicy
    ) -> BaselineEvaluation {
        BaselineEvaluation(
            schemaVersion: 1, asOf: asOf,
            timeZoneIdentifier: calendar.timeZone.identifier,
            timeZoneOffsetSeconds: calendar.timeZone.secondsFromGMT(for: asOf),
            policy: policy,
            exclusions: BaselineExclusionSummary(
                totalInputCount: 0, acceptedCount: 0, duplicateCount: 0,
                confirmedIllnessExcludedCount: 0, futureNotAvailableCount: 0,
                qualityRejectedCount: 0, invalidValueCount: 0,
                unitMismatchCount: 0, invalidTimeRangeCount: 0,
                acceptedQualityIssueCounts: [:]
            ),
            versions: []
        )
    }

}

extension BaselineEvaluation {
    /// 011o 在线判定专用：完全忽略当前活动状态，不把活动未知或缺失作为降置信/弃权理由。
    /// 仍然保留已有的晨间对齐 -> 钟点回退与基线成熟度门槛；返回的原因仅说明实际发生的回退。
    public func resolveIgnoringActivity(
        metric: BaselineMetric,
        at requestedAt: Date,
        calendar: Calendar = Calendar(identifier: .gregorian),
        confirmedWakeAnchor: BaselineWakeAnchor? = nil,
        lookback: BaselineLookback = .primary
    ) -> BaselineResolution {
        let minute: Int = {
            let components = calendar.dateComponents([.hour, .minute], from: requestedAt)
            if let hour = components.hour, let minute = components.minute { return hour * 60 + minute }
            let localSeconds = requestedAt.timeIntervalSince1970
                + Double(calendar.timeZone.secondsFromGMT(for: requestedAt))
            let m = Int(floor(localSeconds / 60)) % 1440
            return m >= 0 ? m : m + 1440
        }()
        let timeOfDay = BaselineTimeContext.timeOfDay(policy.timeOfDayBand(minuteOfDay: minute))
        let eligibleAnchor: BaselineWakeAnchor? = {
            guard let anchor = confirmedWakeAnchor,
                  BaselineEngine.isWakeAnchorEligible(anchor, asOf: asOf) else { return nil }
            let elapsed = requestedAt.timeIntervalSince(anchor.wakeAt)
            guard elapsed >= 0, elapsed < policy.morningAlignmentWindowSeconds else { return nil }
            return anchor
        }()
        let requestedTime: BaselineTimeContext
        if let anchor = eligibleAnchor {
            let minutes = Int(floor(requestedAt.timeIntervalSince(anchor.wakeAt) / 60))
            requestedTime = .sinceWake(policy.sinceWakeBand(minutesSinceWake: minutes))
        } else {
            requestedTime = timeOfDay
        }
        if requestedAt > asOf {
            return BaselineResolution(
                metric: metric, requestedAt: requestedAt, requestedTimeContext: requestedTime,
                requestedActivityLevel: .unknown, attemptedContexts: [], selectedVersion: nil,
                confidence: .reduced, fallbackReasons: [], abstentionReason: .evaluationIsInFuture
            )
        }
        var candidates: [BaselineContextKey] = [BaselineContextKey(time: requestedTime, activity: nil)]
        if eligibleAnchor != nil {
            candidates.append(BaselineContextKey(time: timeOfDay, activity: nil))
        }
        var attempted: [BaselineContextKey] = []
        var selected: BaselineVersion?
        for candidate in candidates {
            attempted.append(candidate)
            if let version = version(metric: metric, context: candidate, lookback: lookback),
               version.effectiveMaturityPhase != .accumulating {
                selected = version
                break
            }
        }
        guard let selected else {
            return BaselineResolution(
                metric: metric, requestedAt: requestedAt, requestedTimeContext: requestedTime,
                requestedActivityLevel: .unknown, attemptedContexts: attempted, selectedVersion: nil,
                confidence: .reduced, fallbackReasons: [], abstentionReason: .insufficientBaseline
            )
        }
        var reasons: [BaselineFallbackReason] = []
        if eligibleAnchor != nil, case .timeOfDay = selected.context.time {
            reasons.append(.wakeAlignmentInsufficient)
        }
        return BaselineResolution(
            metric: metric, requestedAt: requestedAt, requestedTimeContext: requestedTime,
            requestedActivityLevel: .unknown, attemptedContexts: attempted,
            selectedVersion: selected,
            confidence: selected.context.time == requestedTime ? .standard : .reduced,
            fallbackReasons: reasons, abstentionReason: nil
        )
    }
}

extension BaselineEvaluation {
    /// 从请求情境开始，按「晨间 -> 钟点 -> 全活动」逐级回退；只接受非积累期版本。
    /// 回退会降低置信度；没有任何可用版本时明确弃权。
    public func resolve(
        metric: BaselineMetric,
        at requestedAt: Date,
        calendar: Calendar = Calendar(identifier: .gregorian),
        activity: BaselineActivityContext = .unknown,
        confirmedWakeAnchor: BaselineWakeAnchor? = nil,
        lookback: BaselineLookback = .primary
    ) -> BaselineResolution {
        let effectiveActivity = activity.effectiveLevel
        let minute = { () -> Int in
            let components = calendar.dateComponents([.hour, .minute], from: requestedAt)
            if let hour = components.hour, let minute = components.minute { return hour * 60 + minute }
            let localSeconds = requestedAt.timeIntervalSince1970
                + Double(calendar.timeZone.secondsFromGMT(for: requestedAt))
            let m = Int(floor(localSeconds / 60)) % 1440
            return m >= 0 ? m : m + 1440
        }()
        let timeOfDay = BaselineTimeContext.timeOfDay(policy.timeOfDayBand(minuteOfDay: minute))
        let eligibleAnchor: BaselineWakeAnchor? = {
            guard let anchor = confirmedWakeAnchor,
                  BaselineEngine.isWakeAnchorEligible(anchor, asOf: asOf) else { return nil }
            let elapsed = requestedAt.timeIntervalSince(anchor.wakeAt)
            guard elapsed >= 0, elapsed < policy.morningAlignmentWindowSeconds else { return nil }
            return anchor
        }()
        let requestedTime: BaselineTimeContext
        if let anchor = eligibleAnchor {
            let minutes = Int(floor(requestedAt.timeIntervalSince(anchor.wakeAt) / 60))
            requestedTime = .sinceWake(policy.sinceWakeBand(minutesSinceWake: minutes))
        } else {
            requestedTime = timeOfDay
        }

        if requestedAt > asOf {
            return BaselineResolution(
                metric: metric,
                requestedAt: requestedAt,
                requestedTimeContext: requestedTime,
                requestedActivityLevel: effectiveActivity,
                attemptedContexts: [],
                selectedVersion: nil,
                confidence: .reduced,
                fallbackReasons: [],
                abstentionReason: .evaluationIsInFuture
            )
        }

        var candidates: [BaselineContextKey] = []
        if eligibleAnchor != nil {
            if effectiveActivity != .unknown {
                candidates.append(BaselineContextKey(time: requestedTime, activity: effectiveActivity))
            }
            candidates.append(BaselineContextKey(time: requestedTime, activity: nil))
            if effectiveActivity != .unknown {
                candidates.append(BaselineContextKey(time: timeOfDay, activity: effectiveActivity))
            }
            candidates.append(BaselineContextKey(time: timeOfDay, activity: nil))
        } else {
            if effectiveActivity != .unknown {
                candidates.append(BaselineContextKey(time: timeOfDay, activity: effectiveActivity))
            }
            candidates.append(BaselineContextKey(time: timeOfDay, activity: nil))
        }

        var attempted: [BaselineContextKey] = []
        var selected: BaselineVersion?
        for candidate in candidates {
            attempted.append(candidate)
            if let version = version(metric: metric, context: candidate, lookback: lookback),
               version.effectiveMaturityPhase != .accumulating {
                selected = version
                break
            }
        }

        guard let selected else {
            return BaselineResolution(
                metric: metric,
                requestedAt: requestedAt,
                requestedTimeContext: requestedTime,
                requestedActivityLevel: effectiveActivity,
                attemptedContexts: attempted,
                selectedVersion: nil,
                confidence: .reduced,
                fallbackReasons: [],
                abstentionReason: .insufficientBaseline
            )
        }

        var reasons: [BaselineFallbackReason] = []
        if effectiveActivity == .unknown { reasons.append(.unknownActivity) }
        if eligibleAnchor != nil, case .timeOfDay = selected.context.time {
            reasons.append(.wakeAlignmentInsufficient)
        }
        if effectiveActivity != .unknown, selected.context.activity == nil {
            reasons.append(.activityContextInsufficient)
        }
        let exactMatch = effectiveActivity != .unknown
            && selected.context == BaselineContextKey(time: requestedTime, activity: effectiveActivity)
        return BaselineResolution(
            metric: metric,
            requestedAt: requestedAt,
            requestedTimeContext: requestedTime,
            requestedActivityLevel: effectiveActivity,
            attemptedContexts: attempted,
            selectedVersion: selected,
            confidence: exactMatch ? .standard : .reduced,
            fallbackReasons: reasons,
            abstentionReason: nil
        )
    }
}
