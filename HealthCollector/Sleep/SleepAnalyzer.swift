import Foundation

/// 010 睡眠分析器。输入是纯值类型，输出是可直接展示/导出的夜晚结果。
/// 规则版本固定为 v1；任何规则调整都必须先改 sleep-rules 文档并升版本。
struct SleepAnalyzer {
    let parameters: SleepParameters
    let boundary: Date
    let fallbackTimeZone: TimeZone

    init(
        parameters: SleepParameters = .v1,
        boundary: Date = Date(),
        fallbackTimeZone: TimeZone = .current
    ) {
        self.parameters = parameters
        self.boundary = boundary
        self.fallbackTimeZone = fallbackTimeZone
    }

    func analyze(
        samples: [SleepRawSample],
        annotations: [SleepAnnotationSummary] = [],
        windowDays: Int = 14,
        overrides: [SleepNightOverride] = [],
        manualSegments: [SleepManualSegment] = []
    ) -> SleepDashboard {
        let uniqueSamples = deduplicated(samples)
        var issues: [SleepIssue] = []
        var normalized: [NormalizedInterval] = []
        var intervalByUUID: [String: NormalizedInterval] = [:]

        for sample in uniqueSamples {
            let classification = SleepSourceClassifier.classify(sample)
            let stage = SleepStage.from(categoryCode: sample.categoryCode)
            let timeZone = resolvedTimeZone(for: sample)
            let duration = sample.endDate.timeIntervalSince(sample.startDate)

            var anomalyCodes: [SleepIssueCode] = []
            if duration <= 0 {
                anomalyCodes.append(.invalidInterval)
                issues.append(issue(
                    .invalidInterval,
                    message: "结束时间不晚于开始时间，已保留原始样本并从计算中排除。",
                    severity: .blocking,
                    uuids: [sample.uuid]
                ))
            } else if duration > parameters.maxSleepDurationSeconds {
                anomalyCodes.append(.durationOver24Hours)
                issues.append(issue(
                    .durationOver24Hours,
                    message: "单段睡眠超过 24 小时，已保留原始样本并从计算中排除。",
                    severity: .blocking,
                    uuids: [sample.uuid]
                ))
            }
            if sample.endDate > boundary.addingTimeInterval(parameters.futureToleranceSeconds) {
                anomalyCodes.append(.futureData)
                issues.append(issue(
                    .futureData,
                    message: "样本结束时间超出现在 5 分钟以上，已保留原始样本并从计算中排除。",
                    severity: .warning,
                    uuids: [sample.uuid]
                ))
            }
            if stage == .unknown {
                anomalyCodes.append(.unknownStageCode)
                issues.append(issue(
                    .unknownStageCode,
                    message: "未知睡眠分期码 \(sample.categoryCode.map(String.init) ?? "nil")，未猜测归类。",
                    severity: .warning,
                    uuids: [sample.uuid]
                ))
            }
            if classification.hasClassificationConflict {
                issues.append(issue(
                    .sourceClassificationConflict,
                    message: "来源元数据同时包含 Watch 与非 Watch 标记，无法归类，仅保留原始样本。",
                    severity: .warning,
                    uuids: [sample.uuid]
                ))
            }
            if timeZone.wasInferred {
                issues.append(issue(
                    .timeZoneInferred,
                    message: "样本缺少可用来源时区，改用当前时区判断醒来日。",
                    severity: .warning,
                    uuids: [sample.uuid]
                ))
            }

            let computable = duration > 0
                && duration <= parameters.maxSleepDurationSeconds
                && sample.endDate <= boundary.addingTimeInterval(parameters.futureToleranceSeconds)
                && stage != .unknown

            let interval = NormalizedInterval(
                sample: sample,
                stage: stage,
                classification: classification,
                startDate: sample.startDate,
                endDate: sample.endDate,
                timeZone: timeZone.value,
                anomalyCodes: anomalyCodes,
                isComputable: computable
            )
            normalized.append(interval)
            intervalByUUID[sample.uuid] = interval
        }

        let watchSamples = normalized.filter { $0.classification.category == .appleWatch }
        let watchComputable = watchSamples.filter(\.isComputable)
        let watchBySource = Dictionary(grouping: watchComputable, by: { $0.classification.sourceKey })

        var watchEpisodes: [SleepEpisode] = []
        for (_, intervals) in watchBySource {
            let built = buildEpisodes(sourceIntervals: intervals)
            watchEpisodes.append(contentsOf: built.episodes)
            issues.append(contentsOf: built.issues)
        }

        let episodesByDay = Dictionary(grouping: watchEpisodes, by: { "\($0.wakeDateKey)|\($0.timeZoneIdentifier)" })
        let dayKeys = makeDayKeys(windowDays: windowDays)
        let qualityByDay = makeQualityByDay(annotations)
        let overridesByNight = Dictionary(overrides.map { ($0.nightID, $0) }, uniquingKeysWith: { first, _ in first })
        let manualByDay = Dictionary(grouping: manualSegments, by: \.wakeDateKey)
        var nights: [SleepNight] = []

        for dayKey in dayKeys {
            let candidates = episodesByDay
                .filter { $0.key.hasPrefix(dayKey + "|") }
                .map { key, episodes in
                    makeCandidate(key: key, episodes: episodes, overridesByNight: overridesByNight)
                }
                .sorted(by: candidateSort)

            if let candidate = candidates.first {
                nights.append(makeNight(
                    dayKey: dayKey,
                    candidate: candidate,
                    watchSamples: watchSamples,
                    normalized: normalized,
                    intervalByUUID: intervalByUUID,
                    globalIssues: issues,
                    quality: qualityByDay[dayKey],
                    manualSegments: manualByDay[dayKey] ?? []
                ))
            } else {
                nights.append(makeMissingNight(
                    dayKey: dayKey,
                    normalized: normalized,
                    intervalByUUID: intervalByUUID,
                    globalIssues: issues,
                    quality: qualityByDay[dayKey],
                    manualSegments: manualByDay[dayKey] ?? []
                ))
            }
        }

        let diagnostics = SleepSourceClassifier.diagnostics(samples: uniqueSamples)
        return SleepDashboard(
            generatedAt: boundary,
            windowDays: windowDays,
            nights: nights.sorted { $0.wakeDateKey > $1.wakeDateKey },
            sourceDiagnostics: diagnostics,
            ruleVersion: SleepRules.version,
            manualSegments: manualSegments.sorted { $0.startDate > $1.startDate }
        )
    }

