import XCTest
import SwiftData
import UserNotifications
@testable import HealthCollector
import HealthSyncCore

@MainActor
private final class FakeScheduledNotificationCenter: LiveStatusNotificationCentering {
    var status: UNAuthorizationStatus = .authorized
    var pending: [String: UNNotificationRequest] = [:]
    var addedIdentifiers: [String] = []
    var removedIdentifiers: [String] = []

    func notificationAuthorizationStatus() async -> UNAuthorizationStatus { status }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        if status == .notDetermined { status = .authorized }
        return status == .authorized || status == .provisional || status == .ephemeral
    }

    func add(_ request: UNNotificationRequest) async throws {
        pending[request.identifier] = request
        addedIdentifiers.append(request.identifier)
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for identifier in identifiers {
            pending.removeValue(forKey: identifier)
            removedIdentifiers.append(identifier)
        }
    }
}

/// 011q-15：每日五窗定时自评已暂停。旧版持久化的计划/系统请求必须向前迁移清理；
/// 授权、开关、重启、后台刷新与自评保存撤回都不能再把定时提醒排回来。
@MainActor
final class LiveStatusSelfRatingSchedulingTests: XCTestCase {
    private let legacyNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("011q15-schedule-paused-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    private func seedState(_ state: StatusIntegrationState, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try HealthSyncJSON.encode(state).write(to: url)
    }

    private func pendingRequest(_ identifier: String) -> UNNotificationRequest {
        UNNotificationRequest(identifier: identifier, content: UNMutableNotificationContent(), trigger: nil)
    }

    private func legacyReminderIdentifier(planID: String) -> String {
        ScheduledSelfRatingNotificationContract.reminderIdentifier(forPlanID: planID, scheduledAt: legacyNow)
    }

    private func legacyState(planID: String, reminderID: String) -> StatusIntegrationState {
        let schedule = ScheduledSelfRatingState(
            submittedNotificationIdentifiers: [reminderID],
            pendingPlanID: planID,
            pendingReminderIdentifier: reminderID,
            pendingReminderScheduledAt: legacyNow,
            lastReconciledAt: legacyNow
        )
        return StatusIntegrationState(
            enabled: true,
            presentedNotificationIntentID: reminderID,
            presentedNotificationReminderAt: legacyNow,
            scheduledSelfRating: schedule
        )
    }

    private func deviationAssessment(at time: Date) -> DeviationAssessment {
        DeviationAssessment(
            asOf: time, evaluationAsOf: time, policyVersion: "test-policy", status: .obviousDeviation,
            band: .obviousHigher, confidence: nil, maturityPhase: nil, maturitySource: nil,
            baselineVersionID: nil, selectedContext: nil, acuteMetricResults: [],
            qualifyingHeartRateSampleIDs: [], qualifyingBaselineVersionIDs: [], qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: time.addingTimeInterval(-120), latestHeartRateSampledAt: time,
            requiredSampleCount: nil, requiredSpanSeconds: nil, confirmationBasis: .heartRateOnly,
            supportingMetrics: [], isTriggerEligible: true, abstentionReason: nil
        )
    }

    func testOpeningLegacyStateRetiresOnlyScheduledRequestsAndDropsPlans() throws {
        let url = temporaryURL()
        let planID = "legacy-plan"
        let reminderID = legacyReminderIdentifier(planID: planID)
        try seedState(legacyState(planID: planID, reminderID: reminderID), at: url)
        let fake = FakeScheduledNotificationCenter()
        let unrelatedLiveID = "011j-live-unrelated"
        fake.pending[reminderID] = pendingRequest(reminderID)
        fake.pending[unrelatedLiveID] = pendingRequest(unrelatedLiveID)

        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)

