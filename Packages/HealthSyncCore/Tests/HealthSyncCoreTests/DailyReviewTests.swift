import XCTest
@testable import HealthSyncCore
import Foundation

final class DailyReviewTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute, second: second))!
    }

    private func record(
        _ id: UUID = UUID(),
        at occurredAt: Date,
        stress: SubjectiveRatingLevel,
        physical: SubjectiveRatingLevel? = nil,
        mental: SubjectiveRatingLevel? = nil,
        factorKinds: [SubjectiveFactorKind] = [],
        context: SubjectiveRatingContext = .spontaneous
    ) -> SubjectiveRatingRecord {
        SubjectiveRatingRecord(
            id: id,
            createdAt: occurredAt.addingTimeInterval(4),
            occurredAt: occurredAt,
            psychologicalStress: stress,
            physicalFatigue: physical,
            mentalFatigue: mental,
            factors: factorKinds.map { SubjectiveFactor(kind: $0) },
            context: context
        )
    }

    private func episode(
        id: String,
        start: Date,
        end: Date?,
        direction: BaselineDirection = .higher,
        band: BaselineBand = .obviousHigher
    ) -> DeviationEpisode {
        DeviationEpisode(
            id: id,
            startedAt: start,
            confirmedAt: start.addingTimeInterval(60),
            direction: direction,
            band: band,
            confirmationBasis: .heartRateOnly,
            lastQualifyingAt: end ?? start,
            lastObservedAt: end ?? start,
            closedAt: end,
            endReason: end == nil ? nil : .recovered,
            qualifyingSampleIDs: ["sample-\(id)"],
            baselineVersionIDs: ["version-\(id)"]
        )
    }

    private func timeline(
        stats: PhoneStatusPeriodStatistics,
        episodes: [DeviationEpisode] = [],
        ratings: [SubjectiveRatingRecord] = [],
        activities: [PhoneTimelineActivitySpan] = [],
        points: [PhoneTimelineMetricPoint] = []
    ) -> PhoneSharedTimeline {
        PhoneSharedTimelineBuilder.build(
            window: DateInterval(start: stats.windowStart, end: stats.windowEnd),
            episodes: episodes,
            ratings: ratings,
            activities: activities,
            metricPoints: points,
            freshnessWindowSeconds: 900
        )
    }

    private func snapshot(
        stats: PhoneStatusPeriodStatistics,
        timeline: PhoneSharedTimeline,
        ratings: [SubjectiveRatingRecord] = [],
        prompts: [PhoneStatusPromptCompletion] = [],
        sleepAnswers: [SubjectiveSleepAnswer] = [],
        feedback: DailyReviewFeedback? = nil,
        isFixture: Bool = false,
        generatedAt: Date? = nil
    ) -> DailyReviewSnapshot {
        DailyReviewBuilder.build(
            statistics: stats,
            timeline: timeline,
            ratings: ratings,
            prompts: prompts,
            sleepAnswers: sleepAnswers,
            feedback: feedback,
            isFixture: isFixture,
            generatedAt: generatedAt ?? stats.windowEnd,
            timeZoneIdentifier: "UTC",
            calendar: calendar
        )
    }

    func testFeedbackVocabularyIsExactAndPersistsOverwriteByLocalDate() throws {
        XCTAssertEqual(DailyReviewFeedback.allCases.map(\.displayName), ["很有帮助", "有些帮助", "没有帮助", "打扰", "不确定"])
        XCTAssertEqual(Set(DailyReviewFeedback.allCases.map(\.rawValue)).count, 5)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("daily-review-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("daily-review-feedback.json")
        let store = DailyReviewFeedbackFileStore(fileURL: fileURL)
        XCTAssertNil(try store.feedback(for: "2026-12-16"))
        try store.setFeedback(.somewhatHelpful, for: "2026-12-16", at: date(16, 10, 0))
        try store.setFeedback(.veryHelpful, for: "2026-12-17", at: date(17, 9, 0))
        try store.setFeedback(.unsure, for: "2026-12-16", at: date(16, 11, 0))
        let reloaded = DailyReviewFeedbackFileStore(fileURL: fileURL)
        XCTAssertEqual(try reloaded.load().count, 2)
        XCTAssertEqual(try reloaded.feedback(for: "2026-12-16"), .unsure)
        XCTAssertEqual(try reloaded.feedback(for: "2026-12-17"), .veryHelpful)
        XCTAssertEqual(try reloaded.load().first(where: { $0.localDate == "2026-12-16" })?.updatedAt, date(16, 11, 0))
        let badURL = dir.appendingPathComponent("future-feedback.json")
        let future = DailyReviewFeedbackArchive(schemaVersion: 2, records: [])
        try HealthSyncJSON.encode(future).write(to: badURL)
        XCTAssertThrowsError(try DailyReviewFeedbackFileStore(fileURL: badURL).load()) { error in
            XCTAssertEqual(error as? DailyReviewFeedbackFileError, .unsupportedSchema(2))
        }
        let before = try Data(contentsOf: fileURL)
        try Data("broken-json".utf8).write(to: fileURL)
        XCTAssertThrowsError(try store.setFeedback(.notHelpful, for: "2026-12-18", at: date(18, 9, 0)))
        try before.write(to: fileURL)
        XCTAssertEqual(try store.feedback(for: "2026-12-16"), .unsure)
    }

    func testSnapshotUsesTodayWindowCoverageAndKeepsMissingSeparate() {
        let asOf = date(16, 12, 0)
        let intervals = [
            PhoneStatusObservationInterval(start: date(16, 0, 0), end: date(16, 4, 0), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 4, 0), end: date(16, 5, 0), status: .abstained),
            PhoneStatusObservationInterval(start: date(16, 5, 0), end: date(16, 6, 0), status: .mildDeviation),
            PhoneStatusObservationInterval(start: date(16, 6, 0), end: date(16, 8, 0), status: .obviousDeviation)
        ]
        let stats = PhoneStatusStatisticsBuilder.build(period: .today, asOf: asOf, calendar: calendar, intervals: intervals)
        let result = snapshot(stats: stats, timeline: timeline(stats: stats), feedback: .somewhatHelpful)
        XCTAssertEqual(result.localDate, "2026-12-16")
        XCTAssertEqual(result.timeZoneIdentifier, "UTC")
        XCTAssertEqual(result.windowStart, date(16, 0, 0))
        XCTAssertEqual(result.windowEnd, asOf)
        XCTAssertEqual(result.coverage.windowSeconds, 43_200)
        XCTAssertEqual(result.coverage.validMonitoredSeconds, 25_200)
        XCTAssertEqual(result.coverage.abstainedSeconds, 3_600)
        XCTAssertEqual(result.coverage.missingSeconds, 14_400)
        XCTAssertEqual(result.coverage.coverageFraction, 25_200.0 / 43_200.0, accuracy: 0.0001)
        XCTAssertEqual(result.deviation.statusShares.map(\.status), [.similar, .mildDeviation, .obviousDeviation])
        XCTAssertEqual(result.deviation.statusShares[0].seconds, 14_400)
        XCTAssertEqual(result.deviation.statusShares[1].seconds, 3_600)
        XCTAssertEqual(result.deviation.statusShares[2].seconds, 7_200)
        XCTAssertEqual(result.deviation.statusShares.map { $0.fraction }.compactMap { $0 }.reduce(0, +), 1, accuracy: 0.0001)
        XCTAssertEqual(result.feedback, .somewhatHelpful)
        XCTAssertFalse(result.isFixture)
        XCTAssertEqual(result.subjective.changeSummary, "今日暂无自评")
    }
    func testZeroValidSnapshotUsesNilFractionsAndNullJSONWithoutZeroPercent() throws {
        let asOf = date(16, 12, 0)
        let stats = PhoneStatusStatisticsBuilder.build(period: .today, asOf: asOf, calendar: calendar, intervals: [])
        let result = snapshot(stats: stats, timeline: timeline(stats: stats))
        XCTAssertEqual(result.coverage.validMonitoredSeconds, 0)
        XCTAssertGreaterThan(result.coverage.windowSeconds, 0)
        XCTAssertEqual(result.coverage.coverageFraction, 0)
        XCTAssertEqual(result.deviation.statusShares.map { $0.status }, PhoneStatusStatisticsBuilder.monitoringStatuses)
        XCTAssertTrue(result.deviation.statusShares.allSatisfy { $0.fraction == nil && $0.seconds == 0 })
        let encoded = try HealthSyncJSON.encode(result.deviation.statusShares)
        let json = String(decoding: encoded, as: UTF8.self)
        XCTAssertEqual(json.components(separatedBy: "\"fraction\":null").count - 1, 3)
        let decoded = try HealthSyncJSON.decode([DailyReviewStatusShare].self, from: encoded)
        XCTAssertEqual(decoded, result.deviation.statusShares)
    }


    func testDeviationEpisodeCountAndClippedDurationMatchTheStatistics() {
        let asOf = date(16, 10, 30)
        let episodes = [
            episode(id: "first", start: date(16, 8, 0), end: date(16, 8, 30)),
            episode(id: "second", start: date(16, 9, 0), end: nil)
        ]
        let intervals = [
            PhoneStatusObservationInterval(start: date(16, 0, 0), end: date(16, 8, 0), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 8, 0), end: date(16, 8, 30), status: .obviousDeviation),
            PhoneStatusObservationInterval(start: date(16, 8, 30), end: date(16, 9, 0), status: .similar),
            PhoneStatusObservationInterval(start: date(16, 9, 0), end: asOf, status: .obviousDeviation)
        ]
        let stats = PhoneStatusStatisticsBuilder.build(period: .today, asOf: asOf, calendar: calendar, intervals: intervals, episodes: episodes)
        let result = snapshot(stats: stats, timeline: timeline(stats: stats, episodes: episodes))
        XCTAssertEqual(result.deviation.episodeCount, 2)
        XCTAssertEqual(result.deviation.durationSeconds, 7_200, accuracy: 0.5)
        XCTAssertEqual(result.timeline.filter { $0.kind == .deviation }.count, 2)
        XCTAssertEqual(result.timeline.first { $0.id == "deviation:first" }?.endAt, date(16, 8, 30))
    }

    func testSubjectiveChangeComparesFirstAndLastActiveRatingAndSkipsWithdrawn() {
        let asOf = date(16, 10, 30)
        let early = record(at: date(16, 8, 0), stress: .mild, physical: .mild, factorKinds: [.work])
        let middle = record(at: date(16, 9, 0), stress: .high, mental: .moderate, factorKinds: [.work, .sleepDeprivation], context: .dailyReview)
        let late = record(at: date(16, 10, 0), stress: .moderate, physical: .high)
        var withdrawn = record(at: date(16, 10, 10), stress: .extreme)
        withdrawn.withdraw(at: date(16, 10, 20))
        let previousDay = record(at: date(15, 23, 0), stress: .extreme)
        let ratings = [early, middle, late, withdrawn, previousDay]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today,
            asOf: asOf,
            calendar: calendar,
            intervals: [PhoneStatusObservationInterval(start: date(16, 0, 0), end: asOf, status: .similar)],
            ratings: ratings
        )
        let result = snapshot(stats: stats, timeline: timeline(stats: stats, ratings: ratings), ratings: ratings)
        XCTAssertEqual(result.subjective.ratingCount, 3)
        XCTAssertEqual(result.subjective.firstRatingAt, date(16, 8, 0))
        XCTAssertEqual(result.subjective.lastRatingAt, date(16, 10, 0))
        XCTAssertEqual(result.subjective.firstPsychologicalStress, .mild)
        XCTAssertEqual(result.subjective.lastPsychologicalStress, .moderate)
        XCTAssertEqual(result.subjective.firstPhysicalFatigue, .mild)
        XCTAssertEqual(result.subjective.lastPhysicalFatigue, .high)
        XCTAssertNil(result.subjective.firstMentalFatigue)
        XCTAssertNil(result.subjective.lastMentalFatigue)
        XCTAssertEqual(result.subjective.psychologicalStressCounts.count, 5)
        XCTAssertEqual(result.subjective.psychologicalStressCounts.first { $0.level == .moderate }?.count, 1)
        XCTAssertEqual(result.subjective.physicalFatigueCounts.first { $0.level == .mild }?.count, 1)
        XCTAssertEqual(result.subjective.mentalFatigueCounts.first { $0.level == .moderate }?.count, 1)
        XCTAssertEqual(result.subjective.psychologicalStressCounts.first { $0.level == .extreme }?.count, 0)
        XCTAssertTrue(result.subjective.changeSummary.contains("心理压力从轻微压力变为中等压力"))
        XCTAssertTrue(result.subjective.changeSummary.contains("身体疲劳从轻微压力变为压力较大"))
    }

    func testConfirmedFactorsDeduplicateInsideARatingAndExcludeUnknownKinds() {
        let asOf = date(16, 10, 30)
        let one = record(at: date(16, 8, 0), stress: .moderate, factorKinds: [.work, .work, .sleepDeprivation])
        let two = record(at: date(16, 9, 0), stress: .mild, factorKinds: [.work, .unknown, .noObviousFactor])
        let ratings = [one, two]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today,
            asOf: asOf,
            calendar: calendar,
            intervals: [PhoneStatusObservationInterval(start: date(16, 0, 0), end: asOf, status: .similar)],
            ratings: ratings
        )
        let result = snapshot(stats: stats, timeline: timeline(stats: stats, ratings: ratings), ratings: ratings)
        XCTAssertEqual(result.confirmedFactors.first?.factor, .work)
        XCTAssertEqual(result.confirmedFactors.first?.count, 2)
        XCTAssertEqual(result.confirmedFactors.first { $0.factor == .sleepDeprivation }?.count, 1)
        XCTAssertFalse(result.confirmedFactors.contains { $0.factor == .unknown || $0.factor == .noObviousFactor })
    }

    func testUnfinishedItemsNameMissingPromptsAndMissingMonitoringButNotFuturePrompts() {
        let asOf = date(16, 10, 30)
        let prompts = [
            PhoneStatusPromptCompletion(id: "done", dueAt: date(16, 8, 0), completedAt: date(16, 8, 2)),
            PhoneStatusPromptCompletion(id: "missed", dueAt: date(16, 9, 0), completedAt: nil),
            PhoneStatusPromptCompletion(id: "late", dueAt: date(16, 9, 30), completedAt: date(16, 10, 31)),
            PhoneStatusPromptCompletion(id: "future", dueAt: date(16, 11, 0), completedAt: nil),
            PhoneStatusPromptCompletion(id: "previous-day", dueAt: date(15, 23, 0), completedAt: date(15, 23, 5))
        ]
        let dailyReviewRating = record(at: date(16, 10, 0), stress: .moderate, context: .dailyReview)
        let intervals = [PhoneStatusObservationInterval(start: date(16, 0, 0), end: date(16, 9, 0), status: .similar)]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today,
            asOf: asOf,
            calendar: calendar,
            intervals: intervals,
            ratings: [dailyReviewRating],
            prompts: prompts
        )
        let withRating = snapshot(stats: stats, timeline: timeline(stats: stats), ratings: [dailyReviewRating], prompts: prompts)
        XCTAssertEqual(withRating.promptCount, 3)
        XCTAssertEqual(withRating.completedPromptCount, 1)
        XCTAssertEqual(withRating.completionFraction ?? 0, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(Set(withRating.unfinishedItems.map(\.id)).intersection(["prompt:missed", "prompt:late"]).count, 2)
        XCTAssertFalse(withRating.unfinishedItems.contains { $0.id == "prompt:done" || $0.id == "prompt:future" || $0.id == "prompt:previous-day" })
        XCTAssertTrue(withRating.unfinishedItems.contains { $0.id == "monitoring-missing" })
        XCTAssertFalse(withRating.unfinishedItems.contains { $0.id == "bedtime-self-rating" })
        let withoutRating = snapshot(stats: stats, timeline: timeline(stats: stats), prompts: prompts)
        XCTAssertTrue(withoutRating.unfinishedItems.contains { $0.id == "bedtime-self-rating" })
        XCTAssertTrue(withoutRating.unfinishedItems.contains { $0.id == "self-rating-none" })
    }

    func testSleepAnswerIsKeptSeparatelyAndDoesNotCreateUnfinishedPromptOrNumericRating() {
        let asOf = date(16, 10, 30)
        let prompt = PhoneStatusPromptCompletion(id: "sleep-answer", dueAt: date(16, 8, 0), completedAt: nil)
        let sleep = SubjectiveSleepAnswer(
            promptID: prompt.id, context: .scheduledPrompt,
            reminderAt: date(16, 8, 0), answeredAt: date(16, 8, 25)
        )
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: asOf, calendar: calendar, intervals: [],
            prompts: [prompt], sleepAnswers: [sleep]
        )
        let result = snapshot(stats: stats, timeline: timeline(stats: stats), prompts: [prompt], sleepAnswers: [sleep])
        XCTAssertEqual(result.sleepAnswers?.map(\.id), [sleep.id])
        XCTAssertEqual(result.sleepAnswers?.first?.reminderAt, date(16, 8, 0))
        XCTAssertEqual(result.sleepAnswers?.first?.answeredAt, date(16, 8, 25))
        XCTAssertEqual(result.subjective.ratingCount, 0)
        XCTAssertEqual(result.promptCount, 0)
        XCTAssertNil(result.completionFraction)
        XCTAssertFalse(result.unfinishedItems.contains { $0.id == "prompt:\(prompt.id)" })
        XCTAssertFalse(result.unfinishedItems.contains { $0.id == "self-rating-none" })

        let futureSleep = SubjectiveSleepAnswer(
            promptID: prompt.id, context: .scheduledPrompt,
            reminderAt: date(16, 8, 0), answeredAt: date(16, 11, 0)
        )
        let earlyStats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: asOf, calendar: calendar, intervals: [],
            prompts: [prompt], sleepAnswers: [futureSleep]
        )
        let early = snapshot(stats: earlyStats, timeline: timeline(stats: earlyStats), prompts: [prompt], sleepAnswers: [futureSleep])
        XCTAssertEqual((early.sleepAnswers ?? []).count, 0)
        XCTAssertEqual(early.promptCount, 1)
        XCTAssertTrue(early.unfinishedItems.contains { $0.id == "prompt:\(prompt.id)" })
    }

    func testTimelineIsClippedOrderedAndCarriesMetricAndRatingReferences() {
        let asOf = date(16, 10, 30)
        let windowStart = date(16, 0, 0)
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today,
            asOf: asOf,
            calendar: calendar,
            intervals: [PhoneStatusObservationInterval(start: windowStart, end: asOf, status: .similar)]
        )
        let markerID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
        let inRating = PhoneTimelineRatingMarker(
            id: markerID,
            at: date(16, 9, 15),
            psychologicalStress: .moderate,
            physicalFatigue: .mild,
            mentalFatigue: nil,
            factorNames: ["工作", "睡眠不足"]
        )
        let afterRating = PhoneTimelineRatingMarker(id: UUID(), at: date(16, 10, 31), psychologicalStress: .high)
        let clippedDeviation = PhoneTimelineSpan(id: "dev", start: date(15, 23, 50), end: date(16, 1, 30), label: "明显偏离 · 偏高", detail: "确认依据：仅心率")
        let afterDeviation = PhoneTimelineSpan(id: "after-dev", start: date(16, 10, 40), end: date(16, 11, 0), label: "明显偏离 · 偏高", detail: "")
        let activity = PhoneTimelineSpan(id: "act", start: date(16, 7, 0), end: date(16, 8, 0), label: "日常活动", detail: "用户确认")
        let beforePoint = PhoneTimelineMetricPoint(id: "before", metric: .heartRate, at: date(15, 23, 50), value: 50)
        let inPoint = PhoneTimelineMetricPoint(id: "point1", metric: .heartRate, at: date(16, 10, 0), value: 64)
        let afterPoint = PhoneTimelineMetricPoint(id: "after", metric: .heartRate, at: date(16, 10, 31), value: 99)
        let manualTimeline = PhoneSharedTimeline(
            windowStart: windowStart,
            windowEnd: asOf,
            deviationSpans: [clippedDeviation, afterDeviation],
            activitySpans: [activity],
            ratingMarkers: [inRating, afterRating],
            metricPoints: [beforePoint, inPoint, afterPoint],
            freshnessWindowSeconds: 900
        )
        let result = snapshot(stats: stats, timeline: manualTimeline)
        XCTAssertTrue(result.timeline.allSatisfy { $0.at >= windowStart && $0.at <= asOf })
        XCTAssertTrue(zip(result.timeline, result.timeline.dropFirst()).allSatisfy { $0.at <= $1.at })
        XCTAssertEqual(Set(result.timeline.map(\.kind)), [.deviation, .activity, .rating, .metric])
        XCTAssertEqual(result.timeline.filter { $0.kind == .deviation }.count, 1)
        XCTAssertEqual(result.timeline.first { $0.id == "deviation:dev" }?.at, windowStart)
        XCTAssertEqual(result.timeline.first { $0.id == "deviation:dev" }?.endAt, date(16, 1, 30))
        let metric = result.timeline.first { $0.kind == .metric }
        XCTAssertEqual(metric?.value, 64)
        XCTAssertEqual(metric?.metric, .heartRate)
        XCTAssertEqual(metric?.unit, "count/min")
        XCTAssertEqual(metric?.sourceID, "point1")
        XCTAssertEqual(metric?.detail, "64 count/min")
        let rating = result.timeline.first { $0.kind == .rating }
        XCTAssertEqual(rating?.sourceID, markerID.uuidString)
        XCTAssertTrue(rating?.detail.contains("心理压力：中等压力") == true)
        XCTAssertTrue(rating?.detail.contains("因素：工作、睡眠不足") == true)
        XCTAssertFalse(result.timeline.contains { $0.id == "metric:after" || $0.id.contains(afterRating.id.uuidString) || $0.id == "deviation:after-dev" })
    }

    func testSnapshotAndExportManifestRoundTripThroughHealthSyncJSON() throws {
        let asOf = date(16, 10, 30)
        let rating = record(at: date(16, 10, 0), stress: .moderate, physical: .mild, mental: .moderate, factorKinds: [.work], context: .bedtime)
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today,
            asOf: asOf,
            calendar: calendar,
            intervals: [PhoneStatusObservationInterval(start: date(16, 0, 0), end: asOf, status: .similar)],
            ratings: [rating],
            prompts: [PhoneStatusPromptCompletion(id: "prompt-1", dueAt: date(16, 8, 0), completedAt: date(16, 8, 5))]
        )
        let built = snapshot(stats: stats, timeline: timeline(stats: stats, ratings: [rating]), ratings: [rating], prompts: [PhoneStatusPromptCompletion(id: "prompt-1", dueAt: date(16, 8, 0), completedAt: date(16, 8, 5))], feedback: .veryHelpful, isFixture: true)
        let data = try HealthSyncJSON.encode(built)
        let decoded = try HealthSyncJSON.decode(DailyReviewSnapshot.self, from: data)
        XCTAssertEqual(decoded, built)
        let watch = DailyReviewExportWatchSync(isComplete: false, status: "pending", pendingBatchCount: 2, pendingSampleCount: 10, pendingBytes: 2048, gapCount: 1, gapSamples: 3, rejectedBatchCount: 0, statusReasons: ["手表端仍有未同步批次；本次导出不声称完整。"], notice: "未同步：2 批")
        let manifest = DailyReviewExportManifest(
            exportID: "daily-review-export-test",
            generatedAt: asOf,
            appVersion: "0.1.0",
            timeZoneIdentifier: "UTC",
            status: .partial,
            statusReasons: watch.statusReasons,
            reviewCount: 1,
            containsFixtureData: true,
            watchSync: watch,
            files: [DailyReviewExportFileEntry(path: "daily_reviews.json", bytes: data.count, sha256: HealthSyncJSON.sha256Hex(data))]
        )
        let manifestData = try HealthSyncJSON.encode(manifest)
        XCTAssertEqual(try HealthSyncJSON.decode(DailyReviewExportManifest.self, from: manifestData), manifest)
        XCTAssertTrue(manifest.watchSync.notice.contains("未同步"))
    }

    func testLocalDateUsesTheSuppliedCalendar() {
        XCTAssertEqual(DailyReviewBuilder.localDate(for: date(16, 0, 30), calendar: calendar), "2026-12-16")
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(DailyReviewBuilder.localDate(for: date(16, 0, 30), calendar: newYork), "2026-12-15")
    }

    func testTimelineCanBeBuiltOnDemandAndReconstitutesTheEagerSnapshot() {
        let asOf = date(16, 10, 30)
        let ratings = [record(at: date(16, 9, 15), stress: .moderate, factorKinds: [.work])]
        let stats = PhoneStatusStatisticsBuilder.build(
            period: .today, asOf: asOf, calendar: calendar,
            intervals: [PhoneStatusObservationInterval(start: date(16, 0, 0), end: asOf, status: .similar)],
            ratings: ratings
        )
        let shared = timeline(stats: stats, ratings: ratings)
        let eager = snapshot(stats: stats, timeline: shared, ratings: ratings)
        let lazy = DailyReviewBuilder.build(
            statistics: stats, timeline: nil, ratings: ratings, prompts: [],
            feedback: nil, generatedAt: stats.windowEnd, timeZoneIdentifier: "UTC", calendar: calendar
        )
        XCTAssertTrue(lazy.timeline.isEmpty)
        XCTAssertFalse(eager.timeline.isEmpty)
        var loaded = lazy
        loaded.timeline = DailyReviewBuilder.timelineEvents(
            timeline: shared, windowStart: stats.windowStart, windowEnd: stats.windowEnd
        )
        XCTAssertEqual(loaded, eager)
    }
}
