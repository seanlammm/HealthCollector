import XCTest
@testable import HealthSyncCore

final class StatusIntegrationContractTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func assessment(
        at time: Date,
        status: DeviationStatus = .obviousDeviation,
        eligible: Bool = true,
        qualifyingStart: Date? = nil,
        sampleID: String? = nil,
        policyVersion: String = "test-policy",
        scoreReport: DeviationScoreAssessment? = nil
    ) -> DeviationAssessment {
        let band: BaselineBand? = {
            switch status {
            case .obviousDeviation: return .obviousHigher
            case .mildDeviation: return .mildHigher
            case .similar: return .similar
            case .abstained: return nil
            }
        }()
        return DeviationAssessment(
            asOf: time,
            evaluationAsOf: time,
            policyVersion: policyVersion,
            status: status,
            band: band,
            confidence: nil,
            maturityPhase: nil,
            maturitySource: nil,
            baselineVersionID: nil,
            selectedContext: nil,
            acuteMetricResults: [],
            qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [],
            qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: qualifyingStart,
            latestHeartRateSampledAt: time,
            requiredSampleCount: nil,
            requiredSpanSeconds: nil,
            confirmationBasis: status == .obviousDeviation ? .heartRateOnly : nil,
            supportingMetrics: [],
            isTriggerEligible: eligible,
            abstentionReason: nil,
            jointDecision: sampleID.map {
                DeviationJointDecision(
                    participatingMetrics: [.heartRate],
                    decisionSampleIDs: [$0],
                    decisionBaselineVersionIDs: ["baseline-1"],
                    latestEvidenceSampledAt: time,
                    conflictingMetrics: []
                )
            },
            scoreReport: scoreReport
        )
    }

    /// 带真实 011r-1 合成分数报告的评估，用于复现旧 011s 状态升级后样本水位迁移。
    private func scoreReport(
        at time: Date,
        score: Double,
        sampleID: String
    ) -> DeviationScoreAssessment {
        let metricResult = DeviationScoreMetricResult(
            metric: .heartRate,
            freshSampleCount: 1,
            latestSampleID: sampleID,
            latestValue: 80,
            latestSampledAt: time,
            ageSeconds: 0,
            decayFactor: 1,
            isFresh: true,
            unavailableReason: nil,
            periods: [],
            availablePeriodWeightSum: 0.5,
            completeness: 0.5,
            periodScore: score,
            band: DeviationScoreBand.band(forScore: score),
            direction: .higher,
            baseWeight: 0.4,
            effectiveWeight: 0.4,
            normalizedWeight: 0.4,
            contribution: score * 0.4
        )
        return DeviationScoreAssessment(
            asOf: time,
            timeZoneIdentifier: "UTC",
            policy: .candidateV1,
            metricResults: [metricResult],
            score: score,
            band: DeviationScoreBand.band(forScore: score),
            direction: .higher,
            availableMetrics: [.heartRate],
            totalEffectiveWeight: 0.4,
            unavailableReason: nil,
            participantSampleIDs: [sampleID],
            participantWindowIDs: [],
            excludedObservationCount: 0
        )
    }

    /// 模拟 011s 落盘文件：schemaVersion 1，且没有 011r-1 新增的 tracker/episode 可选字段。
    private func legacy011sStateData(from state: StatusIntegrationState) throws -> Data {
        let encoded = try HealthSyncJSON.encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["schemaVersion"] = 1
        var tracker = try XCTUnwrap(object["tracker"] as? [String: Any])
        tracker.removeValue(forKey: "latestSeenMetricSampleIDs")
        tracker.removeValue(forKey: "lastEndedAt")
        tracker.removeValue(forKey: "legacySampleWatermarkSeedPending")
        tracker.removeValue(forKey: "recovery")
        if var episodes = tracker["episodes"] as? [[String: Any]] {
            for index in episodes.indices {
                for key in ["peakScore", "peakBand", "peakAt", "motionConfirmedAt", "scorePolicyVersion", "ruleChangeFrozenAt"] {
                    episodes[index].removeValue(forKey: key)
                }
            }
            tracker["episodes"] = episodes
        }
        object["tracker"] = tracker
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testNewEligibleEpisodeCreatesOneCardAndOneInitialIntent() {
        var state = StatusIntegrationState(enabled: true)
        let update = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)),
            at: base,
            state: &state
        )
        XCTAssertEqual(update.startedEpisodeID, "deviation-episode-1")
        XCTAssertTrue(update.didRegisterNewCard)
        XCTAssertEqual(state.engine.cards.count, 1)
        XCTAssertEqual(state.engine.cards.first?.id, "deviation-episode-1")
        XCTAssertEqual(update.dueIntents.count, 1)
        XCTAssertEqual(update.dueIntents.first?.trigger, .deviationInitial)
        XCTAssertEqual(update.dueIntents.first?.eventID, "deviation-episode-1")
        XCTAssertEqual(state.lastStartedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(state.lastAssessmentStatus, .obviousDeviation)
        XCTAssertEqual(state.lastEvaluatedAt, base)
    }

    func testAuthorizationDeniedSuppressesDueBeforeAdvanceAndDoesNotClaimDelivery() {
        var state = StatusIntegrationState(enabled: true)
        let update = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)),
            at: base,
            state: &state,
            suppressDueFor: .authorizationDenied
        )
        XCTAssertEqual(update.startedEpisodeID, "deviation-episode-1")
        XCTAssertTrue(update.dueIntents.isEmpty, "未授权时不得返回已到期的可发送 intent")
        XCTAssertTrue(state.engine.notifications.isEmpty, "未授权不得留下已发送通知记录")
        XCTAssertEqual(state.engine.suppressions.last?.reason, .authorizationDenied)
        XCTAssertEqual(state.engine.suppressions.count, 1)
        XCTAssertEqual(state.engine.cards.first?.status, .awaitingRating)
    }

    func testAuthorizationDeniedAlsoSuppressesDueRatedChangeFollowUp() {
        var engine = NotificationCardEngine(policy: .candidateV1)
        XCTAssertTrue(engine.registerDeviationEvent(id: "rated-event", startedAt: base, at: base, dataValidUntil: base.addingTimeInterval(900)))
        _ = engine.advance(to: base)
        XCTAssertTrue(engine.recordRating(eventID: "rated-event", ratingID: UUID(), at: base.addingTimeInterval(300)))
        XCTAssertEqual(engine.recordFreshEvidence(eventID: "rated-event", status: .obviousDeviation, at: base.addingTimeInterval(1200)), base.addingTimeInterval(2100))
        XCTAssertEqual(engine.notifications.count, 1)
        var state = StatusIntegrationState(enabled: true, engine: engine)
        let update = StatusIntegrationReducer.consume(
            assessment: assessment(at: base.addingTimeInterval(2100), status: .similar, eligible: false),
            at: base.addingTimeInterval(2100),
            state: &state,
            suppressDueFor: .authorizationDenied
        )
        XCTAssertTrue(update.dueIntents.isEmpty)
        XCTAssertEqual(state.engine.notifications.count, 1, "被抑制的追问不得留下已发送通知记录")
        XCTAssertEqual(state.engine.suppressions.last?.reason, .authorizationDenied)
        XCTAssertEqual(state.engine.suppressions.last?.scheduledAt, base.addingTimeInterval(2100))
        XCTAssertEqual(state.engine.cards.first(where: { $0.id == "rated-event" })?.status, .rated)
        XCTAssertNil(state.engine.cards.first(where: { $0.id == "rated-event" })?.nextNotificationAt)
    }

    func testRepeatedAssessmentDoesNotDuplicateCardOrIntent() {
        var state = StatusIntegrationState(enabled: true)
        let first = assessment(at: base, qualifyingStart: base.addingTimeInterval(-120))
        let update1 = StatusIntegrationReducer.consume(assessment: first, at: base, state: &state)
        let update2 = StatusIntegrationReducer.consume(assessment: first, at: base, state: &state)
        let update3 = StatusIntegrationReducer.consume(assessment: first, at: base.addingTimeInterval(30), state: &state)
        XCTAssertEqual(update1.dueIntents.count, 1)
        XCTAssertEqual(update2.dueIntents.count, 0)
        XCTAssertEqual(update3.dueIntents.count, 0)
        XCTAssertNil(update2.startedEpisodeID)
        XCTAssertEqual(update2.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(state.engine.cards.count, 1)
        XCTAssertEqual(state.engine.notifications.count, 1)
    }

    func testStateRoundTripsAndDoesNotDuplicateAfterReload() throws {
        var state = StatusIntegrationState(enabled: true)
        let value = assessment(at: base, qualifyingStart: base.addingTimeInterval(-120))
        _ = StatusIntegrationReducer.consume(assessment: value, at: base, state: &state)
        let data = try HealthSyncJSON.encode(state)
        var restored = try HealthSyncJSON.decode(StatusIntegrationState.self, from: data)
        XCTAssertEqual(restored, state)
        let update = StatusIntegrationReducer.consume(assessment: value, at: base.addingTimeInterval(20), state: &restored)
        XCTAssertNil(update.startedEpisodeID)
        XCTAssertEqual(restored.engine.cards.count, 1)
        XCTAssertEqual(restored.engine.notifications.count, 1)
    }

    func testIneligibleOrNonObviousAssessmentDoesNotCreateCard() {
        var state = StatusIntegrationState(enabled: true)
        let ineligible = assessment(at: base, eligible: false)
        let u1 = StatusIntegrationReducer.consume(assessment: ineligible, at: base, state: &state)
        XCTAssertNil(u1.startedEpisodeID)
        XCTAssertTrue(state.engine.cards.isEmpty)
        XCTAssertTrue(u1.dueIntents.isEmpty)
        let mild = assessment(at: base.addingTimeInterval(60), status: .mildDeviation, eligible: true)
        let u2 = StatusIntegrationReducer.consume(assessment: mild, at: base.addingTimeInterval(60), state: &state)
        XCTAssertNil(u2.startedEpisodeID)
        XCTAssertTrue(state.engine.cards.isEmpty)
    }

    func testRecoveryEndsEventAndLaterDeviationStartsANewCard() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120), sampleID: "sample-1"),
            at: base, state: &state
        )
        // 011r-1：一次低分不能结束事件；须连续 15 分钟低于 60 分且有新采样支持。
        var end: StatusIntegrationUpdate?
        for step in 1...16 {
            let time = base.addingTimeInterval(Double(step) * 60)
            let sample = step >= 6 ? "sample-2" : "sample-1"
            let update = StatusIntegrationReducer.consume(
                assessment: assessment(at: time, status: .similar, eligible: false, sampleID: sample),
                at: time, state: &state
            )
            if step < 16 { XCTAssertNil(update.endedEpisodeID) }
            end = update
        }
        XCTAssertEqual(end?.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(end?.endedReason, .recovered)
        XCTAssertNil(state.tracker.activeEpisodeID)
        XCTAssertEqual(state.lastEndedEpisodeID, "deviation-episode-1")
        let later = base.addingTimeInterval(1_200)
        let again = StatusIntegrationReducer.consume(
            assessment: assessment(at: later, qualifyingStart: later.addingTimeInterval(-120), sampleID: "sample-3"),
            at: later, state: &state
        )
        XCTAssertEqual(again.startedEpisodeID, "deviation-episode-2")
        XCTAssertTrue(again.didRegisterNewCard)
        XCTAssertEqual(state.engine.cards.map(\.id), ["deviation-episode-1", "deviation-episode-2"])
    }

    func testRatingMakesCardLeaveOpenQueue() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(assessment: assessment(at: base), at: base, state: &state)
        XCTAssertNotNil(state.engine.nextCardToPresent())
        let ratingID = UUID()
        XCTAssertTrue(state.engine.recordRating(eventID: "deviation-episode-1", ratingID: ratingID, at: base.addingTimeInterval(10)))
        XCTAssertNil(state.engine.nextCardToPresent())
        XCTAssertEqual(state.engine.cards.first?.ratings.first?.ratingID, ratingID)
    }

    func testSingleSimilarAssessmentDoesNotEndOrCreateSecondEpisode() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, sampleID: "sample-1"), at: base, state: &state
        )
        let once = StatusIntegrationReducer.consume(
            assessment: assessment(at: base.addingTimeInterval(900), status: .similar, eligible: false, sampleID: "sample-1"),
            at: base.addingTimeInterval(900), state: &state
        )
        XCTAssertNil(once.endedEpisodeID, "时间流逝本身不能证明恢复：还没有新采样支持")
        XCTAssertEqual(state.tracker.activeEpisodeID, "deviation-episode-1")
        XCTAssertEqual(state.tracker.episodes.count, 1)
        XCTAssertFalse(once.didRegisterNewCard)
    }

    func testHRVOnlyJointAssessmentCreatesCardWithEvidenceBasedValidUntil() {
        let evidenceAt = base.addingTimeInterval(-30)
        let hrvOnly = DeviationAssessment(
            asOf: base,
            evaluationAsOf: base,
            policyVersion: "test-policy",
            status: .obviousDeviation,
            band: .obviousHigher,
            confidence: .standard,
            maturityPhase: .graded,
            maturitySource: .automatic,
            baselineVersionID: "hrv-baseline",
            selectedContext: nil,
            acuteMetricResults: [],
            qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [],
            qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: nil,
            latestHeartRateSampledAt: nil,
            requiredSampleCount: nil,
            requiredSpanSeconds: nil,
            confirmationBasis: .hrvOnly,
            supportingMetrics: [],
            isTriggerEligible: true,
            abstentionReason: nil,
            jointDecision: DeviationJointDecision(
                participatingMetrics: [.hrvSDNN],
                decisionSampleIDs: ["sdnn-1"],
                decisionBaselineVersionIDs: ["hrv-baseline"],
                latestEvidenceSampledAt: evidenceAt,
                conflictingMetrics: []
            )
        )
        var state = StatusIntegrationState(enabled: true)
        let update = StatusIntegrationReducer.consume(assessment: hrvOnly, at: base, state: &state)
        XCTAssertTrue(update.didRegisterNewCard)
        XCTAssertEqual(update.dueIntents.first?.trigger, .deviationInitial)
        XCTAssertEqual(state.engine.cards.first?.dataValidUntil, evidenceAt.addingTimeInterval(900))

        var conflictState = StatusIntegrationState(enabled: true)
        let conflict = DeviationAssessment(
            asOf: base,
            evaluationAsOf: base,
            policyVersion: "test-policy",
            status: .abstained,
            band: nil,
            confidence: .standard,
            maturityPhase: .graded,
            maturitySource: .automatic,
            baselineVersionID: nil,
            selectedContext: nil,
            acuteMetricResults: [],
            qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [],
            qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: nil,
            latestHeartRateSampledAt: nil,
            requiredSampleCount: nil,
            requiredSpanSeconds: nil,
            confirmationBasis: nil,
            supportingMetrics: [],
            isTriggerEligible: false,
            abstentionReason: .conflictingAcuteMetrics,
            jointDecision: DeviationJointDecision(
                participatingMetrics: [.heartRate, .hrvSDNN],
                decisionSampleIDs: ["hr-1", "sdnn-1"],
                decisionBaselineVersionIDs: ["hrv-baseline"],
                latestEvidenceSampledAt: evidenceAt,
                conflictingMetrics: [.heartRate, .hrvSDNN]
            )
        )
        let conflicted = StatusIntegrationReducer.consume(assessment: conflict, at: base, state: &conflictState)
        XCTAssertNil(conflicted.startedEpisodeID)
        XCTAssertTrue(conflictState.engine.cards.isEmpty)
        XCTAssertTrue(conflicted.dueIntents.isEmpty)
    }

    /// 011r-1：确认运动保留原事件与峰值、停该事件提醒并交回已排队的 intent；重复确认幂等，
    /// 确认前后连续偏离仍为同一事件，并且该事件开始至当前已知部分进入六条基线排除。
    func testMotionConfirmationRetractsQueuedIntentsAndIsIdempotent() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120)),
            at: base, state: &state
        )
        let intentIDs = state.engine.notifications
            .filter { $0.eventID == "deviation-episode-1" }.map(\.id)
        XCTAssertFalse(intentIDs.isEmpty)
        state.lastSystemScheduledIntentIDs = intentIDs
        let original = state.tracker.episodes[0]

        let confirmedAt = base.addingTimeInterval(120)
        let retracted = StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-1", at: confirmedAt, state: &state
        )
        XCTAssertEqual(Set(retracted), Set(intentIDs))
        XCTAssertTrue(state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertEqual(state.engine.cards.first?.status, .motionConfirmed)
        XCTAssertEqual(state.engine.cards.first?.motionConfirmedAt, confirmedAt)
        XCTAssertNil(state.engine.cards.first?.nextNotificationAt)
        XCTAssertEqual(state.engine.cards.first?.nextTrigger, nil)
        XCTAssertTrue(state.engine.cards.first?.ratings.isEmpty == true, "确认运动不得自动填写压力等级")
        let episode = state.tracker.episodes[0]
        XCTAssertEqual(episode.startedAt, original.startedAt)
        XCTAssertEqual(episode.motionConfirmedAt, confirmedAt)
        XCTAssertEqual(episode.peakScore, original.peakScore)
        XCTAssertEqual(episode.peakAt, original.peakAt)
        XCTAssertEqual(episode.band, original.band)
        XCTAssertEqual(state.tracker.activeEpisodeID, "deviation-episode-1")

        let beforeRepeat = state
        XCTAssertTrue(StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-1", at: confirmedAt.addingTimeInterval(10), state: &state
        ).isEmpty)
        XCTAssertEqual(state, beforeRepeat, "重复确认不得改确认时间、峰值或重建提醒")
        XCTAssertEqual(state.tracker.episodes.count, 1)
        XCTAssertTrue(StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-missing", at: confirmedAt, state: &state
        ).isEmpty)
        XCTAssertEqual(state, beforeRepeat)

        let later = confirmedAt.addingTimeInterval(60)
        let update = StatusIntegrationReducer.consume(
            assessment: assessment(at: later, qualifyingStart: base), at: later, state: &state
        )
        XCTAssertEqual(update.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(update.startedEpisodeID)
        XCTAssertTrue(update.dueIntents.isEmpty, "确认运动后同一事件不得重新提醒")
        XCTAssertEqual(state.engine.cards.count, 1)
        let exclusions = state.tracker.motionExclusions(asOf: later)
        XCTAssertEqual(exclusions.count, 1)
        XCTAssertEqual(exclusions.first?.kind, .confirmedExercise)
        XCTAssertEqual(exclusions.first?.start, base)
        XCTAssertEqual(exclusions.first?.end, Date.distantFuture, "未结束运动用固定远期上界保持刷新稳定")
        XCTAssertEqual(exclusions.first?.confirmedAt, confirmedAt)
        XCTAssertTrue(state.tracker.motionExclusions(asOf: confirmedAt.addingTimeInterval(-1)).isEmpty,
                      "确认前的历史回放不得穿越使用后来的确认")
    }

    /// 011r-1：手动结束活动事件停止后续提醒并固定结束时间；重复结束无副作用，
    /// 之后必须有新的独立明显偏离才建立新事件与新卡。
    func testManualEndRetractsQueuedIntentAndLaterDeviationStartsNewEpisode() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, sampleID: "sample-1"), at: base, state: &state
        )
        let intentIDs = state.engine.notifications
            .filter { $0.eventID == "deviation-episode-1" }.map(\.id)
        state.lastSystemScheduledIntentIDs = intentIDs
        let endedAt = base.addingTimeInterval(600)
        let retracted = StatusIntegrationReducer.endActiveEpisode(at: endedAt, state: &state)
        XCTAssertEqual(Set(retracted), Set(intentIDs))
        XCTAssertTrue(state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertNil(state.tracker.activeEpisodeID)
        XCTAssertEqual(state.lastEndedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(state.lastEndReason, .manual)
        XCTAssertEqual(state.engine.cards.first?.status, .manuallyEnded)
        XCTAssertNil(state.engine.cards.first?.nextNotificationAt)
        XCTAssertTrue(state.engine.cards.first?.ratings.isEmpty == true)
        XCTAssertEqual(state.tracker.episodes[0].closedAt, endedAt)
        XCTAssertEqual(state.tracker.episodes[0].endReason, .manual)
        XCTAssertEqual(state.tracker.motionExclusions(asOf: endedAt.addingTimeInterval(100)), [])

        let afterEnd = state
        XCTAssertTrue(StatusIntegrationReducer.endActiveEpisode(at: endedAt.addingTimeInterval(60), state: &state).isEmpty)
        XCTAssertEqual(state, afterEnd, "没有活动事件时手动结束不得改状态")
        XCTAssertTrue(StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-1", at: endedAt.addingTimeInterval(90), state: &state
        ).isEmpty, "手动结束后的已结束卡不得再确认运动")
        XCTAssertEqual(state, afterEnd, "已结束事件确认失败时不得单独改 tracker")

        let later = endedAt.addingTimeInterval(300)
        let update = StatusIntegrationReducer.consume(
            assessment: assessment(at: later, qualifyingStart: later.addingTimeInterval(-120), sampleID: "sample-2"),
            at: later, state: &state
        )
        XCTAssertEqual(update.startedEpisodeID, "deviation-episode-2")
        XCTAssertTrue(update.didRegisterNewCard)
        XCTAssertEqual(state.engine.cards.map(\.id), ["deviation-episode-1", "deviation-episode-2"])
        XCTAssertEqual(state.engine.cards.last?.status, .awaitingRating)
    }

    /// 011r-1：跨评分版本旧活动事件必须冻结旧卡、撤回已排队 intent；当前只留旧记录，
    /// 不登记新卡，旧证据也不能在同一轮被改写成新规则事件。
    func testRuleVersionChangeFreezesOldActiveEpisodeAndRetractsQueuedIntent() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120), sampleID: "sample-1", policyVersion: "old-score-policy"),
            at: base,
            state: &state
        )
        let oldBefore = state.tracker.episodes[0]
        let oldIntentIDs = state.engine.notifications.filter { $0.eventID == oldBefore.id }.map(\.id)
        XCTAssertFalse(oldIntentIDs.isEmpty)
        state.lastSystemScheduledIntentIDs = oldIntentIDs
        let boundaryAt = base.addingTimeInterval(60)
        let update = StatusIntegrationReducer.consume(
            assessment: assessment(at: boundaryAt, qualifyingStart: base, sampleID: "sample-1"),
            at: boundaryAt,
            state: &state
        )
        XCTAssertEqual(update.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(update.endedReason, .ruleChanged)
        XCTAssertNil(update.startedEpisodeID)
        XCTAssertFalse(update.didRegisterNewCard)
        XCTAssertEqual(Set(update.retractedIntentIDs), Set(oldIntentIDs))
        XCTAssertTrue(state.lastSystemScheduledIntentIDs.isEmpty)
        XCTAssertTrue(update.dueIntents.isEmpty)
        XCTAssertNil(state.tracker.activeEpisodeID)
        XCTAssertEqual(state.lastEndedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(state.lastEndReason, .ruleChanged)
        XCTAssertEqual(state.tracker.lastEndedAt, boundaryAt)
        let frozen = state.tracker.episodes[0]
        XCTAssertEqual(frozen.closedAt, boundaryAt)
        XCTAssertEqual(frozen.endReason, .ruleChanged)
        XCTAssertEqual(frozen.startedAt, oldBefore.startedAt)
        XCTAssertEqual(frozen.peakScore, oldBefore.peakScore)
        XCTAssertEqual(frozen.qualifyingSampleIDs, oldBefore.qualifyingSampleIDs)
        let oldCard = state.engine.cards.first { $0.id == "deviation-episode-1" }
        XCTAssertEqual(oldCard?.status, .archived)
        XCTAssertEqual(oldCard?.archiveReason, .ruleChanged)
        XCTAssertNil(oldCard?.nextNotificationAt)
        XCTAssertNil(oldCard?.nextTrigger)
        XCTAssertEqual(state.engine.cards.count, 1, "旧卡保留历史，不新建新规则卡")
        XCTAssertNotNil(state.engine.notifications.first { $0.id == oldIntentIDs[0] }, "既有通知历史不被抹除")
        let beforeConfirm = state
        XCTAssertTrue(StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-1", at: boundaryAt.addingTimeInterval(10), state: &state
        ).isEmpty, "规则变更已归档的旧卡不得再确认运动")
        XCTAssertEqual(state, beforeConfirm, "归档卡确认失败不得只改 tracker 的确认时间")
        XCTAssertNil(state.tracker.episodes[0].motionConfirmedAt)
    }

    /// DEF-011-018：已恢复的终态事件即使卡还停在 awaitingRating，也不能由事件 ID
    /// 再次确认运动；必须返回空 intent，且 tracker/卡/重试/已排通知全部不变。
    func testRecoveredTerminalEpisodeRejectsMotionConfirmationWithNoSideEffects() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120), sampleID: "sample-1"),
            at: base, state: &state
        )
        for step in 1...16 {
            let time = base.addingTimeInterval(Double(step) * 60)
            let sample = step >= 6 ? "sample-2" : "sample-1"
            _ = StatusIntegrationReducer.consume(
                assessment: assessment(at: time, status: .similar, eligible: false, sampleID: sample),
                at: time, state: &state
            )
        }
        XCTAssertNil(state.tracker.activeEpisodeID)
        XCTAssertEqual(state.tracker.episodes[0].endReason, .recovered)
        XCTAssertEqual(state.engine.cards.first?.status, .awaitingRating, "恢复本身不改卡；运动确认必须仍被拒绝")
        let retryBefore = state.engine.cards.first?.nextNotificationAt
        XCTAssertNotNil(retryBefore, "恢复后旧卡的重试仍在，但不应被确认运动清掉")
        state.lastSystemScheduledIntentIDs = state.engine.notifications
            .filter { $0.eventID == "deviation-episode-1" }.map(\.id)
        let before = state
        let returned = StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-1", at: base.addingTimeInterval(970), state: &state
        )
        XCTAssertTrue(returned.isEmpty, "已恢复终态不得返回需要从系统撤销的 intent")
        XCTAssertEqual(state, before, "已恢复终态确认失败必须保持 tracker 与卡的全部状态不变")
        XCTAssertNil(state.tracker.episodes[0].motionConfirmedAt)
        XCTAssertTrue(state.tracker.motionExclusions(asOf: base.addingTimeInterval(10_000)).isEmpty)
        XCTAssertEqual(state.engine.cards.first?.status, .awaitingRating)
        XCTAssertEqual(state.engine.cards.first?.nextNotificationAt, retryBefore)
        XCTAssertEqual(state.lastSystemScheduledIntentIDs, before.lastSystemScheduledIntentIDs)
    }

    /// DEF-011-018：tracker 仍是活动事件、但卡已归档的终态组合也必须整笔失败，
    /// 不能先把确认时间写进 tracker 才在 engine 失败。
    func testArchivedCardRejectsMotionConfirmationAtomically() {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(assessment: assessment(at: base), at: base, state: &state)
        let intentIDs = state.engine.notifications.map(\.id)
        state.lastSystemScheduledIntentIDs = intentIDs
        let archivedAt = base.addingTimeInterval(60)
        XCTAssertTrue(state.engine.archive(eventID: "deviation-episode-1", at: archivedAt))
        let before = state
        let returned = StatusIntegrationReducer.confirmMotion(
            eventID: "deviation-episode-1", at: archivedAt.addingTimeInterval(10), state: &state
        )
        XCTAssertTrue(returned.isEmpty)
        XCTAssertEqual(state, before, "已归档卡确认失败不得只改 tracker 的确认时间")
        XCTAssertNil(state.tracker.episodes[0].motionConfirmedAt)
        XCTAssertTrue(state.tracker.motionExclusions(asOf: archivedAt.addingTimeInterval(20)).isEmpty)
        XCTAssertEqual(state.engine.cards.first?.status, .archived)
        XCTAssertEqual(state.lastSystemScheduledIntentIDs, intentIDs)
    }

    /// DEF-011-021：011s 旧状态没有最新样本水位。解码时必须从 schema 1 迁移，
    /// 保留历史事件；升级后第一次评估只补种，旧的新鲜样本不能误开事件，
    /// 之后新的独立新鲜样本仍能正常开启新事件与新卡。
    func testLegacySchema1StateSeedsSampleWatermarkAndNeedsAnotherNewSample() throws {
        var state = StatusIntegrationState(enabled: true)
        _ = StatusIntegrationReducer.consume(
            assessment: assessment(at: base, qualifyingStart: base.addingTimeInterval(-120), sampleID: "legacy-1",
                                   scoreReport: scoreReport(at: base, score: 86, sampleID: "legacy-1")),
            at: base, state: &state
        )
        for step in 1...16 {
            let time = base.addingTimeInterval(Double(step) * 60)
            let sample = step >= 6 ? "legacy-2" : "legacy-1"
            _ = StatusIntegrationReducer.consume(
                assessment: assessment(at: time, status: .similar, eligible: false, sampleID: sample,
                                       scoreReport: scoreReport(at: time, score: 40, sampleID: sample)),
                at: time, state: &state
            )
        }
        XCTAssertNil(state.tracker.activeEpisodeID)
        XCTAssertEqual(state.tracker.episodes.count, 1)
        let legacyData = try legacy011sStateData(from: state)
        var restored = try HealthSyncJSON.decode(StatusIntegrationState.self, from: legacyData)
        XCTAssertEqual(restored.schemaVersion, StatusIntegrationState.currentSchemaVersion)
        XCTAssertEqual(restored.schemaVersion, 2, "schema 1 旧状态解码时必须迁移到当前版本")
        XCTAssertEqual(restored.tracker.episodes.count, 1, "历史事件必须保留")
        XCTAssertEqual(restored.tracker.episodes[0].id, "deviation-episode-1")
        XCTAssertEqual(restored.tracker.episodes[0].closedAt, base.addingTimeInterval(960))
        XCTAssertEqual(restored.tracker.episodes[0].endReason, .recovered)
        XCTAssertNil(restored.tracker.latestSeenMetricSampleIDs)
        XCTAssertEqual(restored.tracker.legacySampleWatermarkSeedPending, true)
        XCTAssertEqual(restored.tracker.lastEndedAt, base.addingTimeInterval(960),
                       "旧状态缺少 lastEndedAt 时用历史结束时间补回")
        XCTAssertEqual(restored.engine.cards.count, 1)

        let oldSample = "tester-preexisting-fresh-1"
        let oldTime = base.addingTimeInterval(1_200)
        let oldAssessment = assessment(
            at: oldTime, qualifyingStart: oldTime.addingTimeInterval(-120), sampleID: oldSample,
            scoreReport: scoreReport(at: oldTime, score: 100, sampleID: oldSample)
        )
        let oldUpdate = StatusIntegrationReducer.consume(assessment: oldAssessment, at: oldTime, state: &restored)
        XCTAssertNil(oldUpdate.startedEpisodeID, "旧状态升级后第一次评估只能补种，不能用已有新鲜样本新开事件")
        XCTAssertFalse(oldUpdate.didRegisterNewCard)
        XCTAssertFalse(oldUpdate.dueIntents.contains { $0.eventID == "deviation-episode-2" })
        XCTAssertEqual(restored.tracker.episodes.count, 1)
        XCTAssertEqual(restored.engine.cards.count, 1)
        XCTAssertEqual(restored.tracker.latestSeenMetricSampleIDs?[BaselineMetric.heartRate.rawValue], oldSample)
        XCTAssertNil(restored.tracker.legacySampleWatermarkSeedPending, "第一次看到样本后补种已完成")

        let repeatedOld = StatusIntegrationReducer.consume(
            assessment: oldAssessment, at: oldTime.addingTimeInterval(30), state: &restored
        )
        XCTAssertNil(repeatedOld.startedEpisodeID, "已补种的旧样本重评仍不得开事件")
        XCTAssertFalse(repeatedOld.didRegisterNewCard)
        XCTAssertEqual(restored.tracker.episodes.count, 1)

        let newSample = "tester-new-fresh-2"
        let newTime = oldTime.addingTimeInterval(60)
        let newUpdate = StatusIntegrationReducer.consume(
            assessment: assessment(at: newTime, qualifyingStart: newTime.addingTimeInterval(-120), sampleID: newSample,
                                   scoreReport: scoreReport(at: newTime, score: 100, sampleID: newSample)),
            at: newTime, state: &restored
        )
        XCTAssertEqual(newUpdate.startedEpisodeID, "deviation-episode-2")
        XCTAssertTrue(newUpdate.didRegisterNewCard)
        XCTAssertEqual(restored.tracker.episodes.count, 2)
        XCTAssertEqual(restored.engine.cards.count, 2)
        XCTAssertEqual(restored.tracker.activeEpisodeID, "deviation-episode-2")
        XCTAssertTrue(newUpdate.dueIntents.contains { $0.eventID == "deviation-episode-2" })
    }

    /// DEF-011-021：迁移只处理 schema 1；更高版本必须原样保留，供加载层拒绝且不覆盖原文件。
    func testHigherSchemaVersionDecodesUnchangedWithoutLegacyMigration() throws {
        var state = StatusIntegrationState(enabled: true)
        state.schemaVersion = 99
        let data = try HealthSyncJSON.encode(state)
        let restored = try HealthSyncJSON.decode(StatusIntegrationState.self, from: data)
        XCTAssertEqual(restored.schemaVersion, 99)
        XCTAssertNil(restored.tracker.legacySampleWatermarkSeedPending)
    }

    /// DEF-011-021：旧 schema 即使还没有历史事件，也可能已经评估过样本；首次评估同样
    /// 只能补种，不能把升级前已有的新鲜样本误当新采样开启首个事件。
    func testLegacySchema1StateWithoutHistoryStillSeedsBeforeFirstAssessment() throws {
        var legacy = StatusIntegrationState(enabled: true)
        legacy.schemaVersion = 1
        let data = try HealthSyncJSON.encode(legacy)
        var restored = try HealthSyncJSON.decode(StatusIntegrationState.self, from: data)
        XCTAssertEqual(restored.schemaVersion, StatusIntegrationState.currentSchemaVersion)
        XCTAssertEqual(restored.tracker.legacySampleWatermarkSeedPending, true)
        XCTAssertTrue(restored.tracker.episodes.isEmpty)

        let oldTime = base.addingTimeInterval(60)
        let oldUpdate = StatusIntegrationReducer.consume(
            assessment: assessment(at: oldTime, qualifyingStart: base, sampleID: "legacy-empty-old",
                                   scoreReport: scoreReport(at: oldTime, score: 100, sampleID: "legacy-empty-old")),
            at: oldTime, state: &restored
        )
        XCTAssertNil(oldUpdate.startedEpisodeID)
        XCTAssertTrue(restored.tracker.episodes.isEmpty)
        XCTAssertTrue(restored.engine.cards.isEmpty)
        XCTAssertEqual(restored.tracker.latestSeenMetricSampleIDs?[BaselineMetric.heartRate.rawValue], "legacy-empty-old")
        XCTAssertNil(restored.tracker.legacySampleWatermarkSeedPending)

        let newTime = oldTime.addingTimeInterval(60)
        let newUpdate = StatusIntegrationReducer.consume(
            assessment: assessment(at: newTime, qualifyingStart: oldTime, sampleID: "legacy-empty-new",
                                   scoreReport: scoreReport(at: newTime, score: 100, sampleID: "legacy-empty-new")),
            at: newTime, state: &restored
        )
        XCTAssertEqual(newUpdate.startedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(restored.tracker.episodes.count, 1)
        XCTAssertEqual(restored.engine.cards.count, 1)
    }
}
