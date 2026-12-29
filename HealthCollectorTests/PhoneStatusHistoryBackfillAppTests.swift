import XCTest
import HealthSyncCore
import SwiftData
@testable import HealthCollector

/// 011q-14：App 层补算仓储与后台调度 L1。验证独立表只读隔离、演示/真实分离、缓存指纹失效，
/// 以及调度器写入结果与纯引擎一致、不改写实时历史/快照。
@MainActor
final class PhoneStatusHistoryBackfillAppTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }()

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: AppSchema.schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func observe(_ id: String, value: Double, at when: Date, metric: BaselineMetric = .heartRate) -> BaselineObservation {
        BaselineObservation(id: id, metric: metric, value: value, unit: metric.canonicalUnit, sampledAt: when, sampleEndedAt: when, arrivalAt: when)
    }

    private func scenarioObservations(now: Date) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        let dayStart = calendar.startOfDay(for: now)
        for daysAgo in [5, 4, 3, 2, 1] {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: dayStart)!
            for cell in 0..<8 {
                let when = calendar.date(bySettingHour: 11, minute: cell * 5, second: 0, of: day)!
                result.append(observe("hist-\(daysAgo)-\(cell)", value: cell.isMultiple(of: 2) ? 50 : 70, at: when))
            }
        }
        result.append(observe("anchor-1145", value: 80, at: calendar.date(bySettingHour: 11, minute: 45, second: 0, of: now)!))
        result.append(observe("anchor-1200", value: 60, at: calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now)!))
        // 011r-4 方案五：同时补齐 HRV SDNN 的 4 天基线及两枚锚点，否则不能合成综合分。
        for anchorMinute in [11 * 60 + 45, 12 * 60] {
            for daysAgo in [4, 3, 2, 1] {
                let day = calendar.date(byAdding: .day, value: -daysAgo, to: dayStart)!
                for cell in 0..<2 {
                    let when = calendar.date(bySettingHour: anchorMinute / 60, minute: anchorMinute % 60 + cell * 5, second: 0, of: day)!
                    result.append(observe("sdnn-hist-\(anchorMinute)-\(daysAgo)-\(cell)", value: cell.isMultiple(of: 2) ? 50 : 70, at: when, metric: .hrvSDNN))
                }
            }
            result.append(observe("sdnn-anchor-\(anchorMinute)", value: anchorMinute == 11 * 60 + 45 ? 80 : 60,
                                  at: calendar.date(bySettingHour: anchorMinute / 60, minute: anchorMinute % 60, second: 0, of: now)!, metric: .hrvSDNN))
        }
        return result
    }

    private func point(
        target: Date, computed: Date, status: String = "abstained", input: String, rule: String,
        score: Double? = nil, reason: String? = "missingReading"
    ) -> PhoneStatusBackfillPoint {
        PhoneStatusBackfillPoint(
            targetAt: target, computedAt: computed, statusRaw: status, abstentionReasonRaw: reason,
            score: score, bandRaw: nil, policyVersion: "policy-v1", ruleFingerprint: rule,
            inputFingerprint: input, evidenceCount: 0, latestEvidenceAt: nil
        )
    }

    /// 补算写入只落在独立表；同刻实时记录与快照不变，演示与真实分键，输入指纹变化使缓存失效并原地更新。
    func testStoreUpsertsAreIsolatedDemoSeparatedAndInvalidateCacheByFingerprint() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let now = date(2026, 12, 16, 12, 0, 3)
        let target = date(2026, 12, 16, 11, 55)
        let rule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        XCTAssertTrue(rule.contains(PhoneStatusBackfillEngine.engineVersion))
        let realtime = PhoneStatusHistoryEntity(
            recordKey: "realtime|11:55", isDemo: false, asOf: target, recordedAt: date(2026, 12, 16, 11, 55, 17),
            statusRaw: "mildDeviation", policyVersion: "policy-v1", ruleFingerprint: "realtime-rule",
            sourceRaw: "realtime_assessment", journalPayload: Data([1, 2, 3])
        )
        let snapshot = PhoneStatusSnapshotEntity(
            snapshotKey: "real", payload: Data([4, 5, 6]), asOf: target, generatedAt: date(2026, 12, 16, 11, 56),
            dayKey: "2026-12-16", ruleFingerprint: rule, inputStamp: "orig-stamp", payloadSchemaVersion: 1
        )
        context.insert(realtime)
        context.insert(snapshot)
        try context.save()

        let first = point(target: target, computed: now, input: "input-v1", rule: rule)
        try PhoneStatusHistoryBackfillStore.upsert(context: context, points: [first], isDemo: false, ruleFingerprint: rule)
        var rows = try PhoneStatusHistoryBackfillStore.fetchWindow(
            context: context, isDemo: false, ruleFingerprint: rule, windowStart: target, windowEnd: target
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].recordKey, PhoneStatusHistoryBackfillStore.recordKey(isDemo: false, targetAt: target, ruleFingerprint: rule))
        XCTAssertEqual(rows[0].sourceRaw, PhoneStatusHistoryBackfillStore.sourceRaw)
        XCTAssertEqual(rows[0].statusRaw, "abstained")
        XCTAssertEqual(rows[0].targetAt, target)
        XCTAssertEqual(rows[0].computedAt, now, "实际计算时刻不得伪装成目标时点")
        let key = rows[0].recordKey
        var cached = try PhoneStatusHistoryBackfillStore.cachedPoints(
            context: context, isDemo: false, ruleFingerprint: rule, windowStart: target, windowEnd: target
        )
        XCTAssertEqual(cached.map(\.inputFingerprint), ["input-v1"])

        let revised = point(target: target, computed: now.addingTimeInterval(61), status: "similar", input: "input-v2", rule: rule, score: 12.3, reason: nil)
        try PhoneStatusHistoryBackfillStore.upsert(context: context, points: [revised], isDemo: false, ruleFingerprint: rule)
        rows = try PhoneStatusHistoryBackfillStore.fetchWindow(
            context: context, isDemo: false, ruleFingerprint: rule, windowStart: target, windowEnd: target
        )
        XCTAssertEqual(rows.count, 1, "同一目标时点与规则只保留一行，不重复累积")
        XCTAssertEqual(rows[0].recordKey, key)
        XCTAssertEqual(rows[0].inputFingerprint, "input-v2", "输入指纹变化原地失效")
        XCTAssertEqual(rows[0].statusRaw, "similar")
        XCTAssertEqual(rows[0].computedAt, now.addingTimeInterval(61))
        cached = try PhoneStatusHistoryBackfillStore.cachedPoints(
            context: context, isDemo: false, ruleFingerprint: rule, windowStart: target, windowEnd: target
        )
        XCTAssertEqual(cached.map(\.inputFingerprint), ["input-v2"])
        let decoded = try XCTUnwrap(PhoneStatusHistoryBackfillStore.points(
            context: context, isDemo: false, ruleFingerprint: rule, windowStart: target, windowEnd: target
        ).first)
        XCTAssertEqual(decoded.score, 12.3)
        XCTAssertEqual(decoded.targetAt, target)
        XCTAssertEqual(decoded.computedAt, now.addingTimeInterval(61))

        let demo = point(target: target, computed: now.addingTimeInterval(120), status: "obviousDeviation", input: "demo-input", rule: rule, score: 30, reason: nil)
        try PhoneStatusHistoryBackfillStore.upsert(context: context, points: [demo], isDemo: true, ruleFingerprint: rule)
        let realRows = try PhoneStatusHistoryBackfillStore.fetchWindow(
            context: context, isDemo: false, ruleFingerprint: rule, windowStart: target, windowEnd: target
        )
        let demoRows = try PhoneStatusHistoryBackfillStore.fetchWindow(
            context: context, isDemo: true, ruleFingerprint: rule, windowStart: target, windowEnd: target
        )
        XCTAssertEqual(realRows.map(\.inputFingerprint), ["input-v2"], "演示补算不得覆盖真实补算")
        XCTAssertEqual(demoRows.map(\.inputFingerprint), ["demo-input"])
        XCTAssertNotEqual(realRows[0].recordKey, demoRows[0].recordKey)

        let realtimes = try context.fetch(FetchDescriptor<PhoneStatusHistoryEntity>())
        XCTAssertEqual(realtimes.count, 1)
        XCTAssertEqual(realtimes[0].recordKey, "realtime|11:55")
        XCTAssertEqual(realtimes[0].asOf, target, "同刻实时记录保留原始秒")
        XCTAssertEqual(realtimes[0].recordedAt, date(2026, 12, 16, 11, 55, 17))
        XCTAssertEqual(realtimes[0].statusRaw, "mildDeviation")
        XCTAssertEqual(realtimes[0].sourceRaw, "realtime_assessment")
        XCTAssertEqual(realtimes[0].journalPayload, Data([1, 2, 3]), "实时记录的判定载体不得被补算改写")
        let snapshots = try context.fetch(FetchDescriptor<PhoneStatusSnapshotEntity>())
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots[0].payload, Data([4, 5, 6]))
        XCTAssertEqual(snapshots[0].inputStamp, "orig-stamp")
        XCTAssertEqual(snapshots[0].generatedAt, date(2026, 12, 16, 11, 56))
        XCTAssertEqual(snapshots[0].asOf, target, "补算不顶当前状态快照")
    }

    /// 集中后台调度：真实模式整 7 天窗口补算与纯引擎整批结果逐点一致；只写补算表，演示行、实时行与快照不变；
    /// 原始秒的目标网格保持整 5 分钟；相同输入再次触发命中缓存且不改写已有行的计算时刻。
    func testSchedulerBackfillMatchesEngineAndLeavesRealtimeDemoReaderStateUntouched() async throws {
        let container = try makeContainer()
        let setup = ModelContext(container)
        let now = date(2026, 12, 16, 12, 3, 17)
        let rule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        let realtime = PhoneStatusHistoryEntity(
            recordKey: "realtime|12:02:17", isDemo: false, asOf: date(2026, 12, 16, 12, 2, 17),
            recordedAt: date(2026, 12, 16, 12, 3), statusRaw: "mildDeviation", policyVersion: "policy-v1",
            ruleFingerprint: "realtime-rule", sourceRaw: "realtime_assessment", journalPayload: Data([7, 8, 9])
        )
        let snapshot = PhoneStatusSnapshotEntity(
            snapshotKey: "real", payload: Data([10, 11]), asOf: date(2026, 12, 16, 12, 2, 17),
            generatedAt: date(2026, 12, 16, 12, 3), dayKey: "2026-12-16", ruleFingerprint: rule,
            inputStamp: "stamp-before", payloadSchemaVersion: 1
        )
        setup.insert(realtime)
        setup.insert(snapshot)
        try setup.save()
        let demoHolder = date(2026, 11, 10, 10, 0)
        let demoPoint = point(target: demoHolder, computed: demoHolder, status: "similar", input: "demo-sentinel", rule: rule, score: 5, reason: nil)
        try PhoneStatusHistoryBackfillStore.upsert(context: setup, points: [demoPoint], isDemo: true, ruleFingerprint: rule)

        let observations = scenarioObservations(now: now)
        let request = PhoneStatusHistoryBackfillRequest(
            container: container, isDemo: false, observations: observations, exclusions: [], calendar: calendar, now: now
        )
        await PhoneStatusHistoryBackfillScheduler.shared.enqueue(request)
        await PhoneStatusHistoryBackfillScheduler.shared.waitForIdle(isDemo: false, container: container)
        let actor = PhoneStatusHistoryBackfillScheduler.shared
        let key = "\(ObjectIdentifier(container))|false"
        let failure = await actor.failureDescription(for: key)
        XCTAssertNil(failure)

        let windowStart = now.addingTimeInterval(-PhoneStatusHistoryBackfillStore.windowSeconds)
        let expected = PhoneStatusBackfillEngine().run(
            observations: observations, exclusions: [], windowStart: windowStart, windowEnd: now,
            calendar: calendar, computedAt: now, ruleFingerprint: rule
        ).points
        let check = ModelContext(container)
        let stored = try PhoneStatusHistoryBackfillStore.points(
            context: check, isDemo: false, ruleFingerprint: rule, windowStart: windowStart, windowEnd: now
        )
        XCTAssertEqual(stored.count, expected.count)
        XCTAssertGreaterThan(stored.count, 0)
        XCTAssertTrue(stored.contains { $0.status != .abstained }, "场景必须至少含一个可判定时点")
        for (lhs, rhs) in zip(stored, expected) {
            XCTAssertEqual(lhs.targetAt, rhs.targetAt)
            XCTAssertEqual(lhs.statusRaw, rhs.statusRaw)
            XCTAssertEqual(lhs.abstentionReasonRaw, rhs.abstentionReasonRaw)
            XCTAssertEqual(lhs.inputFingerprint, rhs.inputFingerprint)
            XCTAssertEqual(lhs.targetAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 300), 0, accuracy: 0.001)
            XCTAssertEqual(lhs.computedAt, now, "实际计算时刻与目标时点分开记录")
        }
        let persisted = try PhoneStatusHistoryBackfillStore.fetchWindow(
            context: check, isDemo: false, ruleFingerprint: rule, windowStart: windowStart, windowEnd: now
        )
        XCTAssertTrue(persisted.allSatisfy { $0.sourceRaw == "history_backfill" && $0.computedAt == now })

        let demo = try PhoneStatusHistoryBackfillStore.points(
            context: check, isDemo: true, ruleFingerprint: rule, windowStart: demoHolder, windowEnd: demoHolder
        )
        XCTAssertEqual(demo, [demoPoint], "真实模式补算不得触碰演示补算行")
        let realtimes = try check.fetch(FetchDescriptor<PhoneStatusHistoryEntity>())
        XCTAssertEqual(realtimes.count, 1)
        XCTAssertEqual(realtimes[0].asOf, realtime.asOf, "实时时点保留原始秒，不被整 5 分钟补算吸附")
        XCTAssertEqual(realtimes[0].recordedAt, realtime.recordedAt)
        XCTAssertEqual(realtimes[0].statusRaw, realtime.statusRaw)
        XCTAssertEqual(realtimes[0].sourceRaw, "realtime_assessment")
        XCTAssertEqual(realtimes[0].journalPayload, Data([7, 8, 9]))
        let snapshots = try check.fetch(FetchDescriptor<PhoneStatusSnapshotEntity>())
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots[0].payload, Data([10, 11]))
        XCTAssertEqual(snapshots[0].inputStamp, "stamp-before")
        XCTAssertEqual(snapshots[0].generatedAt, snapshot.generatedAt)
        XCTAssertEqual(snapshots[0].asOf, snapshot.asOf)

        // 相同观测、稍后时刻再次触发：全部目标命中缓存，不更新已有行的实际计算时间；窗口外旧行保留。
        let replayNow = now.addingTimeInterval(60)
        let replay = PhoneStatusHistoryBackfillRequest(
            container: container, isDemo: false, observations: observations, exclusions: [], calendar: calendar, now: replayNow
        )
        await actor.enqueue(replay)
        await actor.waitForIdle(isDemo: false, container: container)
        let replayFailure = await actor.failureDescription(for: key)
        XCTAssertNil(replayFailure)
        let replayCheck = ModelContext(container)
        let replayStart = replayNow.addingTimeInterval(-PhoneStatusHistoryBackfillStore.windowSeconds)
        let afterReplay = try PhoneStatusHistoryBackfillStore.points(
            context: replayCheck, isDemo: false, ruleFingerprint: rule, windowStart: replayStart, windowEnd: replayNow
        )
        XCTAssertEqual(afterReplay.count, expected.count)
        XCTAssertTrue(afterReplay.allSatisfy { $0.computedAt == now }, "缓存命中不应重算或改写实际计算时刻")
        XCTAssertEqual(afterReplay.map(\.targetAt), expected.map(\.targetAt))
    }

    /// T-011-29 v1.1：界面必须写明按目标时刻已采得（允许后来到达）判可见性，不得再用到达时刻口径。
    func testScopeNoticeUsesSampledAvailabilityAndAllowsLaterArrival() {
        let copy = PhoneStatusHistoryBackfillCopy.scopeNotice
        XCTAssertTrue(copy.contains("目标时刻已采得的样本（允许后来到达）"), copy)
        XCTAssertTrue(copy.contains("已确认的运动排除"), copy)
        XCTAssertTrue(copy.contains("不补提醒或待评"), copy)
        XCTAssertTrue(copy.contains("也不计入实时成功率"), copy)
        XCTAssertFalse(copy.contains("之前已到达"), copy)
        XCTAssertFalse(copy.contains("到达时间"), copy)
        XCTAssertFalse(copy.contains("按到达"), copy)
    }
}
