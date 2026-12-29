import XCTest
@testable import HealthSyncCore
import Foundation

private final class NotificationCardEngineTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private var base: Date { date(2026, 12, 16, 14, 0) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func at(_ offsetSeconds: TimeInterval) -> Date {
        return base.addingTimeInterval(offsetSeconds)
    }

    private func newEngine() -> NotificationCardEngine {
        return NotificationCardEngine(policy: .candidateV1)
    }

    private func initialEngine(
        id: String = "event-1",
        validUntil: Date? = nil
    ) -> NotificationCardEngine {
        var engine = newEngine()
        XCTAssertTrue(engine.registerDeviationEvent(
            id: id,
            startedAt: base,
            at: base,
            dataValidUntil: validUntil
        ))
        _ = engine.advance(to: base)
        return engine
    }

    func testPromptCopyAndIndependentSampleRuleAreNeutralAndSeparate() {
        XCTAssertEqual(NotificationTrigger.deviationInitial.promptText, "现在感觉怎么样？")
        XCTAssertEqual(NotificationTrigger.deviationRetry.promptText, "现在感觉怎么样？")
        XCTAssertEqual(NotificationTrigger.scheduledSelfRating.promptText, "现在感觉怎么样？")
        XCTAssertEqual(NotificationTrigger.changeFollowUp.promptText, "好了一些／差不多／更严重了／重新评分")
        XCTAssertTrue(NotificationTrigger.scheduledSelfRating.countsAsIndependentScheduledSample)
        XCTAssertFalse(NotificationTrigger.deviationInitial.countsAsIndependentScheduledSample)
        XCTAssertFalse(NotificationTrigger.deviationRetry.countsAsIndependentScheduledSample)
        XCTAssertFalse(NotificationTrigger.changeFollowUp.countsAsIndependentScheduledSample)
        XCTAssertEqual(NotificationFollowUpResponse.allCases.map { $0.displayName }, ["好了一些", "差不多", "更严重了", "重新评分"])
    }

    func testFifteenMinuteBoundaryAndDataValidityChooseCurrentOrRetrospective() {
        var current = newEngine()
        current.registerDeviationEvent(id: "event", startedAt: base, at: base, dataValidUntil: at(900))
        let first = current.advance(to: base)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.first?.questionTiming, .current)
        XCTAssertEqual(first.first?.promptText, "现在感觉怎么样？")

        var exact = newEngine()
        exact.registerDeviationEvent(id: "event", startedAt: base, at: base, dataValidUntil: at(900))
        let exactResult = exact.advance(to: at(900))
        XCTAssertEqual(exactResult.count, 1)
        XCTAssertEqual(exactResult.first?.questionTiming, .current)

        var late = newEngine()
        late.registerDeviationEvent(id: "event", startedAt: base, at: base, dataValidUntil: at(900))
        let lateResult = late.advance(to: at(901))
        XCTAssertEqual(lateResult.count, 1)
        XCTAssertEqual(lateResult.first?.questionTiming, .retrospective)

