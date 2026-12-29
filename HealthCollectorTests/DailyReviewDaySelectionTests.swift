import XCTest
import HealthSyncCore
@testable import HealthCollector

/// T-011-11（DEF-011-003）：每日回顾的自然日范围、跨日边界、空日与导出一致性。
final class DailyReviewDaySelectionTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private var shanghai: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    private func utcDate(_ day: Int, _ hour: Int = 0, _ minute: Int = 0, month: Int = 12) -> Date {
        utc.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    private func availabilityFixture() -> (data: PhoneStatusScreenData, today: Date, earliest: Date) {
        let data = PhoneStatusDataBuilder.fixture(asOf: utcDate(16, 10, 30))
        return (data, utc.startOfDay(for: data.asOf), utcDate(16, 0, 0, month: 11))
    }

    private func observation(_ id: String, at date: Date) -> BaselineObservation {
        BaselineObservation(id: id, metric: .heartRate, value: 70, unit: "count/min", sampledAt: date)
    }

    func testAvailabilityCoversEarliestRecordThroughTodayAndClampsAtBounds() {
        let (data, today, earliest) = availabilityFixture()
        let availability = DailyReviewDayAvailability(data: data)
        XCTAssertEqual(availability.calendar, utc)
        XCTAssertEqual(availability.todayStart, today)
        XCTAssertEqual(availability.earliestRecordDayStart, earliest, "固定样例最早记录为 30 天前")
        XCTAssertEqual(availability.selectableRange, earliest...today)
        XCTAssertTrue(availability.isSelectable(earliest))
        XCTAssertTrue(availability.isSelectable(today))
        XCTAssertFalse(availability.isSelectable(earliest.addingTimeInterval(-1)))
        XCTAssertFalse(availability.isSelectable(today.addingTimeInterval(86_400)))
        XCTAssertTrue(availability.hasRecords(on: earliest))
        XCTAssertTrue(availability.hasRecords(on: today))
        XCTAssertEqual(availability.recordDays.count, 31, "固定样例包含今天与过去 30 天的记录日")

        XCTAssertEqual(availability.clampedSelection(nil), today, "默认选中今天")
        XCTAssertEqual(availability.clampedSelection(earliest.addingTimeInterval(-1)), earliest)
        XCTAssertEqual(availability.clampedSelection(today.addingTimeInterval(86_400)), today)

        let yesterday = utc.date(byAdding: .day, value: -1, to: today)!
        XCTAssertEqual(availability.previousDay(from: today), yesterday)
        XCTAssertEqual(availability.nextDay(from: yesterday), today)
        XCTAssertNil(availability.previousDay(from: earliest), "最早记录日不可再向前")
        XCTAssertNil(availability.nextDay(from: today), "今天不可再向后")
    }

    func testAvailabilityUsesLocalNaturalDayInsteadOfUTC() throws {
        let instant = utcDate(16, 12, 0)
        let localToday = shanghai.startOfDay(for: instant)
        // 上海本地今天 00:05 的记录：在 UTC 仍是前一天，必须归本地今天。
        let boundary = localToday.addingTimeInterval(300)
        let localData = try PhoneStatusDataBuilder.assemble(
            asOf: instant, calendar: shanghai, observations: [observation("local-boundary", at: boundary)]
        )
        let local = DailyReviewDayAvailability(data: localData)
        XCTAssertEqual(local.todayStart, localToday)
        XCTAssertEqual(local.lowestSelectableDay, localToday)
        XCTAssertTrue(local.hasRecords(on: localToday))
        XCTAssertTrue(local.isSelectable(localToday))
        XCTAssertFalse(local.isSelectable(utcDate(15)), "本地今天之前不可选")
        XCTAssertFalse(local.hasRecords(on: utcDate(15)), "本地 12-16 00:05 的记录不属于 UTC 12-15")

        let utcData = try PhoneStatusDataBuilder.assemble(
            asOf: instant, calendar: utc, observations: [observation("local-boundary", at: boundary)]
        )
        let utcAvailability = DailyReviewDayAvailability(data: utcData)
        XCTAssertEqual(utcAvailability.todayStart, utcDate(16))
        XCTAssertNotEqual(local.todayStart, utcAvailability.todayStart)
        XCTAssertFalse(utcAvailability.hasRecords(on: utcAvailability.todayStart))
        XCTAssertTrue(utcAvailability.hasRecords(on: utcDate(15)))
    }