    // MARK: - Normalization helpers

    private struct NormalizedInterval {
        let sample: SleepRawSample
        let stage: SleepStage
        let classification: SleepSourceClassification
        let startDate: Date
        let endDate: Date
        let timeZone: TimeZone
        let anomalyCodes: [SleepIssueCode]
        let isComputable: Bool
    }

    private struct EpisodeBuild {
        let episodes: [SleepEpisode]
        let issues: [SleepIssue]
    }

    private struct NightCandidate {
        let groupKey: String
        let dateKey: String
        let timeZoneIdentifier: String
        let episodesBySource: [String: [SleepEpisode]]
        let primarySourceKey: String
        let primaryEpisodes: [SleepEpisode]
        let mainEpisode: SleepEpisode
        let mainSleepSource: SleepMainSleepSource
        let confirmedAt: Date?
        let isOverrideStale: Bool

        var sourceCount: Int { episodesBySource.count }
    }

    private func deduplicated(_ samples: [SleepRawSample]) -> [SleepRawSample] {
        var seenUUIDs = Set<String>()
        var seenIntervals = Set<String>()
        var result: [SleepRawSample] = []
        for sample in samples where seenUUIDs.insert(sample.uuid).inserted {
            // §5：同设备、同起止、同分类码的重复记录只保留一条；UUID 不同也不重复计数。
            let intervalKey = [
                sample.sourceKey,
                String(sample.startDate.timeIntervalSince1970),
                String(sample.endDate.timeIntervalSince1970),
                sample.categoryCode.map(String.init) ?? "nil"
            ].joined(separator: "|")
            guard seenIntervals.insert(intervalKey).inserted else { continue }
            result.append(sample)
        }
        return result
    }

