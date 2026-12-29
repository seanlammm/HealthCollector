import XCTest
@testable import HealthSyncCore

/// 011q-11：旧状态/旧回答 payload 必须向后兼容，缺失的原提醒追溯字段保持 nil，不补造。
final class NotificationReminderTraceTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testLegacyStatusIntegrationStateWithoutNotificationTraceDecodesToNil() throws {
        var state = StatusIntegrationState(enabled: true)
        state.presentedNotificationIntentID = "evt::deviationInitial::0"
        state.presentedNotificationReminderAt = base
        let encoded = try HealthSyncJSON.encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "presentedNotificationIntentID")
        object.removeValue(forKey: "presentedNotificationReminderAt")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try HealthSyncJSON.decode(StatusIntegrationState.self, from: legacy)
        XCTAssertEqual(decoded.schemaVersion, StatusIntegrationState.currentSchemaVersion)
        XCTAssertNil(decoded.presentedNotificationIntentID)
        XCTAssertNil(decoded.presentedNotificationReminderAt)
        XCTAssertTrue(decoded.enabled)
    }

    func testLegacyScheduledStateWithoutPendingReminderDecodesToNil() throws {
        var state = ScheduledSelfRatingState()
        state.pendingPlanID = "plan-1"
        state.pendingReminderIdentifier = "011j-scheduled-reminder-plan-1@123"
        state.pendingReminderScheduledAt = base
        let encoded = try HealthSyncJSON.encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "pendingReminderIdentifier")
        object.removeValue(forKey: "pendingReminderScheduledAt")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try HealthSyncJSON.decode(ScheduledSelfRatingState.self, from: legacy)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.pendingPlanID, "plan-1")
        XCTAssertNil(decoded.pendingReminderIdentifier)
        XCTAssertNil(decoded.pendingReminderScheduledAt)
    }

    func testLegacySleepAnswerWithoutOriginalReminderDecodesToUnknown() throws {
        let answeredAt = base.addingTimeInterval(60)
        let answer = SubjectiveSleepAnswer(
            promptID: "evt-1",
            context: .deviationPrompt,
            reminderAt: base,
            answeredAt: answeredAt,
            promptEventID: "evt-1",
            promptIntentID: "evt-1::deviationInitial::0"
        )
        XCTAssertEqual(answer.originalReminderAt, base)
        let encoded = try HealthSyncJSON.encode(answer)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "originalReminderAt")
        object.removeValue(forKey: "promptEventID")
        object.removeValue(forKey: "promptIntentID")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try HealthSyncJSON.decode(SubjectiveSleepAnswer.self, from: legacy)
        XCTAssertNil(decoded.originalReminderAt, "旧 answer 无 originalReminderAt 时不得把旧 reminderAt 当可核原提醒")
        XCTAssertNil(decoded.reminderAt)
        XCTAssertNil(decoded.promptEventID)
        XCTAssertNil(decoded.promptIntentID)
        XCTAssertEqual(decoded.answeredAt, answeredAt)
    }

    func testNewSleepAnswerRoundTripsTraceFields() throws {
        let answer = SubjectiveSleepAnswer(
            promptID: "evt-1",
            context: .deviationPrompt,
            reminderAt: base,
            answeredAt: base.addingTimeInterval(60),
            promptEventID: "evt-1",
            promptIntentID: "evt-1::deviationInitial::0"
        )
        let decoded = try HealthSyncJSON.decode(SubjectiveSleepAnswer.self, from: try HealthSyncJSON.encode(answer))
        XCTAssertEqual(decoded, answer)
        XCTAssertEqual(decoded.originalReminderAt, base)
        XCTAssertEqual(decoded.promptEventID, "evt-1")
        XCTAssertEqual(decoded.promptIntentID, "evt-1::deviationInitial::0")
    }

    func testRatingRecordEditPreservesOriginalPromptTraceAndCreationTime() {
        let record = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(60),
            occurredAt: base,
            psychologicalStress: .moderate,
            context: .deviationPrompt,
            promptEventID: "evt-1",
            promptIntentID: "evt-1::deviationInitial::0",
            originalReminderAt: base
        )
        let id = record.id
        var edited = record
        let changed = edited.applyEdit(at: base.addingTimeInterval(600)) { $0.note = "补充说明" }
        XCTAssertTrue(changed)
        XCTAssertEqual(edited.id, id)
        XCTAssertEqual(edited.createdAt, base.addingTimeInterval(60))
        XCTAssertEqual(edited.updatedAt, base.addingTimeInterval(600))
        XCTAssertEqual(edited.promptEventID, "evt-1")
        XCTAssertEqual(edited.promptIntentID, "evt-1::deviationInitial::0")
        XCTAssertEqual(edited.originalReminderAt, base)
        XCTAssertTrue(edited.undoLastEdit(at: base.addingTimeInterval(700)))
        XCTAssertEqual(edited.originalReminderAt, base)
        XCTAssertEqual(edited.promptIntentID, "evt-1::deviationInitial::0")
        XCTAssertEqual(edited.createdAt, base.addingTimeInterval(60))
    }

    func testLegacyRatingRecordWithoutTraceFieldsDecodesToNil() throws {
        let record = SubjectiveRatingRecord(
            createdAt: base,
            occurredAt: base,
            psychologicalStress: .moderate,
            promptEventID: "evt-1",
            promptIntentID: "evt-1::deviationInitial::0",
            originalReminderAt: base
        )
        let encoded = try HealthSyncJSON.encode(record)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "promptEventID")
        object.removeValue(forKey: "promptIntentID")
        object.removeValue(forKey: "originalReminderAt")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try HealthSyncJSON.decode(SubjectiveRatingRecord.self, from: legacy)
        XCTAssertNil(decoded.promptEventID)
        XCTAssertNil(decoded.promptIntentID)
        XCTAssertNil(decoded.originalReminderAt)
        XCTAssertEqual(decoded.createdAt, base)
    }
}
