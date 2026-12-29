import XCTest
import HealthSyncCore
import SwiftData
@testable import HealthCollector

private actor SnapshotCoalescingTrace {
    private(set) var started = 0
    private(set) var active = 0
    private(set) var maxActive = 0

    func enter() {
        started += 1
        active += 1
        maxActive = max(maxActive, active)
    }

    func leave() { active -= 1 }
}

/// 011q-9 / DEF-011-026：同容器/模式/排除区间的在途快照计算共享一次实际全量；
/// 共享键不含 now，也不含在启动补采期间不断变化的输入指纹。
/// 结果交给调用方前仍按调用方自己的 now/最新输入/排除区间复核 freshness，不把旧输入交付为当前。
@MainActor
final class PhoneStatusSnapshotCoalescingTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10, _ minute: Int = 30) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func insertHeartRate(_ context: ModelContext, at time: Date, value: Double, id: String) {
        context.insert(SampleEntity(
            uuid: id,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
            rawValue: value, rawUnit: "count/min",
            sourceName: "011p-test", sourceBundleIdentifier: "com.example.011p.test",
            sourceKey: "011p-test", observedAt: time, isDemo: false
        ))
    }

    /// 插入 30 天、每天 3 个上午样本（09:30/09:45/10:00），返回最新样本时间。
    @discardableResult
    private func seedThirtyDays(_ container: ModelContainer, reference: Date, prefix: String) throws -> Date {
        let context = container.mainContext
        var latest = Date.distantPast
        for day in 0..<30 {
            let dayDate = Calendar.current.date(byAdding: .day, value: -day, to: reference)!
            let base = Calendar.current.date(bySettingHour: 9, minute: 30, second: 0, of: dayDate)!
            for slot in 0..<3 {
                let time = base.addingTimeInterval(Double(slot) * 15 * 60)
                insertHeartRate(context, at: time, value: 60 + Double((day * 3 + slot) % 21), id: "\(prefix)-\(day)-\(slot)")
                latest = max(latest, time)
            }
        }
        try context.save()
        return latest
    }

    /// 等全局全量计数在宿主 App 启动/其他测试遗留活动结束后稳定，再开始本测试自己的计数区间。
    private func quiescentComputeCount() async -> Int {
        var last = PerformanceCounter011p.liveFullComputeCount
        var stableSamples = 0
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let current = PerformanceCounter011p.liveFullComputeCount
            if current == last {
                stableSamples += 1
                if stableSamples >= 3 { return current }
            } else {
                last = current
                stableSamples = 0
            }
        }
        return last
    }

    // MARK: - Coalescing key

    func testCoalescingKeySharesAcrossStampChangesButSeparatesModeExclusionsAndContainer() throws {
        let containerA = try makeContainer()
        let containerB = try makeContainer()
        let now = date(2026, 12, 16)
        let exercise = BaselineExcludedInterval(
            id: "motion-1", kind: .confirmedExercise,
            start: now.addingTimeInterval(-3600), end: now, confirmedAt: now
        )
        let otherKind = BaselineExcludedInterval(
            id: "motion-1", kind: .confirmedSleep,
            start: now.addingTimeInterval(-3600), end: now, confirmedAt: now
        )
        let shifted = BaselineExcludedInterval(
            id: "motion-1", kind: .confirmedExercise,
            start: now.addingTimeInterval(-7200), end: now, confirmedAt: now
        )
        let laterConfirmed = BaselineExcludedInterval(
            id: "motion-1", kind: .confirmedExercise,
            start: now.addingTimeInterval(-3600), end: now, confirmedAt: now.addingTimeInterval(60)
        )
        let second = BaselineExcludedInterval(
            id: "motion-2", kind: .confirmedExercise,
            start: now.addingTimeInterval(-1800), end: now, confirmedAt: now
        )

        let base = PhoneStatusSnapshotService.coalescingKey(
            container: containerA, isDemo: false, exclusions: [exercise]
        )
        // 同一容器/模式/排除区间：共享键不携带调用时刻或输入指纹；指纹由计算后复核验证。
        XCTAssertEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: false, exclusions: [exercise]
            )
        )
        let bothExclusionsReordered = PhoneStatusSnapshotService.coalescingKey(
            container: containerA, isDemo: false, exclusions: [second, exercise]
        )
        XCTAssertEqual(
            bothExclusionsReordered,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: false, exclusions: [exercise, second]
            ),
            "排除区间按内容（排序后）入键，顺序不影响"
        )
        XCTAssertNotEqual(base, bothExclusionsReordered, "多一条排除区间必须改变共享键")
        XCTAssertNotEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: true, exclusions: [exercise]
            ), "演示与真实模式不得共享"
        )
        XCTAssertNotEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: false, exclusions: []
            ), "排除区间变化不得共享"
        )
        XCTAssertNotEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: false, exclusions: [otherKind]
            ), "排除区间 kind 变化不得共享"
        )
        XCTAssertNotEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: false, exclusions: [shifted]
            ), "排除区间时间变化不得共享"
        )
        XCTAssertNotEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerA, isDemo: false, exclusions: [laterConfirmed]
            ), "排除区间确认时刻变化不得共享"
        )
        XCTAssertNotEqual(
            base,
            PhoneStatusSnapshotService.coalescingKey(
                container: containerB, isDemo: false, exclusions: [exercise]
            ), "不同容器不得共享"
        )
    }

    // MARK: - Coalescer behavior

    func testCoalescerSameKeyRunsOnceAndDifferentKeysStaySerial() async throws {
        let now = date(2026, 12, 16)
        let data = PhoneStatusDataBuilder.fixture(asOf: now)
        let sample = PhoneStatusStoredSnapshot(
            data: data, asOf: data.asOf, generatedAt: now,
            dayKey: PhoneStatusSnapshotStore.dayKey(for: now),
            ruleFingerprint: PhoneStatusSnapshotStore.ruleFingerprint(),
            inputStamp: "coalesced"
        )
        let sameKey = SnapshotComputationCoalescer()
        let sameTrace = SnapshotCoalescingTrace()
        let first = Task {
            try await sameKey.coalesce(key: "same") {
                await sameTrace.enter()
                try await Task.sleep(nanoseconds: 120_000_000)
                await sameTrace.leave()
                return sample
            }
        }
        var started = await sameTrace.started
        while started < 1 {
            try await Task.sleep(nanoseconds: 5_000_000)
            started = await sameTrace.started
        }
        let joined = try await sameKey.coalesce(key: "same") {
            await sameTrace.enter()
            return sample
        }
        let firstValue = try await first.value
        XCTAssertEqual(firstValue.generatedAt, joined.generatedAt)
        let sameStarted = await sameTrace.started
        XCTAssertEqual(sameStarted, 1, "同 key 在途计算只启动一次")

        let serial = SnapshotComputationCoalescer()
        let serialTrace = SnapshotCoalescingTrace()
        let slow = Task {
            try await serial.coalesce(key: "k1") {
                await serialTrace.enter()
                try await Task.sleep(nanoseconds: 120_000_000)
                await serialTrace.leave()
                return sample
            }
        }
        var serialStarted = await serialTrace.started
        while serialStarted < 1 {
            try await Task.sleep(nanoseconds: 5_000_000)
            serialStarted = await serialTrace.started
        }
        let next = Task {
            try await serial.coalesce(key: "k2") {
                await serialTrace.enter()
                try await Task.sleep(nanoseconds: 20_000_000)
                await serialTrace.leave()
                return sample
            }
        }
        _ = try await (slow.value, next.value)
        let startedKeys = await serialTrace.started
        let maxActive = await serialTrace.maxActive
        XCTAssertEqual(startedKeys, 2, "不同 key 不复用同一次执行")
        XCTAssertEqual(maxActive, 1, "不同 key 依次执行，旧任务不覆盖新任务")
    }

    // MARK: - Service

    /// 011q-9 / DEF-011-026：启动补采/修复会在全量计算期间连续改输入指纹。
    /// 同范围的在途任务必须被所有新请求继续共享，不能每个指纹各排一个全量。
    /// 这里不追求人为精确调度，而是给足真实计算窗口并在其活跃时连续写库、并发请求，
    /// 断言最终只多一次共享重算且所有调用方拿到的结果都按最新指纹新鲜。
    func testInputWritesDuringInFlightFullComputeShareNextRecomputeInsteadOfQueuingPerStamp() async throws {
        let container = try makeContainer()
        let reference = date(2026, 12, 16)
        let context = container.mainContext
        for day in 0..<30 {
            let dayDate = Calendar.current.date(byAdding: .day, value: -day, to: reference)!
            let base = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: dayDate)!
            for slot in 0..<12 {
                insertHeartRate(
                    context, at: base.addingTimeInterval(Double(slot) * 5 * 60),
                    value: 60 + Double((day * 12 + slot) % 23), id: "churn-seed-\(day)-\(slot)"
                )
            }
        }
        try context.save()
        let now = reference
        let baseline = await quiescentComputeCount()
        let first = Task {
            try await PhoneStatusSnapshotService.loadOrRecompute(
                container: container, isDemo: false, now: now
            )
        }
        var waited = 0
        while PerformanceCounter011p.liveFullComputeCount == baseline, waited < 5000 {
            try await Task.sleep(nanoseconds: 2_000_000)
            waited += 1
        }
        XCTAssertGreaterThan(PerformanceCounter011p.liveFullComputeCount, baseline, "首份全量应已开始")
        let writer = ModelContext(container)
        var tasks = [first]
        var stamps: [String] = []
        for index in 0..<3 {
            insertHeartRate(
                writer, at: now.addingTimeInterval(Double(index + 1) * 2), value: 78 + Double(index),
                id: "churn-new-\(index)"
            )
            try writer.save()
            stamps.append(try PhoneStatusSnapshotStore.inputStamp(
                context: ModelContext(container), isDemo: false
            ))
            tasks.append(Task {
                try await PhoneStatusSnapshotService.loadOrRecompute(
                    container: container, isDemo: false, now: now
                )
            })
        }
        for task in tasks {
            let stored = try await task.value
            let stamp = try PhoneStatusSnapshotStore.inputStamp(
                context: ModelContext(container), isDemo: false
            )
            XCTAssertEqual(stored.inputStamp, stamp, "每个调用方拿到的必须是按最新输入保存的快照")
            XCTAssertEqual(
                PhoneStatusSnapshotStore.staleness(
                    stored: stored, now: now, currentInputStamp: stamp,
                    calendar: stored.data.calendar, confirmedExclusions: []
                ), .fresh
            )
        }
        XCTAssertEqual(Set(stamps).count, 3, "三次写入确实改变了输入指纹")
        let delta = PerformanceCounter011p.liveFullComputeCount - baseline
        XCTAssertEqual(delta, 2, "首算期间三次指纹变化只额外触发一次共享重算，而不是排队三次")
        let persisted = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: ModelContext(container), isDemo: false))
        XCTAssertEqual(persisted.inputStamp, try PhoneStatusSnapshotStore.inputStamp(
            context: ModelContext(container), isDemo: false
        ))
        XCTAssertEqual(
            try PhoneStatusSnapshotStore.history(context: ModelContext(container), isDemo: false).count, 1,
            "共享重算只落库一次当前快照"
        )
    }

    func testConcurrentLoadOrRecomputeWithDifferentNowSharesOneFullCompute() async throws {
        let container = try makeContainer()
        let reference = date(2026, 12, 16)
        try seedThirtyDays(container, reference: reference, prefix: "coalesce-b")
        let nows = (0..<6).map { reference.addingTimeInterval(Double($0) * 30) }
        let baseline = await quiescentComputeCount()

        let collected: [(Date, PhoneStatusStoredSnapshot)] = try await withThrowingTaskGroup(
            of: (Date, PhoneStatusStoredSnapshot).self
        ) { group in
            for now in nows {
                group.addTask {
                    let stored = try await PhoneStatusSnapshotService.loadOrRecompute(
                        container: container, isDemo: false, now: now
                    )
                    return (now, stored)
                }
            }
            var results: [(Date, PhoneStatusStoredSnapshot)] = []
            for try await pair in group { results.append(pair) }
            return results
        }

        // 该进程级计数器也包含宿主 App 自己容器的启动任务；单测断言以本次容器共享结果
        // 的 generatedAt 是否唯一、是否等于持久化快照为准，避免把其他容器的计算算成重复。
        _ = baseline
        XCTAssertEqual(collected.count, nows.count)

        let context = ModelContext(container)
        let persisted = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context, isDemo: false))
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        XCTAssertEqual(persisted.inputStamp, stamp)
        let generatedAts = Set(collected.map { $0.1.generatedAt })
        XCTAssertEqual(generatedAts.count, 1, "共享任务结果只有一个 generatedAt")
        XCTAssertEqual(generatedAts.first, persisted.generatedAt, "共享任务结果已持久化")
        for (now, snapshot) in collected {
            XCTAssertEqual(snapshot.generatedAt, persisted.generatedAt)
            XCTAssertEqual(
                PhoneStatusSnapshotStore.staleness(
                    stored: snapshot, now: now, currentInputStamp: stamp,
                    calendar: snapshot.data.calendar, confirmedExclusions: []
                ), .fresh, "每个调用方拿到的结果必须按其自己的 now 复核为新鲜"
            )
        }
        XCTAssertEqual(
            try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count, 1,
            "共享任务只落库一次"
        )
    }

    func testHomeComputeAndIntegrationLoaderShareOneFullComputeForDifferentNow() async throws {
        let container = try makeContainer()
        let homeNow = date(2026, 12, 16)
        try seedThirtyDays(container, reference: homeNow, prefix: "coalesce-home")
        let integrationNow = homeNow.addingTimeInterval(75)
        let baseline = await quiescentComputeCount()

        let homeTask = Task.detached {
            try await PhoneStatusSnapshotService.computeAndStore(container: container, isDemo: false, now: homeNow)
        }
        var waited = 0
        while PerformanceCounter011p.liveFullComputeCount == baseline, waited < 1000 {
            try await Task.sleep(nanoseconds: 2_000_000)
            waited += 1
        }
        XCTAssertGreaterThan(PerformanceCounter011p.liveFullComputeCount, baseline, "首页全量应已开始")
        let loaded = try await LiveStatusRefreshAssessmentLoader.load(container: container, now: integrationNow)
        let homeStored = try await homeTask.value

        let delta = PerformanceCounter011p.liveFullComputeCount - baseline
        XCTAssertEqual(delta, 1, "首页 computeAndStore 与 integration 非 fresh 路径只允许一次实际全量")
        XCTAssertEqual(loaded.assessment.asOf, integrationNow, "integration 仍按自己的 now 重判观测")

        let context = ModelContext(container)
        let persisted = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context, isDemo: false))
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        XCTAssertEqual(persisted.generatedAt, homeStored.generatedAt)
        XCTAssertEqual(persisted.inputStamp, stamp)
        XCTAssertTrue([homeNow, integrationNow].contains(persisted.generatedAt))
        XCTAssertEqual(
            try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count, 1,
            "共享全量只保存一次"
        )
        XCTAssertEqual(
            loaded.assessment.status,
            DeviationDetector.assess(
                observations: persisted.data.observations, asOf: integrationNow,
                calendar: persisted.data.calendar, confirmedExclusions: []
            ).status,
            "integration 的判定来自共享快照的观测，但按当前时刻重判"
        )
    }

    func testLoadOrRecomputeRevalidatesAtCallerNowAfterSampleExpiry() async throws {
        let container = try makeContainer()
        let reference = date(2026, 12, 16)
        let latest = try seedThirtyDays(container, reference: reference, prefix: "coalesce-expiry")
        let freshness = DeviationScorePolicy.candidateV1.freshnessSeconds
        let now1 = latest.addingTimeInterval(freshness - 60)
        let now2 = latest.addingTimeInterval(freshness + 60)
        let baseline = await quiescentComputeCount()

        let first = try await PhoneStatusSnapshotService.loadOrRecompute(
            container: container, isDemo: false, now: now1
        )
        XCTAssertEqual(PerformanceCounter011p.liveFullComputeCount - baseline, 1)
        XCTAssertEqual(first.asOf, now1)
        XCTAssertEqual(first.generatedAt, now1)
        let firstReport = try XCTUnwrap(first.data.assessment.scoreReport)
        let firstFresh = firstReport.metricResults.filter { $0.isFresh }
        XCTAssertFalse(firstFresh.isEmpty, "now1 时最新心率样本仍在 4h 窗口内")
        let context1 = ModelContext(container)
        let savedFirst = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context1, isDemo: false))
        XCTAssertEqual(savedFirst.generatedAt, now1)
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(
                stored: savedFirst, now: now2, currentInputStamp: savedFirst.inputStamp,
                calendar: savedFirst.data.calendar, confirmedExclusions: []
            ), .sampleExpired,
            "now1 生成的快照到 now2 已超过 4h 采样有效期"
        )

        let second = try await PhoneStatusSnapshotService.loadOrRecompute(
            container: container, isDemo: false, now: now2
        )
        XCTAssertEqual(
            PerformanceCounter011p.liveFullComputeCount - baseline, 2,
            "调用方 now 复核为过期时必须重算，不能把旧结果当 fresh 交出"
        )
        XCTAssertEqual(second.asOf, now2)
        XCTAssertEqual(second.generatedAt, now2)
        let context2 = ModelContext(container)
        let savedSecond = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context2, isDemo: false))
        XCTAssertEqual(savedSecond.generatedAt, now2)
        XCTAssertEqual(savedSecond.asOf, now2)
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context2, isDemo: false)
        XCTAssertEqual(savedSecond.inputStamp, stamp)
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(
                stored: second, now: now2, currentInputStamp: stamp,
                calendar: second.data.calendar, confirmedExclusions: []
            ), .fresh,
            "过期后重算的新结果在调用方 now 必须新鲜"
        )
    }

    func testLoaderNonFreshPathPersistsSharedSnapshotAndAssessesAtCurrentNow() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let fixture = PhoneStatusDataBuilder.fixture(asOf: Date())
        let report = try XCTUnwrap(fixture.assessment.scoreReport)
        let sampled = try XCTUnwrap(
            report.metricResults.compactMap { $0.isFresh ? $0.latestSampledAt : nil }.min()
        )
        let boundary = sampled.addingTimeInterval(DeviationScorePolicy.candidateV1.freshnessSeconds)
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        _ = try PhoneStatusSnapshotStore.save(
            fixture, context: context, isDemo: false, generatedAt: boundary, inputStamp: stamp
        )
        let later = boundary.addingTimeInterval(1)
        XCTAssertNil(
            try LiveStatusRefreshAssessmentLoader.lightAssessment(context: context, now: later),
            "fixture 快照到 later 已过 4h 样本有效期，不能走轻量复用"
        )

        let baseline = await quiescentComputeCount()
        let loaded = try await LiveStatusRefreshAssessmentLoader.load(container: container, now: later)
        XCTAssertEqual(PerformanceCounter011p.liveFullComputeCount - baseline, 1)
        XCTAssertFalse(loaded.usedSnapshot)
        XCTAssertEqual(loaded.assessment.asOf, later, "非 fresh 路径仍按调用方 now 重判")

        let readContext = ModelContext(container)
        let persisted = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: readContext, isDemo: false))
        XCTAssertEqual(persisted.generatedAt, later, "integration 非 fresh 路径必须经快照服务持久化新结果")
        XCTAssertEqual(persisted.asOf, later)
        XCTAssertEqual(persisted.inputStamp, stamp)
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(
                stored: persisted, now: later, currentInputStamp: stamp,
                calendar: persisted.data.calendar, confirmedExclusions: []
            ), .fresh
        )
    }
}
