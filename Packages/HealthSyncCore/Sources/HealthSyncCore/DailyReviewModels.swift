import Foundation

// 011h 每日回顾与导出契约。这里只汇总既有事实与 011g 统计；不产生通知，不写回评分。
public enum DailyReviewFeedback: String, CaseIterable, Codable, Identifiable, Sendable {
    case veryHelpful = "veryHelpful"
    case somewhatHelpful = "somewhatHelpful"
    case notHelpful = "notHelpful"
    case disruptive = "disruptive"
    case unsure = "unsure"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .veryHelpful: return "很有帮助"
        case .somewhatHelpful: return "有些帮助"
        case .notHelpful: return "没有帮助"
        case .disruptive: return "打扰"
        case .unsure: return "不确定"
        }
    }
}

public struct DailyReviewFeedbackRecord: Codable, Equatable, Sendable {
    public let localDate: String
    public let feedback: DailyReviewFeedback
    public let updatedAt: Date
    public init(localDate: String, feedback: DailyReviewFeedback, updatedAt: Date) {
        self.localDate = localDate
        self.feedback = feedback
        self.updatedAt = updatedAt
    }
}

public struct DailyReviewFeedbackArchive: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let records: [DailyReviewFeedbackRecord]
    public init(schemaVersion: Int = 1, records: [DailyReviewFeedbackRecord] = []) {
        self.schemaVersion = schemaVersion
        self.records = records
    }
}

public enum DailyReviewFeedbackFileError: Error, LocalizedError, Equatable {
    case unsupportedSchema(Int)
    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let value):
            return "每日回顾反馈版本 \(value) 高于当前支持的版本 1，未覆盖原文件。"
        }
    }
}

/// 低频、选填的反馈。只按本地日期保存一个值；读取失败时调用方不应写入。
public struct DailyReviewFeedbackFileStore: Sendable {
    public let fileURL: URL
    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() throws -> [DailyReviewFeedbackRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        let archive = try HealthSyncJSON.decode(DailyReviewFeedbackArchive.self, from: data)
        guard archive.schemaVersion == 1 else { throw DailyReviewFeedbackFileError.unsupportedSchema(archive.schemaVersion) }
        return archive.records
    }

    public func feedback(for localDate: String) throws -> DailyReviewFeedback? {
        try load().first(where: { $0.localDate == localDate })?.feedback
    }

    @discardableResult
    public func setFeedback(_ feedback: DailyReviewFeedback, for localDate: String, at: Date) throws -> DailyReviewFeedbackRecord {
        var records = try load()
        let record = DailyReviewFeedbackRecord(localDate: localDate, feedback: feedback, updatedAt: at)
        if let index = records.firstIndex(where: { $0.localDate == localDate }) {
            records[index] = record
        } else {
            records.append(record)
        }
        records.sort { $0.localDate < $1.localDate }
        let data = try HealthSyncJSON.encode(DailyReviewFeedbackArchive(records: records))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        return record
    }
}

public struct DailyReviewLevelCount: Codable, Equatable, Sendable, Identifiable {
    public let level: SubjectiveRatingLevel
    public let count: Int
    public var id: Int { level.rawValue }
    public init(level: SubjectiveRatingLevel, count: Int) {
        self.level = level
        self.count = count
    }
}

public struct DailyReviewFactorCount: Codable, Equatable, Sendable, Identifiable {
    public let factor: SubjectiveFactorKind
    public let count: Int
    public var id: String { factor.rawValue }
    public init(factor: SubjectiveFactorKind, count: Int) {
        self.factor = factor
        self.count = count
    }
}

public struct DailyReviewCoverage: Codable, Equatable, Sendable {
    public let windowSeconds: TimeInterval
    public let validMonitoredSeconds: TimeInterval
    public let abstainedSeconds: TimeInterval
    public let missingSeconds: TimeInterval
    public let coverageFraction: Double
    /// 011h-1：未计算区间（独立于缺测/证据不足）；旧快照缺省 nil 按 0 展示。
    public let uncomputedSeconds: TimeInterval?
    public init(windowSeconds: TimeInterval, validMonitoredSeconds: TimeInterval, abstainedSeconds: TimeInterval, missingSeconds: TimeInterval, coverageFraction: Double, uncomputedSeconds: TimeInterval? = nil) {
        self.windowSeconds = windowSeconds
        self.validMonitoredSeconds = validMonitoredSeconds
        self.abstainedSeconds = abstainedSeconds
        self.missingSeconds = missingSeconds
        self.coverageFraction = coverageFraction
        self.uncomputedSeconds = uncomputedSeconds
    }
}

