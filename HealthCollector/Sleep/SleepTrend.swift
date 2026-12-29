import Foundation

enum SleepTrendRange: Int, CaseIterable, Identifiable, Sendable {
    case seven = 7
    case thirty = 30

    var id: Int { rawValue }
    var label: String { "\(rawValue) 天" }
    var denominator: Int { rawValue }
    var minimumValidNights: Int { self == .seven ? SleepRules.baseline7MinNights : SleepRules.baseline30MinNights }
    var extensionDays: Int { self == .seven ? SleepRules.sevenNightExtensionDays : rawValue }
}

struct SleepTrendSummary: Sendable, Equatable {
    let range: SleepTrendRange
    let endDateKey: String?
    let denominator: Int
    let actualWindowDays: Int
    let baseNightCount: Int
    let nights: [SleepNight]
    let validNights: [SleepNight]
    let missingCount: Int
    let recordingCount: Int
    let invalidCount: Int
    let averageSeconds: TimeInterval?
    let minimumValidNights: Int
    let midpointMinutes: Double?
    let earliestMidpointMinutes: Int?
    let latestMidpointMinutes: Int?
    let stagePercentages: [SleepStage: Double]
    let excludedStageNightCount: Int

    var hasEnoughForAverage: Bool { averageSeconds != nil }
    var coverageText: String { "\(validNights.count)/\(denominator)" }
    var isExtended: Bool { actualWindowDays > denominator }
}

enum SleepTrendCalculator {
    static func summary(
        range: SleepTrendRange,
        dashboard: SleepDashboard,
        calendar: Calendar = .current
    ) -> SleepTrendSummary {
        let sorted = dashboard.nights.sorted { $0.wakeDateKey > $1.wakeDateKey }
        let endNight = sorted.first { $0.state != .missing && $0.state != .recording }
            ?? sorted.first { $0.state != .missing }
            ?? sorted.first
        guard let endNight else {
            return SleepTrendSummary(
                range: range, endDateKey: nil, denominator: range.denominator,
                actualWindowDays: 0, baseNightCount: 0, nights: [], validNights: [],
                missingCount: 0, recordingCount: 0, invalidCount: 0,
                averageSeconds: nil, minimumValidNights: range.minimumValidNights,
                midpointMinutes: nil, earliestMidpointMinutes: nil, latestMidpointMinutes: nil,
                stagePercentages: [:], excludedStageNightCount: 0
            )
        }

        let endKey = endNight.wakeDateKey
        let byKey = Dictionary(dashboard.nights.map { ($0.wakeDateKey, $0) }, uniquingKeysWith: { first, _ in first })
        let baseKeys = keys(endingAt: endKey, days: range.denominator, calendar: calendar)
        let baseNights = baseKeys.compactMap { byKey[$0] }
        let baseValid = baseNights.filter(\.isValid).count

        let actualDays: Int
        if range == .seven, baseValid < range.minimumValidNights {
            let span = availableSpanDays(endingAt: endKey, in: byKey, calendar: calendar)
            actualDays = max(range.denominator, min(range.extensionDays, span))
        } else {
            actualDays = range.denominator
        }
        let windowKeys = keys(endingAt: endKey, days: actualDays, calendar: calendar)
        let windowNights = windowKeys.compactMap { byKey[$0] }.sorted { $0.wakeDateKey < $1.wakeDateKey }
        let validNights = windowNights.filter(\.isValid)

        let average: TimeInterval? = validNights.count >= range.minimumValidNights
            ? validNights.reduce(0) { $0 + $1.mainSleepSeconds } / Double(validNights.count)
            : nil

        let midpointValues = validNights.compactMap { localMinuteOfDay(for: $0) }
        let circularMean = circularMeanMinutes(midpointValues)

        var stageSeconds: [SleepStage: TimeInterval] = [:]
        var excludedStageNights = 0
        for night in validNights {
            guard night.hasStageBreakdown, night.mainEpisode?.hasStageOverlap != true else {
                excludedStageNights += 1
                continue
            }
            guard let episode = night.mainEpisode else {
                excludedStageNights += 1
                continue
            }
            for stage in [SleepStage.core, .deep, .rem, .unspecified] {
                stageSeconds[stage, default: 0] += episode.stageSeconds(for: stage)
            }
        }
        let totalStage = stageSeconds.values.reduce(0, +)
        let percentages: [SleepStage: Double] = totalStage > 0
            ? stageSeconds.mapValues { $0 / totalStage }
            : [:]

        return SleepTrendSummary(
            range: range,
            endDateKey: endKey,
            denominator: range.denominator,
            actualWindowDays: actualDays,
            baseNightCount: baseNights.count,
            nights: windowNights,
            validNights: validNights,
            missingCount: windowNights.filter { $0.state == .missing }.count,
            recordingCount: windowNights.filter { $0.state == .recording }.count,
            invalidCount: windowNights.filter { $0.state == .invalid }.count,
            averageSeconds: average,
            minimumValidNights: range.minimumValidNights,
            midpointMinutes: circularMean,
            earliestMidpointMinutes: midpointValues.min().map { Int($0.rounded()) },
            latestMidpointMinutes: midpointValues.max().map { Int($0.rounded()) },
            stagePercentages: percentages,
            excludedStageNightCount: excludedStageNights
        )
    }

