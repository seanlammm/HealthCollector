import XCTest
@testable import HealthCollector

/// 010a 睡眠规则的纯值测试：不依赖真机、HealthKit 或 SwiftData。
final class SleepAnalyzerTests: XCTestCase {
    private var zone: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }
    private var boundary: Date { date(2026, 12, 10, 12, 0) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute
        ))!
    }

    private func sample(
        _ uuid: String,
        _ start: Date,
        _ end: Date,
        code: Int?,
        sourceKey: String = "watch-1",
        sourceName: String = "Apple Watch",
        bundle: String = "com.apple.Health",
        productType: String? = "Watch7,1",
        deviceModel: String? = "Watch7,1",
        deviceName: String? = "Apple Watch",
        timeZone: String? = "Asia/Shanghai"
    ) -> SleepRawSample {
        SleepRawSample(
            uuid: uuid,
            startDate: start,
            endDate: end,
            categoryCode: code,
            sourceName: sourceName,
            sourceBundleIdentifier: bundle,
            sourceKey: sourceKey,
            sourceRevisionProductType: productType,
            deviceModel: deviceModel,
            deviceName: deviceName,
            sourceTimeZoneIdentifier: timeZone
        )
    }

    private func analyze(
        _ samples: [SleepRawSample],
        annotations: [SleepAnnotationSummary] = [],
        windowDays: Int = 2,
        boundary override: Date? = nil
    ) -> SleepDashboard {
        SleepAnalyzer(
            parameters: .v1,
            boundary: override ?? boundary,
            fallbackTimeZone: zone
        ).analyze(samples: samples, annotations: annotations, windowDays: windowDays)
    }

    private func night(_ dashboard: SleepDashboard, _ key: String) -> SleepNight? {
        dashboard.nights.first { $0.wakeDateKey == key }
    }

    func testCrossMidnightNightSelectsLongestEpisodeAndBuildsStageTotals() {
        let samples = [
            sample("inbed", date(2026, 12, 9, 22, 50), date(2026, 12, 10, 7, 10), code: 0),
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("deep", date(2026, 12, 10, 1, 0), date(2026, 12, 10, 2, 0), code: 4),
            sample("core-2", date(2026, 12, 10, 2, 0), date(2026, 12, 10, 3, 30), code: 3),
            sample("rem-1", date(2026, 12, 10, 3, 30), date(2026, 12, 10, 4, 30), code: 5),
            sample("awake", date(2026, 12, 10, 4, 30), date(2026, 12, 10, 4, 40), code: 2),
            sample("core-3", date(2026, 12, 10, 4, 40), date(2026, 12, 10, 6, 0), code: 3),
            sample("rem-2", date(2026, 12, 10, 6, 0), date(2026, 12, 10, 7, 0), code: 5)
        ]

        let dashboard = analyze(samples)
        XCTAssertEqual(dashboard.nights.count, 2)
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少 2026-12-10 夜")
        }

        XCTAssertEqual(night.state, .valid)
        XCTAssertTrue(night.isValid)
        XCTAssertEqual(night.mainSleepSeconds, 28_200, accuracy: 0.5)
        XCTAssertEqual(night.mainStartDate, date(2026, 12, 9, 23, 0))
        XCTAssertEqual(night.mainEndDate, date(2026, 12, 10, 7, 0))
        XCTAssertEqual(night.mainEpisode?.awakeSeconds ?? -1, 600, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.inBedSeconds ?? -1, 28_800, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.awakeSegmentCount, 1)
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .core) ?? -1, 17_400, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .deep) ?? -1, 3_600, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .rem) ?? -1, 7_200, accuracy: 0.5)
        XCTAssertEqual(night.otherSleep.count, 0)
        XCTAssertEqual(night.warningIssues.count, 0)
        XCTAssertTrue(night.hasStageBreakdown)
        if let percentages = night.mainEpisode?.stagePercentages {
            XCTAssertEqual(percentages.values.reduce(0, +), 1.0, accuracy: 0.0001)
        } else {
            XCTFail("完整分期夜应能计算占比")
        }
    }

    func testMidnightEndBelongsToPreviousWakeDate() {
        let samples = [
            sample("core", date(2026, 12, 9, 22, 0), date(2026, 12, 10, 0, 0), code: 3)
        ]
        let dashboard = analyze(samples)
        guard let previous = night(dashboard, "2026-12-09") else {
            return XCTFail("00:00 结束应归前一日")
        }
        XCTAssertEqual(previous.state, .valid)
        XCTAssertEqual(previous.mainSleepSeconds, 7_200, accuracy: 0.5)
        XCTAssertEqual(previous.mainEndDate, date(2026, 12, 10, 0, 0))
        XCTAssertEqual(night(dashboard, "2026-12-10")?.state, .missing)
    }

    func testGapBridgesOnlyWhenFullyCoveredByAwake() {
        let bridged = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("awake", date(2026, 12, 10, 1, 0), date(2026, 12, 10, 1, 20), code: 2),
            sample("core-2", date(2026, 12, 10, 1, 20), date(2026, 12, 10, 3, 0), code: 3)
        ])
        guard let bridgedNight = night(bridged, "2026-12-10") else {
            return XCTFail("缺少桥接夜")
        }
        XCTAssertEqual(bridgedNight.state, .valid)
        XCTAssertEqual(bridgedNight.mainSleepSeconds, 13_200, accuracy: 0.5)
        XCTAssertEqual(bridgedNight.mainEpisode?.awakeSeconds ?? -1, 1_200, accuracy: 0.5)
        XCTAssertEqual(bridgedNight.mainEpisode?.awakeSegmentCount, 1)
        XCTAssertEqual(bridgedNight.otherSleep.count, 0)

        let notBridged = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("core-2", date(2026, 12, 10, 1, 20), date(2026, 12, 10, 3, 0), code: 3)
        ])
        guard let notBridgedNight = night(notBridged, "2026-12-10") else {
            return XCTFail("缺少未桥接夜")
        }
        XCTAssertEqual(notBridgedNight.mainSleepSeconds, 7_200, accuracy: 0.5)
        XCTAssertEqual(notBridgedNight.otherSleep.count, 1)
        XCTAssertEqual(notBridgedNight.napEpisodes.count, 1)
        XCTAssertEqual(notBridgedNight.allSleepSeconds, 13_200, accuracy: 0.5)
    }

    func testPartialAwakeCoverageDoesNotBridge() {
        let dashboard = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("awake", date(2026, 12, 10, 1, 5), date(2026, 12, 10, 1, 20), code: 2),
            sample("core-2", date(2026, 12, 10, 1, 20), date(2026, 12, 10, 3, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.mainSleepSeconds, 7_200, accuracy: 0.5)
        XCTAssertEqual(night.otherSleep.count, 1)
    }

    func testGapOverThirtyMinutesDoesNotBridgeEvenWithAwake() {
        let dashboard = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("awake", date(2026, 12, 10, 1, 0), date(2026, 12, 10, 1, 31), code: 2),
            sample("core-2", date(2026, 12, 10, 1, 31), date(2026, 12, 10, 3, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.mainSleepSeconds, 7_200, accuracy: 0.5)
        XCTAssertEqual(night.otherSleep.count, 1)
    }

    func testSameStageOverlapUsesUnion() {
        let dashboard = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("core-2", date(2026, 12, 10, 0, 0), date(2026, 12, 10, 2, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .valid)
        XCTAssertEqual(night.mainSleepSeconds, 10_800, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .core) ?? -1, 10_800, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.hasStageOverlap, false)
    }

    func testDifferentStageOverlapBlocksNightAndDisablesPercentages() {
        let dashboard = analyze([
            sample("core", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("deep", date(2026, 12, 10, 0, 0), date(2026, 12, 10, 2, 0), code: 4)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertFalse(night.isValid)
        XCTAssertEqual(night.mainEpisode?.hasStageOverlap, true)
        XCTAssertNil(night.mainEpisode?.stagePercentages)
        XCTAssertTrue(night.blockingIssues.contains { $0.code == .mainSleepStageOverlap })
        XCTAssertTrue(night.validityReasons.contains(SleepIssueCode.mainSleepStageOverlap.rawValue))
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .core) ?? -1, 7_200, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .deep) ?? -1, 7_200, accuracy: 0.5)
    }

    func testSubSecondStageBoundaryOverlapDoesNotBlockNight() {
        let ulp = 1.1920928955078125e-07
        let dashboard = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("deep", date(2026, 12, 10, 1, 0), date(2026, 12, 10, 2, 0).addingTimeInterval(ulp), code: 4),
            sample("core-2", date(2026, 12, 10, 2, 0), date(2026, 12, 10, 3, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .valid)
        XCTAssertTrue(night.isValid)
        XCTAssertEqual(night.mainEpisode?.hasStageOverlap, false)
        XCTAssertFalse(night.issues.contains { $0.code == .sameDeviceStageOverlap })
        XCTAssertFalse(night.blockingIssues.contains { $0.code == .mainSleepStageOverlap })
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .core) ?? -1, 10_800, accuracy: 0.5)
        XCTAssertEqual(night.mainEpisode?.stageSeconds(for: .deep) ?? -1, 3_600, accuracy: 0.5)
    }

    func testStageOverlapBeyondOneSecondStillBlocksNight() {
        let dashboard = analyze([
            sample("core-1", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3),
            sample("deep", date(2026, 12, 10, 1, 0), date(2026, 12, 10, 2, 0).addingTimeInterval(2), code: 4),
            sample("core-2", date(2026, 12, 10, 2, 0), date(2026, 12, 10, 3, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertFalse(night.isValid)
        XCTAssertEqual(night.mainEpisode?.hasStageOverlap, true)
        XCTAssertTrue(night.blockingIssues.contains { $0.code == .mainSleepStageOverlap })
        XCTAssertNil(night.mainEpisode?.stagePercentages)
    }

    func testInBedIsOptionalAndNeverAddedToSleep() {
        let withInBed = analyze([
            sample("inbed", date(2026, 12, 9, 22, 50), date(2026, 12, 10, 7, 10), code: 0),
            sample("core", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3)
        ])
        guard let inBedNight = night(withInBed, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(inBedNight.mainEpisode?.inBedSeconds ?? -1, 28_800, accuracy: 0.5)
        XCTAssertEqual(inBedNight.mainSleepSeconds, 28_800, accuracy: 0.5)
        XCTAssertEqual(inBedNight.allSleepSeconds, 28_800, accuracy: 0.5)

        let withoutInBed = analyze([
            sample("core", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3)
        ])
        XCTAssertNil(night(withoutInBed, "2026-12-10")?.mainEpisode?.inBedSeconds)
    }

    func testInBedOnlyNightIsInvalid() {
        let dashboard = analyze([
            sample("inbed", date(2026, 12, 9, 22, 0), date(2026, 12, 10, 7, 0), code: 0)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertNil(night.mainEpisode)
        XCTAssertEqual(night.watchSampleCount, 1)
        XCTAssertTrue(night.issues.contains { $0.code == .noAsleepIntervals })
        XCTAssertTrue(night.validityReasons.contains(SleepIssueCode.noAsleepIntervals.rawValue))
    }

    func testNapAndFragmentClassification() {
        let dashboard = analyze(
            [
                sample("main", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3),
                sample("nap", date(2026, 12, 10, 13, 0), date(2026, 12, 10, 13, 45), code: 3),
                sample("fragment", date(2026, 12, 10, 15, 0), date(2026, 12, 10, 15, 5), code: 3)
            ],
            boundary: date(2026, 12, 10, 18, 0)
        )
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.mainSleepSeconds, 28_800, accuracy: 0.5)
        XCTAssertEqual(night.otherSleep.count, 2)
        XCTAssertEqual(night.napEpisodes.count, 1)
        XCTAssertEqual(night.fragmentEpisodes.count, 1)
        XCTAssertEqual(night.otherSleepSeconds, 3_000, accuracy: 0.5)
        XCTAssertEqual(night.allSleepSeconds, 31_800, accuracy: 0.5)
    }

    func testUnknownStageInsideMainSleepBlocksNight() {
        let dashboard = analyze([
            sample("core", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3),
            sample("unknown", date(2026, 12, 10, 1, 0), date(2026, 12, 10, 2, 0), code: 99)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertFalse(night.isValid)
        XCTAssertTrue(night.issues.contains { $0.code == .unknownStageCode })
        XCTAssertTrue(night.issues.contains { $0.code == .mainSleepIntersectsAnomaly })
        XCTAssertTrue(night.validityReasons.contains(SleepIssueCode.mainSleepIntersectsAnomaly.rawValue))
        XCTAssertEqual(night.watchSampleCount, 2)
    }

    func testUnknownStageFromAnotherSourceDoesNotBlockWatchNight() {
        let dashboard = analyze([
            sample("core", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3),
            sample(
                "iphone-unknown",
                date(2026, 12, 10, 1, 0),
                date(2026, 12, 10, 2, 0),
                code: 99,
                sourceKey: "iphone-1",
                sourceName: "iPhone",
                productType: "iPhone15,2",
                deviceModel: "iPhone15,2",
                deviceName: "iPhone"
            )
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .valid)
        XCTAssertTrue(night.isValid)
        XCTAssertFalse(night.issues.contains { $0.code == .unknownStageCode })
        XCTAssertFalse(night.blockingIssues.contains { $0.code == .mainSleepIntersectsAnomaly })
    }

    func testIPhoneOnlyNightIsMissingAndShownAsComparison() {
        let dashboard = analyze([
            sample(
                "iphone",
                date(2026, 12, 9, 23, 0),
                date(2026, 12, 10, 7, 0),
                code: 3,
                sourceKey: "iphone-1",
                sourceName: "iPhone",
                productType: "iPhone15,2",
                deviceModel: "iPhone15,2",
                deviceName: "iPhone"
            )
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .missing)
        XCTAssertFalse(night.isValid)
        XCTAssertNil(night.mainEpisode)
        XCTAssertEqual(night.watchSampleCount, 0)
        XCTAssertEqual(night.comparison.count, 1)
        XCTAssertEqual(night.comparison.first?.sourceCategory, .iphone)
        XCTAssertEqual(night.comparison.first?.includedInPrimary, false)
        XCTAssertTrue(night.validityReasons.contains(SleepIssueCode.noPrimarySourceSamples.rawValue))
        XCTAssertTrue(night.issues.contains { $0.code == .nonPrimarySourceOnly })
    }

    func testAutoSleepIsComparisonOnly() {
        let dashboard = analyze([
            sample("watch", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3),
            sample(
                "autosleep",
                date(2026, 12, 9, 22, 45),
                date(2026, 12, 10, 7, 15),
                code: 3,
                sourceKey: "autosleep-1",
                sourceName: "AutoSleep",
                bundle: "com.tantsissa.autosleep",
                productType: "iPhone15,2",
                deviceModel: "iPhone15,2",
                deviceName: "iPhone"
            )
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .valid)
        XCTAssertEqual(night.comparison.count, 1)
        XCTAssertEqual(night.comparison.first?.sourceCategory, .autoSleep)
        XCTAssertEqual(night.comparison.first?.isAutoSleep, true)
        XCTAssertEqual(night.comparison.first?.includedInPrimary, false)
        XCTAssertTrue(night.comparison.first?.note.contains("AutoSleep") ?? false)
    }

    func testMultipleWatchSourcesPickLongestAsleepAndWarn() {
        let dashboard = analyze([
            sample(
                "watch-a",
                date(2026, 12, 9, 23, 0),
                date(2026, 12, 10, 5, 0),
                code: 3,
                sourceKey: "watch-a",
                sourceName: "Apple Watch A"
            ),
            sample(
                "watch-b",
                date(2026, 12, 9, 22, 0),
                date(2026, 12, 10, 7, 0),
                code: 3,
                sourceKey: "watch-b",
                sourceName: "Apple Watch B"
            )
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .valid)
        XCTAssertEqual(night.primarySourceKey, "watch-b")
        XCTAssertEqual(night.primarySourceName, "Apple Watch B")
        XCTAssertEqual(night.comparison.count, 1)
        XCTAssertEqual(night.comparison.first?.sourceKey, "watch-a")
        XCTAssertTrue(night.warningIssues.contains { $0.code == .multipleWatchDevices })
    }

    func testInvalidIntervalIsReportedOnInvalidNight() {
        let point = date(2026, 12, 9, 23, 0)
        let dashboard = analyze([
            sample("zero", point, point, code: 3)
        ])
        guard let night = night(dashboard, "2026-12-09") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertEqual(night.watchSampleCount, 1)
        XCTAssertTrue(night.issues.contains { $0.code == .invalidInterval })
        XCTAssertTrue(night.issues.contains { $0.code == .noAsleepIntervals })
    }

    func testOverLongSleepIsExcluded() {
        let dashboard = analyze([
            sample("long", date(2026, 12, 8, 12, 0), date(2026, 12, 9, 13, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-09") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertNil(night.mainEpisode)
        XCTAssertTrue(night.issues.contains { $0.code == .durationOver24Hours })
    }

    func testRecordingAndValidBoundary() {
        let recording = analyze([
            sample("recording", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 11, 56), code: 3)
        ])
        XCTAssertEqual(night(recording, "2026-12-10")?.state, .recording)

        let valid = analyze([
            sample("valid", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 11, 54), code: 3)
        ])
        XCTAssertEqual(night(valid, "2026-12-10")?.state, .valid)
    }

    func testFutureSampleIsReported() {
        let dashboard = analyze([
            sample("future", date(2026, 12, 10, 8, 0), date(2026, 12, 10, 13, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.state, .invalid)
        XCTAssertNil(night.mainEpisode)
        XCTAssertTrue(night.issues.contains { $0.code == .futureData })
    }

    func testTiedEpisodesChooseEarlierStartAsMainSleep() {
        let dashboard = analyze([
            sample("later", date(2026, 12, 10, 2, 0), date(2026, 12, 10, 4, 0), code: 3),
            sample("earlier", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 1, 0), code: 3)
        ])
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.mainSleepSeconds, 7_200, accuracy: 0.5)
        XCTAssertEqual(night.mainStartDate, date(2026, 12, 9, 23, 0))
        XCTAssertEqual(night.otherSleep.count, 1)
    }

    func testSleepQualityAnnotationIsAttachedToWakeDate() {
        let annotation = SleepAnnotationSummary(
            occurredAt: date(2026, 12, 10, 10, 0),
            rating: 4,
            note: "主观睡感"
        )
        let dashboard = analyze(
            [sample("core", date(2026, 12, 9, 23, 0), date(2026, 12, 10, 7, 0), code: 3)],
            annotations: [annotation]
        )
        guard let night = night(dashboard, "2026-12-10") else {
            return XCTFail("缺少夜晚")
        }
        XCTAssertEqual(night.sleepQualityRating, 4)
        XCTAssertEqual(night.sleepQualityNote, "主观睡感")
    }
}