        XCTAssertNil(coordinator.state.scheduledSelfRating, "旧五窗计划必须退役")
        XCTAssertTrue(coordinator.state.enabled, "清理旧定时计划不改变偏离提醒开关")
        XCTAssertNil(coordinator.state.presentedNotificationIntentID)
        XCTAssertNil(coordinator.state.presentedNotificationReminderAt)
        XCTAssertEqual(fake.removedIdentifiers, [reminderID], "只撤销旧定时请求，不误删其它通知")
        XCTAssertEqual(Set(fake.pending.keys), [unrelatedLiveID])
        XCTAssertTrue(fake.addedIdentifiers.isEmpty, "迁移只清理，不能排入新的定时请求")
        let saved = try HealthSyncJSON.decode(StatusIntegrationState.self, from: Data(contentsOf: url))
        XCTAssertNil(saved.scheduledSelfRating, "清理结果必须落盘，重启不能复活旧计划")

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)
        XCTAssertNil(reopened.state.scheduledSelfRating)
        XCTAssertEqual(fake.removedIdentifiers, [reminderID], "已迁移的状态重启不重复撤销")
        XCTAssertTrue(fake.addedIdentifiers.isEmpty)
    }

    func testAuthorizationEnableRefreshAndReopenNeverResubmitScheduledReminders() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let url = temporaryURL()
        let fake = FakeScheduledNotificationCenter()
        fake.status = .notDetermined
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)

        coordinator.setEnabled(true)
        let granted = await coordinator.requestNotificationAuthorization()
        XCTAssertTrue(granted)
        XCTAssertEqual(coordinator.notificationAuthorizationStatus, .authorized)
        _ = await coordinator.refresh(context: context, isDemo: false, now: legacyNow)
        coordinator.setEnabled(false)
        coordinator.setEnabled(true)

        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)
        let regranted = await reopened.requestNotificationAuthorization()
        XCTAssertTrue(regranted)
        _ = await reopened.refresh(context: context, isDemo: false, now: legacyNow.addingTimeInterval(60))
        _ = await reopened.refresh(context: context, isDemo: false, now: legacyNow.addingTimeInterval(120))
        _ = await reopened.refresh(context: context, isDemo: true, now: legacyNow.addingTimeInterval(180))

        XCTAssertNil(reopened.state.scheduledSelfRating)
        XCTAssertTrue(fake.addedIdentifiers.allSatisfy {
            !$0.hasPrefix(ScheduledSelfRatingNotificationContract.reminderPrefix)
        }, "授权、开关、重启或刷新后都不得再有定时自评请求：\(fake.addedIdentifiers)")
        XCTAssertTrue(fake.pending.keys.allSatisfy {
            !$0.hasPrefix(ScheduledSelfRatingNotificationContract.reminderPrefix)
        })
    }

    func testLegacyScheduledNotificationResponsesAndAnswersAreIgnoredAfterPause() throws {
        let url = temporaryURL()
        let planID = "legacy-plan"
        let reminderID = legacyReminderIdentifier(planID: planID)
        let promptID = ScheduledSelfRatingNotificationContract.promptEventID(forPlanID: planID)
        try seedState(legacyState(planID: planID, reminderID: reminderID), at: url)
        let fake = FakeScheduledNotificationCenter()
        fake.pending[reminderID] = pendingRequest(reminderID)
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)
        let retiredState = coordinator.state

        coordinator.handleNotificationResponse(
            identifier: reminderID,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: legacyNow.addingTimeInterval(5)
        )

        XCTAssertEqual(coordinator.state, retiredState, "旧定时通知回调不得重新写入待评状态")
        XCTAssertNil(coordinator.presentedNotificationEventID)
        XCTAssertNil(coordinator.pendingPromptForPresentedNotification())
        XCTAssertNil(coordinator.currentPendingPrompt())
        XCTAssertNil(coordinator.state.lastResponseAt)
        XCTAssertNil(coordinator.state.lastResponseIntentID)
        XCTAssertFalse(coordinator.recordRating(eventID: promptID, ratingID: UUID(), at: legacyNow.addingTimeInterval(10)))
        XCTAssertFalse(coordinator.recordSkip(eventID: promptID, at: legacyNow.addingTimeInterval(15)))
        XCTAssertFalse(coordinator.recordSleepingAtReminder(
            eventID: promptID, answerID: UUID(), at: legacyNow.addingTimeInterval(20)
        ))
        XCTAssertEqual(coordinator.state, retiredState, "旧定时待评的作答入口全部关闭")
        XCTAssertTrue(coordinator.state.engine.cards.isEmpty)
        XCTAssertTrue(coordinator.state.engine.notifications.isEmpty)
    }

    func testIndependentDeviationPromptStillWorksAfterScheduledPause() throws {
        let fake = FakeScheduledNotificationCenter()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: temporaryURL(), notificationCenter: fake)
        let devAt = legacyNow.addingTimeInterval(100)
        let update = coordinator.applyAssessment(deviationAssessment(at: devAt), at: devAt)
        XCTAssertEqual(update.startedEpisodeID, "deviation-episode-1")
        let intent = try XCTUnwrap(coordinator.state.engine.notifications.first { $0.eventID == "deviation-episode-1" })

        coordinator.handleNotificationResponse(
            identifier: LiveStatusIntegrationCoordinator.notificationRequestPrefix + intent.id,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            at: devAt.addingTimeInterval(5)
        )

        XCTAssertEqual(coordinator.pendingPromptForPresentedNotification()?.id, "deviation-episode-1")
        XCTAssertEqual(coordinator.pendingPromptForPresentedNotification()?.ratingContext, .deviationPrompt)
        XCTAssertTrue(coordinator.recordRating(
            eventID: "deviation-episode-1", ratingID: UUID(), at: devAt.addingTimeInterval(10)
        ))
        XCTAssertNil(coordinator.currentPendingPrompt())
        XCTAssertNil(coordinator.state.scheduledSelfRating)
    }

    func testSavedWithdrawnAndRestoredRatingsDoNotResubmitScheduledReminders() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let fake = FakeScheduledNotificationCenter()
        let url = temporaryURL()
        let coordinator = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)
        coordinator.setEnabled(true)
        let repository = SubjectiveRatingRepository(context: context, isDemo: false)
        let record = try repository.create(
            at: legacyNow, occurredAt: nil, psychologicalStress: .moderate, context: .spontaneous
        )
        _ = await coordinator.refresh(context: context, isDemo: false, now: legacyNow.addingTimeInterval(10))
        _ = try repository.withdraw(id: record.id, at: legacyNow.addingTimeInterval(20))
        _ = await coordinator.refresh(context: context, isDemo: false, now: legacyNow.addingTimeInterval(20))
        _ = try repository.restore(id: record.id, at: legacyNow.addingTimeInterval(30))
        _ = await coordinator.refresh(context: context, isDemo: false, now: legacyNow.addingTimeInterval(30))

        XCTAssertNil(coordinator.state.scheduledSelfRating)
        XCTAssertTrue(fake.addedIdentifiers.allSatisfy {
            !$0.hasPrefix(ScheduledSelfRatingNotificationContract.reminderPrefix)
        }, "保存、撤回恢复自评后不允许重新排定时提醒：\(fake.addedIdentifiers)")
        let reopened = LiveStatusIntegrationCoordinator(fileURL: url, notificationCenter: fake)
        XCTAssertNil(reopened.state.scheduledSelfRating)
    }
}