    /// 个人较短夜基线：最近 28 个既往有效夜、至少 7 个，线性插值 p10；只展示，不改有效夜。
    static func shortNightThreshold(
        for night: SleepNight,
        allNights: [SleepNight],
        calendar: Calendar = .current
    ) -> TimeInterval? {
        guard let currentDay = date(from: night.wakeDateKey, calendar: calendar) else { return nil }
        let lookbackStart = calendar.date(byAdding: .day, value: -SleepRules.shortNightLookbackDays, to: currentDay) ?? currentDay
        let prior = allNights
            .filter { $0.isValid && $0.wakeDateKey < night.wakeDateKey }
            .filter { candidate in
                guard let day = date(from: candidate.wakeDateKey, calendar: calendar) else { return false }
                return day >= lookbackStart
            }
            .sorted { $0.wakeDateKey > $1.wakeDateKey }
            .prefix(SleepRules.shortNightLookbackDays)
        guard prior.count >= SleepRules.shortNightMinNights else { return nil }
        return percentile(prior.map(\.mainSleepSeconds), fraction: Double(SleepRules.shortNightPercentile) / 100)
    }

    static func isShortNight(
        _ night: SleepNight,
        allNights: [SleepNight],
        calendar: Calendar = .current
    ) -> Bool {
        guard night.isValid, night.mainSleepSeconds > 0,
              let threshold = shortNightThreshold(for: night, allNights: allNights, calendar: calendar) else {
            return false
        }
        return night.mainSleepSeconds <= threshold
    }

    static func localMinuteOfDay(for night: SleepNight, calendar: Calendar = .current) -> Double? {
        guard let midpoint = night.mainMidpoint else { return nil }
        var zoneCalendar = calendar
        zoneCalendar.timeZone = TimeZone(identifier: night.timeZoneIdentifier) ?? calendar.timeZone
        let components = zoneCalendar.dateComponents([.hour, .minute, .second], from: midpoint)
        return Double((components.hour ?? 0) * 60 + (components.minute ?? 0)) + Double(components.second ?? 0) / 60
    }

    static func midpointText(_ minutes: Double?) -> String {
        guard let minutes else { return "—" }
        let normalized = (minutes.truncatingRemainder(dividingBy: 1440) + 1440).truncatingRemainder(dividingBy: 1440)
        let total = Int(normalized.rounded())
        return String(format: "%02d:%02d", (total / 60) % 24, total % 60)
    }

    static func percentile(_ values: [TimeInterval], fraction: Double) -> TimeInterval? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        guard sorted.count > 1 else { return sorted[0] }
        let position = Double(sorted.count - 1) * fraction
        let lower = Int(floor(position))
        let upper = Int(ceil(position))
        if lower == upper { return sorted[lower] }
        let weight = position - Double(lower)
        return sorted[lower] * (1 - weight) + sorted[upper] * weight
    }

    private static func keys(endingAt endKey: String, days: Int, calendar: Calendar) -> [String] {
        guard let end = date(from: endKey, calendar: calendar) else { return [] }
        return (0..<max(1, days)).reversed().compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: end) else { return nil }
            return key(from: day, calendar: calendar)
        }
    }

    /// 实际可回溯的日历跨度：从最近一个非缺测夜到窗口结束日。
    /// 只有缺测行不算证据；跨度不足 7 天时仍按主窗口 7 天报告。
    private static func availableSpanDays(endingAt endKey: String, in byKey: [String: SleepNight], calendar: Calendar) -> Int {
        guard let end = date(from: endKey, calendar: calendar) else { return 0 }
        let earliest = byKey.values
            .filter { $0.state != .missing }
            .compactMap { date(from: $0.wakeDateKey, calendar: calendar) }
            .filter { $0 <= end }
            .min()
        guard let earliest else { return 0 }
        let span = calendar.dateComponents([.day], from: earliest, to: end).day ?? 0
        return max(1, span + 1)
    }

    private static func date(from key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = 12
        return calendar.date(from: components)
    }

    private static func key(from date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private static func circularMeanMinutes(_ minutes: [Double]) -> Double? {
        guard !minutes.isEmpty else { return nil }
        let radians = minutes.map { $0 / 1440 * 2 * Double.pi }
        let x = radians.map(cos).reduce(0, +) / Double(radians.count)
        let y = radians.map(sin).reduce(0, +) / Double(radians.count)
        guard hypot(x, y) > 0.001 else { return nil }
        var angle = atan2(y, x)
        if angle < 0 { angle += 2 * Double.pi }
        return angle / (2 * Double.pi) * 1440
    }
}
