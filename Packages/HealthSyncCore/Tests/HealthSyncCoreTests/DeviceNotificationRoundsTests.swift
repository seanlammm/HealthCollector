import XCTest
@testable import HealthSyncCore

final class DeviceNotificationRoundsTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func intent(event: String, round: Int, trigger: NotificationTrigger = .deviationInitial) -> NotificationIntent {
        NotificationIntent(
            id: "\(event)::\(trigger.rawValue)::\(round)", eventID: event, trigger: trigger,
            questionTiming: trigger == .changeFollowUp ? .changeFollowUp : .current,
            scheduledAt: base.addingTimeInterval(TimeInterval(round * 60)),
            deliveredAt: base.addingTimeInterval(TimeInterval(round * 60)),
            promptText: trigger.promptText, policyVersion: "notification-v2"
        )
    }

    func testDeliveryIsDeduplicatedPerRoundAndCompletedRoundCancelsLaterSends() {
        var ledger = DeviceNotificationRoundLedger()
        let first = intent(event: "evt-a", round: 1)
        XCTAssertEqual(ledger.recordDelivery(first, on: .phone, at: base), .accepted)
        XCTAssertEqual(ledger.recordDelivery(first, on: .phone, at: base), .duplicateOnSameDevice)
        // DEF-011-001：断连时允许同一轮在两端各自提醒；去重必须按设备分别成立。
        XCTAssertEqual(ledger.recordDelivery(first, on: .watch, at: base), .accepted)
        XCTAssertEqual(ledger.recordDelivery(first, on: .watch, at: base), .duplicateOnSameDevice)
        XCTAssertTrue(ledger.hasDelivered(first.id, on: .phone))
        XCTAssertTrue(ledger.hasDelivered(first.id, on: .watch))
        let other = intent(event: "evt-b", round: 1)
        XCTAssertEqual(ledger.recordDelivery(other, on: .phone, at: base), .accepted)
        XCTAssertTrue(ledger.recordSubmission(eventID: "evt-a", roundID: first.id, ratingID: UUID(), ratingLevel: .mild, device: .phone, submittedAt: base.addingTimeInterval(4), receivedAt: base.addingTimeInterval(5)))
        XCTAssertEqual(ledger.recordDelivery(first, on: .phone, at: base.addingTimeInterval(6)), .cancelledBecauseEventCompleted)
        XCTAssertFalse(ledger.recordDelivery(other, on: .phone, at: base.addingTimeInterval(6)) == .cancelledBecauseEventCompleted)
        XCTAssertEqual(ledger.deliveries.count, 3)
    }

    func testLaterSubmittedTimeWinsEvenWhenItArrivesFirst() {
        let round = intent(event: "evt-a", round: 1)
        let earlyID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let lateID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        var watchFirst = DeviceNotificationRoundLedger()
        _ = watchFirst.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: lateID, ratingLevel: .high, device: .watch, submittedAt: base.addingTimeInterval(200), receivedAt: base.addingTimeInterval(201))
        _ = watchFirst.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: earlyID, ratingLevel: .mild, device: .phone, submittedAt: base.addingTimeInterval(100), receivedAt: base.addingTimeInterval(500))
        let resolution = watchFirst.resolution(eventID: "evt-a", roundID: round.id)
        XCTAssertEqual(resolution.outcome, .resolved)
        XCTAssertTrue(resolution.conflict)
        XCTAssertEqual(resolution.effectiveRatingID, lateID)
        XCTAssertEqual(resolution.effectiveRatingLevel, .high)
        XCTAssertEqual(resolution.submissions.count, 2)
        XCTAssertTrue(resolution.countsTowardStatistics)

        var phoneLedger = DeviceNotificationRoundLedger()
        _ = phoneLedger.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: earlyID, ratingLevel: .mild, device: .phone, submittedAt: base.addingTimeInterval(100), receivedAt: base.addingTimeInterval(105))
        XCTAssertTrue(phoneLedger.merge(watchFirst))
        let merged = phoneLedger.resolution(eventID: "evt-a", roundID: round.id)
        XCTAssertEqual(merged.effectiveRatingLevel, .high)
        XCTAssertEqual(merged.effectiveRatingID, lateID)
        XCTAssertTrue(merged.conflict)
        XCTAssertFalse(phoneLedger.merge(watchFirst))
        XCTAssertEqual(phoneLedger.submissions.count, 2)
    }

    func testIdenticalSubmittedAtWithDifferentLevelsNeedsProductDecisionAndSameLevelIsResolved() {
        let round = intent(event: "evt-a", round: 1)
        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: UUID(), ratingLevel: .mild, device: .phone, submittedAt: base, receivedAt: base.addingTimeInterval(9))
        _ = ledger.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: UUID(), ratingLevel: .high, device: .watch, submittedAt: base, receivedAt: base.addingTimeInterval(1))
        let tie = ledger.resolution(eventID: "evt-a", roundID: round.id)
        XCTAssertEqual(tie.outcome, .pendingProductDecision)
        XCTAssertNil(tie.effectiveRatingID)
        XCTAssertNil(tie.effectiveRatingLevel)
        XCTAssertFalse(tie.countsTowardStatistics)

        let sameRound = intent(event: "evt-same", round: 1)
        var same = DeviceNotificationRoundLedger()
        _ = same.recordSubmission(eventID: "evt-same", roundID: sameRound.id, ratingID: UUID(), ratingLevel: .mild, device: .phone, submittedAt: base, receivedAt: base.addingTimeInterval(1))
        _ = same.recordSubmission(eventID: "evt-same", roundID: sameRound.id, ratingID: UUID(), ratingLevel: .mild, device: .watch, submittedAt: base, receivedAt: base.addingTimeInterval(2))
        let agreed = same.resolution(eventID: "evt-same", roundID: sameRound.id)
        XCTAssertEqual(agreed.outcome, .resolved)
        XCTAssertFalse(agreed.conflict)
        XCTAssertEqual(agreed.submissions.count, 2)
        XCTAssertEqual(same.resolutions(forEventID: "evt-same").filter(\.countsTowardStatistics).count, 1)
    }

    func testDuplicateRatingIDIsIgnoredAndSeparateFollowUpRoundsStayIndependent() {
        let initial = intent(event: "evt-a", round: 1)
        let retry = intent(event: "evt-a", round: 2, trigger: .deviationRetry)
        let followUp = intent(event: "evt-a", round: 1, trigger: .changeFollowUp)
        var ledger = DeviceNotificationRoundLedger()
        let id = UUID()
        XCTAssertTrue(ledger.recordSubmission(eventID: "evt-a", roundID: initial.id, ratingID: id, ratingLevel: .mild, device: .phone, submittedAt: base, receivedAt: base))
        XCTAssertFalse(ledger.recordSubmission(eventID: "evt-a", roundID: initial.id, ratingID: id, ratingLevel: .mild, device: .phone, submittedAt: base, receivedAt: base.addingTimeInterval(10)))
        XCTAssertTrue(ledger.recordSubmission(eventID: "evt-a", roundID: retry.id, ratingID: UUID(), ratingLevel: .high, device: .watch, submittedAt: base.addingTimeInterval(50), receivedAt: base.addingTimeInterval(51)))
        XCTAssertTrue(ledger.recordSubmission(eventID: "evt-a", roundID: followUp.id, ratingID: UUID(), ratingLevel: .moderate, device: .phone, submittedAt: base.addingTimeInterval(80), receivedAt: base.addingTimeInterval(81)))
        XCTAssertEqual(ledger.submissions.count, 3)
        let all = ledger.resolutions(forEventID: "evt-a")
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(all.map(\.effectiveRatingLevel), [.mild, .high, .moderate])
        XCTAssertTrue(ledger.isRoundCompleted(initial.id))
        XCTAssertTrue(ledger.isRoundCompleted(followUp.id))
        XCTAssertEqual(ledger.resolution(eventID: "evt-a", roundID: "unknown").outcome, .open)
    }

    func testDeviceRoutingPrefersForegroundCardThenReachableWatchThenPhoneAndAllowsDisconnectedDuplicates() {
        func route(_ foreground: Bool, _ available: Bool, _ reachable: Bool) -> DeviceNotificationRoute {
            DeviceNotificationRouter.route(DeviceNotificationAvailability(phoneInForeground: foreground, watchAvailable: available, watchReachable: reachable))
        }
        XCTAssertEqual(route(true, true, true), .phoneCard)
        XCTAssertEqual(route(true, false, false), .phoneCard)
        XCTAssertEqual(route(false, true, true), .watch)
        XCTAssertEqual(route(false, true, false), .bothWhileDisconnected)
        XCTAssertEqual(route(false, false, false), .phoneSystem)
        XCTAssertEqual(route(false, false, true), .phoneSystem)
    }

    func testClosureBlocksCompletedRoundAfterRestartAndMergeWhileFollowUpStaysIndependent() throws {
        let first = intent(event: "evt-a", round: 1)
        let followUp = intent(event: "evt-a", round: 1, trigger: .changeFollowUp)
        var ledger = DeviceNotificationRoundLedger()
        XCTAssertTrue(ledger.close(roundIDs: [first.id], eventID: "evt-a", device: .phone, reason: .expired, at: base))
        XCTAssertFalse(ledger.close(roundIDs: [first.id], eventID: "evt-a", device: .phone, reason: .expired, at: base))
        XCTAssertTrue(ledger.isRoundCompleted(first.id))
        XCTAssertEqual(ledger.recordDelivery(first, on: .phone, at: base), .cancelledBecauseEventCompleted)
        XCTAssertEqual(ledger.recordDelivery(followUp, on: .phone, at: base), .accepted)

        let data = try HealthSyncJSON.encode(ledger)
        var restored = try HealthSyncJSON.decode(DeviceNotificationRoundLedger.self, from: data)
        XCTAssertEqual(restored.closures.count, 1)
        XCTAssertEqual(restored.recordDelivery(first, on: .watch, at: base), .cancelledBecauseEventCompleted)

        var older = DeviceNotificationRoundLedger()
        _ = older.recordDelivery(followUp, on: .phone, at: base)
        XCTAssertTrue(older.merge(restored))
        XCTAssertEqual(older.closures.count, 1)
        XCTAssertEqual(older.recordDelivery(first, on: .watch, at: base), .cancelledBecauseEventCompleted)
        XCTAssertFalse(older.merge(restored))
    }

    func testLegacyLedgerPayloadWithoutClosuresStillDecodes() throws {
        let legacy = #"{"deliveries":[],"submissions":[]}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(DeviceNotificationRoundLedger.self, from: legacy)
        XCTAssertTrue(decoded.closures.isEmpty)
    }

    func testSyncMessageRoundTripsPromptRatingAndLedgerAndRejectsInvalidShapes() throws {
        let prompt = DeviceNotificationSyncMessage(sender: .phone, sentAt: base, kind: .prompt, intent: intent(event: "evt-a", round: 1))
        XCTAssertTrue(prompt.isValid)
        let promptEnvelope = try HealthSyncWire.deviceNotificationUserInfo(for: prompt)
        XCTAssertEqual(promptEnvelope[HealthSyncWire.typeKey] as? String, HealthSyncWire.deviceNotificationType)
        XCTAssertEqual(HealthSyncWire.decodeDeviceNotification(from: promptEnvelope), prompt)
        XCTAssertNil(HealthSyncWire.decodePhoneStatus(from: promptEnvelope))

        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordDelivery(try XCTUnwrap(prompt.intent), on: .phone, at: base)
        let rating = DeviceNotificationSyncMessage(sender: .watch, sentAt: base.addingTimeInterval(9), kind: .rating, eventID: "evt-a", roundID: prompt.intent?.id, ratingID: UUID(), ratingLevel: .high, submittedAt: base.addingTimeInterval(8))
        XCTAssertTrue(rating.isValid)
        let ratingEnvelope = try HealthSyncWire.deviceNotificationUserInfo(for: rating)
        XCTAssertEqual(HealthSyncWire.decodeDeviceNotification(from: ratingEnvelope), rating)
        let snapshot = DeviceNotificationSyncMessage(sender: .phone, sentAt: base.addingTimeInterval(10), kind: .ledger, ledger: ledger)
        XCTAssertTrue(snapshot.isValid)
        XCTAssertEqual(HealthSyncWire.decodeDeviceNotification(from: try HealthSyncWire.deviceNotificationUserInfo(for: snapshot)), snapshot)
        XCTAssertFalse(DeviceNotificationSyncMessage(sender: .phone, sentAt: base, kind: .rating).isValid)
        let orphan = NotificationIntent(id: "orphan", eventID: nil, trigger: .deviationInitial, questionTiming: .current, scheduledAt: base, deliveredAt: base, promptText: "现在感觉怎么样？", policyVersion: "notification-v2")
        XCTAssertFalse(DeviceNotificationSyncMessage(sender: .phone, sentAt: base, kind: .prompt, intent: orphan).isValid)
        XCTAssertFalse(DeviceNotificationSyncMessage(sender: .phone, sentAt: base, kind: .ledger, schemaVersion: 99).isValid)
    }

    func testRatingSelectionCountsResolvedRoundOnceExcludesPendingTieAndLeavesSpontaneousRatings() {
        let round = intent(event: "evt-a", round: 1)
        let tieRound = intent(event: "evt-b", round: 1)
        let agreedRound = intent(event: "evt-c", round: 1)
        let earlyID = UUID(uuidString: "00000000-0000-0000-0000-000000000010")!
        let lateID = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
        let tieA = UUID(uuidString: "00000000-0000-0000-0000-000000000020")!
        let tieB = UUID(uuidString: "00000000-0000-0000-0000-000000000021")!
        let agreedA = UUID(uuidString: "00000000-0000-0000-0000-000000000030")!
        let agreedB = UUID(uuidString: "00000000-0000-0000-0000-000000000031")!
        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: earlyID, ratingLevel: .mild, device: .phone, submittedAt: base.addingTimeInterval(100), receivedAt: base.addingTimeInterval(500))
        _ = ledger.recordSubmission(eventID: "evt-a", roundID: round.id, ratingID: lateID, ratingLevel: .high, device: .watch, submittedAt: base.addingTimeInterval(200), receivedAt: base.addingTimeInterval(201))
        _ = ledger.recordSubmission(eventID: "evt-b", roundID: tieRound.id, ratingID: tieA, ratingLevel: .mild, device: .phone, submittedAt: base.addingTimeInterval(300), receivedAt: base)
        _ = ledger.recordSubmission(eventID: "evt-b", roundID: tieRound.id, ratingID: tieB, ratingLevel: .high, device: .watch, submittedAt: base.addingTimeInterval(300), receivedAt: base)
        _ = ledger.recordSubmission(eventID: "evt-c", roundID: agreedRound.id, ratingID: agreedA, ratingLevel: .moderate, device: .phone, submittedAt: base.addingTimeInterval(400), receivedAt: base)
        _ = ledger.recordSubmission(eventID: "evt-c", roundID: agreedRound.id, ratingID: agreedB, ratingLevel: .moderate, device: .watch, submittedAt: base.addingTimeInterval(400), receivedAt: base)

        func record(_ id: UUID, _ level: SubjectiveRatingLevel, roundID: String, eventID: String? = nil, at: Date) -> SubjectiveRatingRecord {
            SubjectiveRatingRecord(id: id, createdAt: at, occurredAt: at, psychologicalStress: level, context: .deviationPrompt, source: .phone, promptEventID: eventID, promptIntentID: roundID)
        }
        let early = record(earlyID, .mild, roundID: round.id, eventID: "evt-a", at: base.addingTimeInterval(100))
        let late = record(lateID, .high, roundID: round.id, eventID: "evt-a", at: base.addingTimeInterval(200))
        let tieFirst = record(tieA, .mild, roundID: tieRound.id, eventID: "evt-b", at: base.addingTimeInterval(300))
        let tieSecond = record(tieB, .high, roundID: tieRound.id, eventID: "evt-b", at: base.addingTimeInterval(300))
        let agreedFirst = record(agreedA, .moderate, roundID: agreedRound.id, eventID: "evt-c", at: base.addingTimeInterval(400))
        let agreedSecond = record(agreedB, .moderate, roundID: agreedRound.id, eventID: "evt-c", at: base.addingTimeInterval(400))
        let spontaneous = SubjectiveRatingRecord(createdAt: base.addingTimeInterval(50), occurredAt: base.addingTimeInterval(50), psychologicalStress: .none)
        let selection = ledger.ratingSelection(from: [early, late, tieFirst, tieSecond, agreedFirst, agreedSecond, spontaneous])

        XCTAssertEqual(selection.countedRatings.map(\.id), [lateID, agreedA, spontaneous.id])
        XCTAssertEqual(selection.conflictResolutions.count, 2)
        XCTAssertEqual(selection.conflictResolutions.map(\.roundID), [round.id, tieRound.id])
        guard let firstConflict = selection.conflictResolutions.first,
              let lastConflict = selection.conflictResolutions.last else {
            XCTFail("应保留两轮跨端冲突")
            return
        }
        XCTAssertEqual(firstConflict.outcome, .resolved)
        XCTAssertEqual(firstConflict.effectiveRatingID, lateID)
        XCTAssertEqual(lastConflict.outcome, .pendingProductDecision)
        XCTAssertEqual(selection.pendingResolutions.count, 1)
        XCTAssertEqual(selection.pendingResolutions.first?.submissions.map { $0.ratingID }, [tieA, tieB])
        // 原始账本仍保留两份提交，数据不因统计去重而丢失。
        XCTAssertEqual(ledger.submissions.count, 6)
        XCTAssertEqual(ledger.ratingSelection(from: selection.countedRatings).countedRatings.count, 3)
    }

    func testConflictPresentationShowsWhitelistedEffectiveValueAndRawSubmissions() {
        let round = intent(event: "evt-conflict", round: 1)
        let earlyID = UUID(uuidString: "00000000-0000-0000-0000-000000000101")!
        let lateID = UUID(uuidString: "00000000-0000-0000-0000-000000000102")!
        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordSubmission(eventID: "evt-conflict", roundID: round.id, ratingID: earlyID, ratingLevel: .mild, device: .phone, submittedAt: base.addingTimeInterval(100), receivedAt: base.addingTimeInterval(900))
        _ = ledger.recordSubmission(eventID: "evt-conflict", roundID: round.id, ratingID: lateID, ratingLevel: .high, device: .watch, submittedAt: base.addingTimeInterval(200), receivedAt: base.addingTimeInterval(201))
        let early = SubjectiveRatingRecord(id: earlyID, createdAt: base.addingTimeInterval(100), occurredAt: base.addingTimeInterval(100), psychologicalStress: .mild, context: .deviationPrompt, source: .phone, promptEventID: "evt-conflict", promptIntentID: round.id)
        let late = SubjectiveRatingRecord(id: lateID, createdAt: base.addingTimeInterval(200), occurredAt: base.addingTimeInterval(200), psychologicalStress: .high, context: .deviationPrompt, source: .watch, promptEventID: "evt-conflict", promptIntentID: round.id)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let presentations = ledger.conflictPresentations(from: [early, late], calendar: utc)
        XCTAssertEqual(presentations.count, 1)
        let presentation = presentations[0]
        XCTAssertFalse(presentation.isPending)
        XCTAssertTrue(presentation.title.contains("已按实际提交时间取最后一次"))
        XCTAssertTrue(presentation.detail.contains("本轮只计一次"))
        XCTAssertTrue(presentation.detail.contains("原始评分仍保留"))
        XCTAssertEqual(presentation.submissionLines.count, 2)
        XCTAssertTrue(presentation.submissionLines[0].contains("iPhone · 轻微压力"))
        XCTAssertTrue(presentation.submissionLines[1].contains("Apple Watch · 压力较大"))
        XCTAssertTrue(presentation.effectiveLine?.contains("压力较大") == true)
        XCTAssertTrue(presentation.effectiveLine?.contains("Apple Watch") == true)
    }

    func testConflictPresentationPendingTieHasNoEffectiveValueAndSaysNotCounted() {
        let round = intent(event: "evt-tie", round: 1)
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000201")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000202")!
        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordSubmission(eventID: "evt-tie", roundID: round.id, ratingID: a, ratingLevel: .moderate, device: .phone, submittedAt: base.addingTimeInterval(300), receivedAt: base)
        _ = ledger.recordSubmission(eventID: "evt-tie", roundID: round.id, ratingID: b, ratingLevel: .extreme, device: .watch, submittedAt: base.addingTimeInterval(300), receivedAt: base)
        let ra = SubjectiveRatingRecord(id: a, createdAt: base.addingTimeInterval(300), occurredAt: base.addingTimeInterval(300), psychologicalStress: .moderate, context: .deviationPrompt, source: .phone, promptEventID: "evt-tie", promptIntentID: round.id)
        let rb = SubjectiveRatingRecord(id: b, createdAt: base.addingTimeInterval(300), occurredAt: base.addingTimeInterval(300), psychologicalStress: .extreme, context: .deviationPrompt, source: .watch, promptEventID: "evt-tie", promptIntentID: round.id)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let presentation = ledger.conflictPresentations(from: [ra, rb], calendar: utc).first
        XCTAssertEqual(presentation?.roundID, round.id)
        XCTAssertEqual(presentation?.isPending, true)
        XCTAssertTrue(presentation?.title.contains("待确认") == true)
        XCTAssertTrue(presentation?.title.contains("暂不计入统计") == true)
        XCTAssertNil(presentation?.effectiveLine)
        XCTAssertEqual(presentation?.submissionLines.count, 2)
        XCTAssertTrue(presentation?.submissionLines.joined().contains("iPhone") == true)
        XCTAssertTrue(presentation?.submissionLines.joined().contains("Apple Watch") == true)
        XCTAssertTrue(ledger.ratingSelection(from: [ra, rb]).countedRatings.isEmpty)
    }

    func testNoConflictAndNonLedgerRatingsHaveNoConflictPresentation() {
        let round = intent(event: "evt-agree", round: 1)
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000301")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000302")!
        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordSubmission(eventID: "evt-agree", roundID: round.id, ratingID: a, ratingLevel: .mild, device: .phone, submittedAt: base, receivedAt: base)
        _ = ledger.recordSubmission(eventID: "evt-agree", roundID: round.id, ratingID: b, ratingLevel: .mild, device: .watch, submittedAt: base, receivedAt: base)
        XCTAssertNil(ledger.resolution(eventID: "evt-agree", roundID: round.id).conflictPresentation())
        XCTAssertTrue(ledger.conflictPresentations(from: []).isEmpty)
        let spontaneous = SubjectiveRatingRecord(createdAt: base, occurredAt: base, psychologicalStress: .mild)
        XCTAssertTrue(ledger.conflictPresentations(from: [spontaneous]).isEmpty)
    }
}
