import XCTest
@testable import HealthSyncCore
import Foundation

private final class ReplayCancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var checks = 0

    var checkCount: Int {
        lock.lock(); defer { lock.unlock() }
        return checks
    }

    func requestCancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        checks += 1
        return true
    }
}

private final class DiagnosticReplayEngineTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private var base: Date { date(2026, 12, 16, 10, 30) }
    private var typical: BaselineActivityContext { BaselineActivityContext(level: .typical) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func at(_ offsetSeconds: TimeInterval) -> Date { base.addingTimeInterval(offsetSeconds) }

    private func historyTime(daysAgo: Int, slot: Int) -> Date {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: base))!
        let morning = calendar.date(bySettingHour: 9, minute: 30, second: 0, of: day)!
        return morning.addingTimeInterval(Double(slot) * 900)
    }

    private func observation(
        _ id: String,
        metric: BaselineMetric = .heartRate,
        value: Double,
        at when: Date,
        arrivalAt: Date? = nil,
        sourceName: String = "Test Source"
    ) -> BaselineObservation {
        BaselineObservation(
            id: id,
            metric: metric,
            value: value,
            sampledAt: when,
            arrivalAt: arrivalAt,
            source: DataQualitySource(sourceKey: "test", name: sourceName),
            activity: typical
        )
    }

    private func history(days: Int = 30, sourceName: String = "Test Source") -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        // 011r：以 D 为今天零点时，只有截至昨日的完整自然日可用于基线。
        for day in 1...days {
            for slot in 0..<3 {
                let value = 60 + Double((day * 3 + slot) % 21)
                result.append(observation(
                    "history-hr-\(day)-\(slot)",
                    value: value,
                    at: historyTime(daysAgo: day, slot: slot),
                    sourceName: sourceName
                ))
            }
        }
        return result
    }

    private func currentHistory() -> [BaselineObservation] {
        history() + [
            observation("current-hr-a", value: 95, at: at(-120)),
            observation("current-hr-b", value: 96, at: at(-60))
        ]
    }

    /// 011r-4：方案五必须两项均可评分。这里给旧 HR-only 夹具配一条可选的 HRV 序列，
    /// 只用于需要验证综合分的测试；仍有大量测试单独验证缺项时不回退。
    private func hrvHistory(days: Int = 30, sourceName: String = "Test Source") -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for day in 1...days {
            let dayStart = calendar.date(byAdding: .day, value: -day, to: calendar.startOfDay(for: base))!
            for cell in 0..<8 {
                let when = dayStart.addingTimeInterval(TimeInterval((630 + cell * 5) * 60))
                let value = cell % 2 == 0 ? 50.0 : 70.0
                result.append(observation(
                    "history-sdnn-\(day)-\(cell)", metric: .hrvSDNN, value: value, at: when, sourceName: sourceName
                ))
            }
        }
        return result
    }

    private func currentHistoryWithHRV() -> [BaselineObservation] {
        history() + hrvHistory() + [
            observation("current-hr-a", value: 95, at: at(-120)),
            observation("current-hr-b", value: 96, at: at(-60)),
            observation("current-sdnn", metric: .hrvSDNN, value: 60 + 2 * 1.4826 * 10, at: at(-10))
        ]
    }

    private func wrap(_ observations: [BaselineObservation], arrivalTimeAvailable: Bool = true) -> [DiagnosticReplayObservation] {
        observations.map { DiagnosticReplayObservation(observation: $0, arrivalTimeAvailable: arrivalTimeAvailable) }
    }

    private func replayPointCopy(
        _ point: DiagnosticReplayPoint,
        at newAt: Date? = nil,
        policyVersion: String? = nil
    ) -> DiagnosticReplayPoint {
        DiagnosticReplayPoint(
            at: newAt ?? point.at,
            status: point.status,
            band: point.band,
            direction: point.direction,
            isTriggerEligible: point.isTriggerEligible,
            confirmationBasis: point.confirmationBasis,
            supportingMetrics: point.supportingMetrics,
            abstentionReason: point.abstentionReason,
            qualifyingHeartRateSampleIDs: point.qualifyingHeartRateSampleIDs,
            qualifyingBaselineVersionIDs: point.qualifyingBaselineVersionIDs,
            latestHeartRateSampleID: point.latestHeartRateSampleID,
            latestHeartRateSampledAt: point.latestHeartRateSampledAt,
            confidence: point.confidence,
            maturityPhase: point.maturityPhase,
            maturitySource: point.maturitySource,
            requiredSampleCount: point.requiredSampleCount,
            requiredSpanSeconds: point.requiredSpanSeconds,
            policyVersion: policyVersion ?? point.policyVersion,
            baselinePolicyVersion: point.baselinePolicyVersion,
            jointDecision: point.jointDecision,
            acuteFreshnessSeconds: point.acuteFreshnessSeconds,
            scoreReport: point.scoreReport
        )
    }

    private func replayResultCopy(
        _ result: DiagnosticReplayResult,
        points: [DiagnosticReplayPoint]
    ) -> DiagnosticReplayResult {
        DiagnosticReplayResult(
            scope: result.scope, windowStart: result.windowStart, windowEnd: result.windowEnd,
            points: points, episodeCount: result.episodeCount, statusCounts: result.statusCounts,
            triggerEligibleCount: result.triggerEligibleCount,
            imputedArrivalTimeCount: result.imputedArrivalTimeCount,
            wasDownsampled: result.wasDownsampled, sideEffects: result.sideEffects,
            deviationPolicyVersion: result.deviationPolicyVersion,
            baselinePolicyVersion: result.baselinePolicyVersion,
            isExperiment: result.isExperiment, limitations: result.limitations,
            inputVersion: result.inputVersion, inputManifest: result.inputManifest,
            ruleFingerprint: result.ruleFingerprint,
            acuteFreshnessSeconds: result.acuteFreshnessSeconds
        )
    }

    func testReplayUsesOnlyInformationAvailableAtEachPoint() {
        let full = currentHistory()
        let early = at(-1800)
        let result = DiagnosticReplayEngine.replay(
            observations: wrap(full), now: base, evaluationTimes: [early, base], calendar: calendar
        )
        XCTAssertEqual(result.points.count, 2)
        let past = result.points[0]
        XCTAssertEqual(past.at, early)
        XCTAssertNotEqual(past.latestHeartRateSampleID, "current-hr-a")
        XCTAssertNotEqual(past.latestHeartRateSampleID, "current-hr-b")
        XCTAssertFalse(past.qualifyingHeartRateSampleIDs.contains("current-hr-a"))
        XCTAssertFalse(past.qualifyingHeartRateSampleIDs.contains("current-hr-b"))

        let withoutFuture = full.filter { $0.sampledAt <= early }
        let replayWithoutFuture = DiagnosticReplayEngine.replay(
            observations: wrap(withoutFuture), now: early, evaluationTimes: [early], calendar: calendar
        )
        XCTAssertEqual(past, replayWithoutFuture.points.first)
        XCTAssertTrue(result.sideEffects.isIsolated)
    }

    func testFutureArrivalIsInvisibleUntilItArrives() {
        let visibleHistory = history()
        let delayed = observation("late-hr", value: 99, at: at(-120), arrivalAt: at(-30))
        let result = DiagnosticReplayEngine.replay(
            observations: wrap(visibleHistory + [delayed]),
            now: base, evaluationTimes: [at(-60), base], calendar: calendar
        )
        XCTAssertEqual(result.points.count, 2)
        XCTAssertNotEqual(result.points[0].latestHeartRateSampleID, "late-hr")
        XCTAssertFalse(result.points[0].qualifyingHeartRateSampleIDs.contains("late-hr"))
        XCTAssertEqual(result.points[1].latestHeartRateSampleID, "late-hr")
    }

    func testMissingArrivalTimeIsLabelledSimulatedAndCounted() {
        let observations = currentHistory()
        let wrappers = wrap(observations, arrivalTimeAvailable: false)
        let result = DiagnosticReplayEngine.replay(observations: wrappers, now: base, calendar: calendar)
        XCTAssertEqual(result.imputedArrivalTimeCount, wrappers.count)
        XCTAssertTrue(result.limitations.contains { $0.contains("缺少到达时间") && $0.contains("模拟") })
        XCTAssertEqual(result.sideEffects, .none)
    }

    func testRecent90DaysExcludesOldDataAndAllHistoryIncludesIt() {
        let old = date(2026, 8, 1, 10, 0)
        let observations = [
            observation("old-hr", value: 70, at: old),
            observation("old-sdnn", metric: .hrvSDNN, value: 60, at: old)
        ]
        let recent = DiagnosticReplayEngine.chooseEvaluationTimes(
            for: wrap(observations), scope: .recent90Days, now: base, calendar: calendar
        )
        let all = DiagnosticReplayEngine.chooseEvaluationTimes(
            for: wrap(observations), scope: .allHistory, now: base, calendar: calendar
        )
        XCTAssertFalse(recent.times.contains(old))
        XCTAssertTrue(all.times.contains(old))
        let recentResult = DiagnosticReplayEngine.replay(
            observations: wrap(observations), scope: .recent90Days, now: base, calendar: calendar
        )
        let allResult = DiagnosticReplayEngine.replay(
            observations: wrap(observations), scope: .allHistory, now: base, calendar: calendar
        )
        XCTAssertGreaterThan(recentResult.windowStart, old)
        XCTAssertLessThanOrEqual(allResult.windowStart, old)
        XCTAssertTrue(recentResult.points.allSatisfy { $0.status == .abstained && $0.decisionSampleIDs.isEmpty },
                      "最近 90 天范围不得把更早的旧读数当作有效判定证据")
        XCTAssertTrue(recentResult.points.contains { $0.latestHeartRateSampleID == "old-hr" && $0.abstentionReason == .staleReading })
        XCTAssertTrue(allResult.points.contains { $0.at == old })
    }

    func testRecent90DayReplayKeepsCompletedLongTermWarmupBoundary() {
        let startOfBaseDay = calendar.startOfDay(for: base)
        let boundaryStart = calendar.date(byAdding: .day, value: -90, to: startOfBaseDay)!
        let all = history(days: 90) + hrvHistory(days: 90) + [
            observation("current-hr-a", value: 95, at: at(-120)),
            observation("current-hr-b", value: 96, at: at(-60)),
            observation("current-sdnn", metric: .hrvSDNN, value: 60 + 2 * 1.4826 * 10, at: at(-10))
        ]
        let evaluation = BaselineEngine.build(observations: all, asOf: base, calendar: calendar)
        let longTerm = evaluation.versions.first {
            $0.metric == .heartRate && $0.lookback == .longTerm && $0.context.time != .allDay
        }
        XCTAssertEqual(longTerm?.windowStart, boundaryStart)
        XCTAssertEqual(longTerm?.windowEnd, startOfBaseDay)
        XCTAssertTrue(longTerm?.includedSampleIDs.contains("history-hr-90-0") == true,
                      "长期基线窗口必须从 D−90 零点开始并包含边界样本")
        XCTAssertEqual(longTerm?.maturity.effectiveDayCount, 90)

        let direct = DeviationDetector.assess(evaluation: evaluation, observations: all, asOf: base, calendar: calendar)
        XCTAssertEqual(direct.status, .obviousDeviation)
        XCTAssertFalse(direct.decisionBaselineVersionIDs.isEmpty)
        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(all), now: base, evaluationTimes: [base], calendar: calendar
        )
        guard let point = replay.points.first else { return XCTFail("最近 90 天回放应有一个判定时点") }
        XCTAssertEqual(point.at, base)
        XCTAssertEqual(point.status, direct.status)
        XCTAssertEqual(point.maturityPhase, direct.maturityPhase)
        XCTAssertEqual(point.decisionBaselineVersionIDs, direct.decisionBaselineVersionIDs,
                       "回放必须让长期基线看到完整的 D−90 边界输入，而不是只从展示范围开始取数")
    }

    private func wakePermissivePolicy() -> BaselinePolicy {
        var policy = BaselinePolicy()
        let easy = BaselineMaturityRequirement(
            minimumEffectiveDays: 1, minimumCoverage: 0, minimumSampleCount: 1,
            maximumRelativeDispersion: 1_000
        )
        policy.cautiousRequirement = easy
        policy.gradedRequirement = easy
        policy.stableRequirement = easy
        return policy
    }

    private func wakeAnchor(daysAgo: Int) -> BaselineWakeAnchor {
        let wake = historyTime(daysAgo: daysAgo, slot: 0).addingTimeInterval(-1800)
        return BaselineWakeAnchor(
            id: "wake-\(daysAgo)", wakeAt: wake, confirmedAt: wake.addingTimeInterval(300)
        )
    }

    func testHRVOnlyReplayDoesNotFallBackToSingleMetricScore() {
        // 011r-4：心率缺失时不按 HRV 100% 评分，也不生成可触发提醒的判定。
        var sdnnHistory: [BaselineObservation] = []
        for day in 1...5 {
            let dayStart = calendar.date(byAdding: .day, value: -day, to: calendar.startOfDay(for: base))!
            for cell in 0..<8 {
                let when = dayStart.addingTimeInterval(TimeInterval((630 + cell * 5) * 60))
                let value = cell % 2 == 0 ? 50.0 : 70.0
                sdnnHistory.append(observation(
                    "history-sdnn-\(day)-\(cell)", metric: .hrvSDNN, value: value, at: when
                ))
            }
        }
        let currentSDNN = observation(
            "current-sdnn", metric: .hrvSDNN, value: 60 + 2 * 1.4826 * 10, at: base
        )
        let all = sdnnHistory + [currentSDNN]
        let direct = DeviationDetector.assess(observations: all, asOf: base, calendar: calendar)
        XCTAssertEqual(direct.status, .abstained)
        XCTAssertNil(direct.band)
        XCTAssertEqual(direct.abstentionReason, .missingReading)
        XCTAssertFalse(direct.isTriggerEligible)
        XCTAssertNil(direct.confirmationBasis)
        let report = try! XCTUnwrap(direct.scoreReport)
        XCTAssertNil(report.score)
        XCTAssertNil(report.band)
        XCTAssertEqual(report.availableMetrics, [])
        XCTAssertEqual(report.totalEffectiveWeight, 0)
        XCTAssertTrue(report.participantSampleIDs.isEmpty)
        XCTAssertNotNil(report.metricResult(for: .hrvSDNN)?.periodScore, "SDNN 单项算得出也不得回退为 100% 权重")
        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(all), now: base, evaluationTimes: [base], calendar: calendar
        )
        guard let point = replay.points.first else { return XCTFail("应有一个回放判定时点") }
        XCTAssertEqual(point.status, .abstained)
        XCTAssertEqual(point.status, direct.status)
        XCTAssertNil(point.confirmationBasis)
        XCTAssertEqual(point.band, direct.band)
        XCTAssertEqual(point.decisionBaselineVersionIDs, direct.decisionBaselineVersionIDs)
        XCTAssertTrue(point.decisionBaselineVersionIDs.isEmpty)
        XCTAssertTrue(point.decisionSampleIDs.isEmpty)
        XCTAssertNil(point.latestHeartRateSampleID)
        XCTAssertTrue(point.supportingMetrics.isEmpty)
    }

    func testLegacyExperimentParametersDoNotAlterUnifiedScorePolicy() {
        let baseline = DiagnosticReplayEngine.replay(
            observations: wrap(currentHistoryWithHRV()), now: base, evaluationTimes: [base], calendar: calendar
        )
        let baselinePoint = baseline.points[0]
        XCTAssertEqual(baselinePoint.status, .obviousDeviation)
        XCTAssertTrue(baselinePoint.isTriggerEligible)
        XCTAssertFalse(baseline.isExperiment)
        XCTAssertEqual(baseline.deviationPolicyVersion, DeviationScorePolicy.current.policyVersion)
        XCTAssertEqual(baseline.baselinePolicyVersion, DeviationScorePolicy.sixWindowBaselinePolicyVersion)
        XCTAssertEqual(baseline.acuteFreshnessSeconds, 14_400)

        // 011r-1：诊断回放固定使用六项动态基线 + 综合评分；旧 011s 实验参数不再改变结果。
        let parameters = DiagnosticExperimentParameters(immediateWindowSeconds: 30)
        let policy = parameters.effectivePolicy()
        XCTAssertTrue(policy.policyVersion.hasPrefix("011d-deviation-experiment-"))
        let experiment = DiagnosticReplayEngine.replay(
            observations: wrap(currentHistoryWithHRV()), now: base, evaluationTimes: [base], calendar: calendar,
            deviationPolicy: policy
        )
        XCTAssertFalse(experiment.isExperiment)
        XCTAssertEqual(experiment.deviationPolicyVersion, DeviationScorePolicy.current.policyVersion)
        XCTAssertEqual(experiment.points, baseline.points)
        XCTAssertEqual(experiment.acuteFreshnessSeconds, 14_400)
        XCTAssertEqual(experiment.sideEffects, .none)
        XCTAssertEqual(baseline.sideEffects, .none)
    }

    func testReplayDownsamplingIsExplicitAndBounded() {
        let result = DiagnosticReplayEngine.replay(
            observations: wrap(history()), now: base, calendar: calendar, maximumEvaluationCount: 5
        )
        XCTAssertLessThanOrEqual(result.points.count, 5)
        XCTAssertTrue(result.wasDownsampled)
        XCTAssertTrue(result.limitations.contains { $0.contains("均匀抽取") })
        XCTAssertEqual(result.points.map(\.at), result.points.map(\.at).sorted())
        XCTAssertEqual(result.points.last?.at, base)
    }

    func testExperimentLedgerPersistsSavesAndRestoresDefaults() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostic-experiment-\(UUID().uuidString)", isDirectory: true)
        let store = DiagnosticExperimentStore(fileURL: directory.appendingPathComponent("experiment.json"))
        let start = date(2026, 12, 16, 10, 0)
        XCTAssertNil(try store.load())
        let modified = DiagnosticExperimentParameters(immediateWindowSeconds: 600, stableHeartRateOnlyMinimumSampleCount: 3)
        let saved = try store.update(parameters: modified, at: start)
        XCTAssertEqual(saved.revision, 1)
        XCTAssertEqual(saved.history.last?.action, .saved)
        XCTAssertEqual(try store.load(), saved)

        let reloaded = DiagnosticExperimentStore(fileURL: store.fileURL)
        XCTAssertEqual(try reloaded.load()?.parameters, modified)
        XCTAssertTrue(try reloaded.currentLedger(at: start).isExperiment)

        let restored = try reloaded.restoreDefaults(at: start.addingTimeInterval(60))
        XCTAssertEqual(restored.revision, 2)
        XCTAssertEqual(restored.parameters, .candidateDefaults)
        XCTAssertEqual(restored.history.map(\.action), [.saved, .restoredDefaults])
        XCTAssertFalse(restored.isExperiment)
        XCTAssertEqual(try store.load(), restored)

        let bad = DiagnosticExperimentLedger(schemaVersion: 2, updatedAt: start)
        try HealthSyncJSON.encode(bad).write(to: store.fileURL, options: .atomic)
        let before = try Data(contentsOf: store.fileURL)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? DiagnosticExperimentStoreError, .unsupportedSchema(2))
        }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
    }

    func testAuditRecordPreservesLayersAndRoundTrips() throws {
        let record = DiagnosticAuditRecord(
            recordID: "audit-1", layer: .judgmentAtTime, eventID: "event-1", segmentID: "seg-1",
            sampleReferences: ["sample-1"], judgmentQuality: "obviousDeviation",
            judgmentVersion: "011d-deviation-candidate-v1", notificationPlanID: "plan-1",
            notificationPlannedAt: at(-60), notificationObservedAt: at(-50),
            suppressionReason: .sleep, operationSource: .replay, ratingContext: .dailyReview,
            ratingAt: at(-40), factorKinds: [.work], ratingChangeKind: .edited,
            isExperiment: true, syncState: "pending", recordedAt: at(-30)
        )
        let data = try HealthSyncJSON.encode(record)
        XCTAssertEqual(try HealthSyncJSON.decode(DiagnosticAuditRecord.self, from: data), record)
        XCTAssertEqual(DiagnosticAuditLayer.allCases.map(\.displayName), ["原始事实", "当时判断", "用户反馈", "离线重算"])
        XCTAssertEqual(record.layer, .judgmentAtTime)
    }

    func testSanitizedDiagnosticReportOmitsIdentifiersAndFreeText() throws {
        var source = DataQualitySource(sourceKey: "secret-source-key", name: "SECRET-SOURCE-NAME")
        source.deviceName = "SECRET-DEVICE-NAME"
        let secretHistory = history(sourceName: "SECRET-SOURCE-NAME")
        let evaluation = BaselineEngine.build(observations: secretHistory, asOf: base, calendar: calendar)
        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(currentHistory()), now: base, evaluationTimes: [base], calendar: calendar
        )
        let coverage = DiagnosticCoverageSummary(
            windowSeconds: 7_776_000, monitoredSeconds: 7_000_000, abstainedSeconds: 100_000,
            missingSeconds: 676_000, coverageFraction: 0.9, gapCount: 4, longestGapSeconds: 3600
        )
        let report = DiagnosticSanitizedReportBuilder.build(
            generatedAt: base, appVersion: "0.1.0", containsFixtureData: true,
            replay: replay, baselineVersions: evaluation.versions, coverage: coverage,
            latency: DiagnosticLatencySummary(timing: CapabilityProbeTimingSummary(offsetsSeconds: [1, 2, 10])),
            energy: DiagnosticEnergySummary(pointCount: 2, startPercent: 100, endPercent: 80, dropPercent: 20,
                                              percentPointsPerHour: 2.5, lowPowerModePointCount: 0),
            sync: DiagnosticSyncSummary(isComplete: false, pendingBatchCount: 2, pendingSampleCount: 10,
                                         pendingBytes: 1024, gapCount: 1, gapSamples: 5, rejectedBatchCount: 0,
                                         statusReasons: ["watch_pending"]),
            experiment: DiagnosticExperimentLedger(revision: 1, updatedAt: base,
                                                   parameters: DiagnosticExperimentParameters(immediateWindowSeconds: 600)),
            suppressionCounts: ["sleep": 1],
            reconciliation: [BaselineReconciliationRow(
                metric: .heartRate, reference: .recentAllDayAuxiliary,
                baselineVersionID: "SECRET-VERSION-ID",
                context: BaselineContextKey(time: .allDay, activity: nil),
                windowStart: base.addingTimeInterval(-6 * 86_400), windowEnd: base,
                rawValidCount: 5, includedCount: 3, excludedCount: 2,
                exclusionReasons: [
                    BaselineReconciliationReasonCount(reason: .duplicate, count: 1),
                    BaselineReconciliationReasonCount(reason: .confirmedExercise, count: 1),
                ],
                coverage: 0.5, effectiveDayCount: 3, observedDaySpan: 6
            )],
            replayValidation: DiagnosticReplayValidation(replay: replay, calendar: calendar)
        )
        let data = try HealthSyncJSON.encode(report)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("SECRET"))
        XCTAssertFalse(json.contains("secret-source-key"))
        XCTAssertFalse(json.contains("secret-device"))
        XCTAssertFalse(json.contains("history-hr-"))
        XCTAssertFalse(json.contains("current-hr-"))
        XCTAssertFalse(json.contains("\"points\""))
        XCTAssertFalse(json.contains("evidenceFingerprint"))
        XCTAssertTrue(json.contains("diagnosticSummary"))
        XCTAssertTrue(json.contains("redactionNotice"))
        XCTAssertEqual(try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: data), report)
        XCTAssertEqual(report.judgments.suppressionCounts, ["sleep": 1])
        XCTAssertEqual(report.baselineReconciliation?.count, 1)
        XCTAssertEqual(report.baselineReconciliation?.first?.rawValidCount, 5)
        XCTAssertEqual(report.baselineReconciliation?.first?.includedCount, 3)
        XCTAssertEqual(report.baselineReconciliation?.first?.excludedCount, 2)
        XCTAssertEqual(report.baselineReconciliation?.first?.exclusionReasons.first?.reason, .duplicate)
        XCTAssertEqual(report.baselineReconciliation?.first?.reconciles, true)
        XCTAssertEqual(report.baselineReconciliation?.first?.sampleUtilization ?? -1, 0.6, accuracy: 1e-12)
        XCTAssertEqual(report.baselineReconciliation?.first?.coverage, 0.5)
        XCTAssertEqual(report.baselineReconciliation?.first?.effectiveDayCount, 3)
        XCTAssertEqual(report.baselineReconciliation?.first?.observedDaySpan, 6)
        XCTAssertFalse(json.contains("SECRET-VERSION-ID"), "脱敏对账不应带基线版本内部标识")
        XCTAssertFalse(json.contains("baselineVersionID"), "对账事实只保留可解释的计数与原因")
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var legacy = object
        legacy.removeValue(forKey: "baselineReconciliation")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let legacyReport = try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: legacyData)
        XCTAssertNil(legacyReport.baselineReconciliation, "旧报告没有对账字段时仍可解码")
        let exportedFacts = try XCTUnwrap(object["baselineReconciliation"] as? [[String: Any]])
        XCTAssertEqual(try XCTUnwrap(exportedFacts.first?["sampleUtilization"] as? Double), 0.6, accuracy: 1e-12)
        XCTAssertEqual(exportedFacts.first?["coverage"] as? Double, 0.5)
        XCTAssertEqual(exportedFacts.first?["effectiveDayCount"] as? Int, 3)
        XCTAssertEqual(exportedFacts.first?["observedDaySpan"] as? Int, 6)
        var legacyFactObjects = exportedFacts
        for key in ["sampleUtilization", "coverage", "effectiveDayCount", "observedDaySpan"] {
            legacyFactObjects[0].removeValue(forKey: key)
        }
        var legacyFactsReport = object
        legacyFactsReport["baselineReconciliation"] = legacyFactObjects
        let legacyFactsData = try JSONSerialization.data(withJSONObject: legacyFactsReport)
        let legacyFactsReportDecoded = try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: legacyFactsData)
        XCTAssertNil(legacyFactsReportDecoded.baselineReconciliation?.first?.sampleUtilization, "旧对账行缺利用率键时仍可解码")
        XCTAssertNil(legacyFactsReportDecoded.baselineReconciliation?.first?.coverage)
        XCTAssertEqual(legacyFactsReportDecoded.baselineReconciliation?.first?.rawValidCount, 5)
        XCTAssertEqual(report.latency.sampleCount, 3)
        XCTAssertTrue(report.containsFixtureData)
        XCTAssertEqual(report.replayValidation?.resultVersion, replay.resultVersion)
        XCTAssertEqual(report.replayValidation?.inputVersion, replay.inputVersion)
        XCTAssertEqual(report.replayValidation?.evaluatedPointCount, replay.points.count)
        XCTAssertEqual(report.replayValidation?.isRuleFrozen, true)
        XCTAssertTrue(json.contains("replayValidation"))
        XCTAssertTrue(json.contains("replay-input-v1-"))
        XCTAssertTrue(json.contains("replay-result-v1-"))
        var legacyValidation = object
        legacyValidation.removeValue(forKey: "replayValidation")
        let legacyValidationData = try JSONSerialization.data(withJSONObject: legacyValidation)
        XCTAssertNil(try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: legacyValidationData).replayValidation,
                     "旧报告没有回放验证字段时仍可解码")
    }

    func testSanitizedScoreReportExportsSixWindowFactsAndOmitsIdentifiers() throws {
        // 011r-5：同一时点提供短期参照样本，使脱敏摘要可验证实际加分及两个指标的最终分。
        let observations = currentHistoryWithHRV() + [
            observation("recent-hr-1", value: 70, at: at(-25 * 60)),
            observation("recent-hr-2", value: 72, at: at(-20 * 60)),
            observation("recent-hr-3", value: 74, at: at(-15 * 60)),
            observation("recent-sdnn-1", metric: .hrvSDNN, value: 70, at: at(-20 * 60))
        ]
        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar
        )
        let scoreReport = try XCTUnwrap(replay.points.last?.scoreReport)
        let coverage = DiagnosticCoverageSummary(
            windowSeconds: 86_400, monitoredSeconds: 86_000, abstainedSeconds: 100,
            missingSeconds: 300, coverageFraction: 0.99, gapCount: 1, longestGapSeconds: 300
        )
        let report = DiagnosticSanitizedReportBuilder.build(
            generatedAt: base, appVersion: "0.1.0", containsFixtureData: true,
            replay: replay, baselineVersions: [], coverage: coverage, scoreReport: scoreReport
        )
        let summary = try XCTUnwrap(report.scoreReportSummary)
        XCTAssertEqual(summary.policyVersion, DeviationScorePolicy.current.policyVersion)
        XCTAssertEqual(summary.resultVersion, scoreReport.resultVersion)
        XCTAssertEqual(summary.metricResults.count, scoreReport.metricResults.count)
        XCTAssertEqual(summary.metricResults.flatMap(\.periods).flatMap(\.attempts).count,
                       scoreReport.metricResults.flatMap(\.periods).flatMap(\.attempts).count)
        XCTAssertEqual(summary.scoringLookbacks, [.recent, .primary])
        XCTAssertEqual(summary.shortTermRule, DeviationScorePolicy.current.shortTermRule)
        XCTAssertEqual(summary.hrvWeightCurve, DeviationScorePolicy.current.hrvWeightCurve)
        for (fact, original) in zip(summary.metricResults, scoreReport.metricResults) {
            XCTAssertEqual(fact.finalScore, original.finalScore, "(fact.metric) 脱敏摘要应带正式单指标最终分")
            XCTAssertNotNil(fact.finalScore)
            let short = try XCTUnwrap(fact.shortTerm, "(fact.metric) 应导出短期变化事实（含未参与原因）")
            let evaluation = try XCTUnwrap(original.shortTerm)
            XCTAssertEqual(short.anchorSampledAt, evaluation.anchorSampledAt)
            XCTAssertEqual(short.referenceWindowMinutes, evaluation.referenceWindowMinutes)
            XCTAssertEqual(short.referenceCount, evaluation.referenceCount)
            XCTAssertEqual(short.requiredReferenceCount, evaluation.requiredReferenceCount)
            XCTAssertEqual(short.baselineLookback, evaluation.baselineLookback)
            XCTAssertEqual(short.baselineMedian, evaluation.baselineMedian, "(fact.metric) 应说明 B 来自哪条基线")
            XCTAssertEqual(short.baselineMAD, evaluation.baselineMAD)
            XCTAssertEqual(short.direction, evaluation.direction)
            XCTAssertEqual(short.shortTermScore, evaluation.shortTermScore)
            XCTAssertEqual(short.appliedGain, evaluation.appliedGain)
            XCTAssertEqual(short.unavailableReason, evaluation.unavailableReason)
            XCTAssertNotNil(evaluation.shortTermScore, "(fact.metric) 应实际得到可用短期分")
        }
        XCTAssertTrue(report.baselines.isEmpty, "011r-1 新快照不混入旧三基线事实")
        XCTAssertNil(report.baselineReconciliation, "011r-1 新快照不混入旧 011o 对账")
        XCTAssertEqual(report.judgments.scoreAvailablePointCount,
                       replay.points.filter { $0.scoreReport?.isAvailable == true }.count)
        XCTAssertEqual(report.judgments.scoreBandCounts,
                       DiagnosticJudgmentSummary.counts(replay.points.compactMap { $0.scoreReport?.band?.rawValue }))

        let encoded = try HealthSyncJSON.encode(report)
        let json = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(json.contains("current-hr-"))
        XCTAssertFalse(json.contains("history-hr-"))
        XCTAssertFalse(json.contains("latestSampleID"))
        XCTAssertFalse(json.contains("participantSampleIDs"))
        XCTAssertFalse(json.contains("participantWindowIDs"))
        XCTAssertFalse(json.contains("\"resultID\""))
        XCTAssertFalse(json.contains("anchorSampleID"), "短期变化不得导出参与样本标识")
        XCTAssertTrue(json.contains("\"finalScore\""))
        XCTAssertTrue(json.contains("\"shortTerm\""))
        XCTAssertEqual(try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: encoded), report)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "scoreReportSummary")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let legacyReport = try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: legacyData)
        XCTAssertNil(legacyReport.scoreReportSummary, "旧报告缺新字段时仍可解码")

        // 旧 011r-1/4 的 scoreReportSummary 没有 finalScore/shortTerm/规则参数，仍应按可选缺键解码。
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var olderSummary = try XCTUnwrap(older["scoreReportSummary"] as? [String: Any])
        for key in ["scoringLookbacks", "shortTermRule", "hrvWeightCurve"] { olderSummary.removeValue(forKey: key) }
        var olderMetrics = try XCTUnwrap(olderSummary["metricResults"] as? [[String: Any]])
        for index in olderMetrics.indices {
            olderMetrics[index].removeValue(forKey: "finalScore")
            olderMetrics[index].removeValue(forKey: "shortTerm")
        }
        olderSummary["metricResults"] = olderMetrics
        older["scoreReportSummary"] = olderSummary
        let olderData = try JSONSerialization.data(withJSONObject: older)
        let olderReport = try HealthSyncJSON.decode(DiagnosticSanitizedReport.self, from: olderData)
        let olderFacts = try XCTUnwrap(olderReport.scoreReportSummary)
        XCTAssertNil(olderFacts.shortTermRule)
        XCTAssertNil(olderFacts.hrvWeightCurve)
        XCTAssertNil(olderFacts.scoringLookbacks)
        XCTAssertTrue(olderFacts.metricResults.allSatisfy { $0.finalScore == nil && $0.shortTerm == nil })
        XCTAssertEqual(olderFacts.metricResults.map(\.periodScore), summary.metricResults.map(\.periodScore))
    }

    func testReplayValidationReportsFourHourBoundaryCoverageAndStaleDetection() {
        let boundary = base
        // 011r-4：同时给心率和 SDNN，恰好 4 小时时仍可综合评分；心率过期后不得按 HRV 单项兜底。
        let observations = history() + hrvHistory() + [
            observation("boundary-hr", value: 99, at: boundary),
            observation("boundary-sdnn", metric: .hrvSDNN, value: 60 + 2 * 1.4826 * 10, at: boundary)
        ]
        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: at(14_401), evaluationTimes: [at(14_400), at(14_401)], calendar: calendar
        )
        XCTAssertEqual(replay.acuteFreshnessSeconds, 14_400)
        XCTAssertEqual(replay.points.count, 2)
        XCTAssertNotEqual(replay.points[0].status, .abstained, "恰好 4 小时仍有有效样本，可参与判定")
        XCTAssertEqual(replay.points[1].status, .abstained, "4 小时零 1 秒过期，不得沿用旧值")
        XCTAssertNotNil(replay.points[0].scoreReport?.metricResult(for: .hrvSDNN)?.periodScore)
        XCTAssertNotNil(replay.points[1].scoreReport?.metricResult(for: .hrvSDNN)?.periodScore,
                        "HRV 过期仍参与评分，只是心率过期时整体不足，不能单指标补分")
        XCTAssertNil(replay.points[1].scoreReport?.score)
        XCTAssertEqual(replay.points[0].latestEvidenceSampledAt, boundary)
        XCTAssertEqual(replay.points[0].acuteFreshnessSeconds, 14_400)

        let validation = DiagnosticReplayValidation(replay: replay, calendar: calendar)
        XCTAssertEqual(validation.evaluatedPointCount, 2)
        XCTAssertEqual(validation.judgedPointCount, 1)
        XCTAssertEqual(validation.pointCoverage ?? -1, 0.5, accuracy: 1e-12)
        // 两个时点在同一分钟：分钟级只计一个评估分钟，且该分钟至少有一次可判定。
        XCTAssertEqual(validation.evaluatedMinuteCount, 1)
        XCTAssertEqual(validation.judgedMinuteCount, 1)
        XCTAssertEqual(validation.minuteCoverage ?? -1, 1, accuracy: 1e-12)
        XCTAssertEqual(validation.timePointCoverage ?? -1, 1, accuracy: 1e-12)
        XCTAssertEqual(validation.freshnessWindowSeconds, 14_400)
        XCTAssertEqual(validation.judgedPointWithEvidenceCount, 1)
        XCTAssertEqual(validation.boundaryJudgedPointCount, 1)
        XCTAssertEqual(validation.staleJudgedPointCount, 0)
        XCTAssertEqual(validation.staleJudgedRate ?? -1, 0, accuracy: 1e-12)
        XCTAssertEqual(validation.maximumJudgedEvidenceAgeSeconds, 14_400)
        XCTAssertEqual(validation.policyMismatchPointCount, 0)
        XCTAssertEqual(validation.freshnessMismatchPointCount, 0)
        XCTAssertTrue(validation.isRuleFrozen)
        XCTAssertEqual(validation.input?.evaluatedTimeCount, 2)
        XCTAssertEqual(validation.input?.candidateEvaluationTimeCount, 2)
        XCTAssertEqual(validation.input?.recordedArrivalTimeCount, observations.count)
        XCTAssertEqual(validation.input?.simulatedArrivalTimeCount, 0)
        XCTAssertEqual(DiagnosticReplayValidation.definitions.count, 4)

        let expired = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: at(14_401), evaluationTimes: [at(14_401)], calendar: calendar
        )
        XCTAssertEqual(expired.points[0].status, .abstained)
        let expiredValidation = DiagnosticReplayValidation(replay: expired, calendar: calendar)
        XCTAssertEqual(expiredValidation.judgedPointCount, 0)
        XCTAssertNil(expiredValidation.staleJudgedRate, "没有可判定证据时不得显示 0%")
        XCTAssertEqual(expiredValidation.boundaryJudgedPointCount, 0)

        // 正常引擎不会输出过期的非弃权点。篡改 at 后仅用于证明审计能识别陈旧误判。
        let judged = replay.points[0]
        let stalePoint = replayPointCopy(judged, at: at(14_401))
        let staleValidation = DiagnosticReplayValidation(
            replay: replayResultCopy(replay, points: [stalePoint]), calendar: calendar
        )
        XCTAssertEqual(staleValidation.judgedPointWithEvidenceCount, 1)
        XCTAssertEqual(staleValidation.staleJudgedPointCount, 1)
        XCTAssertEqual(staleValidation.staleJudgedRate ?? -1, 1, accuracy: 1e-12)
        XCTAssertEqual(staleValidation.boundaryJudgedPointCount, 0)
        XCTAssertEqual(staleValidation.maximumJudgedEvidenceAgeSeconds, 14_401)

        let mismatchedPoint = replayPointCopy(judged, policyVersion: "tampered-policy")
        let mismatchedValidation = DiagnosticReplayValidation(
            replay: replayResultCopy(replay, points: [mismatchedPoint]), calendar: calendar
        )
        XCTAssertEqual(mismatchedValidation.policyMismatchPointCount, 1)
        XCTAssertFalse(mismatchedValidation.isRuleFrozen)
    }

    func testReplayFreezesInputManifestRuleAndResultVersions() throws {
        let observations = currentHistory()
        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar
        )
        let reversed = DiagnosticReplayEngine.replay(
            observations: wrap(observations).reversed(), now: base, evaluationTimes: [base], calendar: calendar
        )
        XCTAssertEqual(replay.inputVersion, reversed.inputVersion, "输入相同的观测、顺序不同仍是同一输入版本")
        XCTAssertEqual(replay.ruleFingerprint, reversed.ruleFingerprint)
        XCTAssertTrue(replay.inputVersion?.hasPrefix("replay-input-v1-") == true)
        XCTAssertTrue(replay.ruleFingerprint?.hasPrefix("replay-rules-v1-") == true)
        XCTAssertTrue(replay.resultVersion.hasPrefix("replay-result-v1-"))
        XCTAssertEqual(replay.resultVersion, reversed.resultVersion)

        let manifest = try XCTUnwrap(replay.inputManifest)
        XCTAssertEqual(manifest.observationCount, observations.count)
        XCTAssertEqual(manifest.evaluatedTimeCount, 1)
        XCTAssertEqual(manifest.candidateEvaluationTimeCount, 1)
        XCTAssertEqual(manifest.recordedArrivalTimeCount, observations.count)
        XCTAssertEqual(manifest.simulatedArrivalTimeCount, 0)
        XCTAssertEqual(manifest.acceptedQualityCount, observations.count)
        XCTAssertEqual(manifest.metricCounts.values.reduce(0, +), observations.count)
        XCTAssertEqual(manifest.wasDownsampled, false)
        XCTAssertLessThanOrEqual(manifest.baselineHistoryObservationCount, observations.count)

        let data = try HealthSyncJSON.encode(replay)
        let decoded = try HealthSyncJSON.decode(DiagnosticReplayResult.self, from: data)
        XCTAssertEqual(decoded, replay)
        XCTAssertEqual(decoded.inputVersion, replay.inputVersion)
        XCTAssertEqual(decoded.ruleFingerprint, replay.ruleFingerprint)
        XCTAssertEqual(decoded.resultVersion, replay.resultVersion)

        var changed = observations
        let original = changed[0]
        changed[0] = observation(original.id, value: original.value + 1, at: original.sampledAt)
        let changedReplay = DiagnosticReplayEngine.replay(
            observations: wrap(changed), now: base, evaluationTimes: [base], calendar: calendar
        )
        XCTAssertNotEqual(changedReplay.inputVersion, replay.inputVersion, "输入值改变必须产生新输入版本")
        XCTAssertNotEqual(changedReplay.resultVersion, replay.resultVersion, "结果改变必须产生新结果版本")

        let missingArrival = wrap(observations).map {
            DiagnosticReplayObservation(observation: $0.observation, arrivalTimeAvailable: false)
        }
        let simulated = DiagnosticReplayEngine.replay(
            observations: missingArrival, now: base, evaluationTimes: [base], calendar: calendar
        )
        XCTAssertNotEqual(simulated.inputVersion, replay.inputVersion, "到达时间是否真实可得也属于冻结输入")
        XCTAssertEqual(simulated.inputManifest?.simulatedArrivalTimeCount, observations.count)
        XCTAssertEqual(simulated.inputManifest?.recordedArrivalTimeCount, 0)

        let experimentPolicy = DiagnosticExperimentParameters(immediateWindowSeconds: 30).effectivePolicy()
        let experiment = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar,
            deviationPolicy: experimentPolicy
        )
        // 011r-1 六窗评分不再读取旧 011s 偏差策略；旧参仅保留调用兼容，不能伪造出「新规则」。
        XCTAssertEqual(experiment.ruleFingerprint, replay.ruleFingerprint)
        XCTAssertEqual(experiment.resultVersion, replay.resultVersion)
        XCTAssertEqual(experiment.inputVersion, replay.inputVersion)
    }

    func testReplayFingerprintIncludesCanonicalConfirmedExclusions() {
        let observations = currentHistory()
        let plain = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar
        )
        XCTAssertEqual(plain.inputManifest?.confirmedExclusionCount, 0)
        let exercise = BaselineExcludedInterval(
            id: "exercise-a", kind: .confirmedExercise,
            start: at(-7_200), end: at(-5_400), confirmedAt: at(-5_000)
        )
        let sleep = BaselineExcludedInterval(
            id: "sleep-b", kind: .confirmedSleep,
            start: at(-10_800), end: at(-7_200), confirmedAt: at(-6_900)
        )
        let excluded = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar,
            confirmedExclusions: [exercise, sleep]
        )
        let reversed = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar,
            confirmedExclusions: [sleep, exercise]
        )
        XCTAssertEqual(excluded.inputVersion, reversed.inputVersion, "排除区间顺序不同仍是同一输入版本")
        XCTAssertEqual(excluded.ruleFingerprint, reversed.ruleFingerprint)
        XCTAssertEqual(excluded.resultVersion, reversed.resultVersion)
        XCTAssertNotEqual(excluded.inputVersion, plain.inputVersion, "确认排除必须进入冻结输入版本")
        XCTAssertNotEqual(excluded.ruleFingerprint, plain.ruleFingerprint, "确认排除必须进入规则指纹")
        XCTAssertEqual(excluded.inputManifest?.confirmedExclusionCount, 2)

        let changedKind = BaselineExcludedInterval(
            id: exercise.id, kind: .confirmedIllness,
            start: exercise.start, end: exercise.end, confirmedAt: exercise.confirmedAt
        )
        let altered = DiagnosticReplayEngine.replay(
            observations: wrap(observations), now: base, evaluationTimes: [base], calendar: calendar,
            confirmedExclusions: [changedKind, sleep]
        )
        XCTAssertNotEqual(altered.ruleFingerprint, excluded.ruleFingerprint, "排除种类变化必须改变规则指纹")
        XCTAssertNotEqual(altered.inputVersion, excluded.inputVersion)
    }

    func testReplayUsesHistoricalDayBoundaryAtEvaluationTime() {
        let midnight = calendar.startOfDay(for: base)
        let beforeMidnight = midnight.addingTimeInterval(-1)
        let lateYesterday = observation("late-yesterday", value: 98, at: midnight.addingTimeInterval(-60))
        let todayMidnight = observation("today-midnight", value: 70, at: midnight)
        let lateYesterdaySDNN = observation("late-yesterday-sdnn", metric: .hrvSDNN, value: 70, at: midnight.addingTimeInterval(-60))
        let todayMidnightSDNN = observation("today-midnight-sdnn", metric: .hrvSDNN, value: 70, at: midnight)
        var midnightContext: [BaselineObservation] = []
        var midnightHRV: [BaselineObservation] = []
        for day in 1...30 {
            let dayMidnight = calendar.date(byAdding: .day, value: -day, to: midnight)!
            for slot in 0..<3 {
                let when = dayMidnight.addingTimeInterval(Double(slot - 1) * 900)
                let value = 62 + Double((day * 3 + slot) % 17)
                midnightContext.append(observation("history-midnight-\(day)-\(slot)", value: value, at: when))
                let sdnnValue = 60 + Double((day * 5 + slot * 3) % 21)
                midnightHRV.append(observation(
                    "history-midnight-sdnn-\(day)-\(slot)", metric: .hrvSDNN, value: sdnnValue, at: when
                ))
            }
        }
        let all = history() + hrvHistory() + midnightContext + midnightHRV + [
            lateYesterday, todayMidnight, lateYesterdaySDNN, todayMidnightSDNN
        ]

        func visible(asOf date: Date) -> [BaselineObservation] {
            all.filter { $0.sampledAt <= date && $0.sampleEndedAt <= date && $0.arrivalAt <= date }
        }
        let beforeEvaluation = BaselineEngine.build(
            observations: visible(asOf: beforeMidnight), asOf: beforeMidnight, calendar: calendar
        )
        let afterEvaluation = BaselineEngine.build(
            observations: visible(asOf: midnight), asOf: midnight, calendar: calendar
        )
        let beforeSevenDay = beforeEvaluation.versions.first { $0.metric == .heartRate && $0.isSevenDayAllDay }
        let afterSevenDay = afterEvaluation.versions.first { $0.metric == .heartRate && $0.isSevenDayAllDay }
        XCTAssertEqual(beforeSevenDay?.windowEnd, calendar.startOfDay(for: beforeMidnight))
        XCTAssertFalse(beforeSevenDay?.includedSampleIDs.contains("late-yesterday") == true,
                       "D 为当时零点：午夜前的当天样本不应提前进入基线")
        XCTAssertEqual(afterSevenDay?.windowEnd, midnight)
        XCTAssertTrue(afterSevenDay?.includedSampleIDs.contains("late-yesterday") == true,
                      "过了午夜，昨天整天进入 [D−N,D) 基线窗口")
        XCTAssertFalse(afterSevenDay?.includedSampleIDs.contains("today-midnight") == true,
                       "D 当天零点样本被右开区间排除，不能作为今天的基线")

        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(all), now: base, evaluationTimes: [beforeMidnight, midnight], calendar: calendar
        )
        XCTAssertEqual(replay.points.count, 2)
        let direct = DeviationDetector.assess(
            evaluation: afterEvaluation, observations: visible(asOf: midnight),
            asOf: midnight, calendar: calendar
        )
        XCTAssertEqual(replay.points[1].status, direct.status)
        XCTAssertFalse(replay.points[1].decisionBaselineVersionIDs.isEmpty, "午夜也应有可用的同时段基线")
        XCTAssertEqual(replay.points[1].decisionBaselineVersionIDs, direct.decisionBaselineVersionIDs)
        XCTAssertEqual(replay.points[1].decisionSampleIDs, direct.decisionSampleIDs)
        XCTAssertEqual(Set(direct.scoreReport?.availableMetrics ?? []), Set([.heartRate, .hrvSDNN]),
                       "跨午夜后有 HR 与 SDNN 两项，才能验证两套动态基线都随 D 切换")
        XCTAssertTrue(direct.decisionSampleIDs.contains("today-midnight"))
        XCTAssertTrue(direct.decisionSampleIDs.contains("today-midnight-sdnn"))

        let beforeDirect = DeviationDetector.assess(
            evaluation: beforeEvaluation, observations: visible(asOf: beforeMidnight),
            asOf: beforeMidnight, calendar: calendar
        )
        XCTAssertEqual(replay.points[0].status, beforeDirect.status)
        XCTAssertEqual(replay.points[0].decisionBaselineVersionIDs, beforeDirect.decisionBaselineVersionIDs)
        XCTAssertNotEqual(replay.points[0].decisionBaselineVersionIDs, replay.points[1].decisionBaselineVersionIDs,
                          "跨午夜时 D 切换，版本不应混用昨天的日界")
    }

    func testReplayPreservesJointHeartRateAndHRVDecisionAtHistoricalPoint() {
        // 011r-1：两条指标都用 5 天 × 8 个 5 分钟格（50/70 交替 → M=60, MAD=10）构造基线，
        // 最新读数 = 60 + 2 × 1.4826 × 10 → 各 80 分。011r-4 按采样龄求动态权重（此处 SDNN 仅 10 秒龄，约 70%），
        // 两项子分都为 80，所以综合仍为 80 分（明显）；不再使用旧的固定 40% / 60% 权重。
        var baseHistory: [BaselineObservation] = []
        for day in 1...5 {
            let dayStart = calendar.date(byAdding: .day, value: -day, to: calendar.startOfDay(for: base))!
            for cell in 0..<8 {
                let when = dayStart.addingTimeInterval(TimeInterval((630 + cell * 5) * 60))
                let value = cell % 2 == 0 ? 50.0 : 70.0
                baseHistory.append(observation("history-hr-\(day)-\(cell)", value: value, at: when))
                baseHistory.append(observation("history-sdnn-\(day)-\(cell)", metric: .hrvSDNN, value: value, at: when))
            }
        }
        // 30 天历史让 7/30/90 三个周期全部可用（每指标 3 个中选窗口，共 6 个）。
        for day in 1...30 {
            let dayStart = calendar.date(byAdding: .day, value: -day, to: calendar.startOfDay(for: base))!
            for cell in 0..<8 {
                let when = dayStart.addingTimeInterval(TimeInterval((630 + cell * 5) * 60))
                let value = cell % 2 == 0 ? 50.0 : 70.0
                baseHistory.append(observation("history-hr-\(day)-\(cell)", value: value, at: when))
                baseHistory.append(observation("history-sdnn-\(day)-\(cell)", metric: .hrvSDNN, value: value, at: when))
            }
        }
        let high = 60 + 2 * 1.4826 * 10
        let hrSample = observation("joint-current-hr", metric: .heartRate, value: high, at: at(-30))
        let sdnnSample = observation("joint-current-sdnn", metric: .hrvSDNN, value: high, at: at(-10))
        let all = baseHistory + [hrSample, sdnnSample]
        let direct = DeviationDetector.assess(observations: all, asOf: base, calendar: calendar)
        XCTAssertEqual(direct.status, .obviousDeviation)
        XCTAssertEqual(direct.confirmationBasis, .joint)
        XCTAssertEqual(Set(direct.jointDecision?.participatingMetrics ?? []), Set([.heartRate, .hrvSDNN]))
        XCTAssertEqual(direct.scoreReport?.score ?? -1, 80, accuracy: 1e-9)

        let replay = DiagnosticReplayEngine.replay(
            observations: wrap(all), now: base, evaluationTimes: [base], calendar: calendar
        )
        guard let point = replay.points.first else { return XCTFail("应有一个联合判定回放点") }
        XCTAssertEqual(point.status, direct.status)
        XCTAssertEqual(point.band, direct.band)
        XCTAssertEqual(point.confirmationBasis, .joint)
        XCTAssertEqual(Set(point.jointDecision?.participatingMetrics ?? []), Set([.heartRate, .hrvSDNN]))
        XCTAssertEqual(point.decisionSampleIDs, direct.decisionSampleIDs)
        XCTAssertEqual(point.decisionSampleIDs, ["joint-current-hr", "joint-current-sdnn"])
        XCTAssertEqual(point.decisionBaselineVersionIDs, direct.decisionBaselineVersionIDs)
        XCTAssertEqual(point.decisionBaselineVersionIDs.count, 4, "011r-5 两项指标各 7 天与 30 天两个中选窗口")
        XCTAssertEqual(point.latestEvidenceSampledAt, at(-10), "联合判定使用可用的最新证据时间")
        let validation = DiagnosticReplayValidation(replay: replay, calendar: calendar)
        XCTAssertEqual(validation.judgedPointCount, 1)
        XCTAssertEqual(validation.judgedPointWithEvidenceCount, 1)
        XCTAssertTrue(validation.isRuleFrozen)
    }

    func testReplayCancellationStopsBeforeScoringAndReportsNoPoints() {
        let probe = ReplayCancellationProbe()
        let times = (0..<6).map { at(Double($0) * 10) }
        let result = DiagnosticReplayEngine.replay(
            observations: wrap(currentHistory()), now: base, evaluationTimes: times,
            calendar: calendar, shouldCancel: { probe.requestCancel() }
        )
        XCTAssertGreaterThan(probe.checkCount, 0)
        XCTAssertTrue(result.points.isEmpty)
        XCTAssertEqual(result.statusCounts, [:])
        XCTAssertEqual(result.sideEffects, .none)
    }

    func testReplayParallelEvaluationMatchesIndependentSinglePointReplays() {
        let wrappers = wrap(currentHistory())
        let times = [at(-1800), at(-120), at(-60), base]
        let first = DiagnosticReplayEngine.replay(
            observations: wrappers, now: base, evaluationTimes: times, calendar: calendar
        )
        let second = DiagnosticReplayEngine.replay(
            observations: wrappers, now: base, evaluationTimes: times, calendar: calendar
        )
        XCTAssertEqual(first, second, "并行回放的结果必须与再次执行完全一致")
        XCTAssertEqual(first.points.map(\.at), times, "tracker 消费与输出仍严格按时间顺序")
        for (index, when) in times.enumerated() {
            let direct = DiagnosticReplayEngine.replay(
                observations: wrappers, now: base, evaluationTimes: [when], calendar: calendar
            )
            XCTAssertEqual(first.points[index], direct.points.first, "多时点并行结果必须等于独立时点回放")
        }
        XCTAssertNotNil(first.inputVersion)
        XCTAssertNotNil(first.ruleFingerprint)
    }
}
