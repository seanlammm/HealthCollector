import XCTest
@testable import HealthSyncCore

final class ScheduledSelfRatingScheduleTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        value.locale = Locale(identifier: "en_US_POSIX")
        return value
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @discardableResult
    private func step(
        _ state: inout ScheduledSelfRatingState,
        now: Date,
        ratings: [Date] = [],
        selectDuePrompt: Bool = true
    ) -> ScheduledSelfRatingReconciliation {
        ScheduledSelfRatingScheduleEngine.reconcile(
            state: &state, now: now, ratingCompletionTimes: ratings,
            calendar: calendar, selectDuePrompt: selectDuePrompt
        )
    }

    func testDefaultFiveWindowsReconcileTenFutureRemindersAndKeepReasonFields() {
        let now = date(2026, 12, 19, 4, 0)
        var state = ScheduledSelfRatingState()
        let result = step(&state, now: now)

        XCTAssertEqual(state.days.count, 2)
        XCTAssertEqual(state.days[0].dayStart, date(2026, 12, 19, 0, 0))
        XCTAssertEqual(state.days[1].dayStart, date(2026, 12, 20, 0, 0))
        let decisions = state.days[0].decisions
        XCTAssertEqual(decisions.map(\.plan.slotID), ["afterWake", "morning", "afternoon", "evening", "beforeBed"])
        XCTAssertEqual(decisions[0].scheduledAt, date(2026, 12, 19, 7, 30))
        XCTAssertEqual(decisions[4].scheduledAt, date(2026, 12, 19, 22, 30))
        for decision in decisions {
            XCTAssertEqual(decision.reason, .scheduled)
            XCTAssertNil(decision.conflictingRatingAt)
            XCTAssertEqual(decision.originalAt, decision.plan.proposedAt)
            XCTAssertLessThanOrEqual(decision.plan.windowStart, decision.plan.proposedAt)
            if decision.plan.isRandomized {
                XCTAssertLessThan(decision.plan.proposedAt, decision.plan.windowEnd)
            } else {
                XCTAssertEqual(decision.plan.proposedAt, decision.plan.windowStart)
            }
        }
        XCTAssertTrue(decisions[1].plan.isRandomized)
        XCTAssertFalse(decisions[0].plan.isRandomized)
        XCTAssertEqual(state.days[1].decisions.count, 5)
        XCTAssertNil(state.pendingPlanID)
        XCTAssertEqual(state.lastReconciledAt, now)
        XCTAssertEqual(result.remindersToAdd.count, 10)
        XCTAssertEqual(result.desiredNotificationIdentifiers, result.remindersToAdd.map(\.notificationIdentifier))
        XCTAssertFalse(result.desiredNotificationIdentifiers.contains { !$0.hasPrefix(ScheduledSelfRatingNotificationContract.reminderPrefix) })
        XCTAssertEqual(result.remindersToAdd.first?.promptText, ScheduledSelfRatingNotificationContract.promptText)
    }

    func testCustomWakeAndBedtimeShiftFixedWindowsAndPreserveThreeMiddayRanges() {
        let now = date(2026, 12, 19, 4, 0)
        var state = ScheduledSelfRatingState(wakeMinuteOfDay: 5 * 60 + 30, bedtimeMinuteOfDay: 22 * 60)
        step(&state, now: now)
        let decisions = state.days[0].decisions
        XCTAssertEqual(decisions.map(\.plan.slotID), ["afterWake", "morning", "afternoon", "evening", "beforeBed"])
        XCTAssertEqual(decisions[0].scheduledAt, date(2026, 12, 19, 6, 0))
        XCTAssertEqual(decisions[4].scheduledAt, date(2026, 12, 19, 21, 30))
        XCTAssertEqual(calendar.component(.hour, from: decisions[1].plan.windowStart), 10)
        XCTAssertEqual(calendar.component(.hour, from: decisions[2].plan.windowStart), 14)
        XCTAssertEqual(calendar.component(.hour, from: decisions[3].plan.windowStart), 17)
        XCTAssertEqual(calendar.component(.minute, from: decisions[3].plan.windowStart), 30)
        XCTAssertEqual(state.wakeMinuteOfDay, 330)
        XCTAssertEqual(state.bedtimeMinuteOfDay, 1320)
    }

    func testRecentRatingReplansOneReminderAndRepeatedReconcileDoesNotDuplicate() {
        let now = date(2026, 12, 19, 4, 0)
        var state = ScheduledSelfRatingState()
        let initial = step(&state, now: now)
        state.submittedNotificationIdentifiers = initial.desiredNotificationIdentifiers
        let morning = state.days[0].decisions[1]
        let oldIdentifier = ScheduledSelfRatingNotificationContract.reminderIdentifier(
            forPlanID: morning.plan.id, scheduledAt: morning.scheduledAt!
        )
        let afterWakeIdentifier = initial.desiredNotificationIdentifiers[0]

        let ratingAt = morning.plan.proposedAt.addingTimeInterval(-600)
        let allowedAt = ratingAt.addingTimeInterval(1800)
        let expected: Date? = allowedAt <= morning.plan.windowEnd ? allowedAt : nil
        let expectedReason: ScheduledSelfRatingDecisionReason = expected == nil ? .cancelledBeyondWindow : .postponedForRecentRating
        let changed = step(&state, now: ratingAt, ratings: [ratingAt])

        let changedMorning = state.decision(forPlanID: morning.plan.id)
        XCTAssertEqual(changedMorning?.scheduledAt, expected)
        XCTAssertEqual(changedMorning?.reason, expectedReason)
        XCTAssertEqual(changedMorning?.conflictingRatingAt, ratingAt)
        XCTAssertEqual(changedMorning?.originalAt, morning.plan.proposedAt)
        XCTAssertTrue(changed.notificationIdentifiersToRemove.contains(oldIdentifier))
        XCTAssertTrue(changed.notificationIdentifiersToRemove.contains(afterWakeIdentifier))
        XCTAssertFalse(changed.desiredNotificationIdentifiers.contains(oldIdentifier))
        if let expected {
            let newIdentifier = ScheduledSelfRatingNotificationContract.reminderIdentifier(
                forPlanID: morning.plan.id, scheduledAt: expected
            )
            XCTAssertTrue(changed.desiredNotificationIdentifiers.contains(newIdentifier))
            XCTAssertEqual(changed.remindersToAdd.map(\.notificationIdentifier), [newIdentifier])
            XCTAssertEqual(changed.remindersToAdd.first?.scheduledAt, expected)
        } else {
            XCTAssertTrue(changed.remindersToAdd.isEmpty)
        }

        var submitted = Set(state.submittedNotificationIdentifiers)
        submitted.subtract(changed.notificationIdentifiersToRemove)
        changed.remindersToAdd.forEach { submitted.insert($0.notificationIdentifier) }
        state.submittedNotificationIdentifiers = submitted.sorted()
        let repeated = step(&state, now: ratingAt.addingTimeInterval(1), ratings: [ratingAt])
        XCTAssertTrue(repeated.notificationIdentifiersToRemove.isEmpty)
        XCTAssertTrue(repeated.remindersToAdd.isEmpty)
        XCTAssertEqual(Set(repeated.desiredNotificationIdentifiers), submitted)
    }

    func testDueSelectionPrefersLatestDueAndRespectsResolvedOrExistingPending() {
        var state = ScheduledSelfRatingState()
        step(&state, now: date(2026, 12, 19, 4, 0))
        let morning = state.days[0].decisions[1]
        let due = morning.scheduledAt!
        step(&state, now: due, selectDuePrompt: true)
        XCTAssertEqual(state.pendingPlanID, morning.plan.id)

        step(&state, now: due.addingTimeInterval(1), selectDuePrompt: false)
        XCTAssertEqual(state.pendingPlanID, morning.plan.id, "不得抢占已有的待评卡")
        state.pendingPlanID = nil
        state.resolvedPlanIDs.append(morning.plan.id)
        step(&state, now: due.addingTimeInterval(2), selectDuePrompt: true)
        XCTAssertNil(state.pendingPlanID, "已完成/跳过的计划不能再次弹出")
    }

    func testNotificationContractRoundTripAndPlanIDPermission() {
        let planID = "morning@1766100000"
        let at = date(2026, 12, 19, 10, 20)
        let reminder = ScheduledSelfRatingNotificationContract.reminderIdentifier(forPlanID: planID, scheduledAt: at)
        let promptID = ScheduledSelfRatingNotificationContract.promptEventID(forPlanID: planID)
        XCTAssertEqual(ScheduledSelfRatingNotificationContract.planID(fromReminderIdentifier: reminder), planID)
        XCTAssertEqual(ScheduledSelfRatingNotificationContract.scheduledAt(fromReminderIdentifier: reminder), at)
        XCTAssertEqual(ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: promptID), planID)
        XCTAssertNil(ScheduledSelfRatingNotificationContract.planID(fromReminderIdentifier: "011j-live-other"))
        XCTAssertNil(ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: "deviation-episode-1"))
    }

    func testScheduledStateRoundTripsAndLegacyIntegrationJSONDecodesNil() throws {
        var schedule = ScheduledSelfRatingState()
        step(&schedule, now: date(2026, 12, 19, 4, 0))
        let integration = StatusIntegrationState(scheduledSelfRating: schedule)
        let decoded = try HealthSyncJSON.decode(StatusIntegrationState.self, from: HealthSyncJSON.encode(integration))
        XCTAssertEqual(decoded.scheduledSelfRating, schedule)
        XCTAssertEqual(decoded.scheduledSelfRating?.days.count, 2)

        let legacyData = try JSONEncoder().encode(StatusIntegrationState())
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("scheduledSelfRating"))
        let legacyDecoded = try HealthSyncJSON.decode(StatusIntegrationState.self, from: legacyData)
        XCTAssertNil(legacyDecoded.scheduledSelfRating)
    }
}
