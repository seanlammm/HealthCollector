import Foundation

struct SleepExportParameters: Codable, Equatable, Sendable {
    let primarySource: String
    let mergeGapMinutes: Int
    let fragmentThresholdMinutes: Int
    let futureToleranceMinutes: Int
    let maxSleepDurationMinutes: Int

    static func v1(_ parameters: SleepParameters = .v1) -> SleepExportParameters {
        SleepExportParameters(
            primarySource: parameters.primarySource.rawValue,
            mergeGapMinutes: parameters.mergeGapMinutes,
            fragmentThresholdMinutes: parameters.fragmentThresholdMinutes,
            futureToleranceMinutes: parameters.futureToleranceMinutes,
            maxSleepDurationMinutes: parameters.maxSleepDurationMinutes
        )
    }
}

struct SleepExportConflict: Codable, Equatable, Sendable {
    let code: String
    let message: String
    let sampleUUIDs: [String]
}

struct SleepExportMainSleep: Codable, Equatable, Sendable {
    let startDate: Date
    let endDate: Date
    let asleepSeconds: Int
    let asleepMinutes: Int
    let inBedSeconds: Int?
    let inBedMinutes: Int?
    let awakeSeconds: Int
    let awakeSegmentCount: Int
    let stageSeconds: [String: Int]
    let stagePercentages: [String: Double]?

    enum CodingKeys: String, CodingKey {
        case startDate, endDate, asleepSeconds, asleepMinutes, inBedSeconds, inBedMinutes
        case awakeSeconds, awakeSegmentCount, stageSeconds, stagePercentages
    }

    init(episode: SleepEpisode) {
        startDate = episode.startDate
        endDate = episode.endDate
        asleepSeconds = Int(episode.asleepSeconds.rounded())
        asleepMinutes = Int((episode.asleepSeconds / 60).rounded())
        inBedSeconds = episode.inBedSeconds.map { Int($0.rounded()) }
        inBedMinutes = episode.inBedSeconds.map { Int(($0 / 60).rounded()) }
        awakeSeconds = Int(episode.awakeSeconds.rounded())
        awakeSegmentCount = episode.awakeSegmentCount
        var seconds: [String: Int] = [:]
        for stage in [SleepStage.core, .deep, .rem, .unspecified] {
            seconds[stage.rawValue] = Int((episode.stageSeconds(for: stage)).rounded())
        }
        stageSeconds = seconds
        if episode.hasStageOverlap || episode.asleepSeconds <= 0 {
            stagePercentages = nil
        } else {
            let total = seconds.values.reduce(0, +)
            if total <= 0 {
                stagePercentages = nil
            } else {
                stagePercentages = seconds.mapValues { value in
                    (Double(value) / episode.asleepSeconds * 1000).rounded() / 10
                }
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(startDate, forKey: .startDate)
        try container.encode(endDate, forKey: .endDate)
        try container.encode(asleepSeconds, forKey: .asleepSeconds)
        try container.encode(asleepMinutes, forKey: .asleepMinutes)
        try container.encode(inBedSeconds, forKey: .inBedSeconds)
        try container.encode(inBedMinutes, forKey: .inBedMinutes)
        try container.encode(awakeSeconds, forKey: .awakeSeconds)
        try container.encode(awakeSegmentCount, forKey: .awakeSegmentCount)
        try container.encode(stageSeconds, forKey: .stageSeconds)
        try container.encode(stagePercentages, forKey: .stagePercentages)
    }
}

struct SleepExportOtherSleep: Codable, Equatable, Sendable {
    let kind: String
    let startDate: Date
    let endDate: Date
    let asleepSeconds: Int

    init(episode: SleepEpisode) {
        kind = "napOrOther"
        startDate = episode.startDate
        endDate = episode.endDate
        asleepSeconds = Int(episode.asleepSeconds.rounded())
    }
}

struct SleepExportManualSegment: Codable, Equatable, Sendable {
    let startDate: Date
    let endDate: Date
    let note: String
}

struct SleepExportAnnotations: Codable, Equatable, Sendable {
    let sleepQuality: Int?
    let note: String?

    enum CodingKeys: String, CodingKey { case sleepQuality, note }

    init(sleepQuality: Int?, note: String?) {
        self.sleepQuality = sleepQuality
        self.note = note
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sleepQuality, forKey: .sleepQuality)
        try container.encode(note, forKey: .note)
    }
}

struct SleepExportComparison: Codable, Equatable, Sendable {
    let sourceKey: String
    let sourceName: String
    let isAutoSleep: Bool
    let asleepSeconds: Int
    let startDate: Date
    let endDate: Date
    let included: Bool
    let reason: String
}

struct SleepExportEvidence: Codable, Equatable, Sendable {
    let sampleUUIDs: [String]
    let sourceKeys: [String]
}

/// 导出根目录 sleep_nights.jsonl 的一行。字段保持与 sleep-rules-v1 §11.2 一致。
struct SleepNightExportRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let nightID: String
    let wakeDate: String
    let wakeTimeZoneIdentifier: String
    let ruleVersion: String
    let parameters: SleepExportParameters
    let state: String
    let isValid: Bool
    let validityReasons: [String]
    let conflicts: [SleepExportConflict]
    let mainSleepSource: String
    let confirmedAt: Date?
    let primaryDeviceKey: String
    let mainSleep: SleepExportMainSleep?
    let otherSleep: [SleepExportOtherSleep]
    let allSleepSeconds: Int
    let manualSegments: [SleepExportManualSegment]
    let annotations: SleepExportAnnotations
    let comparison: [SleepExportComparison]
    let evidence: SleepExportEvidence
    let isDemo: Bool

