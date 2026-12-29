import XCTest
import HealthSyncCore
import SwiftData
import SwiftUI
@testable import HealthCollector

/// 011q-20：滚动/选点等只改变视图状态时，由数据决定的投影必须复用；输入变化必须换键。
@MainActor
final class PhoneScrollPerformanceMemoTests: XCTestCase {
    private func historyKey(
        asOf: TimeInterval = 10_000, windowStart: TimeInterval = 1_000, windowEnd: TimeInterval = 10_000,
        policyVersion: String = "policy", isFixture: Bool = false, fixtureVariant: String = "normal",
        isDemo: Bool = false, ruleFingerprint: String = "rule", realtimeStatus: String = "similar",
        backfillCount: Int = 1, backfillDigest: Int = 7
    ) -> PhoneStatusHistoryTimelineMemoKey {
        PhoneStatusHistoryTimelineMemoKey(
            windowStart: Date(timeIntervalSince1970: windowStart),
            windowEnd: Date(timeIntervalSince1970: windowEnd),
            asOf: Date(timeIntervalSince1970: asOf),
            policyVersion: policyVersion, isFixture: isFixture, fixtureVariant: fixtureVariant,
            isDemo: isDemo, ruleFingerprint: ruleFingerprint,
            realtime: [PhoneStatusHistoryRealtimePoint(
                asOf: Date(timeIntervalSince1970: asOf), statusRaw: realtimeStatus,
                recordKey: "rt-1", recordedAt: Date(timeIntervalSince1970: asOf)
            )],
            backfillCount: backfillCount, backfillDigest: backfillDigest
        )
    }

    private func point(_ second: TimeInterval = 10_000) -> PhoneStatusTimelinePoint {
        PhoneStatusTimelinePoint(
            asOf: Date(timeIntervalSince1970: second), statusRaw: "similar", source: .realtime,
            realtimeRecordKey: "rt-\(Int(second))"
        )
    }

    func testHistoryMemoReusesSameProjectionAndRebuildsOnlyWhenAnInputChanges() {
        let memo = PhoneStatusHistoryTimelineMemo()
        let base = historyKey()
        XCTAssertTrue(memo.points(for: base) { [point()] } == [point()])
        XCTAssertEqual(memo.buildCount, 1)
        XCTAssertTrue(memo.wouldHit(base))

        // 同键：即使滑杆/选点触发再一次 body，也不执行构造闭包。
        var buildCalls = 0
        let reused = memo.points(for: base) { buildCalls += 1; return [] }
        XCTAssertEqual(buildCalls, 0)
        XCTAssertEqual(reused, [point()])
        XCTAssertEqual(memo.hitCount, 1)

        let changed = historyKey(asOf: 10_001)
        XCTAssertFalse(memo.wouldHit(changed))
        let rebuilt = memo.points(for: changed) { buildCalls += 1; return [point(10_001)] }
        XCTAssertEqual(buildCalls, 1)
        XCTAssertEqual(rebuilt, [point(10_001)])
        XCTAssertEqual(memo.buildCount, 2)
        XCTAssertFalse(memo.wouldHit(base))
    }

    func testHistoryMemoKeyCoversEveryInputThatCanChangeTheProjection() {
        let base = historyKey()
        let variants: [(String, PhoneStatusHistoryTimelineMemoKey)] = [
            ("windowStart", historyKey(windowStart: 1_001)),
            ("windowEnd", historyKey(windowEnd: 10_001)),
            ("asOf", historyKey(asOf: 10_001)),
            ("policyVersion", historyKey(policyVersion: "policy-2")),
            ("isFixture", historyKey(isFixture: true)),
            ("fixtureVariant", historyKey(fixtureVariant: "empty")),
            ("isDemo", historyKey(isDemo: true)),
            ("ruleFingerprint", historyKey(ruleFingerprint: "rule-2")),
            ("realtimeStatus", historyKey(realtimeStatus: "mildDeviation")),
            ("backfillCount", historyKey(backfillCount: 2)),
            ("backfillDigest", historyKey(backfillDigest: 8))
        ]
        for (name, variant) in variants {
            XCTAssertNotEqual(variant, base, "\(name) must invalidate the memo")
        }
    }