public struct DailyReviewStatusShare: Codable, Equatable, Sendable, Identifiable {
    public let status: DeviationStatus
    public let seconds: TimeInterval
    /// 有效监测为 0 时占比不判定：导出明确编码为 null。
    public let fraction: Double?
    public var id: String { status.rawValue }
    private enum CodingKeys: String, CodingKey { case status, seconds, fraction }
    public init(status: DeviationStatus, seconds: TimeInterval, fraction: Double?) {
        self.status = status
        self.seconds = seconds
        self.fraction = fraction
    }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(DeviationStatus.self, forKey: .status)
        seconds = try container.decode(TimeInterval.self, forKey: .seconds)
        fraction = try container.decodeIfPresent(Double.self, forKey: .fraction)
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(seconds, forKey: .seconds)
        if let fraction {
            try container.encode(fraction, forKey: .fraction)
        } else {
            try container.encodeNil(forKey: .fraction)
        }
    }
}

public struct DailyReviewDeviationSummary: Codable, Equatable, Sendable {
    public let episodeCount: Int
    /// 011r-3：兼容旧导出的原字段，含义是明显偏离事件跨度并集，不是有效偏离时长。
    public let durationSeconds: TimeInterval
    /// 011r-3：三档有效监测中“明显偏离”的实际秒数。旧导出没有该字段。
    public let effectiveDeviationSeconds: TimeInterval?
    /// 011r-3：证据中断并集秒数，单列，不是有效偏离。旧导出没有该字段。
    public let interruptionSeconds: TimeInterval?
    public let statusShares: [DailyReviewStatusShare]
    public init(episodeCount: Int, durationSeconds: TimeInterval, statusShares: [DailyReviewStatusShare], effectiveDeviationSeconds: TimeInterval? = nil, interruptionSeconds: TimeInterval? = nil) {
        self.episodeCount = episodeCount
        self.durationSeconds = durationSeconds
        self.statusShares = statusShares
        self.effectiveDeviationSeconds = effectiveDeviationSeconds
        self.interruptionSeconds = interruptionSeconds
    }
}

public struct DailyReviewSubjectiveSummary: Codable, Equatable, Sendable {
    public let ratingCount: Int
    public let psychologicalStressCounts: [DailyReviewLevelCount]
    public let physicalFatigueCounts: [DailyReviewLevelCount]
    public let mentalFatigueCounts: [DailyReviewLevelCount]
    public let firstRatingAt: Date?
    public let lastRatingAt: Date?
    public let firstPsychologicalStress: SubjectiveRatingLevel?
    public let lastPsychologicalStress: SubjectiveRatingLevel?
    public let firstPhysicalFatigue: SubjectiveRatingLevel?
    public let lastPhysicalFatigue: SubjectiveRatingLevel?
    public let firstMentalFatigue: SubjectiveRatingLevel?
    public let lastMentalFatigue: SubjectiveRatingLevel?
    public let changeSummary: String

    public init(
        ratingCount: Int,
        psychologicalStressCounts: [DailyReviewLevelCount],
        physicalFatigueCounts: [DailyReviewLevelCount],
        mentalFatigueCounts: [DailyReviewLevelCount],
        firstRatingAt: Date?,
        lastRatingAt: Date?,
        firstPsychologicalStress: SubjectiveRatingLevel?,
        lastPsychologicalStress: SubjectiveRatingLevel?,
        firstPhysicalFatigue: SubjectiveRatingLevel?,
        lastPhysicalFatigue: SubjectiveRatingLevel?,
        firstMentalFatigue: SubjectiveRatingLevel?,
        lastMentalFatigue: SubjectiveRatingLevel?,
        changeSummary: String
    ) {
        self.ratingCount = ratingCount
        self.psychologicalStressCounts = psychologicalStressCounts
        self.physicalFatigueCounts = physicalFatigueCounts
        self.mentalFatigueCounts = mentalFatigueCounts
        self.firstRatingAt = firstRatingAt
        self.lastRatingAt = lastRatingAt
        self.firstPsychologicalStress = firstPsychologicalStress
        self.lastPsychologicalStress = lastPsychologicalStress
        self.firstPhysicalFatigue = firstPhysicalFatigue
        self.lastPhysicalFatigue = lastPhysicalFatigue
        self.firstMentalFatigue = firstMentalFatigue
        self.lastMentalFatigue = lastMentalFatigue
        self.changeSummary = changeSummary
    }
}

