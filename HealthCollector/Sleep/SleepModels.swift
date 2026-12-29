import Foundation

/// 睡眠分析的纯值类型输入。查询层把 SampleEntity 映射到这里，
/// 分析器不依赖 SwiftData，便于用合成样本覆盖边界规则。
struct SleepRawSample: Sendable, Equatable, Identifiable {
    let uuid: String
    let startDate: Date
    let endDate: Date
    let categoryCode: Int?
    let sourceName: String
    let sourceBundleIdentifier: String
    let sourceKey: String
    let sourceRevisionProductType: String?
    let deviceModel: String?
    let deviceName: String?
    let sourceTimeZoneIdentifier: String?

    var id: String { uuid }
}

struct SleepAnnotationSummary: Sendable, Equatable {
    let occurredAt: Date
    let rating: Int?
    let note: String
}

struct SleepSourceClassification: Sendable, Equatable {
    let category: SleepSourceCategory
    let sourceKey: String
    let sourceName: String
    let productType: String?
    let deviceModel: String?
    let deviceName: String?
    let hasClassificationConflict: Bool
}

struct SleepEpisode: Sendable, Equatable, Identifiable {
    let episodeID: String
    let sourceKey: String
    let sourceName: String
    let sourceCategory: SleepSourceCategory
    let deviceModel: String?
    let startDate: Date
    let endDate: Date
    let asleepSeconds: TimeInterval
    let awakeSeconds: TimeInterval
    /// 与 episode 相交的 inBed 并集；没有 inBed 时为 nil，界面显示“未记录”。
    let inBedSeconds: TimeInterval?
    let awakeSegmentCount: Int
    let stageSeconds: [SleepStage: TimeInterval]
    let hasStageOverlap: Bool
    let timeZoneIdentifier: String
    let wakeDateKey: String
    let sampleUUIDs: [String]

    var id: String { episodeID }
    var spanSeconds: TimeInterval { max(0, endDate.timeIntervalSince(startDate)) }
    var midpoint: Date { startDate.addingTimeInterval(spanSeconds / 2) }

    var stagePercentages: [SleepStage: Double]? {
        guard !hasStageOverlap, asleepSeconds > 0 else { return nil }
        var result: [SleepStage: Double] = [:]
        for (stage, seconds) in stageSeconds where stage.isAsleep {
            result[stage] = seconds / asleepSeconds
        }
        return result
    }

    func stageSeconds(for stage: SleepStage) -> TimeInterval {
        stageSeconds[stage] ?? 0
    }
}

struct SleepComparison: Sendable, Equatable, Identifiable {
    let sourceKey: String
    let sourceName: String
    let sourceCategory: SleepSourceCategory
    let deviceModel: String?
    let startDate: Date
    let endDate: Date
    let asleepSeconds: TimeInterval
    let isAutoSleep: Bool
    let includedInPrimary: Bool
    let note: String

    var id: String { sourceKey }
}

struct SleepIssue: Sendable, Equatable, Identifiable, Hashable {
    let code: SleepIssueCode
    let message: String
    let severity: SleepIssueSeverity
    let sampleUUIDs: [String]

    var id: String { "\(code.rawValue):\(sampleUUIDs.joined(separator: ","))" }
}


enum SleepMainSleepSource: String, Codable, Sendable, Hashable {
    case auto
    case userOverride

    var label: String {
        switch self {
        case .auto: return "自动判定"
        case .userOverride: return "用户改选"
        }
    }
}

/// 用户对某一夜主睡眠候选的确认/改选记录。
/// 只记录候选，不修改候选起止；候选失效时分析器回退自动候选并标记 overrideStale。
struct SleepNightOverride: Sendable, Equatable {
    let nightID: String
    let candidateID: String
    let confirmedAt: Date
    let ruleVersion: String
}

/// 手动补记是独立层：不参与有效夜、趋势、总睡眠，也不合并或覆盖原始样本。
struct SleepManualSegment: Sendable, Equatable, Identifiable {
    let annotationID: String
    let startDate: Date
    let endDate: Date
    let timeZoneIdentifier: String
    let note: String