    func testChartStaticCachesReuseDrawingAndRebuildOnDisplayIdentityOrCanvasChange() {
        let identity = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let start = Date(timeIntervalSince1970: 1_000)
        let end = Date(timeIntervalSince1970: 10_000)
        let metricKey = PhoneMetricChartStaticKey(
            dataIdentity: identity, width: 320, height: 92, windowStart: start,
            windowEnd: end, bucketCount: 4, pointCount: 8, segmentCount: 2
        )
        let metricCache = PhoneMetricChartStaticCache()
        let emptyMetric = PhoneMetricChartStaticDrawing(
            scale: PhoneMetricChartScale(lower: 0, span: 1), baselines: [], sampleSegments: []
        )
        var metricBuilds = 0
        _ = metricCache.value(for: metricKey) { metricBuilds += 1; return emptyMetric }
        _ = metricCache.value(for: metricKey) { metricBuilds += 1; return emptyMetric }
        XCTAssertEqual(metricBuilds, 1)
        XCTAssertEqual(metricCache.hitCount, 1)
        let resized = PhoneMetricChartStaticKey(
            dataIdentity: identity, width: 321, height: 92, windowStart: start,
            windowEnd: end, bucketCount: 4, pointCount: 8, segmentCount: 2
        )
        _ = metricCache.value(for: resized) { metricBuilds += 1; return emptyMetric }
        XCTAssertEqual(metricBuilds, 2)
        let newIdentity = PhoneMetricChartStaticKey(
            dataIdentity: UUID(), width: 321, height: 92, windowStart: start,
            windowEnd: end, bucketCount: 4, pointCount: 8, segmentCount: 2
        )
        _ = metricCache.value(for: newIdentity) { metricBuilds += 1; return emptyMetric }
        XCTAssertEqual(metricBuilds, 3)

        let historyKey = PhoneHistoryChartStaticKey(
            dataIdentity: identity, width: 320, height: 150, windowStart: start,
            windowEnd: end, pointCount: 12
        )
        let historyCache = PhoneHistoryChartStaticCache()
        let emptyHistory = PhoneHistoryChartStaticDrawing(
            dots: [], links: [], validCount: 0, abstainedCount: 0,
            latestStatus: nil, latestAsOf: nil
        )
        var historyBuilds = 0
        _ = historyCache.value(for: historyKey) { historyBuilds += 1; return emptyHistory }
        _ = historyCache.value(for: historyKey) { historyBuilds += 1; return emptyHistory }
        XCTAssertEqual(historyBuilds, 1)
        XCTAssertEqual(historyCache.hitCount, 1)
        let morePoints = PhoneHistoryChartStaticKey(
            dataIdentity: identity, width: 320, height: 150, windowStart: start,
            windowEnd: end, pointCount: 13
        )
        _ = historyCache.value(for: morePoints) { historyBuilds += 1; return emptyHistory }
        XCTAssertEqual(historyBuilds, 2)
    }

    func testRatingMemoReusesDecodedListAndInvalidatesOnRatingRevisionOrDemoMode() {
        let record = SubjectiveRatingRecord(
            createdAt: Date(timeIntervalSince1970: 100), occurredAt: nil,
            psychologicalStress: .moderate
        )
        let row = SubjectiveRatingEntity(record: record, isDemo: true)
        let base = SubjectiveRatingListMemoKey(ratings: [row], sleepAnswers: [], isDemo: true)
        XCTAssertEqual(base.ratingCount, 1)
        XCTAssertEqual(base.sleepCount, 0)
        let memo = SubjectiveRatingListMemo()
        var decodeCalls = 0
        let first = memo.snapshot(for: base) {
            decodeCalls += 1
            return SubjectiveRatingListSnapshot(records: [record], sleepAnswers: [])
        }
        XCTAssertEqual(first.records, [record])
        XCTAssertEqual(memo.buildCount, 1)
        XCTAssertTrue(memo.wouldHit(base))

        // 同一批行再次求值不再解码/排序。
        let hit = memo.snapshot(for: base) {
            decodeCalls += 1
            return SubjectiveRatingListSnapshot(records: [], sleepAnswers: [])
        }
        XCTAssertEqual(hit.records, [record])
        XCTAssertEqual(decodeCalls, 1)
        XCTAssertEqual(memo.hitCount, 1)

        // 自评行编辑后 revision/payload 变化，必须出现不同的键。
        row.psychologicalStressRaw = SubjectiveRatingLevel.high.rawValue
        let edited = SubjectiveRatingListMemoKey(ratings: [row], sleepAnswers: [], isDemo: true)
        XCTAssertNotEqual(edited, base)
        XCTAssertNotEqual(
            SubjectiveRatingListMemoKey(ratings: [row], sleepAnswers: [], isDemo: false), edited
        )
        // 演示/真实过滤结果不同也必须换键。
        XCTAssertNotEqual(
            SubjectiveRatingListMemoKey(ratings: [row], sleepAnswers: [], isDemo: false), base
        )
    }