    func testNoRecordsAllowsOnlyTodayAndEmptyTodayDoesNotDropEarlierSelectableDay() throws {
        let now = utcDate(16, 10, 30)
        let empty = try PhoneStatusDataBuilder.assemble(asOf: now, calendar: utc, observations: [])
        let noRecords = DailyReviewDayAvailability(data: empty)
        XCTAssertNil(noRecords.earliestRecordDayStart)
        XCTAssertTrue(noRecords.recordDays.isEmpty)
        XCTAssertEqual(noRecords.lowestSelectableDay, noRecords.todayStart)
        XCTAssertEqual(noRecords.selectableRange, noRecords.todayStart...noRecords.todayStart)
        XCTAssertTrue(noRecords.isSelectable(noRecords.todayStart))
        XCTAssertFalse(noRecords.isSelectable(noRecords.todayStart.addingTimeInterval(-1)))
        XCTAssertEqual(noRecords.clampedSelection(noRecords.todayStart.addingTimeInterval(-86_400)), noRecords.todayStart)
        XCTAssertNil(noRecords.previousDay(from: noRecords.todayStart))
        XCTAssertNil(noRecords.nextDay(from: noRecords.todayStart))
        XCTAssertFalse(noRecords.hasRecords(on: noRecords.todayStart))

        let yesterday = utcDate(15, 9, 0)
        let priorDay = try PhoneStatusDataBuilder.assemble(
            asOf: now, calendar: utc, observations: [observation("yesterday-only", at: yesterday)]
        )
        let withEarlierRecord = DailyReviewDayAvailability(data: priorDay)
        XCTAssertEqual(withEarlierRecord.earliestRecordDayStart, utcDate(15))
        XCTAssertEqual(withEarlierRecord.recordDays, [utcDate(15)])
        XCTAssertTrue(withEarlierRecord.hasRecords(on: utcDate(15)))
        XCTAssertFalse(withEarlierRecord.hasRecords(on: utcDate(16)), "当天无记录")
        XCTAssertTrue(withEarlierRecord.isSelectable(utcDate(16)), "更早记录日到今天仍可选")
        XCTAssertEqual(withEarlierRecord.clampedSelection(nil), utcDate(16))
        XCTAssertEqual(withEarlierRecord.previousDay(from: utcDate(16)), utcDate(15))
        XCTAssertEqual(withEarlierRecord.nextDay(from: utcDate(15)), utcDate(16))
        XCTAssertNil(withEarlierRecord.previousDay(from: utcDate(15)))
        XCTAssertFalse(withEarlierRecord.isSelectable(utcDate(14)))
    }

    func testHistoricalDayBuilderUsesHalfOpenBoundariesAndRejectsCancellation() throws {
        let fixture = PhoneStatusDataBuilder.fixture(asOf: utcDate(16, 10, 30))
        let dayStart = utcDate(15)
        let dayEnd = utcDate(16)
        let changes = fixture.baselineChanges + [
            PhoneStatusBaselineChange(at: dayStart, metric: .heartRate, summary: "边界起点"),
            PhoneStatusBaselineChange(at: dayEnd, metric: .hrvSDNN, summary: "边界终点归次日")
        ]
        let data = PhoneStatusScreenData(
            asOf: fixture.asOf, calendar: fixture.calendar,
            evaluation: fixture.evaluation, assessment: fixture.assessment,
            observations: fixture.observations, ratings: fixture.ratings,
            episodes: fixture.episodes, activitySpans: fixture.activitySpans,
            intervals: fixture.intervals, prompts: fixture.prompts,
            baselineChanges: changes, pendingPrompt: fixture.pendingPrompt,
            wakeAnchorDate: fixture.wakeAnchorDate, isFixture: fixture.isFixture,
            confirmedExclusions: fixture.confirmedExclusions,
            sleepAnswers: fixture.resolvedSleepAnswers,
            dayReconstruction: fixture.dayReconstruction
        )
        let reviewPrompts = fixture.prompts + [
            PhoneStatusPromptCompletion(id: "boundary-start-prompt", dueAt: dayStart),
            PhoneStatusPromptCompletion(id: "boundary-end-prompt", dueAt: dayEnd)
        ]
        let snapshot = try XCTUnwrap(DailyReviewDayBuilder.build(
            dayStart: dayStart, data: data, reviewPrompts: reviewPrompts, feedback: nil
        ))
        XCTAssertEqual(snapshot.windowStart, dayStart)
        XCTAssertEqual(snapshot.windowEnd, dayEnd)
        XCTAssertEqual(snapshot.localDate, "2026-12-15")
        XCTAssertEqual(snapshot.timeZoneIdentifier, utc.timeZone.identifier)
        XCTAssertEqual(snapshot.baselineChangeCount, 1, "只算 [00:00, 次日 00:00) 的基线变化")
        XCTAssertEqual(snapshot.promptCount, 1, "边界起点计入、次日 00:00 的提醒不计入")
        XCTAssertEqual(snapshot.completedPromptCount, 0)
        XCTAssertTrue(snapshot.timeline.isEmpty, "首屏/换日不读取时间线明细，导出时才按需生成")

        XCTAssertNil(DailyReviewDayBuilder.build(
            dayStart: dayStart, data: data, reviewPrompts: reviewPrompts, feedback: nil,
            shouldCancel: { true }
        ), "已取消的历史日结果必须丢弃")

        let nextDayStart = dayEnd
        let nextDayEnd = utcDate(17)
        let next = try XCTUnwrap(DailyReviewDayBuilder.build(
            dayStart: nextDayStart, data: data, reviewPrompts: reviewPrompts, feedback: nil
        ))
        XCTAssertEqual(next.windowStart, nextDayStart)
        XCTAssertEqual(next.windowEnd, nextDayEnd)
        XCTAssertEqual(next.localDate, "2026-12-16")
        XCTAssertEqual(next.baselineChangeCount, 1, "只算次日的边界终点变化，不重算前一日")
        XCTAssertNotEqual(next.windowStart, snapshot.windowStart)

        let events = try XCTUnwrap(DailyReviewDayBuilder.timelineEvents(dayStart: dayStart, data: data))
        XCTAssertFalse(events.isEmpty)
        XCTAssertTrue(events.allSatisfy { $0.at >= dayStart && $0.at < dayEnd },
                      "历史日时间线明细必须限制在所选自然日的半开区间内")
        XCTAssertEqual(events, DailyReviewDayBuilder.timelineEvents(dayStart: dayStart, data: data))
        XCTAssertNil(DailyReviewDayBuilder.timelineEvents(dayStart: dayStart, data: data, shouldCancel: { true }))
    }