public struct DailyReviewUnfinishedItem: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let dueAt: Date?
    public let label: String
    public init(id: String, kind: String, dueAt: Date? = nil, label: String) {
        self.id = id
        self.kind = kind
        self.dueAt = dueAt
        self.label = label
    }
}

public struct DailyReviewTimelineEvent: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case deviation, activity, rating, metric }
    public let id: String
    public let kind: Kind
    public let at: Date
    public let endAt: Date?
    public let title: String
    public let detail: String
    public let metric: BaselineMetric?
    public let value: Double?
    public let unit: String?
    public let sourceID: String?

    public init(id: String, kind: Kind, at: Date, endAt: Date? = nil, title: String, detail: String, metric: BaselineMetric? = nil, value: Double? = nil, unit: String? = nil, sourceID: String? = nil) {
        self.id = id
        self.kind = kind
        self.at = at
        self.endAt = endAt
        self.title = title
        self.detail = detail
        self.metric = metric
        self.value = value
        self.unit = unit
        self.sourceID = sourceID
    }
}

public struct DailyReviewSnapshot: Codable, Equatable, Sendable, Identifiable {
    public let schemaVersion: Int
    public let generatedAt: Date
    public let localDate: String
    public let timeZoneIdentifier: String
    public let windowStart: Date
    public let windowEnd: Date
    public let isFixture: Bool
    public let coverage: DailyReviewCoverage
    public let deviation: DailyReviewDeviationSummary
    public let subjective: DailyReviewSubjectiveSummary
    public let confirmedFactors: [DailyReviewFactorCount]
    public let unfinishedItems: [DailyReviewUnfinishedItem]
    /// 每日回顾首屏可先留空；展开全天时间线后再按需写入（011o 懒加载）。
    public var timeline: [DailyReviewTimelineEvent]
    public let feedback: DailyReviewFeedback?
    public let promptCount: Int
    public let completedPromptCount: Int
    public let completionFraction: Double?
    public let baselineChangeCount: Int
    /// 011j-1：今日窗口内（按原提醒时间）的独立睡眠回答；旧快照缺键为空。
    public let sleepAnswers: [SubjectiveSleepAnswer]?
    /// 011h-1：当日三项指标汇总与偏离事件（仅真实重建提供；旧快照/fixture 缺省 nil）。
    public let dayMetrics: [PhoneStatusDayMetricSummary]?
    public let dayDeviationEvents: [PhoneStatusDayDeviationEvent]?
    public let isReconstructionComplete: Bool?
    /// DEF-011-001：本轮窗口内已成功解析的跨设备冲突；原始提交另存账本，不覆盖或删除。
    public let ratingConflicts: [DeviceRoundResolution]?
    public var id: String { localDate }

    public init(schemaVersion: Int = 1, generatedAt: Date, localDate: String, timeZoneIdentifier: String, windowStart: Date, windowEnd: Date, isFixture: Bool, coverage: DailyReviewCoverage, deviation: DailyReviewDeviationSummary, subjective: DailyReviewSubjectiveSummary, confirmedFactors: [DailyReviewFactorCount], unfinishedItems: [DailyReviewUnfinishedItem], timeline: [DailyReviewTimelineEvent], feedback: DailyReviewFeedback?, promptCount: Int, completedPromptCount: Int, completionFraction: Double?, baselineChangeCount: Int, sleepAnswers: [SubjectiveSleepAnswer]? = nil, dayMetrics: [PhoneStatusDayMetricSummary]? = nil, dayDeviationEvents: [PhoneStatusDayDeviationEvent]? = nil, isReconstructionComplete: Bool? = nil, ratingConflicts: [DeviceRoundResolution]? = nil) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.localDate = localDate
        self.timeZoneIdentifier = timeZoneIdentifier
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.isFixture = isFixture
        self.coverage = coverage
        self.deviation = deviation
        self.subjective = subjective
        self.confirmedFactors = confirmedFactors
        self.unfinishedItems = unfinishedItems
        self.timeline = timeline
        self.feedback = feedback
        self.promptCount = promptCount
        self.completedPromptCount = completedPromptCount
        self.completionFraction = completionFraction
        self.baselineChangeCount = baselineChangeCount
        self.sleepAnswers = sleepAnswers
        self.dayMetrics = dayMetrics
        self.dayDeviationEvents = dayDeviationEvents
        self.isReconstructionComplete = isReconstructionComplete
        self.ratingConflicts = ratingConflicts
    }
}