    enum CodingKeys: String, CodingKey {
        case schemaVersion, nightID, wakeDate, wakeTimeZoneIdentifier, ruleVersion
        case parameters, state, isValid, validityReasons, conflicts, mainSleepSource
        case confirmedAt, primaryDeviceKey, mainSleep, otherSleep, allSleepSeconds
        case manualSegments, annotations, comparison, evidence, isDemo
    }

    static func make(
        night: SleepNight,
        parameters: SleepParameters = .v1,
        isDemo: Bool = false
    ) -> SleepNightExportRecord? {
        // 无主来源键（包括有 Watch 样本但没有可判定睡眠候选的 invalid 夜）不导出：
        // 校验契约要求 primaryDeviceKey 是非空字符串，不能用 null 占位主来源。
        guard let primaryDeviceKey = night.primarySourceKey,
              !primaryDeviceKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let main = night.mainEpisode.map(SleepExportMainSleep.init)
        let other = night.otherSleep.map(SleepExportOtherSleep.init)
        let manual = night.manualSegments.map {
            SleepExportManualSegment(startDate: $0.startDate, endDate: $0.endDate, note: $0.note)
        }
        let comparison = night.comparison.map { item in
            SleepExportComparison(
                sourceKey: item.sourceKey,
                sourceName: item.sourceName,
                isAutoSleep: item.isAutoSleep,
                asleepSeconds: Int(item.asleepSeconds.rounded()),
                startDate: item.startDate,
                endDate: item.endDate,
                included: false,
                reason: "nonPrimarySource"
            )
        }
        var uuids: [String] = []
        var keys: [String] = []
        for episode in night.otherSleep + [night.mainEpisode].compactMap({ $0 }) {
            uuids.append(contentsOf: episode.sampleUUIDs)
            keys.append(episode.sourceKey)
        }
        return SleepNightExportRecord(
            schemaVersion: 1,
            nightID: night.nightID,
            wakeDate: night.wakeDateKey,
            wakeTimeZoneIdentifier: night.timeZoneIdentifier,
            ruleVersion: night.ruleVersion,
            parameters: .v1(parameters),
            state: night.state.rawValue,
            isValid: night.isValid,
            validityReasons: night.validityReasons,
            conflicts: night.issues.map {
                SleepExportConflict(code: $0.code.rawValue, message: $0.message, sampleUUIDs: $0.sampleUUIDs)
            },
            mainSleepSource: night.mainSleepSource.rawValue,
            confirmedAt: night.confirmedAt,
            primaryDeviceKey: primaryDeviceKey,
            mainSleep: main,
            otherSleep: other,
            allSleepSeconds: Int(night.allSleepSeconds.rounded()),
            manualSegments: manual,
            annotations: SleepExportAnnotations(sleepQuality: night.sleepQualityRating, note: night.sleepQualityNote),
            comparison: comparison,
            evidence: SleepExportEvidence(
                sampleUUIDs: Array(Set(uuids)).sorted(),
                sourceKeys: Array(Set(keys)).sorted()
            ),
            isDemo: isDemo
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(nightID, forKey: .nightID)
        try container.encode(wakeDate, forKey: .wakeDate)
        try container.encode(wakeTimeZoneIdentifier, forKey: .wakeTimeZoneIdentifier)
        try container.encode(ruleVersion, forKey: .ruleVersion)
        try container.encode(parameters, forKey: .parameters)
        try container.encode(state, forKey: .state)
        try container.encode(isValid, forKey: .isValid)
        try container.encode(validityReasons, forKey: .validityReasons)
        try container.encode(conflicts, forKey: .conflicts)
        try container.encode(mainSleepSource, forKey: .mainSleepSource)
        try container.encode(confirmedAt, forKey: .confirmedAt)
        try container.encode(primaryDeviceKey, forKey: .primaryDeviceKey)
        try container.encode(mainSleep, forKey: .mainSleep)
        try container.encode(otherSleep, forKey: .otherSleep)
        try container.encode(allSleepSeconds, forKey: .allSleepSeconds)
        try container.encode(manualSegments, forKey: .manualSegments)
        try container.encode(annotations, forKey: .annotations)
        try container.encode(comparison, forKey: .comparison)
        try container.encode(evidence, forKey: .evidence)
        try container.encode(isDemo, forKey: .isDemo)
    }
}

enum SleepExportSelection {
    /// 只导出有主来源键的完整夜；排除缺测、记录中的今夜，以及没有主来源键的 invalid 夜。
    /// 后者可能有 Watch 样本但没有可判定的主睡眠，不能以 null 主来源设备键写入。
    static func records(
        dashboard: SleepDashboard,
        isDemo: Bool = false
    ) -> [SleepNightExportRecord] {
        dashboard.nights
            .filter { $0.state == .valid || $0.state == .invalid }
            .filter { $0.watchSampleCount > 0 }
            .sorted { $0.wakeDateKey < $1.wakeDateKey }
            .compactMap { SleepNightExportRecord.make(night: $0, isDemo: isDemo) }
    }
}