    func testHistoricalDayExportRoundTripsConsistentSnapshotAndChecksum() throws {
        let fixture = PhoneStatusDataBuilder.fixture(asOf: utcDate(16, 10, 30))
        let dayStart = utcDate(15)
        var snapshot = try XCTUnwrap(DailyReviewDayBuilder.build(
            dayStart: dayStart, data: fixture, reviewPrompts: fixture.prompts, feedback: nil
        ))
        XCTAssertTrue(snapshot.timeline.isEmpty)
        let events = try XCTUnwrap(DailyReviewDayBuilder.timelineEvents(dayStart: dayStart, data: fixture))
        snapshot.timeline = events
        XCTAssertEqual(snapshot.windowStart, dayStart)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("daily-review-day-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let outcome = try DailyReviewExportService.export(
            reviews: [snapshot], watchSync: .empty, generatedAt: fixture.asOf,
            appVersion: "0.1.0", timeZoneIdentifier: snapshot.timeZoneIdentifier,
            exportsDirectory: directory
        )
        XCTAssertEqual(outcome.manifest.reviewCount, 1)
        XCTAssertEqual(outcome.payload.reviews, [snapshot])
        let bytes = try Data(contentsOf: outcome.payloadURL)
        XCTAssertEqual(outcome.manifest.files[0].bytes, bytes.count)
        XCTAssertEqual(outcome.manifest.files[0].sha256, HealthSyncJSON.sha256Hex(bytes))
        let verified = try DailyReviewExportService.verifyExport(at: outcome.directoryURL)
        XCTAssertEqual(verified.manifest, outcome.manifest)
        XCTAssertEqual(verified.payload, outcome.payload)
        XCTAssertEqual(verified.payload.reviews.first?.timeline, events)
        XCTAssertEqual(verified.payload.reviews.first?.windowStart, dayStart)
    }

    func testLatestOnlyLoadGateRejectsStaleRapidSwitches() {
        var gate = DailyReviewLoadGate()
        let todayToken = gate.begin()
        XCTAssertTrue(gate.accepts(todayToken))
        let newDateToken = gate.begin()
        XCTAssertTrue(gate.accepts(newDateToken))
        XCTAssertFalse(gate.accepts(todayToken), "快速换日后，上一日期的异步结果不得覆盖新日期")
        let anotherDateToken = gate.begin()
        XCTAssertFalse(gate.accepts(newDateToken))
        XCTAssertTrue(gate.accepts(anotherDateToken))
        XCTAssertEqual(gate.generation, 3)
    }
}
