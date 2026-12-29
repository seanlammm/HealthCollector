import XCTest
@testable import HealthSyncCore

final class DeviationEpisodeTrackerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func assessment(
        at time: Date,
        score: Double?,
        sampleIDs: [String],
        direction: DeviationScoreDirection = .higher,
        sampleTime: Date? = nil,
        policyVersion: String = "011r1-composite-score-v1",
        hasBaseline: Bool = true
    ) -> DeviationAssessment {
        let evidenceAt = sampleTime ?? time
        let band: BaselineBand?
        let status: DeviationStatus
        if let score {
            switch DeviationScoreBand.band(forScore: score) {
            case .similar:
                band = .similar; status = .similar
            case .mild:
                band = direction == .lower ? .mildLower : .mildHigher; status = .mildDeviation
            case .obvious:
                band = direction == .lower ? .obviousLower : .obviousHigher; status = .obviousDeviation
            }
        } else {
            band = nil; status = .abstained
        }
        let report: DeviationScoreAssessment? = hasBaseline ? score.map { value in
            let metricResults: [DeviationScoreMetricResult] = sampleIDs.last.map { sampleID in
                [DeviationScoreMetricResult(
                    metric: .heartRate,
                    freshSampleCount: 1,
                    latestSampleID: sampleID,
                    latestValue: 80,
                    latestSampledAt: evidenceAt,
                    ageSeconds: max(0, time.timeIntervalSince(evidenceAt)),
                    decayFactor: 1,
                    isFresh: time.timeIntervalSince(evidenceAt) <= 14_400,
                    unavailableReason: nil,
                    periods: [],
                    availablePeriodWeightSum: 0.5,
                    completeness: 0.5,
                    periodScore: value,
                    band: DeviationScoreBand.band(forScore: value),
                    direction: direction,
                    baseWeight: 0.4,
                    effectiveWeight: 0.4,
                    normalizedWeight: 0.4,
                    contribution: value * 0.4
                )]
            } ?? []
            return DeviationScoreAssessment(
                asOf: time,
                timeZoneIdentifier: "UTC",
                policy: .candidateV1,
                metricResults: metricResults,
                score: value,
                band: DeviationScoreBand.band(forScore: value),
                direction: direction,
                availableMetrics: [.heartRate],
                totalEffectiveWeight: 0.4,
                unavailableReason: nil,
                participantSampleIDs: sampleIDs,
                participantWindowIDs: [],
                excludedObservationCount: 0
            )
        } : insufficientBaselineReport(at: time, direction: direction, sampleID: sampleIDs.last, evidenceAt: evidenceAt)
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
            qualifyingRunStartAt: nil,
            latestHeartRateSampledAt: evidenceAt,
            requiredSampleCount: nil,
            requiredSpanSeconds: nil,
            confirmationBasis: status == .abstained ? nil : .heartRateOnly,
            supportingMetrics: status == .abstained ? [] : [.heartRate],
            isTriggerEligible: status == .obviousDeviation,
            abstentionReason: status == .abstained ? .insufficientScoreBaseline : nil,
            jointDecision: sampleIDs.isEmpty ? nil : DeviationJointDecision(
                participatingMetrics: [.heartRate],
                decisionSampleIDs: sampleIDs,
                decisionBaselineVersionIDs: ["window-1"],
                latestEvidenceSampledAt: evidenceAt,
                conflictingMetrics: []
            ),
            acuteFreshnessSeconds: 14_400,
            scoreReport: report
        )
    }

    /// 011r-3 复核补充：新鲜读数但没有可用基线时，评分报告仍存在且 isFresh，
    /// 但 periodScore/effectiveWeight 为空、status 为证据不足，不能作为有效判定证据。
    private func insufficientBaselineReport(
        at time: Date,
        direction: DeviationScoreDirection,
        sampleID: String?,
        evidenceAt: Date
    ) -> DeviationScoreAssessment {
        let metricResults = sampleID.map { id in
            [DeviationScoreMetricResult(
                metric: .heartRate, freshSampleCount: 1, latestSampleID: id, latestValue: 80,
                latestSampledAt: evidenceAt, ageSeconds: max(0, time.timeIntervalSince(evidenceAt)),
                decayFactor: 1, isFresh: time.timeIntervalSince(evidenceAt) <= 14_400,
                unavailableReason: .insufficientBaseline, periods: [], availablePeriodWeightSum: 0,
                completeness: 0, periodScore: nil, band: nil, direction: direction,
                baseWeight: 0.4, effectiveWeight: nil, normalizedWeight: nil, contribution: nil
            )]
        } ?? []
        return DeviationScoreAssessment(
            asOf: time, timeZoneIdentifier: "UTC", policy: .candidateV1,
            metricResults: metricResults, score: nil, band: nil, direction: direction,
            availableMetrics: [], totalEffectiveWeight: 0, unavailableReason: .insufficientBaseline,
            participantSampleIDs: [], participantWindowIDs: [], excludedObservationCount: 0
        )
    }

    private func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    func testMildAndDirectionChangeContinueTheSameEpisode() {
        var tracker = DeviationEpisodeTracker()
        let first = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        XCTAssertEqual(first.startedEpisodeID, "deviation-episode-1")
        let mild = tracker.consume(assessment(at: at(60), score: 65, sampleIDs: ["s2"]))
        XCTAssertEqual(mild.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(mild.endedEpisodeID)
        let flipped = tracker.consume(assessment(at: at(120), score: 88, sampleIDs: ["s3"], direction: .lower))
        XCTAssertEqual(flipped.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(flipped.startedEpisodeID)
        XCTAssertEqual(tracker.episodes.count, 1)
        let episode = tracker.episodes[0]
        XCTAssertEqual(episode.startedAt, base, "事件开始时间始终是首达 80 分的原始判定时间")
        XCTAssertEqual(episode.lastQualifyingAt, at(120))
        XCTAssertEqual(Set(episode.qualifyingSampleIDs), Set(["s1", "s2", "s3"]))
        XCTAssertNil(episode.closedAt)
    }

    func testAbstainedDoesNotCloseEpisodeOrStitchRecovery() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        for step in 1...8 {
            let change = tracker.consume(assessment(at: at(Double(step) * 60), score: 40, sampleIDs: ["s2"]))
            XCTAssertEqual(change.continuedEpisodeID, "deviation-episode-1")
        }
        let gap = tracker.consume(assessment(at: at(540), score: nil, sampleIDs: []))
        XCTAssertEqual(gap.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(gap.endedEpisodeID, "证据不足不能当成恢复")
        XCTAssertNil(tracker.recovery)
        let restart = tracker.consume(assessment(at: at(600), score: 40, sampleIDs: ["s2"]))
        XCTAssertNil(restart.endedEpisodeID)
        XCTAssertEqual(tracker.recovery?.startedAt, at(600))
        XCTAssertNotNil(tracker.activeEpisodeID)
    }

    func testRecoveryEndsAfter15MinutesWithNewSampleSupport() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        var ended: DeviationEpisodeChange?
        for step in 1...16 {
            let sample = step >= 6 ? "s2" : "s1"
            let change = tracker.consume(assessment(at: at(Double(step) * 60), score: 40, sampleIDs: [sample]))
            if step < 16 { XCTAssertNil(change.endedEpisodeID, "step \(step)") }
            ended = change
        }
        XCTAssertEqual(ended?.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(ended?.endReason, .recovered)
        XCTAssertNil(tracker.activeEpisodeID)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(960), "首次低分 +60s 起满 900s")
        XCTAssertEqual(tracker.episodes[0].endReason, .recovered)
    }

    func testRecoveryWithoutNewSampleNeverEnds() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        for step in 1...30 {
            let change = tracker.consume(assessment(at: at(Double(step) * 60), score: 40, sampleIDs: ["s1"]))
            XCTAssertNil(change.endedEpisodeID, "仅时间流逝没有新采样不能证明恢复")
        }
        XCTAssertEqual(tracker.activeEpisodeID, "deviation-episode-1")
    }

    func testReaching60ResetsTheRecoveryTimer() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        for step in 1...5 {
            _ = tracker.consume(assessment(at: at(Double(step) * 60), score: 40, sampleIDs: ["s2"]))
        }
        let mild = tracker.consume(assessment(at: at(360), score: 60, sampleIDs: ["s3"]))
        XCTAssertNil(mild.endedEpisodeID, "达到 60 分即中断恢复计时")
        XCTAssertNil(tracker.recovery)
        let newStart = tracker.consume(assessment(at: at(420), score: 40, sampleIDs: ["s4"]))
        XCTAssertNil(newStart.endedEpisodeID)
        XCTAssertEqual(tracker.recovery?.startedAt, at(420))
        for step in 1...13 {
            let change = tracker.consume(assessment(at: at(420 + Double(step) * 60), score: 40, sampleIDs: ["s4"]))
            XCTAssertNil(change.endedEpisodeID)
        }
        let final = tracker.consume(assessment(at: at(420 + 14 * 60), score: 40, sampleIDs: ["s4"]))
        XCTAssertNil(final.endedEpisodeID, "还没有新采样，不得在 15 分钟整点结束")
        let withNewSample = tracker.consume(assessment(at: at(420 + 15 * 60), score: 40, sampleIDs: ["s5"]))
        XCTAssertEqual(withNewSample.endedEpisodeID, "deviation-episode-1")
    }

    /// 011r-3：评估间隔超过 5 分钟不再单独重置；有连续有效证据覆盖时保留原观察起点。
    func testRecoveryGapOverFiveMinutesDoesNotResetWhileEvidenceRemainsValid() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        let first = tracker.consume(assessment(at: at(60), score: 40, sampleIDs: ["s2"]))
        XCTAssertNil(first.endedEpisodeID)
        XCTAssertEqual(tracker.recovery?.startedAt, at(60))
        let afterGap = tracker.consume(assessment(at: at(400), score: 40, sampleIDs: ["s2"]))
        XCTAssertNil(afterGap.endedEpisodeID, "证据仍新鲜，不能仅因评估间隔大于 5 分钟重置恢复观察")
        XCTAssertEqual(tracker.recovery?.startedAt, at(60))
        XCTAssertEqual(tracker.evidenceValidUntil, at(60 + 14_400))
        let finished = tracker.consume(assessment(at: at(960), score: 40, sampleIDs: ["s3"]))
        XCTAssertEqual(finished.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(finished.endReason, .recovered)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(960), "从 at(60) 观察起点连续覆盖满 900 秒，不以最后一次评估重新计时")
    }

    func testManualEndAndNewSampleNeededBeforeANewEpisode() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        let ended = tracker.endActiveEpisode(at: at(100))
        XCTAssertEqual(ended.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(ended.endReason, .manual)
        XCTAssertNil(tracker.activeEpisodeID)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(100))
        XCTAssertEqual(tracker.episodes[0].endReason, .manual)
        // 结束前就采集的旧证据不能立即重开事件。
        let stale = tracker.consume(assessment(at: at(150), score: 88, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertNil(stale.startedEpisodeID)
        let fresh = tracker.consume(assessment(at: at(200), score: 88, sampleIDs: ["s2"]))
        XCTAssertEqual(fresh.startedEpisodeID, "deviation-episode-2")
    }

    func testConfirmMotionIsIdempotentAndExclusionUsesFirstJudgmentTime() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 72, sampleIDs: ["s1"]))
        XCTAssertNil(tracker.activeEpisodeID, "轻微偏离不建事件")
        let started = tracker.consume(assessment(at: at(300), score: 86, sampleIDs: ["s2"]))
        XCTAssertEqual(started.startedEpisodeID, "deviation-episode-1")
        XCTAssertTrue(tracker.confirmMotion(at: at(420)))
        XCTAssertFalse(tracker.confirmMotion(at: at(500)), "重复点击不得重复确认或改动开始时间")
        let episode = tracker.episodes[0]
        XCTAssertTrue(episode.isMotion)
        XCTAssertEqual(episode.motionConfirmedAt, at(420))
        XCTAssertEqual(episode.motionStartAt, at(300), "运动起点 = 首次达到 80 分的判定时间")
        XCTAssertEqual(episode.startedAt, at(300))
        XCTAssertTrue(tracker.motionExclusions(asOf: at(419)).isEmpty, "确认前的历史不能穿越使用后来的确认")
        let open = tracker.motionExclusions(asOf: at(600))
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual(open.first?.kind, .confirmedExercise)
        XCTAssertEqual(open.first?.start, at(300))
        XCTAssertEqual(open.first?.end, Date.distantFuture, "未结束时用固定远期上界，避免每次刷新 asOf 被误判为输入变化")
        XCTAssertEqual(open.first?.confirmedAt, at(420))
        _ = tracker.endActiveEpisode(at: at(900))
        XCTAssertEqual(tracker.motionExclusions(asOf: at(2000)).first?.end, at(900), "结束后固定区间")
        XCTAssertEqual(tracker.episodes[0].durationSeconds(asOf: at(2000)), 600)
    }

    /// DEF-011-018：已恢复的终态事件不能再用显式事件 ID 确认运动，
    /// 失败不得写 motionConfirmedAt 或新增运动排除。
    func testRecoveredTerminalEpisodeRejectsMotionConfirmationWithoutStateChange() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        for step in 1...16 {
            _ = tracker.consume(assessment(at: at(Double(step) * 60), score: 40, sampleIDs: [step >= 6 ? "s2" : "s1"]))
        }
        XCTAssertNil(tracker.activeEpisodeID)
        XCTAssertEqual(tracker.episodes[0].endReason, .recovered)
        let before = tracker
        XCTAssertFalse(tracker.confirmMotion(episodeID: "deviation-episode-1", at: at(1_020)))
        XCTAssertEqual(tracker, before, "已恢复终态确认失败不得改确认时间、观测时间或任何状态")
        XCTAssertNil(tracker.episodes[0].motionConfirmedAt)
        XCTAssertTrue(tracker.motionExclusions(asOf: at(10_000)).isEmpty)
        XCTAssertFalse(tracker.confirmMotion(at: at(1_020)))
        XCTAssertEqual(tracker, before)
    }

    /// 同一新鲜样本因权重或其他重算条件变化越线，不能凭同一证据新开事件；重启后仍保持水位。
    func testOnlyNewFreshSampleCanStartAfterEarlierNonTriggeringScore() throws {
        var tracker = DeviationEpisodeTracker()
        XCTAssertNil(tracker.consume(assessment(at: base, score: 40, sampleIDs: ["s1"], sampleTime: base)).startedEpisodeID)
        let sameSample = tracker.consume(assessment(at: at(60), score: 88, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertNil(sameSample.startedEpisodeID, "没有新样本时同一样本由低分变高分不能新开事件")
        XCTAssertNil(tracker.activeEpisodeID)
        let saved = try HealthSyncJSON.encode(tracker)
        var restored = try HealthSyncJSON.decode(DeviationEpisodeTracker.self, from: saved)
        XCTAssertNil(restored.consume(assessment(at: at(120), score: 88, sampleIDs: ["s1"], sampleTime: base)).startedEpisodeID)
        let newSample = restored.consume(assessment(at: at(180), score: 88, sampleIDs: ["s2"], sampleTime: at(180)))
        XCTAssertEqual(newSample.startedEpisodeID, "deviation-episode-1")
    }

    /// 单纯过期后旧样本越线仍不得触发，直到新采样也达到明显偏离才建立事件。
    func testExpiredLatestSampleCrossingThresholdDoesNotStartEpisode() {
        var tracker = DeviationEpisodeTracker()
        XCTAssertNil(tracker.consume(assessment(at: base, score: 40, sampleIDs: ["s1"], sampleTime: base)).startedEpisodeID)
        let expired = tracker.consume(assessment(at: at(15_000), score: 88, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertNil(expired.startedEpisodeID, "仅过期后越过 80 分不能使用旧样本开新事件")
        XCTAssertNil(tracker.activeEpisodeID)
        let fresh = tracker.consume(assessment(at: at(15_060), score: 88, sampleIDs: ["s2"], sampleTime: at(15_060)))
        XCTAssertEqual(fresh.startedEpisodeID, "deviation-episode-1")
    }

    /// 恢复结束后，刚用于结束事件的样本不能再次开事件；必须有下一个未见新鲜样本。
    func testRecoveredEpisodeDoesNotReopenFromSameSeenSample() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        for step in 1...16 {
            let time = at(Double(step) * 60)
            let change = tracker.consume(assessment(at: time, score: 40, sampleIDs: [step >= 6 ? "s2" : "s1"]))
            if step == 16 { XCTAssertEqual(change.endedEpisodeID, "deviation-episode-1") }
        }
        XCTAssertNil(tracker.activeEpisodeID)
        let same = tracker.consume(assessment(at: at(1020), score: 86, sampleIDs: ["s2"], sampleTime: at(960)))
        XCTAssertNil(same.startedEpisodeID, "恢复后同一已见样本不能凭重算再次触发")
        let next = tracker.consume(assessment(at: at(1080), score: 86, sampleIDs: ["s3"], sampleTime: at(1080)))
        XCTAssertEqual(next.startedEpisodeID, "deviation-episode-2")
    }

    func testPeakScoreAndFullMotionScenarioFromHandoverExample() {
        var tracker = DeviationEpisodeTracker()
        // 12:05 为 72 分（轻微，不建事件）；12:10 为 86 分首次异常。
        let noon = base
        XCTAssertNil(tracker.consume(assessment(at: noon.addingTimeInterval(-300), score: 72, sampleIDs: ["s0"])).startedEpisodeID)
        let start = tracker.consume(assessment(at: noon, score: 86, sampleIDs: ["s1"]))
        XCTAssertEqual(start.startedEpisodeID, "deviation-episode-1")
        XCTAssertTrue(tracker.confirmMotion(at: noon.addingTimeInterval(120)))
        let afterMild = tracker.consume(assessment(at: noon.addingTimeInterval(600), score: 78, sampleIDs: ["s2"]))
        XCTAssertEqual(afterMild.continuedEpisodeID, "deviation-episode-1")
        let peak = tracker.consume(assessment(at: noon.addingTimeInterval(900), score: 93, sampleIDs: ["s3"]))
        XCTAssertEqual(peak.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(peak.startedEpisodeID)
        let episode = tracker.episodes[0]
        XCTAssertEqual(tracker.episodes.count, 1)
        XCTAssertEqual(episode.startedAt, noon)
        XCTAssertEqual(episode.peakScore, 93)
        XCTAssertEqual(episode.peakAt, noon.addingTimeInterval(900))
        XCTAssertEqual(episode.motionConfirmedAt, noon.addingTimeInterval(120))
        XCTAssertEqual(episode.motionStartAt, noon)
    }

    func testTrackerStateRoundTripsAcrossRestart() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"]))
        _ = tracker.confirmMotion(at: at(60))
        for step in 1...6 {
            _ = tracker.consume(assessment(at: at(Double(step) * 60), score: 40, sampleIDs: ["s2"]))
        }
        let data = try HealthSyncJSON.encode(tracker)
        var restored = try HealthSyncJSON.decode(DeviationEpisodeTracker.self, from: data)
        XCTAssertEqual(restored, tracker)
        XCTAssertNotNil(restored.recovery)
        XCTAssertTrue(restored.confirmMotion(at: at(400)) == false, "重启后重复确认仍幂等")
        XCTAssertEqual(restored.episodes.count, 1)
    }

    /// 011s 旧活动事件（持久化时没有 scorePolicyVersion 字段）升级后不得被 011r-1 续写：
    /// 按当前判定时点冻结、清恢复观察，只把新规则的样本水位补种；必须再有新新鲜样本才新建事件。
    func testLegacyActiveEpisodeFreezesAtScoreRuleBoundaryAndNeedsNewSample() throws {
        var tracker = DeviationEpisodeTracker()
        let oldPolicy = "011s-joint-hr-hrv-v1"
        XCTAssertEqual(
            tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], policyVersion: oldPolicy)).startedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertNil(
            tracker.consume(assessment(at: at(30), score: 40, sampleIDs: ["s1"], sampleTime: base, policyVersion: oldPolicy)).startedEpisodeID
        )
        XCTAssertNotNil(tracker.recovery)
        // 模拟旧版本已落盘的文件：旧字段不存在，解码得到 nil。
        let legacyData = try HealthSyncJSON.encode(tracker)
        var legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        var legacyEpisodes = try XCTUnwrap(legacyObject["episodes"] as? [[String: Any]])
        legacyEpisodes[0].removeValue(forKey: "scorePolicyVersion")
        legacyObject["episodes"] = legacyEpisodes
        let legacyWithoutField = try JSONSerialization.data(withJSONObject: legacyObject)
        var restored = try HealthSyncJSON.decode(DeviationEpisodeTracker.self, from: legacyWithoutField)
        XCTAssertNil(restored.episodes[0].scorePolicyVersion)
        let before = restored.episodes[0]

        let boundaryAt = at(60)
        let boundary = restored.consume(assessment(at: boundaryAt, score: 93, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(boundary.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(boundary.endReason, .ruleChanged)
        XCTAssertNil(boundary.startedEpisodeID, "切规则当轮不能拿旧水位重建新事件")
        XCTAssertNil(restored.activeEpisodeID)
        XCTAssertNil(restored.recovery, "旧规则的恢复观察不能带入新规则")
        XCTAssertEqual(restored.lastEndedAt, boundaryAt)
        XCTAssertEqual(restored.episodes.count, 1)
        let frozen = restored.episodes[0]
        XCTAssertEqual(frozen.scorePolicyVersion, nil, "旧事件的原始规则身份仍为旧状态，不伪造为当前版本")
        XCTAssertEqual(frozen.closedAt, boundaryAt)
        XCTAssertEqual(frozen.endReason, .ruleChanged)
        XCTAssertEqual(frozen.startedAt, before.startedAt)
        XCTAssertEqual(frozen.confirmedAt, before.confirmedAt)
        XCTAssertEqual(frozen.confirmationBasis, before.confirmationBasis)
        XCTAssertEqual(frozen.lastQualifyingAt, before.lastQualifyingAt)
        XCTAssertEqual(frozen.qualifyingSampleIDs, before.qualifyingSampleIDs)
        XCTAssertEqual(frozen.baselineVersionIDs, before.baselineVersionIDs)
        XCTAssertEqual(frozen.peakScore, before.peakScore)
        XCTAssertEqual(frozen.peakBand, before.peakBand)
        XCTAssertEqual(frozen.peakAt, before.peakAt)

        let same = restored.consume(assessment(at: at(120), score: 93, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertNil(same.startedEpisodeID, "同一份旧样本的重新评分不能建立新版本事件")
        let fresh = restored.consume(assessment(at: at(180), score: 93, sampleIDs: ["s2"], sampleTime: at(180)))
        XCTAssertEqual(fresh.startedEpisodeID, "deviation-episode-2")
        XCTAssertEqual(restored.episodes[1].scorePolicyVersion, "011r1-composite-score-v1")
        XCTAssertEqual(restored.episodes[0].endReason, .ruleChanged)
        XCTAssertEqual(restored.episodes.count, 2)
    }

    /// 011r-1 跨规则版本：已确认运动的旧活动事件不能借规则切换提前闭合，否则运动排除会被截断。
    /// 旧事件保留原峰值与资格样本，仅按新规则合法恢复（15 分钟 <60 且有新样本）或手动结束。
    func testConfirmedMotionStaysExcludedAcrossScoreRuleBoundaryUntilLegalRecovery() throws {
        var tracker = DeviationEpisodeTracker()
        let oldPolicy = "011s-joint-hr-hrv-v1"
        XCTAssertEqual(
            tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], policyVersion: oldPolicy)).startedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertTrue(tracker.confirmMotion(at: at(10)))
        let confirmed = tracker.episodes[0]
        let boundaryAt = at(60)
        let boundary = tracker.consume(assessment(at: boundaryAt, score: 93, sampleIDs: ["s1"]))
        XCTAssertNil(boundary.endedEpisodeID, "规则切换不是已确认运动的合法结束")
        XCTAssertEqual(boundary.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.activeEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.recovery, nil)
        XCTAssertEqual(tracker.episodes[0].ruleChangeFrozenAt, boundaryAt)
        XCTAssertEqual(tracker.episodes[0].motionConfirmedAt, confirmed.motionConfirmedAt)
        XCTAssertEqual(tracker.episodes[0].peakScore, confirmed.peakScore)
        XCTAssertEqual(tracker.episodes[0].qualifyingSampleIDs, confirmed.qualifyingSampleIDs)
        XCTAssertEqual(tracker.episodes[0].lastQualifyingAt, confirmed.lastQualifyingAt)
        XCTAssertEqual(tracker.motionExclusions(asOf: boundaryAt).first?.end, Date.distantFuture)

        let next = tracker.consume(assessment(at: at(120), score: 93, sampleIDs: ["s2"]))
        XCTAssertEqual(next.continuedEpisodeID, "deviation-episode-1", "新规则证据不能改写旧事件或另起事件")
        XCTAssertEqual(tracker.episodes.count, 1)
        XCTAssertEqual(tracker.episodes[0].peakScore, confirmed.peakScore)
        XCTAssertEqual(tracker.episodes[0].qualifyingSampleIDs, confirmed.qualifyingSampleIDs)
        XCTAssertEqual(tracker.motionExclusions(asOf: at(120)).first?.end, Date.distantFuture)
        XCTAssertEqual(try HealthSyncJSON.decode(DeviationEpisodeTracker.self, from: HealthSyncJSON.encode(tracker)), tracker)

        for step in 0...15 {
            let time = at(180 + Double(step) * 60)
            let sampleIDs = step == 0 ? ["s2"] : ["s\(step + 2)"]
            let low = tracker.consume(assessment(at: time, score: 40, sampleIDs: sampleIDs))
            if step < 15 {
                XCTAssertEqual(low.continuedEpisodeID, "deviation-episode-1")
                XCTAssertEqual(tracker.motionExclusions(asOf: time).first?.end, Date.distantFuture)
            } else {
                XCTAssertEqual(low.endedEpisodeID, "deviation-episode-1")
                XCTAssertEqual(low.endReason, .recovered)
            }
        }
        XCTAssertNil(tracker.activeEpisodeID)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(1080))
        XCTAssertEqual(tracker.episodes[0].endReason, .recovered)
        XCTAssertEqual(tracker.episodes[0].ruleChangeFrozenAt, boundaryAt)
        XCTAssertEqual(tracker.episodes[0].peakScore, confirmed.peakScore)
        let closedExclusion = try XCTUnwrap(tracker.motionExclusions(asOf: at(2000)).first)
        XCTAssertEqual(closedExclusion.start, base)
        XCTAssertEqual(closedExclusion.end, at(1080), "合法恢复后运动排除固定到结束时间")
    }

    /// 跨版本已确认运动的冻结事件也必须达到 60 分即中断恢复计时，不能沿用中断前的 startedAt。
    func testFrozenMotionRecoveryRestartsAfterMildDeviation() {
        var tracker = DeviationEpisodeTracker()
        let oldPolicy = "011s-joint-hr-hrv-v1"
        XCTAssertEqual(
            tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], policyVersion: oldPolicy)).startedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertTrue(tracker.confirmMotion(at: at(10)))
        XCTAssertEqual(
            tracker.consume(assessment(at: at(60), score: 93, sampleIDs: ["s1"])).continuedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertEqual(
            tracker.consume(assessment(at: at(180), score: 40, sampleIDs: ["s2"])).continuedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertEqual(tracker.recovery?.startedAt, at(180))
        let mild = tracker.consume(assessment(at: at(240), score: 65, sampleIDs: ["s3"]))
        XCTAssertEqual(mild.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(tracker.recovery, "达到 60 分即中断恢复计时")
        let again = tracker.consume(assessment(at: at(300), score: 40, sampleIDs: ["s4"]))
        XCTAssertEqual(again.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.recovery?.startedAt, at(300), "中断后的新低分从当前时刻重新计时")
        for step in 1...15 {
            let time = at(300 + Double(step) * 60)
            let low = tracker.consume(assessment(at: time, score: 40, sampleIDs: ["fresh-\(step)"]))
            if step < 15 {
                XCTAssertEqual(low.continuedEpisodeID, "deviation-episode-1")
            } else {
                XCTAssertEqual(low.endedEpisodeID, "deviation-episode-1")
                XCTAssertEqual(low.endReason, .recovered)
                XCTAssertEqual(tracker.episodes[0].closedAt, at(1200))
            }
        }
    }

    /// 缺测/过期（abstained）同样打断恢复；观察时刻更新且下一组低分重新起算。
    func testFrozenMotionRecoveryRestartsAfterAbstained() {
        var tracker = DeviationEpisodeTracker()
        let oldPolicy = "011s-joint-hr-hrv-v1"
        XCTAssertEqual(
            tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], policyVersion: oldPolicy)).startedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertTrue(tracker.confirmMotion(at: at(10)))
        XCTAssertEqual(
            tracker.consume(assessment(at: at(60), score: 93, sampleIDs: ["s1"])).continuedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertEqual(
            tracker.consume(assessment(at: at(180), score: 40, sampleIDs: ["s2"])).continuedEpisodeID,
            "deviation-episode-1"
        )
        XCTAssertEqual(tracker.recovery?.startedAt, at(180))
        let abstained = tracker.consume(assessment(at: at(240), score: nil, sampleIDs: ["s3"]))
        XCTAssertEqual(abstained.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(tracker.recovery, "缺测或过期不能保持恢复计时")
        XCTAssertEqual(tracker.episodes[0].lastObservedAt, at(240))
        let again = tracker.consume(assessment(at: at(300), score: 40, sampleIDs: ["s4"]))
        XCTAssertEqual(again.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.recovery?.startedAt, at(300), "缺测后的新低分重新计时")
        for step in 1...15 {
            let time = at(300 + Double(step) * 60)
            let low = tracker.consume(assessment(at: time, score: 40, sampleIDs: ["fresh-\(step)"]))
            if step < 15 {
                XCTAssertEqual(low.continuedEpisodeID, "deviation-episode-1")
            } else {
                XCTAssertEqual(low.endedEpisodeID, "deviation-episode-1")
                XCTAssertEqual(low.endReason, .recovered)
                XCTAssertEqual(tracker.episodes[0].closedAt, at(1200))
            }
        }
    }

    /// 011r-3：30 分钟恰好标记；60 分钟恰好按失效边界 + 3600 秒关闭，不按当前评估时刻。
    /// 关闭后同刻的样本不能开新事件，之后的新鲜合格样本才可另起并沿用同来源身份。
    func testEvidenceInterruptionMarksAt30MinutesAndClosesAt60MinuteBoundary() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let validity = at(14_400)
        XCTAssertEqual(tracker.evidenceValidUntil, validity)

        let firstGap = tracker.consume(assessment(at: at(14_401), score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(firstGap.continuedEpisodeID, "deviation-episode-1")
        var interruption = try XCTUnwrap(tracker.activeEpisode?.currentEvidenceInterruption)
        XCTAssertEqual(interruption.startedAt, validity)
        XCTAssertNil(interruption.markedAt, "未满 30 分钟不能标记")
        XCTAssertNil(interruption.endedAt)

        let beforeMark = tracker.consume(assessment(at: at(16_199), score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(beforeMark.continuedEpisodeID, "deviation-episode-1")
        XCTAssertFalse(tracker.activeEpisode?.hasMarkedEvidenceInterruption ?? true, "满 30 分钟前一秒未标记")
        let marked = tracker.consume(assessment(at: at(16_200), score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(marked.continuedEpisodeID, "deviation-episode-1")
        interruption = try XCTUnwrap(tracker.activeEpisode?.currentEvidenceInterruption)
        XCTAssertEqual(interruption.markedAt, at(16_200), "从失效边界起恰好 1800 秒标记")
        XCTAssertTrue(tracker.activeEpisode?.hasMarkedEvidenceInterruption == true)

        let restored = try HealthSyncJSON.decode(DeviationEpisodeTracker.self, from: HealthSyncJSON.encode(tracker))
        XCTAssertEqual(restored, tracker, "中断与标记状态须跨重启保留")
        tracker = restored

        let beforeClose = tracker.consume(assessment(at: at(17_999), score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(beforeClose.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(tracker.episodes[0].closedAt, "满 60 分钟前一秒仍属原事件")
        let closed = tracker.consume(assessment(at: at(18_000), score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(closed.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(closed.endReason, .evidenceInterrupted)
        XCTAssertNil(closed.startedEpisodeID)
        XCTAssertNil(tracker.activeEpisodeID)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(18_000), "结束时刻取中断满 60 分钟的边界")
        XCTAssertEqual(tracker.episodes[0].endReason, .evidenceInterrupted)
        let finished = try XCTUnwrap(tracker.episodes[0].evidenceInterruptions?.last)
        XCTAssertEqual(finished.startedAt, validity)
        XCTAssertEqual(finished.markedAt, at(16_200))
        XCTAssertEqual(finished.endedAt, at(18_000))
        XCTAssertEqual(finished.durationSeconds(), 3_600)

        let sameBoundary = tracker.consume(assessment(at: at(18_000), score: 86, sampleIDs: ["s2"], sampleTime: at(18_000)))
        XCTAssertNil(sameBoundary.startedEpisodeID, "恰在结束边界的样本不是结束之后的新合格证据")
        let reopened = tracker.consume(assessment(at: at(18_001), score: 86, sampleIDs: ["s3"], sampleTime: at(18_001)))
        XCTAssertEqual(reopened.startedEpisodeID, "deviation-episode-2")
        XCTAssertEqual(tracker.episodes.count, 2)
        XCTAssertEqual(tracker.episodes[1].startedAt, at(18_001))
        XCTAssertGreaterThan(tracker.episodes[1].startedAt, try XCTUnwrap(tracker.episodes[0].closedAt))
        XCTAssertEqual(tracker.episodes[1].source, .realtime)
    }

    /// 011r-3：后台停跑跨过 60 分钟后再出现新的明显样本，先以边界关闭旧事件，
    /// 同一轮再消费当前判定开启新事件；两件事都不丢失也互不覆盖。
    func testLateResumeClosesAtBoundaryThenStartsNewEpisodeInSameAssessment() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let resumedAt = at(21_400)
        let change = tracker.consume(assessment(at: resumedAt, score: 86, sampleIDs: ["s2"], sampleTime: resumedAt))
        XCTAssertEqual(change.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(change.endReason, .evidenceInterrupted)
        XCTAssertEqual(change.startedEpisodeID, "deviation-episode-2")
        XCTAssertEqual(tracker.episodes.count, 2)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(18_000))
        XCTAssertEqual(tracker.episodes[1].startedAt, resumedAt)
        XCTAssertEqual(tracker.activeEpisodeID, "deviation-episode-2")
        XCTAssertEqual(tracker.evidenceValidUntil, resumedAt.addingTimeInterval(14_400))
        XCTAssertEqual(tracker.episodes[0].evidenceInterruptions?.last?.endedAt, at(18_000))
    }

    /// 011r-3 复核修正：评估时点已越过关闭边界时，即使带的是边界前的新鲜样本，
    /// 也必须先按边界结束旧事件；不能用该旧样本清除中断或另开新事件。
    func testLateEvaluationWithPreBoundarySampleCannotRescueExpiredEpisode() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let lateAt = at(21_400)
        let preBoundarySample = at(15_400)
        let change = tracker.consume(
            assessment(at: lateAt, score: 86, sampleIDs: ["s2"], sampleTime: preBoundarySample)
        )
        XCTAssertEqual(change.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(change.endReason, .evidenceInterrupted)
        XCTAssertNil(change.startedEpisodeID, "边界前的样本不能新开事件")
        XCTAssertEqual(tracker.episodes.count, 1)
        XCTAssertNil(tracker.activeEpisodeID)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(18_000))
        XCTAssertEqual(tracker.episodes[0].evidenceInterruptions?.last?.endedAt, at(18_000))
        XCTAssertEqual(tracker.evidenceValidUntil, nil)
    }

    /// 011r-3 复核修正：新鲜新样本但无可用基线不构成有效偏离判断。
    /// 它不能推进有效期、清除中断标记或结束证据中断。
    func testFreshSampleWithoutBaselineCannotExtendValidityOrClearInterruption() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        _ = tracker.consume(assessment(at: at(14_401), score: nil, sampleIDs: [], sampleTime: nil))
        let validityBefore = try XCTUnwrap(tracker.evidenceValidUntil)
        let insufficientAt = at(15_400)
        let insufficient = tracker.consume(
            assessment(at: insufficientAt, score: nil, sampleIDs: ["s2"], sampleTime: insufficientAt, hasBaseline: false)
        )
        XCTAssertEqual(insufficient.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(insufficient.endedEpisodeID)
        XCTAssertEqual(tracker.evidenceValidUntil, validityBefore, "无基线样本不能续期")
        let interruption = try XCTUnwrap(tracker.activeEpisode?.currentEvidenceInterruption)
        XCTAssertNil(interruption.markedAt)
        XCTAssertNil(interruption.endedAt, "无基线不能当成证据恢复")
        XCTAssertEqual(tracker.recovery, nil)

        // 满 30 / 60 分钟仍按原有效期边界推进，不被这些新鲜但无基线的读数拖延。
        _ = tracker.consume(assessment(at: at(16_200), score: nil, sampleIDs: ["s3"], sampleTime: at(16_200), hasBaseline: false))
        XCTAssertEqual(tracker.activeEpisode?.currentEvidenceInterruption?.markedAt, at(16_200))
        let closed = tracker.consume(assessment(at: at(18_000), score: nil, sampleIDs: ["s4"], sampleTime: at(18_000), hasBaseline: false))
        XCTAssertEqual(closed.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(closed.endReason, .evidenceInterrupted)
        XCTAssertEqual(tracker.episodes[0].closedAt, at(18_000))
        XCTAssertNil(tracker.activeEpisodeID)
    }

    /// 011r-3：满 30 分钟后恢复有效判断清除标记但仍属原事件；正常重新观察满 15 分钟且有新样本才恢复。
    func testValidEvidenceReturnBefore60MinutesClearsMarkAndRecoversSameEpisode() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        _ = tracker.consume(assessment(at: at(14_401), score: 40, sampleIDs: ["s1"], sampleTime: base))
        _ = tracker.consume(assessment(at: at(16_200), score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertTrue(tracker.activeEpisode?.hasMarkedEvidenceInterruption == true)

        let returnAt = at(16_800)
        let returned = tracker.consume(assessment(at: returnAt, score: 40, sampleIDs: ["s2"], sampleTime: returnAt))
        XCTAssertEqual(returned.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.activeEpisodeID, "deviation-episode-1")
        XCTAssertNil(tracker.activeEpisode?.currentEvidenceInterruption, "恢复有效判断后不再处于中断状态")
        XCTAssertFalse(tracker.activeEpisode?.hasMarkedEvidenceInterruption ?? true)
        let endedInterruption = try XCTUnwrap(tracker.episodes[0].evidenceInterruptions?.last)
        XCTAssertEqual(endedInterruption.endedAt, returnAt)
        XCTAssertNil(endedInterruption.markedAt, "恢复有效判断须清除中断标记")
        XCTAssertEqual(tracker.recovery?.startedAt, returnAt)

        let recovered = tracker.consume(assessment(at: at(17_700), score: 40, sampleIDs: ["s3"], sampleTime: at(17_700)))
        XCTAssertEqual(recovered.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(recovered.endReason, .recovered)
        XCTAssertEqual(tracker.episodes.count, 1, "中断恢复仍属同一事件，不另开编号")
        XCTAssertEqual(tracker.episodes[0].closedAt, at(17_700))
        XCTAssertEqual(tracker.episodes[0].evidenceInterruptions?.last?.endedAt, returnAt)
    }

    /// 011r-3：重复读取同一份旧样本不续期；即使恰在有效期边界仍新鲜，之后也按原边界开始中断计时。
    func testRepeatedOldSampleDoesNotExtendEvidenceValidity() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let validity = at(14_400)
        let repeated = tracker.consume(assessment(at: validity, score: 40, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(repeated.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.evidenceValidUntil, validity, "重复样本不得把有效期推进")
        XCTAssertEqual(tracker.recovery?.startedAt, validity)
        _ = tracker.consume(assessment(at: validity.addingTimeInterval(1), score: 40, sampleIDs: ["s1"], sampleTime: base))
        let interruption = try XCTUnwrap(tracker.activeEpisode?.currentEvidenceInterruption)
        XCTAssertEqual(interruption.startedAt, validity, "缺口从原有效期边界起算，而不是从读到旧样本的时刻")
        XCTAssertNil(tracker.recovery)
    }

    /// 011r-3：时间倒退中止本轮恢复观察；后续正常证据只能重新起算观察，不能沿用倒退前的起点。
    func testTimeRegressionAbortsRecoveryObservation() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let normal = tracker.consume(assessment(at: at(60), score: 40, sampleIDs: ["s2"], sampleTime: at(60)))
        XCTAssertEqual(normal.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(tracker.recovery?.startedAt, at(60))
        let rewind = tracker.consume(assessment(at: at(30), score: 40, sampleIDs: ["s2"], sampleTime: at(30)))
        XCTAssertEqual(rewind.continuedEpisodeID, "deviation-episode-1")
        XCTAssertNil(tracker.recovery, "时间倒退必须中止本轮观察")
        XCTAssertEqual(tracker.activeEpisodeID, "deviation-episode-1")
        _ = tracker.consume(assessment(at: at(70), score: 40, sampleIDs: ["s2"], sampleTime: at(70)))
        XCTAssertEqual(tracker.recovery?.startedAt, at(70), "后续正常观察重新从当前时刻开始")
    }

    /// 011r-3：持续有效明显偏离证据可跨 13 小时，不按事件总时长强关。
    func testContinuousFreshObviousEvidenceFor13HoursDoesNotForceClose() {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        for step in 1...26 {
            let time = base.addingTimeInterval(Double(step) * 1_800)
            let change = tracker.consume(assessment(at: time, score: 86, sampleIDs: ["fresh-\(step)"], sampleTime: time))
            XCTAssertEqual(change.continuedEpisodeID, "deviation-episode-1", "step \(step)")
            XCTAssertNil(change.endedEpisodeID)
            XCTAssertNil(change.startedEpisodeID)
        }
        XCTAssertEqual(tracker.episodes.count, 1)
        XCTAssertEqual(tracker.episodes[0].closedAt, nil)
        XCTAssertEqual(tracker.episodeSource, .realtime)
        XCTAssertEqual(tracker.episodes[0].evidenceInterruptions, [], "新事件明确记录为尚无证据中断；旧状态缺字段才是 nil")
        XCTAssertFalse(tracker.activeEpisode?.hasMarkedEvidenceInterruption ?? true)
        XCTAssertEqual(tracker.episodes[0].durationSeconds(asOf: base.addingTimeInterval(46_800)), 46_800)
    }

    /// 旧 011r-1 持久化的活动事件没有 evidenceValidUntil：按最新样本时间加新鲜度重建边界，
    /// 不从评估时刻或旧 lastQualifyingAt 续期，以免升级后漏掉已经形成的缺口。
    /// 真实的过期评分结果已没有 periodScore/band，但曾列入 episode 的合格样本可还原证据。
    func testLegacyActiveStateRebuildsValidityFromQualifiedStaleSampleNotEvaluation() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        _ = tracker.consume(assessment(at: at(1_000), score: 65, sampleIDs: ["s1"], sampleTime: base))
        let validity = at(14_400)
        XCTAssertEqual(tracker.evidenceValidUntil, validity)
        XCTAssertEqual(tracker.episodes[0].lastQualifyingAt, at(1_000), "旧版最后判定时刻晚于最后有效样本的采样时")
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: HealthSyncJSON.encode(tracker)) as? [String: Any]
        )
        object.removeValue(forKey: "evidenceValidUntil")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        var legacy = try HealthSyncJSON.decode(DeviationEpisodeTracker.self, from: legacyData)
        XCTAssertNil(legacy.evidenceValidUntil, "模拟 011r-1 旧状态缺少新增字段")
        XCTAssertEqual(legacy.activeEpisodeID, "deviation-episode-1")

        // 评估时刻远晚于旧样本有效期，且没有新样本。必须从样本采样时 + 4 小时起算缺口，
        // 不能把 lastQualifyingAt（旧版评估时刻）或当前评估时刻当作新有效期。
        let late = at(14_401)
        let stale = assessment(at: late, score: nil, sampleIDs: ["s1"], sampleTime: base, hasBaseline: false)
        XCTAssertEqual(stale.status, .abstained)
        XCTAssertNil(stale.scoreReport?.metricResults.first?.periodScore, "旧样本过期后评分引擎不再给 band/periodScore")
        XCTAssertNil(stale.scoreReport?.metricResults.first?.band)
        XCTAssertNil(stale.scoreReport?.metricResults.first?.effectiveWeight)
        let change = legacy.consume(stale)
        XCTAssertEqual(change.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(legacy.evidenceValidUntil, validity, "必须从曾参与判定的旧样本采样时重建，不得从 lastQualifyingAt 续期")
        let interruption = try XCTUnwrap(legacy.activeEpisode?.currentEvidenceInterruption)
        XCTAssertEqual(interruption.startedAt, validity)
        XCTAssertNil(interruption.markedAt, "从失效边界起只过了 1 秒")
    }

    /// 旧活动事件已进入恢复观察时，最新有效判定是正常样本（不在 episode.qualifyingSampleIDs）。
    /// 过期后它同样会被引擎清空评分，但仍在 recovery.sampleIDs 中，可还原旧证据边界。
    func testLegacyActiveRecoveryUsesRecordedNormalSampleWhenScoreExpired() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let normalAt = at(60)
        _ = tracker.consume(assessment(at: normalAt, score: 40, sampleIDs: ["n1"], sampleTime: normalAt))
        let validity = at(14_460)
        XCTAssertEqual(tracker.evidenceValidUntil, validity)
        XCTAssertEqual(tracker.episodes[0].qualifyingSampleIDs, ["s1"], "正常恢复证据不写入异常事件的合格样本")
        XCTAssertEqual(tracker.recovery?.sampleIDs, ["n1"])

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: HealthSyncJSON.encode(tracker)) as? [String: Any]
        )
        object.removeValue(forKey: "evidenceValidUntil")
        var legacy = try HealthSyncJSON.decode(
            DeviationEpisodeTracker.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(legacy.evidenceValidUntil, "模拟 011r-1 旧状态缺少新增字段")
        let late = validity.addingTimeInterval(1)
        let stale = assessment(at: late, score: nil, sampleIDs: ["n1"], sampleTime: normalAt, hasBaseline: false)
        XCTAssertNil(stale.scoreReport?.metricResults.first?.periodScore)
        let change = legacy.consume(stale)
        XCTAssertEqual(change.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(legacy.evidenceValidUntil, validity, "旧恢复样本的采样时可以还原边界，不能用旧异常判定时刻或评估时刻")
        XCTAssertEqual(legacy.activeEpisode?.currentEvidenceInterruption?.startedAt, validity)
        XCTAssertNil(legacy.activeEpisode?.currentEvidenceInterruption?.markedAt)
    }

    /// 011r-3 复核修正：升级前的旧活动事件缺少 evidenceValidUntil 时，
    /// 新鲜但无基线的样本不能拿来重建或推进有效期；仍须从最后一个有效判定证据起算缺口。
    func testLegacyActiveStateIgnoresFreshSampleWithoutBaselineWhenRebuildingValidity() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        // 在有效期边界还做了一次有效温和判定：旧版只保存判定时刻，没有样本有效期。
        // 这份状态没有可定位的旧样本时间，已知覆盖的保守下界只能是该判定时刻。
        _ = tracker.consume(assessment(at: at(14_400), score: 65, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(tracker.evidenceValidUntil, at(14_400))
        XCTAssertEqual(tracker.episodes[0].lastQualifyingAt, at(14_400))
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: HealthSyncJSON.encode(tracker)) as? [String: Any]
        )
        object.removeValue(forKey: "evidenceValidUntil")
        var legacy = try HealthSyncJSON.decode(
            DeviationEpisodeTracker.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(legacy.evidenceValidUntil, "模拟 011r-1 旧状态缺少新增字段")

        let insufficientAt = at(14_401)
        let change = legacy.consume(
            assessment(at: insufficientAt, score: nil, sampleIDs: ["s2"], sampleTime: insufficientAt, hasBaseline: false)
        )
        XCTAssertEqual(change.continuedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(legacy.evidenceValidUntil, at(14_400), "无基线新样本不能把旧边界推后")
        let interruption = try XCTUnwrap(legacy.activeEpisode?.currentEvidenceInterruption)
        XCTAssertEqual(interruption.startedAt, at(14_400))
        XCTAssertNil(interruption.markedAt)

        _ = legacy.consume(
            assessment(at: at(16_200), score: nil, sampleIDs: ["s3"], sampleTime: at(16_200), hasBaseline: false)
        )
        XCTAssertEqual(legacy.activeEpisode?.currentEvidenceInterruption?.markedAt, at(16_200))
        let closed = legacy.consume(
            assessment(at: at(18_000), score: nil, sampleIDs: ["s4"], sampleTime: at(18_000), hasBaseline: false)
        )
        XCTAssertEqual(closed.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(closed.endReason, .evidenceInterrupted)
        XCTAssertEqual(legacy.episodes[0].closedAt, at(18_000))
        XCTAssertNil(legacy.activeEpisodeID)
    }

    /// 011r-3 复核补充：最新未合格样本会遮住较早已记的合格样本，无法定位旧采样时不得
    /// 把 lastQualifyingAt 加新鲜度续到未来；只能从最后有效判定时刻的保守下界起算。
    func testLegacyActiveValidityFallsBackToLastValidJudgementWhenNewerUnqualifiedSampleShadowsEvidence() throws {
        var tracker = DeviationEpisodeTracker()
        _ = tracker.consume(assessment(at: base, score: 86, sampleIDs: ["s1"], sampleTime: base))
        let lastValid = at(13_940)
        _ = tracker.consume(assessment(at: lastValid, score: 65, sampleIDs: ["s1"], sampleTime: base))
        XCTAssertEqual(tracker.evidenceValidUntil, at(14_400))
        XCTAssertEqual(tracker.episodes[0].lastQualifyingAt, lastValid)

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: HealthSyncJSON.encode(tracker)) as? [String: Any]
        )
        object.removeValue(forKey: "evidenceValidUntil")
        var legacy = try HealthSyncJSON.decode(
            DeviationEpisodeTracker.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        // 较晚采样的 s2 未达到评分条件，升级后的报告只列 s2（同样已过期）；
        // s1 仍在旧事件已记录的有效样本中，却不再出现在报告里。
        let upgradeAt = at(64_800)
        // 已过期且无可用评分结果，报告只保留最新样本 s2；s1 不在报告里。
        let stale = assessment(
            at: upgradeAt, score: nil, sampleIDs: ["s2"], sampleTime: at(15_000), hasBaseline: false
        )
        XCTAssertEqual(stale.scoreReport?.metricResults.map(\.latestSampleID), ["s2"])
        XCTAssertEqual(stale.scoreReport?.metricResults.first?.isFresh, false)
        let change = legacy.consume(stale)

        XCTAssertEqual(change.endedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(change.endReason, .evidenceInterrupted)
        XCTAssertEqual(legacy.episodes[0].closedAt, at(17_540), "只能保守地从最后有效判定起算，不能加 4 小时后变成 31_940")
        XCTAssertEqual(legacy.episodes[0].evidenceInterruptions?.last?.startedAt, lastValid)
        XCTAssertNil(legacy.evidenceValidUntil)
    }

    /// 011r-3：历史重建与实时各自保留来源与身份；即使顺序号和时刻相同也不拼接。
    func testRealtimeAndHistoryReconstructionUseDistinctSourcesAndIdentities() {
        var realtime = DeviationEpisodeTracker()
        var history = DeviationEpisodeTracker(source: .historyReconstruction)
        let realtimeChange = realtime.consume(assessment(at: base, score: 86, sampleIDs: ["same-sample"]))
        let historyChange = history.consume(assessment(at: base, score: 86, sampleIDs: ["same-sample"]))
        XCTAssertEqual(realtimeChange.startedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(historyChange.startedEpisodeID, "history-reconstruction-episode-1")
        XCTAssertNotEqual(realtimeChange.startedEpisodeID, historyChange.startedEpisodeID)
        XCTAssertEqual(realtime.episodes[0].source, .realtime)
        XCTAssertEqual(history.episodes[0].source, .historyReconstruction)
        XCTAssertEqual(realtime.episodeSource, .realtime)
        XCTAssertEqual(history.episodeSource, .historyReconstruction)
    }

    /// 011r-3 复核补充：两种来源即使序号相同，也可对应不同日期、不同数量和不同先后。
    /// 它们各自维护序号、间隔 18 分钟才达到证据中断并另开；不能用序号或相近时刻猜配。
    func testRealtimeAndHistorySourcesRemainIndependentAcrossDifferentTimesCountsAndDays() throws {
        var realtime = DeviationEpisodeTracker()
        var history = DeviationEpisodeTracker(source: .historyReconstruction)
        let r1 = realtime.consume(assessment(at: base, score: 86, sampleIDs: ["r1"], sampleTime: base))
        _ = realtime.consume(assessment(at: at(18_000), score: 40, sampleIDs: ["r1"], sampleTime: base))
        let r2 = realtime.consume(assessment(at: at(18_001), score: 86, sampleIDs: ["r2"], sampleTime: at(18_001)))
        let historyStart = at(86_460)
        let h1 = history.consume(assessment(at: historyStart, score: 86, sampleIDs: ["h1"], sampleTime: historyStart))
        XCTAssertEqual(r1.startedEpisodeID, "deviation-episode-1")
        XCTAssertEqual(r2.startedEpisodeID, "deviation-episode-2")
        XCTAssertEqual(h1.startedEpisodeID, "history-reconstruction-episode-1")
        XCTAssertNotEqual(r1.startedEpisodeID, h1.startedEpisodeID, "同序号但来源不同，身份不得冲突")
        XCTAssertEqual(realtime.episodes.count, 2)
        XCTAssertEqual(history.episodes.count, 1, "历史来源只有一个事件，不能借实时序号补配")
        XCTAssertEqual(realtime.episodes[1].startedAt, at(18_001))
        XCTAssertEqual(history.episodes[0].startedAt, historyStart)
        XCTAssertTrue(Set(realtime.episodes.map(\.id)).isDisjoint(with: Set(history.episodes.map(\.id))))
        try XCTAssertLessThanOrEqual(
            XCTUnwrap(realtime.episodes[0].closedAt), realtime.episodes[1].startedAt,
            "同来源前后事件不得重叠"
        )
        XCTAssertEqual(realtime.activeEpisodeID, "deviation-episode-2")
        XCTAssertEqual(history.activeEpisodeID, "history-reconstruction-episode-1")
        XCTAssertEqual(realtime.episodes[0].endReason, .evidenceInterrupted)
        XCTAssertTrue(history.episodes.allSatisfy { $0.source == .historyReconstruction })
        XCTAssertTrue(realtime.episodes.allSatisfy { $0.source == .realtime })
    }
}
