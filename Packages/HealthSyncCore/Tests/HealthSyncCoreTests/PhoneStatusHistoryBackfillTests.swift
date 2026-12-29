import XCTest
@testable import HealthSyncCore
import Foundation

/// 011q-14：历史状态自动补算引擎的 L1 测试（纯 Core，无 SwiftData / 通知 / 待评依赖）。
final class PhoneStatusHistoryBackfillTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private var dayStart: Date { calendar.startOfDay(for: date(2026, 12, 16, 0, 0)) }

    private func moment(daysAgo: Int, minuteOfDay: Int) -> Date {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: dayStart)!
        return calendar.date(bySettingHour: minuteOfDay / 60, minute: minuteOfDay % 60, second: 0, of: day)!
    }

    private func observe(
        _ id: String, value: Double, at when: Date, arrivalAt: Date? = nil,
        endedAt: Date? = nil, metric: BaselineMetric = .heartRate
    ) -> BaselineObservation {
        BaselineObservation(
            id: id, metric: metric, value: value, sampledAt: when,
            sampleEndedAt: endedAt ?? when, arrivalAt: arrivalAt ?? endedAt ?? when
        )
    }

    private func alternating(metric: BaselineMetric = .heartRate, daysAgo: [Int], startMinute: Int) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        for days in daysAgo {
            for cell in 0..<8 {
                result.append(observe(
                    "hist-\(metric.rawValue)-\(days)-\(cell)", value: cell.isMultiple(of: 2) ? 50 : 70,
                    at: moment(daysAgo: days, minuteOfDay: startMinute + cell * 5), metric: metric
                ))
            }
        }
        return result
    }

    /// 5 天 × 8 格双指标基线（11:00–11:35），加 11:45 与 12:00 两个时刻的心率与 HRV 锚点。
    /// 011r-4 方案五要求两项均有可用周期分，不能再以单指标场景声称存在可判定时点。
    private func scenarioObservations() -> [BaselineObservation] {
        alternating(metric: .heartRate, daysAgo: [5, 4, 3, 2, 1], startMinute: 660)
            + alternating(metric: .hrvSDNN, daysAgo: [5, 4, 3, 2, 1], startMinute: 660)
            + [
                observe("hr-anchor-1145", value: 80, at: date(2026, 12, 16, 11, 45)),
                observe("hr-anchor-1200", value: 60, at: date(2026, 12, 16, 12, 0)),
                observe("hrv-anchor-1145", value: 80, at: date(2026, 12, 16, 11, 45), metric: .hrvSDNN),
                observe("hrv-anchor-1200", value: 60, at: date(2026, 12, 16, 12, 0), metric: .hrvSDNN)
            ]
    }

    private func cached(from points: [PhoneStatusBackfillPoint]) -> [PhoneStatusBackfillCachedPoint] {
        points.map { PhoneStatusBackfillCachedPoint(targetAt: $0.targetAt, inputFingerprint: $0.inputFingerprint, ruleFingerprint: $0.ruleFingerprint) }
    }

    private func run(
        _ observations: [BaselineObservation],
        exclusions: [BaselineExcludedInterval] = [],
        start: Date, end: Date,
        computedAt: Date = Date(timeIntervalSince1970: 1797423000),
        existing: [PhoneStatusBackfillCachedPoint] = [],
        rule: String = PhoneStatusBackfillEngine.defaultRuleFingerprint,
        batchLimit: Int? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> PhoneStatusBackfillRunResult {
        PhoneStatusBackfillEngine().run(
            observations: observations, exclusions: exclusions,
            windowStart: start, windowEnd: end, calendar: calendar, computedAt: computedAt,
            existing: existing, ruleFingerprint: rule, batchLimit: batchLimit, shouldCancel: shouldCancel
        )
    }

    // MARK: - 网格

    func testTargetsAlignToWallClockFiveMinuteGrid() {
        let at = date(2026, 12, 16, 10, 2, 17)
        XCTAssertEqual(PhoneStatusBackfillEngine.alignedTarget(atOrBefore: at, calendar: calendar), date(2026, 12, 16, 10, 0))
        XCTAssertEqual(PhoneStatusBackfillEngine.alignedTarget(atOrAfter: at, calendar: calendar), date(2026, 12, 16, 10, 5))
        XCTAssertEqual(PhoneStatusBackfillEngine.alignedTarget(atOrBefore: date(2026, 12, 16, 10, 5), calendar: calendar), date(2026, 12, 16, 10, 5))
        let grid = PhoneStatusBackfillEngine.targets(
            windowStart: date(2026, 12, 16, 10, 0, 1), windowEnd: date(2026, 12, 16, 10, 20), calendar: calendar
        )
        XCTAssertEqual(grid, [5, 10, 15, 20].map { date(2026, 12, 16, 10, $0) })
        // 晚于实际计算时刻的目标时点不得出现。
        let capped = run(scenarioObservations(), start: date(2026, 12, 16, 11, 55), end: date(2026, 12, 16, 12, 20), computedAt: date(2026, 12, 16, 12, 3, 12))
        XCTAssertEqual(capped.points.map(\.targetAt), [date(2026, 12, 16, 11, 55), date(2026, 12, 16, 12, 0)])
    }

    // MARK: - 等价性

    func testEachTargetEqualsDeviationDetectorAssessAtThatTarget() {
        let observations = scenarioObservations()
        let start = date(2026, 12, 16, 11, 35)
        let end = date(2026, 12, 16, 12, 5)
        let result = run(observations, start: start, end: end)
        XCTAssertEqual(result.points.map(\.targetAt), PhoneStatusBackfillEngine.targets(windowStart: start, windowEnd: end, calendar: calendar))
        XCTAssertEqual(result.points.count, 7)
        XCTAssertNil(result.nextTarget)
        XCTAssertFalse(result.cancelled)
        XCTAssertTrue(result.points.contains { $0.status != .abstained }, "场景必须至少含一个可判定时点")
        for point in result.points {
            let direct = DeviationDetector.assess(observations: observations, asOf: point.targetAt, calendar: calendar)
            XCTAssertEqual(point.statusRaw, direct.status.rawValue, "status @ \(point.targetAt)")
            XCTAssertEqual(point.abstentionReasonRaw, direct.abstentionReason?.rawValue, "reason @ \(point.targetAt)")
            XCTAssertEqual(point.bandRaw, direct.scoreReport?.band?.rawValue, "band @ \(point.targetAt)")
            if let lhs = point.score, let rhs = direct.scoreReport?.score {
                XCTAssertEqual(lhs, rhs, accuracy: 1e-9)
            } else {
                XCTAssertNil(point.score)
                XCTAssertNil(direct.scoreReport?.score)
            }
            XCTAssertEqual(point.evidenceCount, direct.scoreReport?.participantSampleIDs.count ?? 0)
            let latest = direct.scoreReport?.metricResults.compactMap { $0.isFresh ? $0.latestSampledAt : nil }.max()
            XCTAssertEqual(point.latestEvidenceAt, latest)
            XCTAssertEqual(point.policyVersion, direct.policyVersion)
            XCTAssertEqual(point.computedAt, date(2026, 12, 16, 12, 10))
            XCTAssertNotEqual(point.computedAt, point.targetAt, "实际计算时刻与目标时点必须分开可追溯")
        }
    }

    // MARK: - 未来不可见

    func testFutureSampleAndFutureExclusionNeverAffectPastTargets() {
        let base = scenarioObservations().filter { $0.id != "hr-anchor-1200" }
        let start = date(2026, 12, 16, 11, 35)
        let end = date(2026, 12, 16, 12, 0)
        let before = run(base, start: start, end: end)
        let futureSample = observe("hr-future", value: 92, at: date(2026, 12, 16, 12, 0), arrivalAt: date(2026, 12, 16, 12, 0))
        let futureExclusion = BaselineExcludedInterval(
            id: "ex-future", kind: .confirmedExercise,
            start: date(2026, 12, 16, 11, 40), end: date(2026, 12, 16, 12, 30),
            confirmedAt: date(2026, 12, 16, 12, 0)
        )
        let after = run(base + [futureSample], exclusions: [futureExclusion], start: start, end: end)
        XCTAssertEqual(before.points.count, after.points.count)
        for (old, new) in zip(before.points, after.points) where old.targetAt < date(2026, 12, 16, 12, 0) {
            XCTAssertEqual(new, old, "未来样本/未来确认不得改变过去时点（含输入指纹）@ \(old.targetAt)")
        }
        let oldAtNoon = before.points.first { $0.targetAt == date(2026, 12, 16, 12, 0) }!
        let newAtNoon = after.points.first { $0.targetAt == date(2026, 12, 16, 12, 0) }!
        XCTAssertNotEqual(newAtNoon.inputFingerprint, oldAtNoon.inputFingerprint, "到达目标时刻的未来信息在该时点才生效")
    }

    // MARK: - 迟到 / 修订 / 删除

    func testLateArrivalBackfillsFromSampleTimeRatherThanArrivalTime() {
        let base = scenarioObservations()
        let start = date(2026, 12, 16, 11, 40)
        let end = date(2026, 12, 16, 12, 0)
        let initial = run(base, start: start, end: end)
        XCTAssertEqual(initial.points.map(\.targetAt), [40, 45, 50, 55, 60].map { date(2026, 12, 16, 11, $0) })
        // 样本在 11:50 已采完，11:55 才同步到达：历史重建按已采得的数据补齐，
        // 11:50 的目标应纳入它；更早的目标（11:40、11:45）仍不纳入；11:55 及以后照常纳入。
        let late = observe("hr-late", value: 91, at: date(2026, 12, 16, 11, 50), arrivalAt: date(2026, 12, 16, 11, 55))
        let updated = run(base + [late], start: start, end: end, existing: cached(from: initial.points))
        XCTAssertEqual(updated.points.map(\.targetAt), [date(2026, 12, 16, 11, 50), date(2026, 12, 16, 11, 55), date(2026, 12, 16, 12, 0)])
        XCTAssertEqual(updated.reusedCount, 2)
        let updatedFPs = Dictionary(uniqueKeysWithValues: updated.points.map { ($0.targetAt, $0.inputFingerprint) })
        for old in initial.points {
            if let newFP = updatedFPs[old.targetAt] {
                XCTAssertNotEqual(newFP, old.inputFingerprint)
            } else {
                XCTAssertLessThan(old.targetAt, date(2026, 12, 16, 11, 50))
            }
        }
        XCTAssertNil(updated.nextTarget)
    }

    func testArrivalDelayAloneDoesNotChangePastFingerprintOrResultAndFutureAcquisitionStillExcluded() {
        let base = scenarioObservations()
        let start = date(2026, 12, 16, 11, 40)
        let end = date(2026, 12, 16, 12, 0)
        let immediate = run(base, start: start, end: end)
        // 所有样本都晚一天才同步，但采样时间完全相同：历史重建必须与按时到达逐字段一致。
        let delayed = base.map { item in
            observe(item.id, value: item.value, at: item.sampledAt,
                    arrivalAt: item.sampledAt.addingTimeInterval(86_400), endedAt: item.sampleEndedAt,
                    metric: item.metric)
        }
        let rebuilt = run(delayed, start: start, end: end)
        XCTAssertEqual(rebuilt.points, immediate.points)
        // 相反，只要采样结束在未来，即便 arrivalAt 历史很早也不能偷看。
        let future = observe("hr-future-sampled", value: 99, at: date(2026, 12, 16, 12, 0),
                             arrivalAt: date(2026, 12, 16, 11, 0))
        let withFuture = run(base + [future], start: start, end: end)
        for point in withFuture.points where point.targetAt < date(2026, 12, 16, 12, 0) {
            let original = immediate.points.first { $0.targetAt == point.targetAt }!
            XCTAssertEqual(point, original)
        }
    }

    func testRevisionAndDeletionOnlyRecomputeTargetsWhoseInputsChanged() {
        let base = scenarioObservations()
        let start = date(2026, 12, 16, 11, 40)
        let end = date(2026, 12, 16, 12, 0)
        let initial = run(base, start: start, end: end)
        let cache = cached(from: initial.points)
        let affected = [date(2026, 12, 16, 11, 45), date(2026, 12, 16, 11, 50), date(2026, 12, 16, 11, 55), date(2026, 12, 16, 12, 0)]

        // 修订：同一条样本的值被改写。
        let revised = base.map { item -> BaselineObservation in
            guard item.id == "hr-anchor-1145" else { return item }
            return observe(item.id, value: 95, at: item.sampledAt, arrivalAt: item.arrivalAt)
        }
        let afterRevision = run(revised, start: start, end: end, existing: cache)
        XCTAssertEqual(afterRevision.points.map(\.targetAt), affected)
        XCTAssertEqual(afterRevision.reusedCount, 1, "11:40 尚未看到 11:45 的锚点")
        for point in afterRevision.points {
            let old = initial.points.first { candidate in candidate.targetAt == point.targetAt }!
            XCTAssertNotEqual(point.inputFingerprint, old.inputFingerprint)
        }

        // 删除：移除同一条锚点样本。
        let deleted = base.filter { $0.id != "hr-anchor-1145" && $0.id != "hrv-anchor-1145" }
        let afterDeletion = run(deleted, start: start, end: end, existing: cache)
        XCTAssertEqual(afterDeletion.points.map(\.targetAt), affected)
        XCTAssertEqual(afterDeletion.reusedCount, 1)
        XCTAssertEqual(afterDeletion.points.first { $0.targetAt == date(2026, 12, 16, 11, 45) }?.latestEvidenceAt, nil, "删除后 11:45 只剩历史基线，无新鲜锚点")

        // 无变化再次运行：全部命中缓存，不返回任何点。
        let unchanged = run(base, start: start, end: end, existing: cache)
        XCTAssertTrue(unchanged.points.isEmpty)
        XCTAssertEqual(unchanged.reusedCount, 5)
        XCTAssertNil(unchanged.nextTarget)
    }

    func testExclusionConfirmationOnlyAffectsTargetsAtOrAfterConfirmation() {
        let base = scenarioObservations()
        let start = date(2026, 12, 16, 11, 40)
        let end = date(2026, 12, 16, 12, 0)
        let initial = run(base, start: start, end: end)
        let exclusion = BaselineExcludedInterval(
            id: "ex-confirmed-late", kind: .confirmedExercise,
            start: date(2026, 12, 16, 11, 30), end: date(2026, 12, 16, 12, 30),
            confirmedAt: date(2026, 12, 16, 11, 50)
        )
        let updated = run(base, exclusions: [exclusion], start: start, end: end, existing: cached(from: initial.points))
        XCTAssertEqual(updated.points.map(\.targetAt), [date(2026, 12, 16, 11, 50), date(2026, 12, 16, 11, 55), date(2026, 12, 16, 12, 0)])
        XCTAssertEqual(updated.reusedCount, 2)
        // 排除生效后这些时点的输入指纹改变并重算，结果与带排除的直接评估一致；过去时点完全不变。
        for point in updated.points {
            let old = initial.points.first { candidate in candidate.targetAt == point.targetAt }!
            XCTAssertNotEqual(point.inputFingerprint, old.inputFingerprint)
            let direct = DeviationDetector.assess(observations: base, asOf: point.targetAt, calendar: calendar, confirmedExclusions: [exclusion])
            XCTAssertEqual(point.statusRaw, direct.status.rawValue)
            XCTAssertEqual(point.bandRaw, direct.scoreReport?.band?.rawValue)
            XCTAssertEqual(point.evidenceCount, direct.scoreReport?.participantSampleIDs.count ?? -1)
        }
    }

    // MARK: - 新鲜度与基线窗随目标时点

    func testFourHourFreshnessBoundaryIsEvaluatedAtEachTargetWithoutNewSamples() {
        // 12:00 时唯一新鲜锚点在 08:00（4 小时整）；12:05 时同一锚点过期 5 分钟。
        var observations = alternating(metric: .heartRate, daysAgo: [5, 4, 3, 2, 1], startMinute: 480)
            + alternating(metric: .hrvSDNN, daysAgo: [5, 4, 3, 2, 1], startMinute: 480)
        observations.append(observe("hr-anchor-0800", value: 80, at: date(2026, 12, 16, 8, 0)))
        observations.append(observe("hrv-anchor-0800", value: 80, at: date(2026, 12, 16, 8, 0), metric: .hrvSDNN))
        let result = run(observations, start: date(2026, 12, 16, 11, 55), end: date(2026, 12, 16, 12, 5))
        let atNoon = result.points.first { $0.targetAt == date(2026, 12, 16, 12, 0) }!
        XCTAssertNotEqual(atNoon.status, .abstained, "4 小时整仍有效")
        let at1205 = result.points.first { $0.targetAt == date(2026, 12, 16, 12, 5) }!
        XCTAssertEqual(at1205.status, .abstained)
        XCTAssertEqual(at1205.abstentionReason, .staleReading, "无新样本也必须按时点过期")
        let at1155 = result.points.first { $0.targetAt == date(2026, 12, 16, 11, 55) }!
        XCTAssertNotEqual(at1155.status, .abstained)
        // 同一锚点在三个目标时点给出不同状态，证明没有把某一时刻的判定沿用到其它时点。
        XCTAssertNotEqual(atNoon.inputFingerprint, at1205.inputFingerprint)
    }

    // MARK: - 分批 / 取消 / 续算

    func testBatchLimitAndResumeRebuildExactSameTimelineWithoutLossOrDuplicates() {
        let observations = scenarioObservations()
        let start = date(2026, 12, 16, 11, 35)
        let end = date(2026, 12, 16, 12, 5)
        let full = run(observations, start: start, end: end)
        XCTAssertEqual(full.points.count, 7)

        var cache: [PhoneStatusBackfillCachedPoint] = []
        var computed: [PhoneStatusBackfillPoint] = []
        var rounds = 0
        var cursor = start
        while true {
            let part = run(observations, start: cursor, end: end, existing: cache, batchLimit: 2)
            rounds += 1
            XCTAssertLessThanOrEqual(part.points.count, 2)
            computed += part.points
            cache = cached(from: computed)
            if let next = part.nextTarget {
                XCTAssertTrue(part.hasMore)
                cursor = next
            } else {
                XCTAssertFalse(part.hasMore)
                break
            }
            XCTAssertLessThan(rounds, 10)
        }
        XCTAssertEqual(rounds, 4, "7 点 / 每批 2 点 = 4 批")
        XCTAssertEqual(computed.map(\.targetAt), full.points.map(\.targetAt))
        XCTAssertEqual(computed.map(\.inputFingerprint), full.points.map(\.inputFingerprint))
        XCTAssertEqual(computed.map(\.statusRaw), full.points.map(\.statusRaw))
        XCTAssertEqual(Set(computed.map(\.targetAt)).count, computed.count, "续算不得重复")
    }

    func testCancellationStopsBeforeRemainingTargetsAndKeepsOnlyComputedPoints() {
        let observations = scenarioObservations()
        let start = date(2026, 12, 16, 11, 35)
        let end = date(2026, 12, 16, 12, 5)
        let probe = CancelProbe(cancelFromCall: 3)
        let result = run(observations, start: start, end: end, shouldCancel: { probe.shouldCancel() })
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(result.points.count, 2, "第 3 次检查前取消，只保留已算出的 2 个点")
        XCTAssertEqual(result.nextTarget, date(2026, 12, 16, 11, 45))
        XCTAssertTrue(result.hasMore)
        // 取消后续算：传入已保存的部分缓存，从 nextTarget 接着得到完整结果。
        let resumed = run(observations, start: result.nextTarget!, end: end, existing: cached(from: result.points))
        let combined = result.points + resumed.points
        let full = run(observations, start: start, end: end)
        XCTAssertEqual(combined.map(\.targetAt), full.points.map(\.targetAt))
        XCTAssertEqual(combined.map(\.inputFingerprint), full.points.map(\.inputFingerprint))

        // 立刻取消（未算出任何点）：不能产出空点充数。
        let immediate = run(observations, start: start, end: end, shouldCancel: { true })
        XCTAssertTrue(immediate.cancelled)
        XCTAssertTrue(immediate.points.isEmpty)
        XCTAssertEqual(immediate.nextTarget, start)
    }

    // MARK: - 缓存失效

    func testRuleFingerprintChangeInvalidatesCacheAndComputedAtDoesNot() {
        let observations = scenarioObservations()
        let start = date(2026, 12, 16, 11, 35)
        let end = date(2026, 12, 16, 12, 5)
        let old = run(observations, start: start, end: end, rule: "rule-old")
        let cache = cached(from: old.points)
        let sameRuleLater = run(observations, start: start, end: end, computedAt: date(2026, 12, 16, 12, 30), existing: cache, rule: "rule-old")
        XCTAssertTrue(sameRuleLater.points.isEmpty, "实际计算时刻变化不使结果失效")
        XCTAssertEqual(sameRuleLater.reusedCount, old.points.count)
        let newRule = run(observations, start: start, end: end, existing: cache, rule: "rule-new")
        XCTAssertEqual(newRule.reusedCount, 0)
        XCTAssertEqual(newRule.points.count, old.points.count, "规则/门槛指纹变化后所有目标重算")
        XCTAssertTrue(newRule.points.allSatisfy { $0.ruleFingerprint == "rule-new" })
        for point in newRule.points {
            let oldPoint = old.points.first { candidate in candidate.targetAt == point.targetAt }!
            XCTAssertNotEqual(point.inputFingerprint, oldPoint.inputFingerprint)
        }
    }

    // MARK: - 只读合并：同刻实时优先

    func testSameInstantRealtimeWinsAndOriginalRealtimeSecondsArePreserved() {
        let observations = scenarioObservations()
        let start = date(2026, 12, 16, 11, 55)
        let end = date(2026, 12, 16, 12, 5)
        let result = run(observations, start: start, end: end)
        let backfill = result.points
        let realtime = [
            PhoneStatusHistoryRealtimePoint(asOf: date(2026, 12, 16, 12, 0), statusRaw: DeviationStatus.obviousDeviation.rawValue, recordKey: "realtime-1200", recordedAt: date(2026, 12, 16, 12, 0, 20), computedAt: date(2026, 12, 16, 12, 0, 25)),
            PhoneStatusHistoryRealtimePoint(asOf: date(2026, 12, 16, 12, 2, 17), statusRaw: DeviationStatus.mildDeviation.rawValue, recordKey: "realtime-120217", recordedAt: date(2026, 12, 16, 12, 2, 19))
        ]
        let backfillBefore = backfill
        let realtimeBefore = realtime
        let merged = PhoneStatusHistoryTimeline.merge(backfill: backfill, realtime: realtime)
        XCTAssertEqual(backfill, backfillBefore, "合并不得改写补算数组")
        XCTAssertEqual(realtime, realtimeBefore, "合并不得改写实时数组")

        let atNoon = merged.filter { $0.asOf == date(2026, 12, 16, 12, 0) }
        XCTAssertEqual(atNoon.count, 1, "同刻不得出现两个竞争点")
        XCTAssertEqual(atNoon.first?.source, .realtime)
        XCTAssertEqual(atNoon.first?.statusRaw, DeviationStatus.obviousDeviation.rawValue)
        XCTAssertEqual(atNoon.first?.realtimeRecordKey, "realtime-1200")
        XCTAssertEqual(atNoon.first?.recordedAt, date(2026, 12, 16, 12, 0, 20))
        XCTAssertEqual(atNoon.first?.realtimeComputedAt, date(2026, 12, 16, 12, 0, 25), "实时实际计算时刻只读保留，不与目标时点混淆")
        XCTAssertEqual(atNoon.first?.supersededBackfill?.targetAt, date(2026, 12, 16, 12, 0), "被实时覆盖的补算仅作追溯留存")
        XCTAssertNotEqual(atNoon.first?.supersededBackfill?.statusRaw, atNoon.first?.statusRaw, "实时值不被补算替换")

        let rawSecond = merged.first { $0.realtimeRecordKey == "realtime-120217" }
        XCTAssertNotNil(rawSecond, "实时点保留原始秒，不吸附到整 5 分钟")
        XCTAssertEqual(rawSecond?.asOf, date(2026, 12, 16, 12, 2, 17))
        XCTAssertEqual(rawSecond?.statusRaw, DeviationStatus.mildDeviation.rawValue)
        XCTAssertEqual(rawSecond?.source, .realtime)

        // 11:55 与 12:05 仍只有补算来源；12:00 的补算不再单列。
        XCTAssertEqual(merged.filter { $0.source == .backfill }.map(\.asOf), [date(2026, 12, 16, 11, 55), date(2026, 12, 16, 12, 5)])
        XCTAssertEqual(merged.map(\.asOf), merged.map(\.asOf).sorted(), "时间线按时刻升序")
        XCTAssertEqual(merged.count, 4)
    }

    func testRealtimeOnlyRecordNotAtGridStillAppearsAndBackfillDoesNotOverwriteIt() {
        let realtime = [
            PhoneStatusHistoryRealtimePoint(asOf: date(2026, 12, 16, 12, 1, 30), statusRaw: DeviationStatus.similar.rawValue, recordKey: "rt-only", recordedAt: date(2026, 12, 16, 12, 1, 31))
        ]
        let merged = PhoneStatusHistoryTimeline.merge(backfill: [], realtime: realtime)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.source, .realtime)
        XCTAssertEqual(merged.first?.realtimeRecordKey, "rt-only")
        XCTAssertNil(merged.first?.backfill)
        XCTAssertEqual(merged.first?.asOf, date(2026, 12, 16, 12, 1, 30))
    }
}

/// 线程安全的取消探针：第 n 次（1-based）调用起返回 true。
private final class CancelProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let cancelFromCall: Int
    init(cancelFromCall: Int) { self.cancelFromCall = cancelFromCall }
    func shouldCancel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return calls >= cancelFromCall
    }
}
