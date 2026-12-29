import SwiftData
import XCTest
@testable import HealthCollector

/// 010b：改选、手动补记、趋势、导出契约与标注存储。
@MainActor
final class Sleep010bTests: XCTestCase {
    private var zone: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }
    private var boundary: Date { date(2026, 12, 10, 12, 0) }
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute
        ))!
    }

    private func sample(
        _ uuid: String,
        _ start: Date,
        _ end: Date,
        code: Int = 3
    ) -> SleepRawSample {
        SleepRawSample(
            uuid: uuid,
            startDate: start,
            endDate: end,
            categoryCode: code,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.Health",
            sourceKey: "watch-1",
            sourceRevisionProductType: "Watch7,1",
            deviceModel: "Watch7,1",
            deviceName: "Apple Watch",
            sourceTimeZoneIdentifier: "Asia/Shanghai"
        )
    }

    private func analyze(
        _ samples: [SleepRawSample],
        windowDays: Int = 2,
        overrides: [SleepNightOverride] = [],
        manualSegments: [SleepManualSegment] = []
    ) -> SleepDashboard {
        SleepAnalyzer(parameters: .v1, boundary: boundary, fallbackTimeZone: zone).analyze(
            samples: samples,
            annotations: [],
            windowDays: windowDays,
            overrides: overrides,
            manualSegments: manualSegments
        )
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "Sleep010bTests",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func longNight() -> [SleepRawSample] {
        [sample("night", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0))]
    }

    // MARK: - 主睡眠改选

    func testUserOverrideSelectsAnotherCandidateWithoutChangingItsBounds() {
        var samples = longNight()
        samples.append(sample("nap", date(2026, 12, 10, 9, 0), date(2026, 12, 10, 10, 0)))
        let automatic = analyze(samples)
        guard let night = automatic.latestNight, let nap = night.otherSleep.first else {
            return XCTFail("需要主睡眠与午睡候选")
        }
        XCTAssertEqual(night.mainSleepSource, .auto)

        let confirmedAt = date(2026, 12, 10, 12, 30)
        let override = SleepNightOverride(
            nightID: night.nightID,
            candidateID: nap.episodeID,
            confirmedAt: confirmedAt,
            ruleVersion: SleepRules.version
        )
        let dashboard = analyze(samples, overrides: [override])
        guard let overridden = dashboard.latestNight else { return XCTFail("缺少夜晚") }
        XCTAssertEqual(overridden.mainSleepSource, .userOverride)
        XCTAssertEqual(overridden.mainEpisode?.episodeID, nap.episodeID)
        XCTAssertEqual(overridden.mainStartDate, nap.startDate)
        XCTAssertEqual(overridden.mainEndDate, nap.endDate)
        XCTAssertEqual(overridden.confirmedAt, confirmedAt)
        XCTAssertFalse(overridden.isOverrideStale)
    }

    func testStaleOverrideFallsBackToAutomaticWithWarning() {
        let automatic = analyze(longNight())
        guard let night = automatic.latestNight else { return XCTFail("缺少夜晚") }
        let override = SleepNightOverride(
            nightID: night.nightID,
            candidateID: "sleep-episode:missing",
            confirmedAt: date(2026, 12, 10, 12, 30),
            ruleVersion: SleepRules.version
        )
        let dashboard = analyze(longNight(), overrides: [override])
        guard let stale = dashboard.latestNight else { return XCTFail("缺少夜晚") }
        XCTAssertEqual(stale.mainSleepSource, .auto)
        XCTAssertTrue(stale.isOverrideStale)
        XCTAssertEqual(stale.mainEpisode?.episodeID, night.mainEpisode?.episodeID)
        XCTAssertTrue(stale.issues.contains { $0.code == .overrideStale })
    }

    // MARK: - 手动补记

    func testManualSegmentIsAttachedButNeverChangesValidityOrMainSleep() {
        let automatic = analyze(longNight())
        guard let original = automatic.latestNight else { return XCTFail("缺少夜晚") }
        let manual = SleepManualSegment(
            annotationID: "manual-1",
            startDate: date(2026, 12, 10, 2, 0),
            endDate: date(2026, 12, 10, 3, 0),
            timeZoneIdentifier: "Asia/Shanghai",
            note: "补记"
        )
        let dashboard = analyze(longNight(), manualSegments: [manual])
        guard let night = dashboard.latestNight else { return XCTFail("缺少夜晚") }
        XCTAssertEqual(night.manualSegments.count, 1)
        XCTAssertEqual(dashboard.manualSegments(for: "2026-12-10").count, 1)
        XCTAssertTrue(night.hasManualOverlap)
        XCTAssertEqual(night.isValid, original.isValid)
        XCTAssertEqual(night.mainSleepSeconds, original.mainSleepSeconds)
        XCTAssertEqual(night.state, original.state)
    }

    // MARK: - 趋势与基线

    func testSevenNightTrendUsesCircularMidpointAndCoverage() {
        var samples: [SleepRawSample] = []
        for offset in 0..<8 {
            let day = 10 - offset
            samples.append(sample(
                "night-\(day)",
                date(2026, 12, day - 1, 23, 0),
                date(2026, 12, day, 7, 0)
            ))
        }
        let dashboard = analyze(samples, windowDays: 8)
        let summary = SleepTrendCalculator.summary(range: .seven, dashboard: dashboard, calendar: calendar)
        XCTAssertEqual(summary.denominator, 7)
        XCTAssertEqual(summary.baseNightCount, 7)
        XCTAssertEqual(summary.validNights.count, 7)
        XCTAssertEqual(summary.averageSeconds ?? 0, 28_800, accuracy: 0.5)
        XCTAssertEqual(summary.midpointMinutes ?? 0, 180, accuracy: 0.5)
        XCTAssertEqual(summary.earliestMidpointMinutes, 180)
        XCTAssertEqual(summary.latestMidpointMinutes, 180)
        XCTAssertEqual(summary.coverageText, "7/7")
        XCTAssertFalse(summary.isExtended)
        XCTAssertEqual(summary.stagePercentages[.core] ?? 0, 1.0, accuracy: 0.0001)
    }

    func testSevenNightExtensionStopsAtObservedCalendarSpan() {
        let samples = [
            sample("old", date(2026, 12, 2, 23, 0), date(2026, 12, 3, 7, 0)),
            sample("latest", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0))
        ]
        let dashboard = analyze(samples, windowDays: 8)
        let summary = SleepTrendCalculator.summary(range: .seven, dashboard: dashboard, calendar: calendar)
        XCTAssertEqual(summary.baseNightCount, 7)
        XCTAssertEqual(summary.validNights.count, 2)
        XCTAssertEqual(summary.actualWindowDays, 8)
        XCTAssertTrue(summary.isExtended)
        XCTAssertEqual(summary.nights.count, 8)
        XCTAssertEqual(summary.missingCount, 6)
        XCTAssertNil(summary.averageSeconds)
    }

    func testShortNightThresholdNeedsSevenPriorValidNights() {
        var samples: [SleepRawSample] = []
        for offset in 0..<6 {
            let day = 10 - offset
            samples.append(sample("a-\(day)", date(2026, 12, day - 1, 23, 0), date(2026, 12, day, 7, 0)))
        }
        let six = analyze(samples, windowDays: 6)
        guard let sixNight = six.latestNight else { return XCTFail("缺少夜晚") }
        XCTAssertNil(SleepTrendCalculator.shortNightThreshold(for: sixNight, allNights: six.nights, calendar: calendar))

        samples.append(sample("a-4", date(2026, 12, 3, 23, 0), date(2026, 12, 4, 5, 0)))
        samples.append(sample("a-3", date(2026, 12, 2, 23, 0), date(2026, 12, 3, 7, 0)))
        let seven = analyze(samples, windowDays: 8)
        guard let sevenNight = seven.latestNight else { return XCTFail("缺少夜晚") }
        let threshold = SleepTrendCalculator.shortNightThreshold(
            for: sevenNight, allNights: seven.nights, calendar: calendar
        )
        XCTAssertNotNil(threshold)
        XCTAssertGreaterThan(threshold ?? 0, 0)
        XCTAssertLessThanOrEqual(threshold ?? .infinity, 8 * 3600)
    }

    // MARK: - 导出契约

    func testSleepExportRecordCarriesNullsStagesAndNonPrimaryComparison() throws {
        var samples = longNight()
        samples.append(SleepRawSample(
            uuid: "phone",
            startDate: date(2026, 12, 9, 23, 30),
            endDate: date(2026, 12, 10, 6, 30),
            categoryCode: 3,
            sourceName: "iPhone",
            sourceBundleIdentifier: "com.apple.health.Health",
            sourceKey: "iphone-1",
            sourceRevisionProductType: "iPhone17,1",
            deviceModel: "iPhone17,1",
            deviceName: "iPhone",
            sourceTimeZoneIdentifier: "Asia/Shanghai"
        ))
        let dashboard = analyze(samples)
        guard let night = dashboard.latestNight else { return XCTFail("缺少夜晚") }
        let records = SleepExportSelection.records(dashboard: dashboard, isDemo: false)
        XCTAssertEqual(records.count, 1)
        let record = records[0]
        XCTAssertEqual(record.schemaVersion, 1)
        XCTAssertEqual(record.mainSleepSource, "auto")
        XCTAssertEqual(record.comparison.count, 1)
        XCTAssertFalse(record.comparison[0].included)
        XCTAssertEqual(record.mainSleep?.stageSeconds.keys.sorted(), ["core", "deep", "rem", "unspecified"])

        let data = try ExportJSON.encoder.encode(record)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object["mainSleep"] as? [String: Any])
        let main = try XCTUnwrap(object["mainSleep"] as? [String: Any])
        XCTAssertTrue(main["startDate"] is String)
        XCTAssertTrue(object["confirmedAt"] is NSNull || object["confirmedAt"] == nil)
    }

    func testExportSelectionExcludesMissingAndRecordingNights() {
        let dashboard = analyze(longNight(), windowDays: 2)
        let keys = SleepExportSelection.records(dashboard: dashboard, isDemo: false)
            .map(\.wakeDate)
        XCTAssertEqual(keys, ["2026-12-10"])
    }

    func testExportSelectionSkipsInvalidNightWithoutPrimaryDeviceKey() {
        // 有 Watch 样本但没有可判定睡眠候选：模拟 011q-1 真机 DEF-011-004 的 invalid 夜。
        // watchSampleCount > 0 不代表有有效主来源键；不得导出 null 的 primaryDeviceKey。
        let dashboard = analyze([
            sample("inbed-only", date(2026, 12, 9, 22, 0), date(2026, 12, 10, 7, 0), code: 0)
        ])
        guard let invalid = dashboard.latestNight else { return XCTFail("缺少 invalid 夜") }
        XCTAssertEqual(invalid.state, .invalid)
        XCTAssertNil(invalid.primarySourceKey)
        XCTAssertGreaterThan(invalid.watchSampleCount, 0)
        XCTAssertTrue(SleepExportSelection.records(dashboard: dashboard, isDemo: false).isEmpty,
                      "无主来源键的 invalid 夜不得导出 null primaryDeviceKey")
    }

    // MARK: - 标注存储

    func testAnnotationStoreRoundTripsOverrideManualAndQuality() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        var samples = longNight()
        samples.append(sample("nap", date(2026, 12, 10, 9, 0), date(2026, 12, 10, 10, 0)))
        let dashboard = analyze(samples)
        guard let night = dashboard.latestNight, let nap = night.otherSleep.first else {
            return XCTFail("需要候选")
        }
        try SleepAnnotationStore.saveOverride(
            context: context, night: night, candidateID: nap.episodeID,
            isDemo: false, confirmedAt: date(2026, 12, 10, 12, 30)
        )
        try SleepAnnotationStore.saveManual(
            context: context,
            startDate: date(2026, 12, 10, 2, 0),
            endDate: date(2026, 12, 10, 3, 0),
            timeZoneIdentifier: "Asia/Shanghai",
            note: "补记",
            isDemo: false
        )
        try SleepAnnotationStore.saveQuality(
            context: context, night: night, rating: 4, note: "还行", isDemo: false
        )
        try context.save()

        let loaded = try SleepAnnotationStore.load(
            context: context, isDemo: false, lowerBound: date(2026, 12, 1)
        )
        XCTAssertEqual(loaded.overrides.count, 1)
        XCTAssertEqual(loaded.overrides[0].nightID, night.nightID)
        XCTAssertEqual(loaded.overrides[0].candidateID, nap.episodeID)
        XCTAssertEqual(loaded.manualSegments.count, 1)
        XCTAssertEqual(loaded.manualSegments[0].note, "补记")

        let quality = try context.fetch(FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { $0.kind == "sleepQuality" && $0.isDemo == false }
        ))
        XCTAssertEqual(quality.count, 1)
        XCTAssertEqual(quality[0].rating, 4)
        XCTAssertEqual(quality[0].note, "还行")

        try SleepAnnotationStore.saveQuality(
            context: context, night: night, rating: 5, note: "改成很好", isDemo: false
        )
        let updated = try context.fetch(FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { $0.kind == "sleepQuality" && $0.isDemo == false }
        ))
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].rating, 5)
        XCTAssertEqual(updated[0].note, "改成很好")
    }
}
