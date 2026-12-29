import XCTest
import UserNotifications
@testable import HealthCollector
import HealthSyncCore

final class ScheduledSelfRatingSummaryPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func state(at dates: [Date]) -> ScheduledSelfRatingState {
        ScheduledSelfRatingState(submittedNotificationIdentifiers: dates.map {
            ScheduledSelfRatingNotificationContract.reminderIdentifier(forPlanID: "slot@0", scheduledAt: $0)
        })
    }

    func testDisabledScheduleNeverExposesNextEvenWhenSubmittedIdentifiersRemain() {
        let next = ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
            schedule: state(at: [now.addingTimeInterval(3600)]),
            isEnabled: false,
            authorizationStatus: .authorized,
            now: now
        )
        XCTAssertNil(next)
    }

    func testNextRequiresDeliverableNotificationAuthorization() {
        for status: UNAuthorizationStatus in [.notDetermined, .denied] {
            XCTAssertNil(ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
                schedule: state(at: [now.addingTimeInterval(3600)]),
                isEnabled: true,
                authorizationStatus: status,
                now: now
            ), "状态 \(status.rawValue) 不应显示下一次")
        }
        for status: UNAuthorizationStatus in [.authorized, .provisional, .ephemeral] {
            XCTAssertEqual(ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
                schedule: state(at: [now.addingTimeInterval(3600)]),
                isEnabled: true,
                authorizationStatus: status,
                now: now
            ), now.addingTimeInterval(3600), "状态 \(status.rawValue) 应允许显示已提交的下一次")
        }
    }

    func testNextIsEarliestFutureSubmittedReminderAndIgnoresPastOrMissingOnes() {
        let first = now.addingTimeInterval(3600)
        let soon = now.addingTimeInterval(120)
        let schedule = state(at: [now.addingTimeInterval(-60), first, now, soon])
        XCTAssertEqual(ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
            schedule: schedule,
            isEnabled: true,
            authorizationStatus: .authorized,
            now: now
        ), soon)
        XCTAssertNil(ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
            schedule: state(at: [now.addingTimeInterval(-60), now]),
            isEnabled: true,
            authorizationStatus: .authorized,
            now: now
        ))
        XCTAssertNil(ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
            schedule: ScheduledSelfRatingState(),
            isEnabled: true,
            authorizationStatus: .authorized,
            now: now
        ))
        XCTAssertNil(ScheduledSelfRatingSummaryPresentation.nextSubmittedReminderDate(
            schedule: nil,
            isEnabled: true,
            authorizationStatus: .authorized,
            now: now
        ))
    }
}
