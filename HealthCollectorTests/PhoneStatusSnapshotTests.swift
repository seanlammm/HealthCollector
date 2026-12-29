import XCTest
import HealthSyncCore
import SwiftData
@testable import HealthCollector

private actor SnapshotComputationCounter {
    private(set) var started = 0

    func markStarted() { started += 1 }
}

/// 011p：状态快照仓储、输入指纹、按日去重与跨启动复用。
@MainActor
final class PhoneStatusSnapshotTests: XCTestCase {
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

    func testSaveLoadRoundTripAndStalenessDecision() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        let data = PhoneStatusDataBuilder.fixture(asOf: now)
        let saved = try PhoneStatusSnapshotStore.save(
            data, context: context, isDemo: false, generatedAt: now, inputStamp: "stamp-a"
        )
        XCTAssertEqual(saved.dayKey, PhoneStatusSnapshotStore.dayKey(for: now))
        let loaded = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context, isDemo: false))
        XCTAssertEqual(loaded.generatedAt, now)
        XCTAssertEqual(loaded.asOf, data.asOf)
        XCTAssertEqual(loaded.inputStamp, "stamp-a")
        XCTAssertEqual(loaded.data.assessment.status, data.assessment.status)
        XCTAssertEqual(loaded.data.observations.count, data.observations.count)

        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: loaded, now: now, currentInputStamp: "stamp-a"), .fresh
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: loaded, now: now, currentInputStamp: "stamp-b"), .inputChanged
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: loaded, now: date(2026, 12, 17), currentInputStamp: "stamp-a"), .newDay
        )
        let otherRule = PhoneStatusStoredSnapshot(
            data: loaded.data, asOf: loaded.asOf, generatedAt: loaded.generatedAt, dayKey: loaded.dayKey,
            ruleFingerprint: "older-policy", inputStamp: loaded.inputStamp
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(stored: otherRule, now: now, currentInputStamp: "stamp-a"), .ruleChanged
        )
        // 011r-1：确认运动区间变化必须让快照失效，规则指纹须反映新评分策略版本。
        let exclusion = BaselineExcludedInterval(
            id: "motion-deviation-episode-1", kind: .confirmedExercise,
            start: now.addingTimeInterval(-3600), end: now, confirmedAt: now
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(
                stored: loaded, now: now, currentInputStamp: "stamp-a", confirmedExclusions: [exclusion]
            ), .inputChanged
        )
        XCTAssertEqual(
            PhoneStatusSnapshotStore.staleness(
                stored: loaded, now: now, currentInputStamp: "stamp-a", confirmedExclusions: []
            ), .fresh
        )
        XCTAssertTrue(
            PhoneStatusSnapshotStore.ruleFingerprint().contains(DeviationScorePolicy.current.policyVersion)
        )
        XCTAssertNotEqual(
            PhoneStatusSnapshotStore.ruleFingerprint(), "older-policy"
        )
    }

    func testSnapshotIsPerModeAndUpsertsWithoutDuplicates() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        let fixture = PhoneStatusDataBuilder.fixture(asOf: now)
        try PhoneStatusSnapshotStore.save(fixture, context: context, isDemo: false, generatedAt: now, inputStamp: "s")
        XCTAssertNil(try PhoneStatusSnapshotStore.load(context: context, isDemo: true))
        try PhoneStatusSnapshotStore.save(fixture, context: context, isDemo: false, generatedAt: now.addingTimeInterval(60), inputStamp: "s2")
        let entityCount = try context.fetchCount(FetchDescriptor<PhoneStatusSnapshotEntity>())
        XCTAssertEqual(entityCount, 1, "同一模式只保留一行快照")
        XCTAssertEqual(try PhoneStatusSnapshotStore.load(context: context, isDemo: false)?.inputStamp, "s2")
        try PhoneStatusSnapshotStore.delete(context: context, isDemo: false)
        XCTAssertNil(try PhoneStatusSnapshotStore.load(context: context, isDemo: false))
    }

    func testInputStampChangesOnBackfillEditAndDelete() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        let empty = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        insertHeartRate(context, at: now.addingTimeInterval(-60), value: 70, id: "hr-1")
        try context.save()
        let afterInsert = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        XCTAssertNotEqual(empty, afterInsert, "补录新样本必须改变输入指纹")

        let sample = try XCTUnwrap(context.fetch(FetchDescriptor<SampleEntity>()).first)
        sample.modifiedAt = now.addingTimeInterval(5)
        try context.save()
        let afterEdit = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        XCTAssertNotEqual(afterInsert, afterEdit, "修改已有样本必须改变输入指纹")

        context.delete(sample)
        try context.save()
        let afterDelete = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        XCTAssertNotEqual(afterEdit, afterDelete, "删除样本必须改变输入指纹")
    }

    func testComputeAndStoreIsReusedUntilInputChanges() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        for day in 0..<30 {
            let dayDate = Calendar.current.date(byAdding: .day, value: -day, to: now)!
            let base = Calendar.current.date(bySettingHour: 9, minute: 30, second: 0, of: dayDate)!
            for slot in 0..<3 {
                let time = base.addingTimeInterval(Double(slot) * 15 * 60)
                insertHeartRate(context, at: time, value: 60 + Double((day * 3 + slot) % 21), id: "011p-hr-\(day)-\(slot)")
            }
        }
        try context.save()

        let first = try await PhoneStatusSnapshotService.computeAndStore(container: container, isDemo: false, now: now)
        XCTAssertEqual(first.dayKey, PhoneStatusSnapshotStore.dayKey(for: now))
        XCTAssertEqual(first.ruleFingerprint, PhoneStatusSnapshotStore.ruleFingerprint())
        let reused = try await PhoneStatusSnapshotService.loadOrRecompute(container: container, isDemo: false, now: now)
        XCTAssertEqual(reused.generatedAt, first.generatedAt, "指纹未变时直接复用快照，不重算")

        // 跨启动：新上下文读取同一份持久快照。
        let relaunched = try PhoneStatusSnapshotStore.load(context: ModelContext(container), isDemo: false)
        XCTAssertEqual(relaunched?.generatedAt, first.generatedAt)

        insertHeartRate(context, at: now.addingTimeInterval(-30), value: 88, id: "011p-hr-new")
        try context.save()
        let afterInputChange = try await PhoneStatusSnapshotService.loadOrRecompute(container: container, isDemo: false, now: now)
        XCTAssertGreaterThanOrEqual(afterInputChange.generatedAt, first.generatedAt)
        XCTAssertNotEqual(afterInputChange.inputStamp, first.inputStamp, "补录后按需失效重算")
    }

    func testCurrentViewRebuildsAtLaterCutoffWithoutReplacingStoredSnapshotOrHistory() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        for day in 0..<30 {
            let dayDate = Calendar.current.date(byAdding: .day, value: -day, to: now)!
            let base = Calendar.current.date(bySettingHour: 9, minute: 30, second: 0, of: dayDate)!
            for slot in 0..<3 {
                let time = base.addingTimeInterval(Double(slot) * 15 * 60)
                insertHeartRate(context, at: time, value: 60 + Double((day * 3 + slot) % 21), id: "011h-current-\\(day)-\\(slot)")
            }
        }
        insertHeartRate(context, at: now.addingTimeInterval(-60), value: 120, id: "011h-current-high")
        try context.save()

        let stored = try await PhoneStatusSnapshotService.computeAndStore(container: container, isDemo: false, now: now)
        let historyBefore = try PhoneStatusSnapshotStore.history(context: context, isDemo: false)
        XCTAssertEqual(historyBefore.count, 1)

        let first = try await PhoneStatusSnapshotService.computeForCurrentView(container: container, isDemo: false, now: now)
        XCTAssertEqual(first.asOf, now)
        let firstDay = try XCTUnwrap(first.data.dayReconstruction)
        XCTAssertEqual(firstDay.windowEnd, now)
        XCTAssertTrue(first.data.statistics(for: .today).windowEnd == now)

        let later = now.addingTimeInterval(600)
        let laterSnapshot = try await PhoneStatusSnapshotService.computeForCurrentView(container: container, isDemo: false, now: later)
        XCTAssertEqual(laterSnapshot.asOf, later)
        let laterDay = try XCTUnwrap(laterSnapshot.data.dayReconstruction)
        XCTAssertGreaterThan(laterDay.windowEnd, firstDay.windowEnd, "同一本地日的再次查看必须推进窗口截止点")
        let laterStats = laterSnapshot.data.statistics(for: .today)
        XCTAssertEqual(laterStats.windowEnd, later)
        let laterWindow = later.timeIntervalSince(Calendar.current.startOfDay(for: later))
        XCTAssertEqual(laterStats.coverageFraction, laterStats.validMonitoredSeconds / laterWindow, accuracy: 0.0001)
        XCTAssertEqual(laterDay.windowStart, Calendar.current.startOfDay(for: later))

        let stillStored = try XCTUnwrap(PhoneStatusSnapshotStore.load(context: context, isDemo: false))
        XCTAssertEqual(stillStored.generatedAt, stored.generatedAt, "每日回顾的临时重建不得覆盖首页共享快照")
        XCTAssertEqual(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).count, historyBefore.count,
                       "每日回顾的临时重建不得追加判定历史")
    }

    func testInFlightSnapshotComputationsWithSameKeyCoalesce() async throws {
        let coalescer = SnapshotComputationCoalescer()
        let counter = SnapshotComputationCounter()
        let now = date(2026, 12, 16)
        let data = PhoneStatusDataBuilder.fixture(asOf: now)
        let sample = PhoneStatusStoredSnapshot(
            data: data, asOf: data.asOf, generatedAt: now,
            dayKey: PhoneStatusSnapshotStore.dayKey(for: now),
            ruleFingerprint: PhoneStatusSnapshotStore.ruleFingerprint(),
            inputStamp: "coalesced"
        )
        let first = Task {
            try await coalescer.coalesce(key: "same-day") {
                await counter.markStarted()
                try await Task.sleep(nanoseconds: 250_000_000)
                return sample
            }
        }
        var started = await counter.started
        while started < 1 {
            try await Task.sleep(nanoseconds: 5_000_000)
            started = await counter.started
        }
        let joined = try await coalescer.coalesce(key: "same-day") {
            await counter.markStarted()
            return sample
        }
        let original = try await first.value
        XCTAssertEqual(original.generatedAt, joined.generatedAt)
        let count = await counter.started
        XCTAssertEqual(count, 1, "同 key 在途计算只启动一次，并发调用共享结果")

        let afterCompletion = try await coalescer.coalesce(key: "same-day") {
            await counter.markStarted()
            return sample
        }
        XCTAssertEqual(afterCompletion.generatedAt, sample.generatedAt)
        let finalCount = await counter.started
        XCTAssertEqual(finalCount, 2, "前一个任务完成后登记清除，后续请求可重新计算")
    }

    func testDailyRefreshComputesOncePerLocalDay() async throws {
        let container = try makeContainer()
        let now = date(2026, 12, 16)
        let first = await PhoneStatusDailyRefresh.runIfNeeded(now: now, container: container)
        guard case .computed = first else { return XCTFail("首次应计算，得到 \(first)") }
        let second = await PhoneStatusDailyRefresh.runIfNeeded(now: now.addingTimeInterval(3600), container: container)
        XCTAssertEqual(second, .skippedAlreadyRanToday, "同一天第二次运行按日去重")
        let nextDay = await PhoneStatusDailyRefresh.runIfNeeded(now: date(2026, 12, 17), container: container)
        guard case .computed = nextDay else { return XCTFail("新的一天应重算，得到 \(nextDay)") }
    }

    func testLightAssessmentUsesSnapshotWithoutRecomputingBaseline() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        for day in 0..<30 {
            let dayDate = Calendar.current.date(byAdding: .day, value: -day, to: now)!
            let base = Calendar.current.date(bySettingHour: 9, minute: 30, second: 0, of: dayDate)!
            for slot in 0..<3 {
                let time = base.addingTimeInterval(Double(slot) * 15 * 60)
                insertHeartRate(context, at: time, value: 60 + Double((day * 3 + slot) % 21), id: "011p-light-\(day)-\(slot)")
            }
        }
        try context.save()
        _ = try await PhoneStatusSnapshotService.computeAndStore(container: container, isDemo: false, now: now)

        let light = try XCTUnwrap(try LiveStatusRefreshAssessmentLoader.lightAssessment(context: context, now: now))
        XCTAssertTrue(light.usedSnapshot)
        XCTAssertEqual(light.assessment.asOf, now)
        let full = try PhoneStatusDataBuilder.live(container: container, isDemo: false, now: now)
        XCTAssertEqual(light.assessment.status, full.assessment.status)

        // 跨过一天后不再走轻量路径，回退完整计算。
        XCTAssertNil(try LiveStatusRefreshAssessmentLoader.lightAssessment(context: context, now: date(2026, 12, 17)))
    }

    func testHistoryRecordsOnlySavedAssessmentsAndUpsertsSameTime() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        let data = PhoneStatusDataBuilder.fixture(asOf: now)
        XCTAssertTrue(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).isEmpty,
                      "没有保存过判定时，不显示补写或反推的历史点")

        try PhoneStatusSnapshotStore.save(data, context: context, isDemo: false, generatedAt: now, inputStamp: "s1")
        var points = try PhoneStatusSnapshotStore.history(context: context, isDemo: false)
        XCTAssertEqual(points.count, 1)
        XCTAssertEqual(points[0].asOf, data.asOf)
        XCTAssertEqual(points[0].status, data.assessment.status)
        XCTAssertEqual(points[0].recordedAt, now)

        let laterGeneratedAt = now.addingTimeInterval(60)
        try PhoneStatusSnapshotStore.save(data, context: context, isDemo: false, generatedAt: laterGeneratedAt, inputStamp: "s2")
        points = try PhoneStatusSnapshotStore.history(context: context, isDemo: false)
        XCTAssertEqual(points.count, 1, "同一判定时点重复计算应更新已记录结果，不生成重复点")
        XCTAssertEqual(points[0].recordedAt, laterGeneratedAt)

        // fixture(asOf:) 把 asOf 规整为参考日期 UTC 10:30；now 与 now+3600 落在同一 UTC 日时
        // 两次 fixture 的 asOf 相同（会按同一历史点 upsert）。这里显式基于 data.asOf 构造晚 1 小时的判定。
        let laterData = PhoneStatusScreenData(
            asOf: data.asOf.addingTimeInterval(3_600), calendar: data.calendar, evaluation: data.evaluation,
            assessment: data.assessment, observations: data.observations, ratings: data.ratings,
            episodes: data.episodes, activitySpans: data.activitySpans, intervals: data.intervals,
            prompts: data.prompts, baselineChanges: data.baselineChanges, pendingPrompt: data.pendingPrompt,
            wakeAnchorDate: data.wakeAnchorDate, isFixture: data.isFixture,
            confirmedExclusions: data.confirmedExclusions
        )
        XCTAssertNotEqual(PhoneStatusSnapshotStore.historyKey(
            isDemo: false, asOf: data.asOf, policyVersion: data.assessment.policyVersion
        ), PhoneStatusSnapshotStore.historyKey(
            isDemo: false, asOf: laterData.asOf, policyVersion: laterData.assessment.policyVersion
        ), "两个判定时点必须是不同的历史键，才能验证新增而非 upsert")
        try PhoneStatusSnapshotStore.save(laterData, context: context, isDemo: false, generatedAt: laterGeneratedAt, inputStamp: "s3")
        points = try PhoneStatusSnapshotStore.history(context: context, isDemo: false)
        XCTAssertEqual(points.map(\.asOf), [data.asOf, laterData.asOf], "历史点是实际保存过的判定时点，按时间排序且不补中间缺口")
        XCTAssertTrue(try PhoneStatusSnapshotStore.history(context: context, isDemo: true).isEmpty, "演示历史与真实历史隔离")
        XCTAssertTrue(try PhoneStatusSnapshotStore.history(context: context, isDemo: false, policyVersion: "old-policy").isEmpty,
                      "只显示相同规则版本的历史")

        try PhoneStatusSnapshotStore.delete(context: context, isDemo: false)
        XCTAssertTrue(try PhoneStatusSnapshotStore.history(context: context, isDemo: false).isEmpty)
    }

    func testLiveLoadIncludesCompletedLongTermBoundaryAtNinetyDaysBeforeLocalMidnight() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16)
        let calendar = Calendar.current
        let boundaryStart = calendar.date(byAdding: .day, value: -90, to: calendar.startOfDay(for: now))!
        insertHeartRate(context, at: boundaryStart, value: 60, id: "011r-boundary-90")
        try context.save()

        let data = try PhoneStatusDataBuilder.live(container: container, isDemo: false, now: now)
        XCTAssertTrue(data.observations.contains { $0.id == "011r-boundary-90" }, "首先必须取到 D−90 零点样本")
        let longTermVersions = data.evaluation.versions.filter {
            $0.metric == .heartRate && $0.lookback == .longTerm && $0.context.time != .allDay
        }
        XCTAssertTrue(longTermVersions.contains { $0.windowStart == boundaryStart && $0.includedSampleIDs.contains("011r-boundary-90") },
                      "90 天长期基线查询必须从 D−90 零点开始，不能漏掉完整窗口的第一天")
    }

    // 011q8：刚过午夜时 6 小时窗跨到前一日，取数起点必须按窗口最早时刻所在本地日零点再回看 90 天。
    func testLiveLoadAfterMidnightCoversPreviousLocalDayForCrossMidnightWindow() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = date(2026, 12, 16, 0, 30)
        let calendar = Calendar.current
        let earliestDisplayDay = calendar.startOfDay(for: now.addingTimeInterval(-6 * 3_600))
        let fetchBoundary = calendar.date(byAdding: .day, value: -90, to: earliestDisplayDay)!
        XCTAssertLessThan(earliestDisplayDay, calendar.startOfDay(for: now), "测试前提：短窗在当前本地日零点之前开始")
        insertHeartRate(context, at: fetchBoundary, value: 60, id: "011q8-cross-midnight-boundary-90")
        insertHeartRate(context, at: fetchBoundary.addingTimeInterval(-1), value: 60, id: "011q8-cross-midnight-before-boundary")
        let evaluationAnchor = calendar.date(byAdding: .day, value: -90, to: calendar.startOfDay(for: now))!
        insertHeartRate(context, at: evaluationAnchor, value: 61, id: "011q8-current-time-window-anchor")
        try context.save()

        let data = try PhoneStatusDataBuilder.live(container: container, isDemo: false, now: now)
        XCTAssertTrue(data.observations.contains { $0.id == "011q8-cross-midnight-boundary-90" },
                      "跨午夜短窗必须取到其最早视窗当地日 D−90 零点样本")
        XCTAssertFalse(data.observations.contains { $0.id == "011q8-cross-midnight-before-boundary" },
                       "取数仍遵守原有下界，不能变成全库扫描")
        // 评估本身以当前所选时刻 t=now 的当地日为锚（今日零点−90 天）；取数比这个锚点更早一天，
        // 只是为了让跨午夜显示窗里的更早 t 也有足够历史。
        let longTermVersions = data.evaluation.versions.filter {
            $0.metric == .heartRate && $0.lookback == .longTerm && $0.context.time != .allDay
        }
        XCTAssertTrue(longTermVersions.contains {
            $0.windowStart == evaluationAnchor && $0.includedSampleIDs.contains("011q8-current-time-window-anchor")
        }, "当前时刻的评估窗口仍按今日零点−90 天，不被取数范围放宽改变")
    }
}