    func testAutoRefreshPolicyMergesWithin300msAndObeysRangeInterval() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(PhoneStatusAutoRefreshController.minimumInterval(for: .sixHours), 30)
        XCTAssertEqual(PhoneStatusAutoRefreshController.minimumInterval(for: .allDay), 60)
        // 请求后不足 300ms：继续等到合并窗口结束。
        XCTAssertEqual(PhoneStatusAutoRefreshController.nextDelay(
            now: t0.addingTimeInterval(0.1), lastRequestAt: t0,
            lastCompletedAt: nil, minimumInterval: 30), 0.2, accuracy: 0.0001)
        // 上一轮完成后不足 30s：必须让到最小间隔。
        XCTAssertEqual(PhoneStatusAutoRefreshController.nextDelay(
            now: t0.addingTimeInterval(1), lastRequestAt: t0,
            lastCompletedAt: t0.addingTimeInterval(-20), minimumInterval: 30), 9, accuracy: 0.0001)
        // 全天使用 60s；超过两个约束即可立即刷新。
        XCTAssertEqual(PhoneStatusAutoRefreshController.nextDelay(
            now: t0.addingTimeInterval(31), lastRequestAt: t0,
            lastCompletedAt: t0.addingTimeInterval(-31), minimumInterval: 60), 0, accuracy: 0.0001)
        XCTAssertEqual(PhoneStatusAutoRefreshController.nextDelay(
            now: t0.addingTimeInterval(2), lastRequestAt: t0,
            lastCompletedAt: t0.addingTimeInterval(-1), minimumInterval: 30), 27, accuracy: 0.0001)
    }

    func testHistoryChartSummaryCacheReusesLabelAndRebuildsWhenDataIdentityOrWindowChanges() {
        let identity = UUID()
        let start = Date(timeIntervalSince1970: 1_000)
        let end = Date(timeIntervalSince1970: 10_000)
        let key = PhoneHistoryChartSummaryKey(
            dataIdentity: identity, windowStart: start, windowEnd: end, pointCount: 12
        )
        let cache = PhoneHistoryChartStaticCache()
        var builds = 0
        let summary = PhoneHistoryChartSummary(
            validCount: 10, abstainedCount: 2, latestStatus: .similar, latestAsOf: end
        )
        _ = cache.summary(for: key) { builds += 1; return summary }
        _ = cache.summary(for: key) { builds += 1; return summary }
        XCTAssertEqual(builds, 1, "重复 body（选点/滚动）必须复用摘要")
        XCTAssertEqual(cache.summaryBuildCount, 1)

        // 数据身份、窗口或点数变化：摘要必须重算，不能显示旧的有效点数。
        _ = cache.summary(for: PhoneHistoryChartSummaryKey(
            dataIdentity: UUID(), windowStart: start, windowEnd: end, pointCount: 12
        )) { builds += 1; return summary }
        _ = cache.summary(for: PhoneHistoryChartSummaryKey(
            dataIdentity: identity, windowStart: start, windowEnd: end.addingTimeInterval(1), pointCount: 12
        )) { builds += 1; return summary }
        _ = cache.summary(for: PhoneHistoryChartSummaryKey(
            dataIdentity: identity, windowStart: start, windowEnd: end, pointCount: 13
        )) { builds += 1; return summary }
        XCTAssertEqual(builds, 4)
        XCTAssertEqual(cache.summaryBuildCount, 4)
    }

    func testOrderedPointMatchingKeepsLastInclusiveToleranceAndReturnsNilBetweenPoints() {
        func timeline(_ second: TimeInterval, key: String) -> PhoneStatusTimelinePoint {
            PhoneStatusTimelinePoint(
                asOf: Date(timeIntervalSince1970: second), statusRaw: "similar", source: .realtime,
                realtimeRecordKey: key
            )
        }
        let points = [timeline(100, key: "a"), timeline(200, key: "b"), timeline(200, key: "c"), timeline(300, key: "d")]
        let matched = PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 200.9), in: points)
        XCTAssertEqual(matched?.realtimeRecordKey, "c", "同刻多点保持取排序末项；±1 秒开区间内可取")
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 199), in: points))
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 199.5), in: points)?.realtimeRecordKey, "c")
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 300.999), in: points)?.realtimeRecordKey, "d")
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 201), in: points))
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 101), in: points))
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 150), in: points))
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 150), in: [] as [PhoneStatusTimelinePoint]))
        // 边界 ±1 秒是严格小于，与旧逐点 last 口径一致。
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 201), in: [timeline(200, key: "b")]))
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: Date(timeIntervalSince1970: 100.5), in: points)?.realtimeRecordKey, "a")
    }

    func testRatingPagingDecodesOnlyVisiblePrefixAndPreservesTotalAndOrder() {
        let rows: [SubjectiveRatingEntity] = (0..<30).map { index in
            let record = SubjectiveRatingRecord(
                createdAt: Date(timeIntervalSince1970: 1_000 + Double(index)), occurredAt: nil,
                psychologicalStress: .moderate
            )
            return SubjectiveRatingEntity(record: record, isDemo: true)
        }
        let other = SubjectiveRatingRecord(
            createdAt: Date(timeIntervalSince1970: 5_000), occurredAt: nil, psychologicalStress: .high
        )
        let otherRow = SubjectiveRatingEntity(record: other, isDemo: false)
        let firstPage = SubjectiveRatingListPageBuilder.snapshot(
            ratings: rows + [otherRow], sleepAnswers: [], isDemo: true,
            ratingLimit: SubjectiveRatingListPageBuilder.pageSize, sleepLimit: SubjectiveRatingListPageBuilder.pageSize
        )
        XCTAssertEqual(firstPage.ratingTotal, 30)
        XCTAssertEqual(firstPage.records.count, 25)
        XCTAssertEqual(firstPage.records.first?.createdAt, Date(timeIntervalSince1970: 1_029))
        XCTAssertEqual(firstPage.records.last?.createdAt, Date(timeIntervalSince1970: 1_005))
        XCTAssertEqual(firstPage.sleepTotal, 0)

        let all = SubjectiveRatingListPageBuilder.snapshot(
            ratings: rows + [otherRow], sleepAnswers: [], isDemo: true,
            ratingLimit: 50, sleepLimit: 50
        )
        XCTAssertEqual(all.records.count, 30)
        XCTAssertEqual(all.records.first?.createdAt, Date(timeIntervalSince1970: 1_029))
        XCTAssertEqual(all.records.last?.createdAt, Date(timeIntervalSince1970: 1_000))
        let base = SubjectiveRatingListMemoKey(ratings: rows, sleepAnswers: [], isDemo: true)
        let larger = SubjectiveRatingListMemoKey(ratings: rows, sleepAnswers: [], isDemo: true, ratingLimit: 50)
        XCTAssertNotEqual(base, larger, "翻页加载必须重建解码快照")
    }

    func testAutoRefreshCoalescesRepeatedRequestsWithin300msAndUsesLatestWork() async throws {
        let controller = PhoneStatusAutoRefreshController()
        var runs: [Int] = []
        controller.request(minimumInterval: 0) { runs.append(1) }
        controller.request(minimumInterval: 0) { runs.append(2) }
        XCTAssertEqual(controller.requestCount, 2)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(runs, [2], "300ms 内的重复请求只保留最后一次待办")
        XCTAssertEqual(controller.runCount, 1)
    }

    func testScrollingPausesNoncriticalRefreshAndFlushesOneTrailingRunAfterSettle() async throws {
        let controller = PhoneStatusAutoRefreshController()
        var runs = 0
        controller.request(minimumInterval: 30) { runs += 1 }
        try await Task.sleep(for: .milliseconds(80))
        controller.setScrolling(true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(runs, 0, "滚动开始应取消尚未执行的非必要自动刷新")
        controller.request(minimumInterval: 30) { runs += 1 }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(runs, 0, "滚动期间不能执行自动刷新")
        controller.setScrolling(false)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(runs, 1, "静止约 250ms 后应合并尾次，并遵守最低间隔只执行一次")
        controller.setScrolling(false)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(runs, 1, "重复静止信号不得重复触发")
    }

    func testSharedTimelineStaticCacheIgnoresSelectionAndInvalidatesOnIdentityWindowOrSize() {
        let identity = UUID()
        let start = Date(timeIntervalSince1970: 1_000)
        let end = Date(timeIntervalSince1970: 10_000)
        func key(dataIdentity: UUID? = nil, width: CGFloat = 320, height: CGFloat = 98,
                 windowStart: Date? = nil, windowEnd: Date? = nil, ids: [String] = ["a"], bands: Int = 2) -> PhoneSharedTimelineStaticKey {
            PhoneSharedTimelineStaticKey(
                dataIdentity: dataIdentity ?? identity, width: width, height: height,
                windowStart: windowStart ?? start, windowEnd: windowEnd ?? end, deviationIDs: ids,
                coverageCount: bands, coverageDomainStart: start
            )
        }
        let drawing = PhoneSharedTimelineStaticDrawing(
            coverageBackground: Path(), missingHatch: Path(), insufficientEvidenceDots: Path(),
            uncomputedLines: Path(), coverageLabels: [], deviations: [], deviationLabels: [],
            axisPath: Path(), axisLabels: []
        )
        let cache = PhoneSharedTimelineStaticCache()
        var builds = 0
        let base = key()
        _ = cache.value(for: base) { builds += 1; return drawing }
        // 选点/滑块只改变 selection，不改变 key：应命中静态层。
        _ = cache.value(for: base) { builds += 1; return drawing }
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(cache.hitCount, 1)
        let variants: [PhoneSharedTimelineStaticKey] = [
            key(dataIdentity: UUID()), key(width: 322), key(height: 99),
            key(windowStart: start.addingTimeInterval(1)), key(windowEnd: end.addingTimeInterval(1)),
            key(ids: ["a", "b"]), key(bands: 3)
        ]
        for variant in variants {
            XCTAssertNotEqual(variant, base)
            _ = cache.value(for: variant) { builds += 1; return drawing }
        }
        XCTAssertEqual(builds, 1 + variants.count, "数据版本/范围/尺寸/点或覆盖带变化都必须重建，不能显示旧路径")
    }

    func testHistoryQueryLookbackCoversAllDayWindowWithMargin() {
        // 当前页最宽历史范围是全天；48 小时查询回看必须覆盖一个自然日并留出 asOf 与时钟余量。
        XCTAssertGreaterThan(PhoneStatusHistoryQueryWindow.lookbackSeconds, 24 * 60 * 60)
        XCTAssertGreaterThan(PhoneStatusHistoryQueryWindow.lookaheadSeconds, 0)
    }

    func testPixelBucketsPreserveEachSegmentEndpointsExtremaAndOrder() {
        let start = Date(timeIntervalSince1970: 0)
        let end = Date(timeIntervalSince1970: 1_000)
        var points: [PhoneCurvePoint] = []
        for index in 0..<1_000 {
            points.append(PhoneCurvePoint(
                id: "p-\(index)", sampledAt: Date(timeIntervalSince1970: Double(index)),
                value: sin(Double(index) * 0.37) * 10 + Double(index % 13)
            ))
        }
        let reduced = PhoneMetricChartPlot.pixelBucketPoints(
            points, windowStart: start, windowEnd: end, plotWidth: 10
        )
        XCTAssertLessThan(reduced.count, points.count)
        XCTAssertEqual(reduced.map(\.sampledAt), reduced.map(\.sampledAt).sorted())
        XCTAssertEqual(Set(reduced.map(\.id)).count, reduced.count)
        for bucket in 0..<10 {
            let source = Array(points[(bucket * 100)..<((bucket + 1) * 100)])
            let kept = reduced.filter { $0.sampledAt >= source[0].sampledAt && $0.sampledAt <= source[99].sampledAt }
            XCTAssertEqual(kept.first?.id, source.first?.id, "每桶首点必须保留")
            XCTAssertEqual(kept.last?.id, source.last?.id, "每桶末点必须保留")
            XCTAssertEqual(kept.map(\.value).min(), source.map(\.value).min(), "每桶最小值不能丢失")
            XCTAssertEqual(kept.map(\.value).max(), source.map(\.value).max(), "每桶最大值不能丢失")
            XCTAssertLessThanOrEqual(kept.count, 4, "每像素桶最多保留首、末、极值")
        }
        // 稀疏时点数少于像素桶，不丢点、不重排。
        let sparse = (0..<12).map { index in
            PhoneCurvePoint(
                id: "s-\(index)", sampledAt: start.addingTimeInterval(Double(index) * 90),
                value: Double(index)
            )
        }
        XCTAssertEqual(PhoneMetricChartPlot.pixelBucketPoints(
            sparse, windowStart: start, windowEnd: end, plotWidth: 100
        ).map(\.id), sparse.map(\.id))
    }
}
