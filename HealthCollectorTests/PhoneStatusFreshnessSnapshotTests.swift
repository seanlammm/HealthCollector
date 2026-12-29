import XCTest
import HealthSyncCore
import SwiftData
@testable import HealthCollector

private actor SnapshotKeyTraceCounter {
    private(set) var started = 0
    private(set) var active = 0
    private(set) var maxActive = 0
    func enter() {
        started += 1; active += 1; maxActive = max(maxActive, active)
    }
    func leave() { active -= 1 }
}

/// 011q-9 / T-011-25：快照有效期以指标采样时间 4h 计，含边界；同刻同输入才复用，跨时点不复用。
@MainActor
final class PhoneStatusFreshnessSnapshotTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: AppSchema.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
    }

    private func utcDate(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    private func latestSampledAt(_ data: PhoneStatusScreenData) throws -> Date {
        let report = try XCTUnwrap(data.assessment.scoreReport)
        return try XCTUnwrap(report.metricResults.compactMap { $0.isFresh ? $0.latestSampledAt : nil }.min())
    }

    /// 仅测试慢计算时序：把 fixture 的唯一评分时点平移到 HRV 已在 2–6 小时权重窗口内的起算时刻。
    /// 原始 HR/HRV 采样、周期分与可用权重保持来自同一 fixture，不改产品评分。
    private func fixtureScoreAsOf(_ asOf: Date) throws -> PhoneStatusScreenData {
        let data = PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 10, 30))
        let encoded = try JSONEncoder().encode(data)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var assessment = try XCTUnwrap(object["assessment"] as? [String: Any])
        var scoreReport = try XCTUnwrap(assessment["scoreReport"] as? [String: Any])
        let timestamp = asOf.timeIntervalSinceReferenceDate
        object["asOf"] = timestamp
        assessment["asOf"] = timestamp
        assessment["evaluationAsOf"] = timestamp
        scoreReport["asOf"] = timestamp
        assessment["scoreReport"] = scoreReport
        object["assessment"] = assessment
        return try JSONDecoder().decode(
            PhoneStatusScreenData.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    func testSnapshotFreshAtFourHourBoundaryAndHistoricalOneSecondAfterWithoutNewSamples() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let data = PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 10, 30))
        let sampled = try latestSampledAt(data)
        let now = sampled
        let saved = try PhoneStatusSnapshotStore.save(data, context: context, isDemo: false, generatedAt: now, inputStamp: "fresh-a")
        let weightStart = sampled.addingTimeInterval(2 * 3600)
        let boundary = sampled.addingTimeInterval(DeviationScorePolicy.current.freshnessSeconds)
        XCTAssertEqual(PhoneStatusSnapshotStore.staleness(stored: saved, now: now, currentInputStamp: "fresh-a"), .fresh)
        XCTAssertEqual(PhoneStatusSnapshotStore.staleness(stored: saved, now: weightStart.addingTimeInterval(-1), currentInputStamp: "fresh-a"), .fresh)
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: saved, now: weightStart, currentInputStamp: "fresh-a"), .fresh,
            "恰好 2 小时权重仍为上限；任务在该边界立即复核，随后按一分钟更新"
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: saved, now: boundary, currentInputStamp: "fresh-a"), .weightAging,
            "4 小时 HRV 仍参与，但按实际采样龄的权重仍需重算"
        )
        XCTAssertFalse(PhoneStatusSnapshotStaleness.weightAging.isHistorical, "权重将更新不等于旧结论作废")
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: saved, now: boundary.addingTimeInterval(1), currentInputStamp: "fresh-a"), .sampleExpired,
            "心率同时超过 4 小时，才进入真正不可参与的历史回看"
        )
        let loaded = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context, isDemo: false))
        XCTAssertEqual(loaded.asOf, saved.asOf, "过期是判定失效，不应改写旧记录的原判定时点")
        XCTAssertTrue(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count >= 1)
    }

    func testRecomputeOnWeightAgingRefreshesAssessmentCutoffWithNoNewSample() async throws {
        let container = try makeContainer()
        let data = PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 10, 30))
        let sampled = try latestSampledAt(data)
        let weightStart = sampled.addingTimeInterval(2 * 3600)
        // 用真实输入指纹保存带当前评分结果的 fixture：空库没有样本，live 重建的结果不含 scoreReport。
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: container.mainContext, isDemo: false)
        let saved = try PhoneStatusSnapshotStore.save(
            data, context: container.mainContext, isDemo: false, generatedAt: data.asOf, inputStamp: stamp
        )
        let atStart = try await PhoneStatusSnapshotService.loadOrRecompute(
            container: container, isDemo: false, now: weightStart
        )
        XCTAssertEqual(atStart.generatedAt, saved.generatedAt, "恰好 2 小时权重仍为上限，同一输入仍可复用旧快照")
        XCTAssertEqual(atStart.inputStamp, stamp, "复用真实输入指纹")

        let later = weightStart.addingTimeInterval(1)
        let recomputed = try await PhoneStatusSnapshotService.loadOrRecompute(container: container, isDemo: false, now: later)
        XCTAssertEqual(recomputed.inputStamp, saved.inputStamp, "没有新样本、输入指纹不变")
        XCTAssertEqual(recomputed.asOf, later, "跨过 2 小时权重起点后必须按新时刻无新样本重判")
        XCTAssertEqual(recomputed.generatedAt, later)
        XCTAssertGreaterThan(recomputed.generatedAt, saved.generatedAt)
        let completedAt = try XCTUnwrap(recomputed.completedAt)
        XCTAssertGreaterThanOrEqual(completedAt, recomputed.generatedAt)
        let reloaded = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: container.mainContext, isDemo: false))
        XCTAssertEqual(reloaded.completedAt, completedAt, "完成时刻随快照持久化，跨启动仍沿用同一宽限锚点")
    }

    func testSlowSnapshotComputeIsFreshFromCompletionAndSchedulesNextTickFromThere() throws {
        let container = try makeContainer()
        let original = PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 10, 30))
        let sampled = try latestSampledAt(original)
        let start = sampled.addingTimeInterval(2 * 3600)
        let slowStart = start.addingTimeInterval(30 * 60)
        let data = try fixtureScoreAsOf(slowStart)
        let report = try XCTUnwrap(data.assessment.scoreReport)
        let completedAt = slowStart.addingTimeInterval(65) // 起算到完成超过一分钟
        let saved = try PhoneStatusSnapshotStore.save(
            data, context: container.mainContext, isDemo: false,
            generatedAt: slowStart, completedAt: completedAt, inputStamp: "slow-compute"
        )
        XCTAssertEqual(try XCTUnwrap(saved.completedAt), completedAt)
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: saved, now: completedAt.addingTimeInterval(1), currentInputStamp: "slow-compute"),
            .fresh,
            "刚完成的结果按完成时刻享有 60 秒宽限，不能因起算 asOf 已过 66 秒而立刻重试"
        )
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(
                report: report, now: completedAt.addingTimeInterval(1), completedAt: saved.completedAt
            ), completedAt.addingTimeInterval(60),
            "后续每分重算要从完成时刻起排，不能沿用已经过去的起算分钟"
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: saved, now: completedAt.addingTimeInterval(60.001), currentInputStamp: "slow-compute"),
            .weightAging
        )
        let loaded = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: container.mainContext, isDemo: false))
        XCTAssertEqual(loaded.completedAt, completedAt)
    }

    func testCoalescerDoesNotShareDifferentTimeOrInputKeysAndRemainsSerial() async throws {
        let coalescer = SnapshotComputationCoalescer()
        let trace = SnapshotKeyTraceCounter()
        let now = Date()
        let data = PhoneStatusDataBuilder.fixture(asOf: now)
        let sample = PhoneStatusStoredSnapshot(data: data, asOf: data.asOf, generatedAt: now,
            dayKey: PhoneStatusSnapshotStore.dayKey(for: now), ruleFingerprint: PhoneStatusSnapshotStore.ruleFingerprint(), inputStamp: "a")
        let first = Task {
            try await coalescer.coalesce(key: "t1|input-a") {
                await trace.enter()
                try await Task.sleep(nanoseconds: 120_000_000)
                await trace.leave()
                return sample
            }
        }
        while await trace.started < 1 { try await Task.sleep(nanoseconds: 5_000_000) }
        let second = Task {
            try await coalescer.coalesce(key: "t2|input-a") {
                await trace.enter()
                try await Task.sleep(nanoseconds: 20_000_000)
                await trace.leave()
                return sample
            }
        }
        _ = try await (first.value, second.value)
        let started = await trace.started
        let maxActive = await trace.maxActive
        XCTAssertEqual(started, 2, "时点不同不得复用同一在途结果")
        XCTAssertEqual(maxActive, 1, "不同键隔离并串行执行，旧任务不覆盖新任务")
    }
}