public enum DailyReviewBuilder {
    public static func localDate(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public static func build(
        statistics: PhoneStatusPeriodStatistics,
        timeline: PhoneSharedTimeline? = nil,
        ratings: [SubjectiveRatingRecord],
        prompts: [PhoneStatusPromptCompletion],
        sleepAnswers: [SubjectiveSleepAnswer] = [],
        feedback: DailyReviewFeedback?,
        isFixture: Bool = false,
        generatedAt: Date,
        timeZoneIdentifier: String,
        calendar: Calendar,
        deviceRoundLedger: DeviceNotificationRoundLedger? = nil
    ) -> DailyReviewSnapshot {
        let windowStart = statistics.windowStart
        let windowEnd = statistics.windowEnd
        let rawActiveRatings = ratings.filter { record in
            record.state == .active && record.latestOccurredAt >= windowStart && record.latestOccurredAt <= windowEnd
        }
        let ratingSelection = deviceRoundLedger?.ratingSelection(from: rawActiveRatings)
        let activeRatings = (ratingSelection?.countedRatings ?? rawActiveRatings).sorted { lhs, rhs in
            if lhs.latestOccurredAt != rhs.latestOccurredAt { return lhs.latestOccurredAt < rhs.latestOccurredAt }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let first = activeRatings.first
        let last = activeRatings.last
        let changeSummary = subjectiveChangeSummary(count: activeRatings.count, first: first, last: last)
        let levelCounts: ([SubjectiveRatingLevel: Int]) -> [DailyReviewLevelCount] = { counts in
            SubjectiveRatingLevel.allCases.map { DailyReviewLevelCount(level: $0, count: counts[$0] ?? 0) }
        }
        let subjective = DailyReviewSubjectiveSummary(
            ratingCount: activeRatings.count,
            psychologicalStressCounts: levelCounts(statistics.ratingCounts),
            physicalFatigueCounts: levelCounts(statistics.physicalFatigueCounts),
            mentalFatigueCounts: levelCounts(statistics.mentalFatigueCounts),
            firstRatingAt: first?.latestOccurredAt,
            lastRatingAt: last?.latestOccurredAt,
            firstPsychologicalStress: first?.psychologicalStress,
            lastPsychologicalStress: last?.psychologicalStress,
            firstPhysicalFatigue: first?.physicalFatigue,
            lastPhysicalFatigue: last?.physicalFatigue,
            firstMentalFatigue: first?.mentalFatigue,
            lastMentalFatigue: last?.mentalFatigue,
            changeSummary: changeSummary
        )
        let shares: [DailyReviewStatusShare] = [.similar, .mildDeviation, .obviousDeviation].map { status in
            DailyReviewStatusShare(status: status, seconds: statistics.seconds(for: status), fraction: statistics.fraction(for: status))
        }
        let factors = statistics.confirmedFactorCounts.map { DailyReviewFactorCount(factor: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.factor.rawValue < rhs.factor.rawValue
            }
        var unfinished: [DailyReviewUnfinishedItem] = []
        let windowSleepAnswers = sleepAnswers.filter {
            let time = $0.originalReminderAt ?? $0.answeredAt
            return time >= windowStart && time <= windowEnd && $0.answeredAt <= windowEnd
        }
            .sorted { ($0.originalReminderAt ?? $0.answeredAt) < ($1.originalReminderAt ?? $1.answeredAt) }
        let sleepPromptIDs = Set(windowSleepAnswers.map(\.promptID))
        for prompt in prompts where prompt.dueAt >= windowStart && prompt.dueAt <= windowEnd && !sleepPromptIDs.contains(prompt.id) {
            if prompt.completedAt == nil || (prompt.completedAt ?? .distantFuture) > windowEnd {
                unfinished.append(DailyReviewUnfinishedItem(id: "prompt:\(prompt.id)", kind: "prompt", dueAt: prompt.dueAt, label: "未完成的自评提醒"))
            }
        }
        let hasBedtimeSelfRating = activeRatings.contains { $0.context == .bedtime || $0.context == .dailyReview }
        if !hasBedtimeSelfRating {
            unfinished.append(DailyReviewUnfinishedItem(id: "bedtime-self-rating", kind: "bedtimeSelfRating", label: "睡前自评或每日回顾自评未填写"))
        }
        if activeRatings.isEmpty && windowSleepAnswers.isEmpty {
            unfinished.append(DailyReviewUnfinishedItem(id: "self-rating-none", kind: "selfRating", label: "今日还没有自评"))
        }
        if statistics.missingSeconds > 0 {
            unfinished.append(DailyReviewUnfinishedItem(id: "monitoring-missing", kind: "missingMonitoring", label: "缺测 \(durationText(statistics.missingSeconds))"))
        }
        if statistics.abstainedSeconds > 0 {
            unfinished.append(DailyReviewUnfinishedItem(id: "monitoring-abstained", kind: "abstainedMonitoring", label: "证据不足 \(durationText(statistics.abstainedSeconds))"))
        }
        if statistics.uncomputedSeconds > 0 {
            unfinished.append(DailyReviewUnfinishedItem(id: "monitoring-uncomputed", kind: "uncomputedMonitoring", label: "尚未计算 \(durationText(statistics.uncomputedSeconds))"))
        }
        unfinished.sort { lhs, rhs in
            switch (lhs.dueAt, rhs.dueAt) {
            case (let l?, let r?) where l != r: return l < r
            case (nil, _?): return false
            case (_?, nil): return true
            default: return lhs.id < rhs.id
            }
        }
        let events = timeline.map { timelineEvents(timeline: $0, windowStart: windowStart, windowEnd: windowEnd) } ?? []
        let coverage = DailyReviewCoverage(
            windowSeconds: max(0, windowEnd.timeIntervalSince(windowStart)),
            validMonitoredSeconds: statistics.validMonitoredSeconds,
            abstainedSeconds: statistics.abstainedSeconds,
            missingSeconds: statistics.missingSeconds,
            coverageFraction: statistics.coverageFraction,
            uncomputedSeconds: statistics.uncomputedSeconds
        )
        return DailyReviewSnapshot(
            generatedAt: generatedAt,
            localDate: localDate(for: windowStart, calendar: calendar),
            timeZoneIdentifier: timeZoneIdentifier,
            windowStart: windowStart,
            windowEnd: windowEnd,
            isFixture: isFixture,
            coverage: coverage,
            deviation: DailyReviewDeviationSummary(
                episodeCount: statistics.deviationEpisodeCount,
                durationSeconds: statistics.deviationDurationSeconds,
                statusShares: shares,
                effectiveDeviationSeconds: statistics.deviationEffectiveDurationSeconds,
                interruptionSeconds: statistics.deviationInterruptionDurationSeconds
            ),
            subjective: subjective,
            confirmedFactors: factors,
            unfinishedItems: unfinished,
            timeline: events,
            feedback: feedback,
            promptCount: statistics.promptCount,
            completedPromptCount: statistics.completedPromptCount,
            completionFraction: statistics.completionFraction,
            baselineChangeCount: statistics.baselineChangeCount,
            sleepAnswers: windowSleepAnswers,
            dayMetrics: statistics.metricSummaries.isEmpty ? nil : statistics.metricSummaries,
            dayDeviationEvents: statistics.deviationEvents.isEmpty ? nil : statistics.deviationEvents,
            isReconstructionComplete: statistics.uncomputedSeconds == 0,
            ratingConflicts: (ratingSelection?.conflictResolutions.isEmpty ?? true) ? nil : ratingSelection?.conflictResolutions
        )
    }

    private static func subjectiveChangeSummary(count: Int, first: SubjectiveRatingRecord?, last: SubjectiveRatingRecord?) -> String {
        guard count > 0, let first, let last else { return "今日暂无自评" }
        if count == 1 { return "今日 1 次自评；暂无可比较的前后变化。" }
        var parts: [String] = []
        if first.psychologicalStress == last.psychologicalStress {
            parts.append("心理压力维持\(first.psychologicalStress.displayName)")
        } else {
            parts.append("心理压力从\(first.psychologicalStress.displayName)变为\(last.psychologicalStress.displayName)")
        }
        if let firstPhysical = first.physicalFatigue, let lastPhysical = last.physicalFatigue {
            if firstPhysical == lastPhysical {
                parts.append("身体疲劳维持\(firstPhysical.displayName)")
            } else {
                parts.append("身体疲劳从\(firstPhysical.displayName)变为\(lastPhysical.displayName)")
            }
        }
        if let firstMental = first.mentalFatigue, let lastMental = last.mentalFatigue {
            if firstMental == lastMental {
                parts.append("精神疲劳维持\(firstMental.displayName)")
            } else {
                parts.append("精神疲劳从\(firstMental.displayName)变为\(lastMental.displayName)")
            }
        }
        return "首次至最近：" + parts.joined(separator: "；")
    }

    /// 每日回顾首屏不构造时间线；展开或导出时再用同一窗口按需生成。
    public static func timelineEvents(timeline: PhoneSharedTimeline, windowStart: Date, windowEnd: Date) -> [DailyReviewTimelineEvent] {
        var events: [DailyReviewTimelineEvent] = []
        for span in timeline.deviationSpans {
            let start = max(span.start, windowStart)
            let end = min(span.end, windowEnd)
            if end > start {
                events.append(DailyReviewTimelineEvent(id: "deviation:\(span.id)", kind: .deviation, at: start, endAt: end, title: span.label, detail: span.detail, sourceID: span.id))
            }
        }
        for span in timeline.activitySpans {
            let start = max(span.start, windowStart)
            let end = min(span.end, windowEnd)
            if end > start {
                events.append(DailyReviewTimelineEvent(id: "activity:\(span.id)", kind: .activity, at: start, endAt: end, title: span.label, detail: span.detail, sourceID: span.id))
            }
        }
        for marker in timeline.ratingMarkers where marker.at >= windowStart && marker.at <= windowEnd {
            var details: [String] = ["心理压力：\(marker.psychologicalStress.displayName)"]
            if let value = marker.physicalFatigue { details.append("身体疲劳：\(value.displayName)") }
            if let value = marker.mentalFatigue { details.append("精神疲劳：\(value.displayName)") }
            if !marker.factorNames.isEmpty { details.append("因素：" + marker.factorNames.joined(separator: "、")) }
            events.append(DailyReviewTimelineEvent(id: "rating:\(marker.id.uuidString)", kind: .rating, at: marker.at, title: "心理自评", detail: details.joined(separator: " · "), sourceID: marker.id.uuidString))
        }
        for point in timeline.metricPoints where point.at >= windowStart && point.at <= windowEnd {
            let valueText = numberText(point.value)
            let unitText = point.metric.canonicalUnit
            events.append(DailyReviewTimelineEvent(id: "metric:\(point.id)", kind: .metric, at: point.at, title: point.metric.displayName, detail: "\(valueText) \(unitText)", metric: point.metric, value: point.value, unit: unitText, sourceID: point.id))
        }
        return events.sorted { lhs, rhs in
            if lhs.at != rhs.at { return lhs.at < rhs.at }
            let rank: [DailyReviewTimelineEvent.Kind: Int] = [.deviation: 0, .activity: 1, .rating: 2, .metric: 3]
            let lr = rank[lhs.kind] ?? 4
            let rr = rank[rhs.kind] ?? 4
            if lr != rr { return lr < rr }
            return lhs.id < rhs.id
        }
    }

    private static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(total) 秒" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) 分钟" }
        return "\(minutes / 60) 小时 \(minutes % 60) 分钟"
    }

    private static func numberText(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        if value == value.rounded() { return String(format: "%.0f", value) }
        return String(format: "%.2f", value)
    }
}