    var id: String { annotationID }
    var durationSeconds: TimeInterval { max(0, endDate.timeIntervalSince(startDate)) }

    var wakeDateKey: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        var day = endDate
        let components = calendar.dateComponents([.hour, .minute, .second], from: endDate)
        if components.hour == 0, components.minute == 0, components.second == 0 {
            day = calendar.date(byAdding: .day, value: -1, to: endDate) ?? endDate
        }
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func overlaps(start: Date, end: Date) -> Bool {
        startDate < end && start < endDate
    }
}

struct SleepNight: Sendable, Equatable, Identifiable {
    let nightID: String
    let wakeDateKey: String
    let timeZoneIdentifier: String
    let state: SleepNightState
    let isValid: Bool
    let primarySourceKey: String?
    let primarySourceName: String?
    let primarySourceCategory: SleepSourceCategory?
    let primaryDeviceName: String?
    let mainEpisode: SleepEpisode?
    let otherSleep: [SleepEpisode]
    let comparison: [SleepComparison]
    let issues: [SleepIssue]
    let validityReasons: [String]
    let allSleepSeconds: TimeInterval
    let watchSampleCount: Int
    let sleepQualityRating: Int?
    let sleepQualityNote: String?
    let ruleVersion: String
    var mainSleepSource: SleepMainSleepSource = .auto
    var confirmedAt: Date? = nil
    var manualSegments: [SleepManualSegment] = []
    var isOverrideStale: Bool = false

    var id: String { nightID }
    var allCandidates: [SleepEpisode] {
        var result = otherSleep
        if let mainEpisode { result.insert(mainEpisode, at: 0) }
        return result
    }
    var hasManualOverlap: Bool {
        guard let mainEpisode else { return false }
        return manualSegments.contains { $0.overlaps(start: mainEpisode.startDate, end: mainEpisode.endDate) }
    }
    var mainSleepSeconds: TimeInterval { mainEpisode?.asleepSeconds ?? 0 }
    var mainStartDate: Date? { mainEpisode?.startDate }
    var mainEndDate: Date? { mainEpisode?.endDate }
    var mainMidpoint: Date? { mainEpisode?.midpoint }
    var napEpisodes: [SleepEpisode] { otherSleep.filter { $0.asleepSeconds >= TimeInterval(SleepRules.fragmentThresholdMinutes * 60) } }
    var fragmentEpisodes: [SleepEpisode] { otherSleep.filter { $0.asleepSeconds < TimeInterval(SleepRules.fragmentThresholdMinutes * 60) } }
    var otherSleepSeconds: TimeInterval { otherSleep.reduce(0) { $0 + $1.asleepSeconds } }
    var blockingIssues: [SleepIssue] { issues.filter { $0.severity == .blocking } }
    var warningIssues: [SleepIssue] { issues.filter { $0.severity == .warning } }
    var hasStageBreakdown: Bool {
        guard let stages = mainEpisode?.stageSeconds else { return false }
        return stages.contains { $0.key.isAsleep && $0.value > 0 }
    }
}

struct SleepSourceDiagnostic: Sendable, Equatable, Identifiable {
    let category: SleepSourceCategory
    let sampleCount: Int
    let sourceNames: [String]
    let deviceModels: [String]
    let conflictCount: Int

    var id: String { category.rawValue }
}

struct SleepDashboard: Sendable, Equatable {
    let generatedAt: Date
    let windowDays: Int
    let nights: [SleepNight]
    let sourceDiagnostics: [SleepSourceDiagnostic]
    let ruleVersion: String
    var manualSegments: [SleepManualSegment] = []

    var latestNight: SleepNight? { nights.first }
    var validNightCount: Int { nights.filter(\.isValid).count }
    var completeNightCount: Int { nights.filter { $0.state != .missing }.count }

    func manualSegments(for wakeDateKey: String) -> [SleepManualSegment] {
        manualSegments.filter { $0.wakeDateKey == wakeDateKey }
    }
}