        var noData = newEngine()
        noData.registerDeviationEvent(id: "event", startedAt: base, at: base, dataValidUntil: nil)
        let noDataResult = noData.advance(to: at(300))
        XCTAssertEqual(noDataResult.count, 1)
        XCTAssertEqual(noDataResult.first?.questionTiming, .retrospective)
    }

    func testSixtyMinuteBoundaryThenHistoricalAndAfter24HoursArchiveCanBackfill() {
        var engine = newEngine()
        engine.registerDeviationEvent(id: "event-1", startedAt: base, at: base, dataValidUntil: at(300))

        XCTAssertEqual(engine.advance(to: base).count, 1)
        XCTAssertTrue(engine.advance(to: at(1799)).isEmpty)
        XCTAssertEqual(engine.advance(to: at(1800)).count, 1)
        XCTAssertTrue(engine.advance(to: at(3599)).isEmpty)
        let boundary = engine.advance(to: at(3600))
        XCTAssertEqual(boundary.count, 1)
        XCTAssertEqual(boundary.first?.trigger, .deviationRetry)
        XCTAssertEqual(boundary.first?.questionTiming, .retrospective)
        XCTAssertEqual(engine.notifications.map { $0.trigger }, [.deviationInitial, .deviationRetry, .deviationRetry])
        XCTAssertNil(engine.cards[0].nextNotificationAt)

        XCTAssertTrue(engine.advance(to: at(3601)).isEmpty)
        XCTAssertEqual(engine.cards[0].status, .historicalPending)
        XCTAssertTrue(engine.advance(to: at(86400)).isEmpty)
        XCTAssertEqual(engine.cards[0].status, .historicalPending)
        XCTAssertTrue(engine.advance(to: at(86401)).isEmpty)
        XCTAssertEqual(engine.cards[0].status, .archived)
        XCTAssertEqual(engine.cards[0].archiveReason, .expiredAfter24Hours)
        XCTAssertEqual(engine.cards.count, 1)

        let ratingID = UUID()
        XCTAssertTrue(engine.recordRating(eventID: "event-1", ratingID: ratingID, at: at(86402), isBackfill: true))
        XCTAssertEqual(engine.cards[0].status, .rated)
        XCTAssertEqual(engine.cards[0].ratings.first?.ratingID, ratingID)
        XCTAssertEqual(engine.cards[0].ratings.first?.isBackfill, true)
    }

    func testSnoozeUsesActionTimeAndDoesNotExtendDeadlineOrCountAsCompletion() {
        var engine = initialEngine(validUntil: at(900))
        XCTAssertTrue(engine.recordOpened(eventID: "event-1", at: at(300)))
        XCTAssertEqual(engine.cards[0].nextNotificationAt, at(1800))
        XCTAssertEqual(engine.cards[0].status, .awaitingRating)

        XCTAssertEqual(engine.recordSnooze(eventID: "event-1", at: at(300)), at(2100))
        XCTAssertTrue(engine.advance(to: at(1800)).isEmpty)
        let afterSnooze = engine.advance(to: at(2100))
        XCTAssertEqual(afterSnooze.count, 1)
        XCTAssertEqual(afterSnooze.first?.scheduledAt, at(2100))
        XCTAssertEqual(afterSnooze.first?.trigger, .deviationRetry)
        XCTAssertEqual(engine.cards[0].nextNotificationAt, at(3600))

        XCTAssertTrue(engine.advance(to: at(2400)).isEmpty)
        XCTAssertNil(engine.recordSnooze(eventID: "event-1", at: at(2400)))
        XCTAssertEqual(engine.cards[0].status, .historicalPending)
        XCTAssertTrue(engine.advance(to: at(3600)).isEmpty)
    }

    func testRatingStopsFillRetriesAndLaterClosureActionsAreRejected() {
        var engine = initialEngine()
        XCTAssertTrue(engine.recordRating(eventID: "event-1", ratingID: UUID(), at: at(300)))
        XCTAssertEqual(engine.cards[0].status, .rated)
        XCTAssertNil(engine.recordSnooze(eventID: "event-1", at: at(300)))
        XCTAssertFalse(engine.recordSkip(eventID: "event-1", at: at(300)))
        XCTAssertFalse(engine.recordUnsure(eventID: "event-1", at: at(300)))
        XCTAssertTrue(engine.advance(to: at(1800)).isEmpty)
        XCTAssertTrue(engine.advance(to: at(3600)).isEmpty)
        XCTAssertEqual(engine.notifications.count, 1)
    }

    func testSkipUnsureAndArchiveStopRetriesAndArchiveAllClearsQueue() {
        var skipped = initialEngine()
        XCTAssertTrue(skipped.recordSkip(eventID: "event-1", at: at(300)))
        XCTAssertEqual(skipped.cards[0].status, .skipped)
        XCTAssertTrue(skipped.advance(to: at(1800)).isEmpty)
        XCTAssertFalse(skipped.recordRating(eventID: "event-1", ratingID: UUID(), at: at(300)))

        var unsure = initialEngine()
        XCTAssertTrue(unsure.recordUnsure(eventID: "event-1", at: at(300)))
        XCTAssertEqual(unsure.cards[0].status, .unsure)
        XCTAssertTrue(unsure.advance(to: at(1800)).isEmpty)

        var archived = initialEngine()
        XCTAssertTrue(archived.archive(eventID: "event-1", at: at(300)))
        XCTAssertEqual(archived.cards[0].status, .archived)
        XCTAssertEqual(archived.cards[0].archiveReason, .manual)
        XCTAssertTrue(archived.advance(to: at(1800)).isEmpty)

        var all = newEngine()
        all.registerDeviationEvent(id: "a", startedAt: base, at: base)
        all.registerDeviationEvent(id: "b", startedAt: base, at: base)
        XCTAssertEqual(all.archiveAll(at: at(300)), 2)
        XCTAssertTrue(all.openCardsNewestFirst().isEmpty)
        XCTAssertEqual(all.cards.map { $0.status }, [.archived, .archived])
    }

    func testFreshEvidenceAfterRatingSchedulesOneFollowUpThenOnlyObviousChanges() {
        var engine = initialEngine(validUntil: at(900))
        XCTAssertFalse(engine.recordFollowUpResponse(eventID: "event-1", response: .better, at: at(300)))
        XCTAssertTrue(engine.recordRating(eventID: "event-1", ratingID: UUID(), at: at(300)))
        XCTAssertEqual(engine.recordFreshEvidence(eventID: "event-1", status: .obviousDeviation, at: at(1200)), at(2100))
        XCTAssertTrue(engine.advance(to: at(1800)).isEmpty)
        let firstFollowUp = engine.advance(to: at(2100))
        XCTAssertEqual(firstFollowUp.count, 1)
        XCTAssertEqual(firstFollowUp.first?.trigger, .changeFollowUp)
        XCTAssertEqual(firstFollowUp.first?.questionTiming, .changeFollowUp)
        XCTAssertEqual(firstFollowUp.first?.promptText, "好了一些／差不多／更严重了／重新评分")
        XCTAssertFalse(firstFollowUp.first?.countsAsIndependentScheduledSample ?? true)
        XCTAssertEqual(engine.cards[0].followUpDeliveredCount, 1)

        XCTAssertTrue(engine.advance(to: at(2200)).isEmpty)
        XCTAssertTrue(engine.recordFollowUpResponse(eventID: "event-1", response: .better, at: at(2210)))
        XCTAssertNil(engine.recordFreshEvidence(eventID: "event-1", status: .mildDeviation, at: at(2200)))
        XCTAssertEqual(engine.recordFreshEvidence(eventID: "event-1", status: .obviousDeviation, at: at(2200)), at(3100))
        let secondFollowUp = engine.advance(to: at(3100))
        XCTAssertEqual(secondFollowUp.count, 1)
        XCTAssertEqual(secondFollowUp.first?.trigger, .changeFollowUp)
        XCTAssertEqual(engine.cards[0].followUpDeliveredCount, 2)
        XCTAssertEqual(engine.cards[0].followUpResponses.map { $0.response }, [.better])
    }

    func testSuppressingRatedFollowUpConsumesItWithoutChangingRatedStatus() {
        var engine = initialEngine(validUntil: at(900))
        XCTAssertTrue(engine.recordRating(eventID: "event-1", ratingID: UUID(), at: at(300)))
        XCTAssertEqual(engine.recordFreshEvidence(eventID: "event-1", status: .obviousDeviation, at: at(1200)), at(2100))
        XCTAssertTrue(engine.suppressNextNotification(eventID: "event-1", reason: .authorizationDenied, at: at(2100)))
        XCTAssertEqual(engine.cards[0].status, .rated)
        XCTAssertNil(engine.cards[0].nextNotificationAt)
        XCTAssertNil(engine.cards[0].nextTrigger)
        XCTAssertEqual(engine.cards[0].followUpDeliveredCount, 0)
        XCTAssertEqual(engine.notifications.count, 1, "只保留评分前的初始提醒，被抑制的追问不得记作已发送")
        XCTAssertEqual(engine.suppressions.last?.scheduledAt, at(2100))
        XCTAssertNil(engine.suppressions.last?.nextAttemptAt)
        XCTAssertTrue(engine.advance(to: at(2200)).isEmpty)
        XCTAssertFalse(engine.suppressNextNotification(eventID: "event-1", reason: .authorizationDenied, at: at(2200)))
    }

    func testDifferentDeviationEventsAreDeferredToFifteenMinuteSpacing() {
        var engine = newEngine()
        engine.registerDeviationEvent(id: "a", startedAt: base, at: base, dataValidUntil: at(3600))
        XCTAssertEqual(engine.advance(to: base).count, 1)
        engine.registerDeviationEvent(id: "b", startedAt: at(300), at: at(300), dataValidUntil: at(3600))
        XCTAssertTrue(engine.advance(to: at(300)).isEmpty)
        XCTAssertEqual(engine.deferrals.count, 1)
        XCTAssertEqual(engine.deferrals.first?.eventID, "b")
        XCTAssertEqual(engine.deferrals.first?.from, at(300))
        XCTAssertEqual(engine.deferrals.first?.to, at(900))
        XCTAssertEqual(engine.cards.first(where: { $0.id == "b" })?.nextNotificationAt, at(900))

        XCTAssertTrue(engine.advance(to: at(899)).isEmpty)
        let delivered = engine.advance(to: at(900))
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.eventID, "b")
        XCTAssertEqual(delivered.first?.scheduledAt, at(900))
        XCTAssertEqual(delivered.first?.questionTiming, .current)
    }

    func testNoDailyCapAllowsTwentyFourEventsAndCrossMidnightRetriesUseEventAnchor() {
        let dayStart = calendar.startOfDay(for: base)
        var unlimited = newEngine()
        for index in 0..<24 {
            let now = dayStart.addingTimeInterval(Double(index) * 900)
            XCTAssertTrue(unlimited.registerDeviationEvent(
                id: "bulk-\(index)",
                startedAt: now,
                at: now,
                dataValidUntil: now.addingTimeInterval(300)
            ))
            XCTAssertEqual(unlimited.advance(to: now).count, 1)
            XCTAssertTrue(unlimited.recordRating(eventID: "bulk-\(index)", ratingID: UUID(), at: now.addingTimeInterval(1)))
        }
        XCTAssertEqual(unlimited.notifications.count, 24)
        XCTAssertEqual(unlimited.cards.count, 24)

        let midnightBase = date(2026, 12, 16, 23, 50)
        var overnight = newEngine()
        overnight.registerDeviationEvent(id: "overnight", startedAt: midnightBase, at: midnightBase)
        XCTAssertEqual(overnight.advance(to: midnightBase).count, 1)
        XCTAssertEqual(overnight.advance(to: midnightBase.addingTimeInterval(1800)).count, 1)
        XCTAssertEqual(overnight.advance(to: midnightBase.addingTimeInterval(3600)).count, 1)
        XCTAssertEqual(overnight.notifications.count, 3)
        XCTAssertEqual(overnight.cards.count, 1)
        XCTAssertEqual(overnight.cards[0].startedAt, midnightBase)
        XCTAssertNil(overnight.cards[0].nextNotificationAt)
        XCTAssertTrue(overnight.advance(to: midnightBase.addingTimeInterval(3601)).isEmpty)
        XCTAssertEqual(overnight.cards[0].status, .historicalPending)
    }

    func testDefaultScheduledReminderPlansAreFiveDeterministicWindows() {
        let day = calendar.startOfDay(for: base)
        let wake = date(2026, 12, 16, 7, 0)
        let bedtime = date(2026, 12, 16, 23, 0)
        let plans = ScheduledSelfRatingPlanner.defaultPlans(
            for: day,
            calendar: calendar,
            wakeAt: wake,
            expectedBedtimeAt: bedtime,
            seed: 42
        )
        XCTAssertEqual(plans.count, 5)
        XCTAssertEqual(plans.map { $0.slotID }, ["afterWake", "morning", "afternoon", "evening", "beforeBed"])
        XCTAssertEqual(plans[0].proposedAt, wake.addingTimeInterval(1800))
        XCTAssertEqual(plans[4].proposedAt, bedtime.addingTimeInterval(-1800))
        XCTAssertEqual(plans[1].windowStart, date(2026, 12, 16, 10, 0))
        XCTAssertEqual(plans[1].windowEnd, date(2026, 12, 16, 11, 0))
        XCTAssertEqual(plans[2].windowStart, date(2026, 12, 16, 14, 0))
        XCTAssertEqual(plans[2].windowEnd, date(2026, 12, 16, 15, 0))
        XCTAssertEqual(plans[3].windowStart, date(2026, 12, 16, 17, 30))
        XCTAssertEqual(plans[3].windowEnd, date(2026, 12, 16, 18, 30))
        for plan in plans where plan.isRandomized {
            XCTAssertGreaterThanOrEqual(plan.proposedAt, plan.windowStart)
            XCTAssertLessThan(plan.proposedAt, plan.windowEnd)
        }
        XCTAssertEqual(plans.map { $0.isRandomized }, [false, true, true, true, false])
        let sameSeed = ScheduledSelfRatingPlanner.defaultPlans(
            for: day,
            calendar: calendar,
            wakeAt: wake,
            expectedBedtimeAt: bedtime,
            seed: 42
        )
        XCTAssertEqual(plans, sameSeed)
        let otherSeed = ScheduledSelfRatingPlanner.defaultPlans(
            for: day,
            calendar: calendar,
            wakeAt: wake,
            expectedBedtimeAt: bedtime,
            seed: 43
        )
        XCTAssertNotEqual(plans, otherSeed)

        let custom = ScheduledSelfRatingSlot(
            id: "custom",
            windowStart: date(2026, 12, 16, 12, 0),
            windowEnd: date(2026, 12, 16, 12, 30),
            isRandomized: true
        )
        let customPlans = ScheduledSelfRatingPlanner.plans(from: [custom], seed: 7)
        XCTAssertEqual(customPlans.count, 1)
        XCTAssertEqual(customPlans[0].slotID, "custom")
        XCTAssertGreaterThanOrEqual(customPlans[0].proposedAt, custom.windowStart)
        XCTAssertLessThan(customPlans[0].proposedAt, custom.windowEnd)
    }

    func testScheduledReminderConflictPostponesThirtyMinutesOrCancelsBeyondWindow() {
        let plan = ScheduledSelfRatingPlan(
            id: "p",
            slotID: "morning",
            windowStart: date(2026, 12, 16, 10, 0),
            windowEnd: date(2026, 12, 16, 11, 0),
            proposedAt: date(2026, 12, 16, 10, 20),
            isRandomized: true
        )
        let resolver = ScheduledSelfRatingResolver()
        let none = resolver.decide(plan: plan, ratingCompletionTimes: [])
        XCTAssertEqual(none.reason, .scheduled)
        XCTAssertEqual(none.scheduledAt, plan.proposedAt)
        XCTAssertNil(none.conflictingRatingAt)

        let exactGap = resolver.decide(plan: plan, ratingCompletionTimes: [date(2026, 12, 16, 9, 50)])
        XCTAssertEqual(exactGap.reason, .scheduled)
        XCTAssertEqual(exactGap.scheduledAt, plan.proposedAt)

        let conflict = resolver.decide(plan: plan, ratingCompletionTimes: [date(2026, 12, 16, 10, 5)])
        XCTAssertEqual(conflict.reason, .postponedForRecentRating)
        XCTAssertEqual(conflict.scheduledAt, date(2026, 12, 16, 10, 35))
        XCTAssertEqual(conflict.originalAt, plan.proposedAt)
        XCTAssertEqual(conflict.conflictingRatingAt, date(2026, 12, 16, 10, 5))

        let endBoundary = resolver.decide(plan: plan, ratingCompletionTimes: [date(2026, 12, 16, 10, 30)])
        XCTAssertEqual(endBoundary.reason, .postponedForRecentRating)
        XCTAssertEqual(endBoundary.scheduledAt, date(2026, 12, 16, 11, 0))

        let beyond = resolver.decide(plan: plan, ratingCompletionTimes: [date(2026, 12, 16, 10, 31)])
        XCTAssertEqual(beyond.reason, .cancelledBeyondWindow)
        XCTAssertNil(beyond.scheduledAt)
        XCTAssertEqual(beyond.originalAt, plan.proposedAt)

        let afterWindow = resolver.decide(plan: plan, ratingCompletionTimes: [date(2026, 12, 16, 11, 5)])
        XCTAssertEqual(afterWindow.reason, .scheduled)
    }

    func testSuppressionsAreRecordedWithoutExtendingTheEventDeadline() {
        var sleepy = initialEngine()
        XCTAssertTrue(sleepy.suppressNextNotification(eventID: "event-1", reason: .sleep, at: at(1800)))
        XCTAssertEqual(sleepy.suppressions.count, 1)
        XCTAssertEqual(sleepy.suppressions[0].reason, .sleep)
        XCTAssertEqual(sleepy.suppressions[0].scheduledAt, at(1800))
        XCTAssertEqual(sleepy.suppressions[0].nextAttemptAt, at(3600))
        XCTAssertTrue(sleepy.advance(to: at(1800)).isEmpty)
        XCTAssertEqual(sleepy.advance(to: at(3600)).count, 1)
        XCTAssertEqual(sleepy.notifications.count, 2)

        var expired = initialEngine()
        XCTAssertTrue(expired.suppressNextNotification(eventID: "event-1", reason: .focus, at: at(1800)))
        XCTAssertTrue(expired.suppressNextNotification(eventID: "event-1", reason: .driving, at: at(3600)))
        XCTAssertEqual(expired.suppressions.map { $0.reason }, [.focus, .driving])
        XCTAssertNil(expired.suppressions.last?.nextAttemptAt)
        XCTAssertEqual(expired.cards[0].status, .historicalPending)
        XCTAssertTrue(expired.advance(to: at(3600)).isEmpty)
        XCTAssertEqual(expired.notifications.count, 1)
    }

    func testCardQueueIsNewestFirstAndOneEventKeepsMultipleLinks() {
        var queue = newEngine()
        queue.registerDeviationEvent(id: "older", startedAt: base, at: base)
        XCTAssertEqual(queue.advance(to: base).count, 1)
        queue.registerDeviationEvent(id: "newer", startedAt: at(300), at: at(300))
        XCTAssertEqual(queue.openCardsNewestFirst().map { $0.id }, ["newer", "older"])
        XCTAssertEqual(queue.nextCardToPresent()?.id, "newer")
        XCTAssertTrue(queue.recordSkip(eventID: "newer", at: at(300)))
        XCTAssertEqual(queue.nextCardToPresent()?.id, "older")
        XCTAssertEqual(queue.archiveAll(at: at(310)), 1)
        XCTAssertTrue(queue.openCardsNewestFirst().isEmpty)

        var multi = initialEngine()
        XCTAssertEqual(multi.advance(to: at(1800)).count, 1)
        let firstID = UUID()
        let secondID = UUID()
        XCTAssertTrue(multi.recordRating(eventID: "event-1", ratingID: firstID, at: at(1860)))
        XCTAssertTrue(multi.recordRating(eventID: "event-1", ratingID: secondID, at: at(1900)))
        XCTAssertEqual(multi.cards.count, 1)
        XCTAssertEqual(multi.cards[0].notificationIDs.count, 2)
        XCTAssertEqual(multi.cards[0].ratings.map { $0.ratingID }, [firstID, secondID])
        XCTAssertEqual(multi.cards[0].ratings.map { $0.recordedAt }, [at(1860), at(1900)])
    }

    func testEngineAndLedgerSurviveCodableRestartWithoutResendingHandledReminder() throws {
        var engine = initialEngine()
        XCTAssertTrue(engine.recordRating(eventID: "event-1", ratingID: UUID(), at: at(300)))
        XCTAssertEqual(engine.recordFreshEvidence(eventID: "event-1", status: .obviousDeviation, at: at(1200)), at(2100))
        let data = try HealthSyncJSON.encode(engine)
        var restored = try HealthSyncJSON.decode(NotificationCardEngine.self, from: data)
        XCTAssertEqual(restored, engine)
        let firstAdvance = restored.advance(to: at(2100))
        XCTAssertEqual(firstAdvance.count, 1)
        let afterRestart = try HealthSyncJSON.encode(restored)
        var restoredAgain = try HealthSyncJSON.decode(NotificationCardEngine.self, from: afterRestart)
        XCTAssertTrue(restoredAgain.advance(to: at(2100)).isEmpty)

        var ledger = DeviceNotificationLedger()
        let intent = NotificationIntent(
            id: "intent-1",
            eventID: "event-1",
            trigger: .deviationInitial,
            questionTiming: .current,
            scheduledAt: base,
            deliveredAt: base,
            promptText: "现在感觉怎么样？",
            policyVersion: NotificationCardPolicy.candidateV1.policyVersion
        )
        XCTAssertEqual(ledger.recordDelivery(intent, on: .phone, at: base), .accepted)
        ledger.recordCompletion(eventID: "event-1", ratingID: UUID(), ratingLevel: .moderate, device: .phone, at: at(300))
        let ledgerData = try HealthSyncJSON.encode(ledger)
        var restoredLedger = try HealthSyncJSON.decode(DeviceNotificationLedger.self, from: ledgerData)
        XCTAssertEqual(restoredLedger, ledger)
        XCTAssertEqual(
            restoredLedger.recordDelivery(intent, on: .watch, at: at(600)),
            .cancelledBecauseEventCompleted
        )
    }

    func testDualDeviceLedgerDeduplicatesAndRecordsOfflineConflict() throws {
        var engine = newEngine()
        engine.registerDeviationEvent(id: "event-1", startedAt: base, at: base)
        let first = engine.advance(to: base).first!
        var ledger = DeviceNotificationLedger()

        XCTAssertEqual(ledger.recordDelivery(first, on: .phone, at: base), .accepted)
        XCTAssertEqual(ledger.recordDelivery(first, on: .phone, at: base), .duplicateOnSameDevice)
        // 离线时两个端都可能已收到同一条；随后同步应以“已完成”撤销另一端的后续提醒。
        XCTAssertEqual(ledger.recordDelivery(first, on: .watch, at: base), .accepted)

        let phoneRatingID = UUID()
        XCTAssertNil(ledger.recordCompletion(
            eventID: "event-1",
            ratingID: phoneRatingID,
            ratingLevel: .moderate,
            device: .phone,
            at: at(300)
        ))
        XCTAssertTrue(ledger.isCompleted("event-1"))
        XCTAssertEqual(ledger.recordDelivery(first, on: .watch, at: at(300)), .cancelledBecauseEventCompleted)

        let watchRatingID = UUID()
        let conflict = ledger.recordCompletion(
            eventID: "event-1",
            ratingID: watchRatingID,
            ratingLevel: .extreme,
            device: .watch,
            at: at(600)
        )
        XCTAssertNotNil(conflict)
        XCTAssertEqual(conflict?.earlier.device, .phone)
        XCTAssertEqual(conflict?.earlier.ratingLevel, .moderate)
        XCTAssertEqual(conflict?.later.device, .watch)
        XCTAssertEqual(conflict?.later.ratingLevel, .extreme)
        XCTAssertEqual(ledger.conflicts.count, 1)
        XCTAssertEqual(ledger.completionReceipts.count, 2)
        XCTAssertNil(ledger.recordCompletion(
            eventID: "event-1",
            ratingID: watchRatingID,
            ratingLevel: .extreme,
            device: .watch,
            at: at(600)
        ))
        XCTAssertEqual(ledger.completionReceipts.count, 2)
    }

    func testSleepingAtReminderStopsOnlyItsCardWithoutRatingCompletionOrTouchingOtherCards() throws {
        var engine = initialEngine(validUntil: at(3600))
        XCTAssertTrue(engine.registerDeviationEvent(id: "event-2", startedAt: at(600), at: at(600), dataValidUntil: at(3600)))
        XCTAssertTrue(engine.advance(to: at(600)).isEmpty)
        let otherBefore = try XCTUnwrap(engine.cards.first(where: { $0.id == "event-2" }))
        let notificationCount = engine.notifications.count
        let answerID = UUID()
        XCTAssertTrue(engine.recordSleepingAtReminder(eventID: "event-1", answerID: answerID, at: at(600)))
        let first = try XCTUnwrap(engine.cards.first(where: { $0.id == "event-1" }))
        XCTAssertEqual(first.status, .sleepingAtReminder)
        XCTAssertEqual(first.sleepAtReminderAnswerID, answerID)
        XCTAssertNil(first.nextNotificationAt)
        XCTAssertNil(first.nextTrigger)
        XCTAssertTrue(first.ratings.isEmpty)
        XCTAssertNil(engine.lastRatingCompletionAt)
        XCTAssertEqual(engine.notifications.count, notificationCount)
        XCTAssertEqual(try XCTUnwrap(engine.cards.first(where: { $0.id == "event-2" })), otherBefore)
        XCTAssertFalse(engine.recordRating(eventID: "event-1", ratingID: UUID(), at: at(700)))
        XCTAssertFalse(engine.recordSleepingAtReminder(eventID: "event-1", answerID: UUID(), at: at(701)))
        let laterDeliveries = engine.advance(to: at(1800))
        XCTAssertFalse(laterDeliveries.isEmpty, "其它待评卡不被睡眠回答取消")
        XCTAssertTrue(laterDeliveries.allSatisfy { $0.eventID == "event-2" })
        XCTAssertEqual(engine.notifications.filter { $0.eventID == "event-1" }.count, 1)
        let restored = try JSONDecoder().decode(NotificationCardEngine.self, from: JSONEncoder().encode(engine))
        XCTAssertEqual(restored.cards.first(where: { $0.id == "event-1" })?.status, .sleepingAtReminder)
        XCTAssertEqual(restored.cards.first(where: { $0.id == "event-1" })?.sleepAtReminderAnswerID, answerID)
    }

    func testConfirmMotionStopsOnlyItsCardKeepsHistoryAndIsIdempotent() throws {
        var engine = initialEngine(validUntil: at(3600))
        XCTAssertTrue(engine.registerDeviationEvent(id: "event-2", startedAt: at(600), at: at(600), dataValidUntil: at(3600)))
        XCTAssertTrue(engine.advance(to: at(600)).isEmpty)
        let otherBefore = try XCTUnwrap(engine.cards.first(where: { $0.id == "event-2" }))
        let notificationsBefore = engine.notifications.count
        let peakBefore = try XCTUnwrap(engine.cards.first(where: { $0.id == "event-1" })).startedAt

        XCTAssertTrue(engine.confirmMotion(eventID: "event-1", at: at(720)))
        let card = try XCTUnwrap(engine.cards.first(where: { $0.id == "event-1" }))
        XCTAssertEqual(card.status, .motionConfirmed)
        XCTAssertEqual(card.motionConfirmedAt, at(720))
        XCTAssertEqual(card.startedAt, peakBefore)
        XCTAssertNil(card.nextNotificationAt)
        XCTAssertNil(card.nextTrigger)
        XCTAssertTrue(card.ratings.isEmpty)
        XCTAssertNil(engine.lastRatingCompletionAt)
        XCTAssertEqual(engine.notifications.count, notificationsBefore)
        XCTAssertFalse(engine.recordRating(eventID: "event-1", ratingID: UUID(), at: at(800)))
        XCTAssertFalse(engine.confirmMotion(eventID: "event-1", at: at(721)))
        XCTAssertEqual(try XCTUnwrap(engine.cards.first(where: { $0.id == "event-1" })).motionConfirmedAt, at(720))
        XCTAssertEqual(try XCTUnwrap(engine.cards.first(where: { $0.id == "event-2" })), otherBefore)
        let later = engine.advance(to: at(1800))
        XCTAssertFalse(later.isEmpty)
        XCTAssertTrue(later.allSatisfy { $0.eventID == "event-2" })
        let restored = try JSONDecoder().decode(NotificationCardEngine.self, from: JSONEncoder().encode(engine))
        XCTAssertEqual(restored.cards.first(where: { $0.id == "event-1" })?.status, .motionConfirmed)
        XCTAssertEqual(restored.cards.first(where: { $0.id == "event-1" })?.motionConfirmedAt, at(720))
    }

    func testManualEndStopsCardRemindersWithoutFillingRating() throws {
        var engine = initialEngine(validUntil: at(3600))
        XCTAssertTrue(engine.recordManualEnd(eventID: "event-1", at: at(300)))
        let card = try XCTUnwrap(engine.cards.first(where: { $0.id == "event-1" }))
        XCTAssertEqual(card.status, .manuallyEnded)
        XCTAssertNil(card.nextNotificationAt)
        XCTAssertNil(card.nextTrigger)
        XCTAssertTrue(card.ratings.isEmpty)
        XCTAssertNil(engine.lastRatingCompletionAt)
        XCTAssertFalse(engine.recordManualEnd(eventID: "event-1", at: at(301)))
        XCTAssertFalse(engine.confirmMotion(eventID: "event-1", at: at(302)))
        XCTAssertTrue(engine.advance(to: at(2000)).isEmpty)
        XCTAssertFalse(engine.confirmMotion(eventID: "missing", at: at(303)))
    }
}