    private func resolvedTimeZone(for sample: SleepRawSample) -> (value: TimeZone, wasInferred: Bool) {
        if let zone = validTimeZone(sample.sourceTimeZoneIdentifier) {
            return (zone, false)
        }
        return (fallbackTimeZone, true)
    }

    private func validTimeZone(_ identifier: String?) -> TimeZone? {
        guard let identifier, !identifier.isEmpty else { return nil }
        return TimeZone(identifier: identifier)
    }

    private func mostFrequentTimeZone(in group: [NormalizedInterval]) -> TimeZone? {
        var counts: [String: Int] = [:]
        for interval in group {
            guard let identifier = validTimeZone(interval.sample.sourceTimeZoneIdentifier)?.identifier else { continue }
            counts[identifier, default: 0] += 1
        }
        let best = counts.max { lhs, rhs in
            if lhs.value == rhs.value { return lhs.key > rhs.key }
            return lhs.value < rhs.value
        }
        return best.flatMap { TimeZone(identifier: $0.key) }
    }

    private func makeDayKeys(windowDays: Int) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = fallbackTimeZone
        let boundaryDay = calendar.startOfDay(for: boundary)
        return (0..<max(1, windowDays)).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: boundaryDay) else { return nil }
            return dateKey(for: date, timeZone: fallbackTimeZone)
        }
    }

    private func dateKey(for date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    /// 醒来日：结束时刻的本地日历日；恰 00:00:00 取前一日。
    private func wakeDateKey(for endDate: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute, .second], from: endDate)
        if components.hour == 0, components.minute == 0, components.second == 0 {
            return dateKey(for: endDate.addingTimeInterval(-1), timeZone: timeZone)
        }
        return dateKey(for: endDate, timeZone: timeZone)
    }

    // MARK: - Episode construction

    private func buildEpisodes(sourceIntervals: [NormalizedInterval]) -> EpisodeBuild {
        let asleep = sourceIntervals.filter { $0.stage.isAsleep }.sorted {
            if $0.startDate == $1.startDate { return $0.endDate < $1.endDate }
            return $0.startDate < $1.startDate
        }
        guard !asleep.isEmpty else { return EpisodeBuild(episodes: [], issues: []) }

        let awakeRanges = mergedRanges(sourceIntervals.filter { $0.stage == .awake }.map { ($0.startDate, $0.endDate) })
        var groups: [[NormalizedInterval]] = []
        var current: [NormalizedInterval] = []

        for interval in asleep {
            guard let first = current.first else {
                current = [interval]
                continue
            }
            let currentEnd = current.map(\.endDate).max() ?? first.endDate
            let gap = interval.startDate.timeIntervalSince(currentEnd)
            let touches = gap <= parameters.touchToleranceSeconds
            let bridgeable = gap > 0
                && gap <= parameters.mergeGapSeconds
                && coversGap(from: currentEnd, to: interval.startDate, awakeRanges: awakeRanges)
            if touches || bridgeable {
                current.append(interval)
            } else {
                groups.append(current)
                current = [interval]
            }
        }
        if !current.isEmpty { groups.append(current) }

        var episodes: [SleepEpisode] = []
        var issues: [SleepIssue] = []
        for group in groups {
            let built = buildEpisode(group: group, sourceIntervals: sourceIntervals, awakeRanges: awakeRanges)
            episodes.append(built.episode)
            issues.append(contentsOf: built.issues)
        }
        return EpisodeBuild(episodes: episodes, issues: issues)
    }

    private func buildEpisode(
        group: [NormalizedInterval],
        sourceIntervals: [NormalizedInterval],
        awakeRanges: [(Date, Date)]
    ) -> (episode: SleepEpisode, issues: [SleepIssue]) {
        let start = group.map(\.startDate).min() ?? group[0].startDate
        let end = group.map(\.endDate).max() ?? group[0].endDate
        let overlapIssues = stageOverlapIssues(group)
        let hasOverlap = !overlapIssues.isEmpty

        var stageSeconds: [SleepStage: TimeInterval] = [:]
        for stage in SleepStage.allCases where stage.isAsleep {
            let ranges = group.filter { $0.stage == stage }.map { ($0.startDate, $0.endDate) }
            let seconds = unionSeconds(ranges)
            if seconds > 0 { stageSeconds[stage] = seconds }
        }
        let asleepSeconds = unionSeconds(group.map { ($0.startDate, $0.endDate) })

        let clippedAwake = clippedRanges(awakeRanges, start: start, end: end)
        let awakeSeconds = unionSeconds(clippedAwake)
        let awakeSegmentCount = mergedRanges(clippedAwake).count

        let inBedRanges = clippedRanges(
            sourceIntervals.filter { $0.stage == .inBed }.map { ($0.startDate, $0.endDate) },
            start: start,
            end: end
        )
        let inBedSeconds = unionSeconds(inBedRanges)

        // §4.2：结束样本时区 → episode 内出现次数最多的合法时区 → 设备当前时区。
        let endInterval = group.max { lhs, rhs in
            if lhs.endDate == rhs.endDate { return lhs.startDate < rhs.startDate }
            return lhs.endDate < rhs.endDate
        } ?? group[0]
        let endZone = validTimeZone(endInterval.sample.sourceTimeZoneIdentifier)
            ?? mostFrequentTimeZone(in: group)
            ?? fallbackTimeZone
        let uniqueZones = Set(group.compactMap { validTimeZone($0.sample.sourceTimeZoneIdentifier)?.identifier })
        var issues: [SleepIssue] = overlapIssues
        if uniqueZones.count > 1 {
            issues.append(issue(
                .timeZoneChanged,
                message: "同一主睡眠 episode 跨多个来源时区，按结束时区归属醒来日。",
                severity: .warning,
                uuids: group.map(\.sample.uuid)
            ))
        }

        let episode = SleepEpisode(
            episodeID: "sleep-episode:\(group[0].classification.sourceKey):\(Int(start.timeIntervalSince1970))-\(Int(end.timeIntervalSince1970))",
            sourceKey: group[0].classification.sourceKey,
            sourceName: group[0].classification.sourceName,
            sourceCategory: group[0].classification.category,
            deviceModel: group.compactMap(\.classification.deviceModel).first,
            startDate: start,
            endDate: end,
            asleepSeconds: asleepSeconds,
            awakeSeconds: awakeSeconds,
            inBedSeconds: inBedSeconds > 0 ? inBedSeconds : nil,
            awakeSegmentCount: awakeSegmentCount,
            stageSeconds: stageSeconds,
            hasStageOverlap: hasOverlap,
            timeZoneIdentifier: endZone.identifier,
            wakeDateKey: wakeDateKey(for: end, timeZone: endZone),
            sampleUUIDs: group.map(\.sample.uuid)
        )
        return (episode, issues)
    }

    private func stageOverlapIssues(_ group: [NormalizedInterval]) -> [SleepIssue] {
        guard group.count > 1 else { return [] }
        var issues: [SleepIssue] = []
        for i in 0..<(group.count - 1) {
            for j in (i + 1)..<group.count {
                let a = group[i]
                let b = group[j]
                guard a.stage != b.stage, a.stage.isAsleep, b.stage.isAsleep else { continue }
                // v1.0.1：HealthKit 相邻分期的边界可相差 1 个 double ULP；
                // 只把超过 touchToleranceSeconds 的重叠视为真实分期冲突。
                let overlapSeconds = min(a.endDate, b.endDate)
                    .timeIntervalSince(max(a.startDate, b.startDate))
                guard overlapSeconds > parameters.touchToleranceSeconds else { continue }
                issues.append(issue(
                    .sameDeviceStageOverlap,
                    message: "同一设备的分期段重叠：\(a.stage.label) 与 \(b.stage.label)。保留原始样本并标记冲突。",
                    severity: .warning,
                    uuids: [a.sample.uuid, b.sample.uuid]
                ))
            }
        }
        return issues
    }

    // MARK: - Night selection

    private func makeCandidate(
        key: String,
        episodes: [SleepEpisode],
        overridesByNight: [String: SleepNightOverride]
    ) -> NightCandidate {
        let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let dateKey = parts.first ?? ""
        let timeZoneIdentifier = parts.count > 1 ? parts[1] : fallbackTimeZone.identifier
        let bySource = Dictionary(grouping: episodes, by: { $0.sourceKey })

        let primary = bySource.max { lhs, rhs in
            let left = lhs.value.reduce(0) { $0 + $1.asleepSeconds }
            let right = rhs.value.reduce(0) { $0 + $1.asleepSeconds }
            if left == right {
                let leftStart = lhs.value.map(\.startDate).min() ?? .distantFuture
                let rightStart = rhs.value.map(\.startDate).min() ?? .distantFuture
                return leftStart > rightStart
            }
            return left < right
        }

        let primaryKey = primary?.key ?? ""
        let sortedPrimary = (bySource[primaryKey] ?? []).sorted(by: episodeSort)
        let automaticMain = sortedPrimary.first ?? episodes[0]

        // §10：覆盖记录只选择现有候选，不改候选起止；候选失效时回退自动候选并标记。
        let nightID = "sleep-night:\(dateKey):\(timeZoneIdentifier)"
        let override = overridesByNight[nightID]
        let overriddenMain = override.flatMap { record in
            sortedPrimary.first { $0.episodeID == record.candidateID }
        }
        let isStale = override != nil && overriddenMain == nil
        let main = overriddenMain ?? automaticMain

        return NightCandidate(
            groupKey: key,
            dateKey: dateKey,
            timeZoneIdentifier: timeZoneIdentifier,
            episodesBySource: bySource,
            primarySourceKey: primaryKey,
            primaryEpisodes: sortedPrimary,
            mainEpisode: main,
            mainSleepSource: overriddenMain == nil ? .auto : .userOverride,
            confirmedAt: overriddenMain == nil ? nil : override?.confirmedAt,
            isOverrideStale: isStale
        )
    }

    private func candidateSort(_ lhs: NightCandidate, _ rhs: NightCandidate) -> Bool {
        if lhs.mainEpisode.asleepSeconds != rhs.mainEpisode.asleepSeconds {
            return lhs.mainEpisode.asleepSeconds > rhs.mainEpisode.asleepSeconds
        }
        if lhs.mainEpisode.startDate != rhs.mainEpisode.startDate {
            return lhs.mainEpisode.startDate < rhs.mainEpisode.startDate
        }
        return lhs.mainEpisode.endDate < rhs.mainEpisode.endDate
    }

    private func episodeSort(_ lhs: SleepEpisode, _ rhs: SleepEpisode) -> Bool {
        if lhs.asleepSeconds != rhs.asleepSeconds { return lhs.asleepSeconds > rhs.asleepSeconds }
        if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
        return lhs.endDate < rhs.endDate
    }

    private func makeNight(
        dayKey: String,
        candidate: NightCandidate,
        watchSamples: [NormalizedInterval],
        normalized: [NormalizedInterval],
        intervalByUUID: [String: NormalizedInterval],
        globalIssues: [SleepIssue],
        quality: SleepAnnotationSummary?,
        manualSegments: [SleepManualSegment]
    ) -> SleepNight {
        let main = candidate.mainEpisode
        let dayWatchSamples = watchSamples.filter {
            wakeDateKey(for: $0.endDate, timeZone: $0.timeZone) == dayKey
        }
        var issues = globalIssues.filter {
            issueApplies($0, dayKey: dayKey, main: main, intervalByUUID: intervalByUUID)
        }
        if candidate.sourceCount > 1 {
            issues.append(issue(
                .multipleWatchDevices,
                message: "同一醒来日有 \(candidate.sourceCount) 个 Watch 来源；按 asleep 时长选主设备，其他仅对照。",
                severity: .warning,
                uuids: []
            ))
        }
        if candidate.isOverrideStale {
            issues.append(issue(
                .overrideStale,
                message: "该夜的用户改选候选已不存在，已回退到自动主睡眠；请重新确认。",
                severity: .warning,
                uuids: []
            ))
        }

        var blockingReasons: [String] = []
        if main.hasStageOverlap {
            blockingReasons.append(SleepIssueCode.mainSleepStageOverlap.rawValue)
            issues.append(issue(
                .mainSleepStageOverlap,
                message: "主睡眠包含同设备异分期重叠，分期占比不可用，本夜不计有效。",
                severity: .blocking,
                uuids: main.sampleUUIDs
            ))
        }

        // §5：异常只影响与它相交的“同一主设备”主睡眠候选；其他来源的异常不算同源冲突。
        let intersectingAnomalies = normalized.filter { interval in
            guard interval.classification.sourceKey == main.sourceKey else { return false }
            guard !interval.isComputable || interval.stage == .unknown else { return false }
            return overlaps(interval.startDate, interval.endDate, main.startDate, main.endDate)
        }
        if !intersectingAnomalies.isEmpty {
            blockingReasons.append(SleepIssueCode.mainSleepIntersectsAnomaly.rawValue)
            issues.append(issue(
                .mainSleepIntersectsAnomaly,
                message: "主睡眠与异常/未知分期样本相交，本夜不计有效。",
                severity: .blocking,
                uuids: intersectingAnomalies.map(\.sample.uuid)
            ))
        }

        let comparison = makeComparisons(
            dayKey: dayKey,
            primarySourceKey: candidate.primarySourceKey,
            normalized: normalized
        )

        var reasons = blockingReasons
        let state: SleepNightState
        if main.endDate > boundary.addingTimeInterval(parameters.futureToleranceSeconds) {
            state = .invalid
            reasons.append(SleepIssueCode.futureData.rawValue)
        } else if main.endDate > boundary.addingTimeInterval(-parameters.futureToleranceSeconds) {
            state = .recording
            reasons.append(SleepIssueCode.nightRecording.rawValue)
            issues.append(issue(
                .nightRecording,
                message: "主睡眠刚结束或仍在记录窗口内，本夜暂不作为完整夜。",
                severity: .warning,
                uuids: main.sampleUUIDs
            ))
        } else if !reasons.isEmpty {
            state = .invalid
        } else {
            state = .valid
        }

        let allSleepSeconds = candidate.primaryEpisodes.reduce(0) { $0 + $1.asleepSeconds }
        let otherSleep = candidate.primaryEpisodes.filter { $0.episodeID != main.episodeID }
        let uniqueIssues = deduplicatedIssues(issues)

        return SleepNight(
            nightID: "sleep-night:\(dayKey):\(candidate.timeZoneIdentifier)",
            wakeDateKey: dayKey,
            timeZoneIdentifier: candidate.timeZoneIdentifier,
            state: state,
            isValid: state == .valid,
            primarySourceKey: candidate.primarySourceKey,
            primarySourceName: main.sourceName,
            primarySourceCategory: main.sourceCategory,
            primaryDeviceName: main.deviceModel,
            mainEpisode: main,
            otherSleep: otherSleep,
            comparison: comparison,
            issues: uniqueIssues,
            validityReasons: reasons,
            allSleepSeconds: allSleepSeconds,
            watchSampleCount: dayWatchSamples.count,
            sleepQualityRating: quality?.rating,
            sleepQualityNote: quality?.note,
            ruleVersion: SleepRules.version,
            mainSleepSource: candidate.mainSleepSource,
            confirmedAt: candidate.confirmedAt,
            manualSegments: manualSegments,
            isOverrideStale: candidate.isOverrideStale
        )
    }

    private func makeMissingNight(
        dayKey: String,
        normalized: [NormalizedInterval],
        intervalByUUID: [String: NormalizedInterval],
        globalIssues: [SleepIssue],
        quality: SleepAnnotationSummary?,
        manualSegments: [SleepManualSegment]
    ) -> SleepNight {
        let watchCount = normalized.filter {
            $0.classification.category == .appleWatch
                && wakeDateKey(for: $0.endDate, timeZone: $0.timeZone) == dayKey
        }.count
        let otherCount = normalized.filter {
            $0.classification.category != .appleWatch
                && $0.classification.category != .unknown
                && $0.isComputable
                && $0.stage.isAsleep
                && wakeDateKey(for: $0.endDate, timeZone: $0.timeZone) == dayKey
        }.count

        let hasWatchSamples = watchCount > 0
        let dayIssues = globalIssues.filter { issue in
            issue.sampleUUIDs.contains { uuid in
                guard let interval = intervalByUUID[uuid] else { return false }
                return wakeDateKey(for: interval.endDate, timeZone: interval.timeZone) == dayKey
            }
        }
        var issues: [SleepIssue] = dayIssues
        var validityReasons: [String] = []
        if hasWatchSamples {
            issues.append(issue(
                .noAsleepIntervals,
                message: "该醒来日有 Watch 样本，但没有有效的 asleep 区间；本夜不计有效。",
                severity: .blocking,
                uuids: []
            ))
            issues.append(issue(
                .noMainSleepCandidate,
                message: "没有可判定的主睡眠候选；本夜不计有效。",
                severity: .blocking,
                uuids: []
            ))
            validityReasons = [
                SleepIssueCode.noAsleepIntervals.rawValue,
                SleepIssueCode.noMainSleepCandidate.rawValue
            ]
        } else {
            issues.append(issue(
                .missingNight,
                message: "该醒来日没有可用的 Watch 睡眠样本；缺测保留在分母中。",
                severity: .warning,
                uuids: []
            ))
            validityReasons = [SleepIssueCode.noPrimarySourceSamples.rawValue]
        }
        if otherCount > 0 {
            issues.append(issue(
                .nonPrimarySourceOnly,
                message: "该日只有非 Watch 来源睡眠，按规则不补位、不参与主睡眠。",
                severity: .warning,
                uuids: []
            ))
        }

        return SleepNight(
            nightID: "sleep-night:\(dayKey):\(fallbackTimeZone.identifier)",
            wakeDateKey: dayKey,
            timeZoneIdentifier: fallbackTimeZone.identifier,
            state: hasWatchSamples ? .invalid : .missing,
            isValid: false,
            primarySourceKey: nil,
            primarySourceName: nil,
            primarySourceCategory: nil,
            primaryDeviceName: nil,
            mainEpisode: nil,
            otherSleep: [],
            comparison: makeComparisons(dayKey: dayKey, primarySourceKey: nil, normalized: normalized),
            issues: deduplicatedIssues(issues),
            validityReasons: validityReasons,
            allSleepSeconds: 0,
            watchSampleCount: watchCount,
            sleepQualityRating: quality?.rating,
            sleepQualityNote: quality?.note,
            ruleVersion: SleepRules.version,
            manualSegments: manualSegments
        )
    }

    private func makeComparisons(
        dayKey: String,
        primarySourceKey: String?,
        normalized: [NormalizedInterval]
    ) -> [SleepComparison] {
        let comparisonIntervals = normalized.filter {
            $0.isComputable
                && $0.stage.isAsleep
                && $0.classification.category != .unknown
                && $0.classification.sourceKey != primarySourceKey
                && wakeDateKey(for: $0.endDate, timeZone: $0.timeZone) == dayKey
        }
        let bySource = Dictionary(grouping: comparisonIntervals, by: { $0.classification.sourceKey })
        return bySource.compactMap { key, intervals -> SleepComparison? in
            guard let first = intervals.first else { return nil }
            let start = intervals.map(\.startDate).min() ?? first.startDate
            let end = intervals.map(\.endDate).max() ?? first.endDate
            let seconds = unionSeconds(intervals.map { ($0.startDate, $0.endDate) })
            guard seconds > 0 else { return nil }
            let category = first.classification.category
            let isAutoSleep = category == .autoSleep
            let note: String
            if category == .appleWatch {
                note = "其他 Watch 设备，仅对照，不参与主睡眠。"
            } else if isAutoSleep {
                note = "AutoSleep 仅对照，不参与主睡眠、不补位。"
            } else if category == .iphone {
                note = "iPhone 睡眠仅对照，不参与主睡眠、不补位。"
            } else {
                note = "其他来源仅对照，不参与主睡眠、不补位。"
            }
            return SleepComparison(
                sourceKey: key,
                sourceName: first.classification.sourceName,
                sourceCategory: category,
                deviceModel: intervals.compactMap(\.classification.deviceModel).first,
                startDate: start,
                endDate: end,
                asleepSeconds: seconds,
                isAutoSleep: isAutoSleep,
                includedInPrimary: false,
                note: note
            )
        }.sorted { lhs, rhs in
            if lhs.sourceCategory != rhs.sourceCategory {
                return categoryRank(lhs.sourceCategory) < categoryRank(rhs.sourceCategory)
            }
            return lhs.sourceName < rhs.sourceName
        }
    }

    private func categoryRank(_ category: SleepSourceCategory) -> Int {
        switch category {
        case .appleWatch: return 0
        case .autoSleep: return 1
        case .iphone: return 2
        case .other: return 3
        case .unknown: return 4
        }
    }

    // MARK: - Issue association

    private func issueApplies(
        _ issue: SleepIssue,
        dayKey: String,
        main: SleepEpisode,
        intervalByUUID: [String: NormalizedInterval]
    ) -> Bool {
        let intervals = issue.sampleUUIDs.compactMap { intervalByUUID[$0] }
        guard !intervals.isEmpty else { return false }
        for interval in intervals {
            // 只有主睡眠同源样本的异常才挂到本夜；其他来源只出现在对照区。
            guard interval.classification.sourceKey == main.sourceKey else { continue }
            if wakeDateKey(for: interval.endDate, timeZone: interval.timeZone) == dayKey {
                return true
            }
            if overlaps(interval.startDate, interval.endDate, main.startDate, main.endDate) {
                return true
            }
        }
        return false
    }

    private func deduplicatedIssues(_ issues: [SleepIssue]) -> [SleepIssue] {
        var seen = Set<String>()
        var result: [SleepIssue] = []
        for issue in issues where seen.insert(issue.id).inserted {
            result.append(issue)
        }
        return result
    }

    private func makeQualityByDay(_ annotations: [SleepAnnotationSummary]) -> [String: SleepAnnotationSummary] {
        var result: [String: SleepAnnotationSummary] = [:]
        for annotation in annotations {
            let key = dateKey(for: annotation.occurredAt, timeZone: fallbackTimeZone)
            if let existing = result[key], existing.occurredAt >= annotation.occurredAt { continue }
            result[key] = annotation
        }
        return result
    }

    // MARK: - Time interval helpers

    private func issue(
        _ code: SleepIssueCode,
        message: String,
        severity: SleepIssueSeverity,
        uuids: [String]
    ) -> SleepIssue {
        SleepIssue(code: code, message: message, severity: severity, sampleUUIDs: uuids)
    }

    private func overlaps(_ aStart: Date, _ aEnd: Date, _ bStart: Date, _ bEnd: Date) -> Bool {
        aStart < bEnd && bStart < aEnd
    }

    private func clippedRanges(
        _ ranges: [(Date, Date)],
        start: Date,
        end: Date
    ) -> [(Date, Date)] {
        ranges.compactMap { range in
            let clippedStart = max(range.0, start)
            let clippedEnd = min(range.1, end)
            return clippedEnd > clippedStart ? (clippedStart, clippedEnd) : nil
        }
    }

    private func mergedRanges(_ ranges: [(Date, Date)]) -> [(Date, Date)] {
        let sorted = ranges.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        guard !sorted.isEmpty else { return [] }
        var result: [(Date, Date)] = [sorted[0]]
        for range in sorted.dropFirst() {
            if range.0 <= result[result.count - 1].1.addingTimeInterval(parameters.touchToleranceSeconds) {
                let current = result[result.count - 1]
                result[result.count - 1] = (current.0, max(current.1, range.1))
            } else {
                result.append(range)
            }
        }
        return result
    }

    private func unionSeconds(_ ranges: [(Date, Date)]) -> TimeInterval {
        mergedRanges(ranges).reduce(0) { $0 + max(0, $1.1.timeIntervalSince($1.0)) }
    }

    private func coversGap(
        from gapStart: Date,
        to gapEnd: Date,
        awakeRanges: [(Date, Date)]
    ) -> Bool {
        guard gapEnd > gapStart else { return false }
        return awakeRanges.contains {
            $0.0 <= gapStart.addingTimeInterval(0.001)
                && $0.1 >= gapEnd.addingTimeInterval(-0.001)
        }
    }
}
