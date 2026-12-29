import XCTest
import HealthSyncCore
@testable import HealthCollector

/// 011q-9 / DEF-011-025：快照逐项当前新鲜度必须按调用方传入的 now 计龄，
/// 不能沿用评分当时保存的 isFresh。全部用固定日期（UTC / Asia-Shanghai），不依赖墙钟。
final class PhoneStatusCurrentFreshnessTests: XCTestCase {
    private let window: TimeInterval = DeviationScorePolicy.candidateV1.freshnessSeconds

    private func utcDate(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))!
    }

    /// 固定 UTC 日的演示 fixture：评分时点为该日 10:30，最新采样为 10:29，
    /// 评分当时心率与 SDNN 的 isFresh 均为 true。
    private func fixtureReport() throws -> DeviationScoreAssessment {
        let data = PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 10, 30))
        return try XCTUnwrap(data.assessment.scoreReport)
    }

    private func sampledAt(of metric: BaselineMetric, in report: DeviationScoreAssessment) throws -> Date {
        let result = try XCTUnwrap(report.metricResults.first { $0.metric == metric })
        return try XCTUnwrap(result.latestSampledAt)
    }

    private func result(_ metric: BaselineMetric, in report: DeviationScoreAssessment) throws -> DeviationScoreMetricResult {
        try XCTUnwrap(report.metricResults.first { $0.metric == metric })
    }

    private struct ResultEdit {
        var isFresh: Bool
        var sampledAt: Date?
    }

    /// 只复制 fixture 快照用于测试：JSON 往返后修改各指标的 isFresh / latestSampledAt，
    /// 不改产品类型、policy 或评分算法。
    private func edited(
        _ report: DeviationScoreAssessment, _ edits: [BaselineMetric: ResultEdit]
    ) throws -> DeviationScoreAssessment {
        let encoded = try JSONEncoder().encode(report)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var metricResults = try XCTUnwrap(object["metricResults"] as? [[String: Any]])
        for index in metricResults.indices {
            let raw = try XCTUnwrap(metricResults[index]["metric"] as? String)
            guard let metric = BaselineMetric(rawValue: raw), let edit = edits[metric] else { continue }
            metricResults[index]["isFresh"] = edit.isFresh
            metricResults[index]["latestSampledAt"] = edit.sampledAt.map { $0.timeIntervalSinceReferenceDate } ?? NSNull()
        }
        object["metricResults"] = metricResults
        return try JSONDecoder().decode(
            DeviationScoreAssessment.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    /// 仅历史旧政策仍按固定 4 小时窗口；方案五使用 policy-aware 的状态与权重边界。
    private func legacyPolicyReport(_ report: DeviationScoreAssessment) throws -> DeviationScoreAssessment {
        let encoded = try JSONEncoder().encode(report)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var policy = try XCTUnwrap(object["policy"] as? [String: Any])
        policy.removeValue(forKey: "hrvWeightCurve")
        object["policy"] = policy
        return try JSONDecoder().decode(
            DeviationScoreAssessment.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private func reportWithAsOf(_ report: DeviationScoreAssessment, _ asOf: Date) throws -> DeviationScoreAssessment {
        let encoded = try JSONEncoder().encode(report)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["asOf"] = asOf.timeIntervalSinceReferenceDate
        return try JSONDecoder().decode(
            DeviationScoreAssessment.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    /// 把 HRV 的周期可用分与有效权重清掉，只保留“不可参与综合”的旧快照字段，用于真正过期的回归。
    private func unusableHRVReport(_ report: DeviationScoreAssessment) throws -> DeviationScoreAssessment {
        let encoded = try JSONEncoder().encode(report)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var metricResults = try XCTUnwrap(object["metricResults"] as? [[String: Any]])
        for index in metricResults.indices where metricResults[index]["metric"] as? String == BaselineMetric.hrvSDNN.rawValue {
            metricResults[index].removeValue(forKey: "periodScore")
            metricResults[index].removeValue(forKey: "effectiveWeight")
        }
        object["metricResults"] = metricResults
        return try JSONDecoder().decode(
            DeviationScoreAssessment.self, from: JSONSerialization.data(withJSONObject: object)
        )
    }

    // MARK: - 边界

    func testExactlyFourHoursAfterSampleIsCurrentAndOneSecondAfterIsExpired() throws {
        let report = try legacyPolicyReport(fixtureReport())
        let hrSample = try sampledAt(of: .heartRate, in: report)
        let hrResult = try result(.heartRate, in: report)
        let before = hrSample.addingTimeInterval(window - 1)
        let boundary = hrSample.addingTimeInterval(window)
        let after = hrSample.addingTimeInterval(window + 1)

        XCTAssertTrue(hrResult.isFresh, "fixture 评分当时为有效")
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrResult, freshnessSeconds: window, now: before), .current
        )
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrResult, freshnessSeconds: window, now: boundary), .current,
            "恰好 4 小时（含边界）仍有效"
        )
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrResult, freshnessSeconds: window, now: after), .expired,
            "4 小时多 1 秒即过期"
        )
        XCTAssertEqual(PhoneStatusCurrentFreshness.nextBoundary(report: report, now: before), boundary)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(report: report, now: boundary), boundary,
            "恰在边界仍安排一次复核，之后 +1s 才翻为过期"
        )
        XCTAssertNil(
            PhoneStatusCurrentFreshness.nextBoundary(report: report, now: after),
            "边界 +1 秒后全部超窗，不再安排边界唤醒"
        )
        XCTAssertEqual(try result(.heartRate, in: report), hrResult, "helper 不修改评分结果")
        XCTAssertEqual(report.metricResults, try fixtureReport().metricResults, "不改 report.metricResults")
    }

    // MARK: - 旧快照 / 评分当时 isFresh

    func testOldReportStillMarkedFreshButPastWindowIsExpiredAtDefectTime() throws {
        let report = try fixtureReport() // 评分时点 10:30 UTC，采样 10:29 UTC，stored isFresh == true
        let hrSample = try sampledAt(of: .heartRate, in: report)
        let affected = try result(.heartRate, in: report)
        XCTAssertTrue(affected.isFresh, "缺陷现场：旧 report 当时判有效")

        // DEF-011-025 现场：约 22:20 查看 15:02 的旧快照，心率采样在 14:49，已超 7 小时。
        let defectTime = utcDate(2026, 12, 16, 22, 20)
        XCTAssertGreaterThan(defectTime.timeIntervalSince(hrSample), window)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: affected, freshnessSeconds: window, now: defectTime), .expired,
            "即使 stored.isFresh == true，超过 4 小时即过期"
        )
        XCTAssertTrue(affected.isFresh, "过期判定不回写评分当时的结果")

        let items = PhoneStatusCurrentFreshness.items(report: report, now: defectTime)
        XCTAssertEqual(items.count, report.metricResults.count)
        let hrItem = try XCTUnwrap(items.first { $0.metric == .heartRate })
        let hrvItem = try XCTUnwrap(items.first { $0.metric == .hrvSDNN })
        XCTAssertEqual(hrItem.state, .expired, "心率超过 4 小时不参与当前综合")
        XCTAssertEqual(hrvItem.state, .participatingBeyondWindow, "HRV 超过 4 小时仍按实际采样龄平滑计权")
        XCTAssertTrue(hrvItem.state.isCurrent)
        XCTAssertFalse(hrvItem.state.label.contains("非当前"))
        XCTAssertTrue(items.allSatisfy { $0.expiresAt == nil }, "权重项由分钟边界单独调度，不提前设固定到期")
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: report, now: defectTime))
        XCTAssertTrue(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(report: report, now: defectTime),
            "旧快照尚未在 6 小时下限重算，需要一次无新样本重判"
        )
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.expired.label.contains("窗口内有效"))
    }

    func testStoredIsFreshFalseIsNotPromotedEvenWhenSampledRecently() throws {
        let report = try fixtureReport()
        let now = utcDate(2026, 12, 16, 10, 31)
        // 采样只有 90 秒龄（在 4h 窗内），但评分当时保存 isFresh == false：不得改口为当前有效。
        let recent = now.addingTimeInterval(-90)
        let notFresh = try edited(report, [
            .heartRate: ResultEdit(isFresh: false, sampledAt: recent),
            .hrvSDNN: ResultEdit(isFresh: false, sampledAt: recent)
        ])
        let hrResult = try result(.heartRate, in: notFresh)
        XCTAssertFalse(hrResult.isFresh)
        XCTAssertLessThan(now.timeIntervalSince(recent), window)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrResult, freshnessSeconds: window, now: now), .expired,
            "isFresh == false 的旧结论不被展示层推翻"
        )
        let items = PhoneStatusCurrentFreshness.items(report: notFresh, now: now)
        XCTAssertTrue(items.allSatisfy { $0.state == .expired && $0.expiresAt == nil })
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: notFresh, now: now))
    }

    func testFutureSampleTimestampIsNotCurrent() throws {
        let report = try fixtureReport()
        let now = utcDate(2026, 12, 16, 10, 31)
        let future = now.addingTimeInterval(60)
        let rolledBack = try edited(report, [
            .heartRate: ResultEdit(isFresh: true, sampledAt: future),
            .hrvSDNN: ResultEdit(isFresh: true, sampledAt: future)
        ])
        let hrResult = try result(.heartRate, in: rolledBack)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrResult, freshnessSeconds: window, now: now), .expired,
            "时钟回拨产生的未来采样不按当前有效显示"
        )
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: rolledBack, now: now))
    }

    // MARK: - 逐项独立

    func testOneCurrentOneExpiredOnlyCurrentSchedulesBoundary() throws {
        let report = try legacyPolicyReport(fixtureReport())
        let now = utcDate(2026, 12, 16, 16, 0)
        let hrSample = now.addingTimeInterval(-60) // 1 分钟前
        let oldSDNNSample = now.addingTimeInterval(-window - 1) // 已超 1 秒
        let mixed = try edited(report, [
            .heartRate: ResultEdit(isFresh: true, sampledAt: hrSample),
            .hrvSDNN: ResultEdit(isFresh: true, sampledAt: oldSDNNSample)
        ])
        let items = PhoneStatusCurrentFreshness.items(report: mixed, now: now)
        let hr = try XCTUnwrap(items.first { $0.metric == .heartRate })
        let sdnn = try XCTUnwrap(items.first { $0.metric == .hrvSDNN })

        XCTAssertEqual(hr.state, .current)
        XCTAssertEqual(sdnn.state, .expired, "单项超窗只过期该项")
        XCTAssertEqual(hr.expiresAt, hrSample.addingTimeInterval(window))
        XCTAssertNil(sdnn.expiresAt, "已过期项不参与边界调度")
        XCTAssertEqual(hr.state.label, "4 小时窗口内有效")
        XCTAssertEqual(sdnn.state.label, "已超窗或无有效采样（非当前）")
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(report: mixed, now: now),
            hrSample.addingTimeInterval(window),
            "nextBoundary 只取当前项的最早到期时刻"
        )

        let oneMinuteLater = now.addingTimeInterval(60)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: try result(.heartRate, in: mixed), freshnessSeconds: window, now: oneMinuteLater),
            .current
        )
    }

    func testAllExpiredWithFreshFlagsYieldsNoCurrentAndNilBoundary() throws {
        // 方案五下超窗 HRV 若有可用周期分与有效权重仍参与；本用例只覆盖真正不可参与的旧口径。
        let report = try legacyPolicyReport(fixtureReport())
        let now = utcDate(2026, 12, 16, 20, 0)
        let old = now.addingTimeInterval(-window - 1)
        let allExpired = try edited(report, [
            .heartRate: ResultEdit(isFresh: true, sampledAt: old),
            .hrvSDNN: ResultEdit(isFresh: true, sampledAt: old)
        ])
        let items = PhoneStatusCurrentFreshness.items(report: allExpired, now: now)
        XCTAssertEqual(items.count, 2)
        XCTAssertFalse(items.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.state == .expired })
        XCTAssertFalse(items.contains { $0.state.isCurrent })
        XCTAssertTrue(items.allSatisfy { $0.expiresAt == nil })
        XCTAssertNil(
            PhoneStatusCurrentFreshness.nextBoundary(report: allExpired, now: now),
            "全过期时 nextBoundary 为 nil（不显示当前有效，也不安排边界）"
        )
        XCTAssertTrue(allExpired.metricResults.allSatisfy { $0.isFresh }, "仅改测试副本的存储标志，helper 不回写")
    }

    // MARK: - 缺失采样

    func testMissingSampledAtIsMissingNotCurrent() throws {
        let report = try fixtureReport()
        let now = utcDate(2026, 12, 16, 10, 31)
        let allMissing = try edited(report, [
            .heartRate: ResultEdit(isFresh: true, sampledAt: nil),
            .hrvSDNN: ResultEdit(isFresh: true, sampledAt: nil)
        ])
        let items = PhoneStatusCurrentFreshness.items(report: allMissing, now: now)
        XCTAssertTrue(items.allSatisfy { $0.state == .missing })
        XCTAssertTrue(items.allSatisfy { $0.sampledAt == nil && $0.expiresAt == nil })
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: allMissing, now: now))
        XCTAssertEqual(items.first?.state.label, "无有效采样")
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.missing.label.contains("窗口内有效"))
    }

    func testOneMissingMetricDoesNotMakeTheOtherCurrentMetricMissing() throws {
        let report = try fixtureReport()
        let now = utcDate(2026, 12, 16, 16, 0)
        let hrSample = now.addingTimeInterval(-30)
        let mixed = try edited(report, [
            .heartRate: ResultEdit(isFresh: true, sampledAt: nil),
            .hrvSDNN: ResultEdit(isFresh: true, sampledAt: hrSample)
        ])
        let items = PhoneStatusCurrentFreshness.items(report: mixed, now: now)
        let hr = try XCTUnwrap(items.first { $0.metric == .heartRate })
        let sdnn = try XCTUnwrap(items.first { $0.metric == .hrvSDNN })
        XCTAssertEqual(hr.state, .missing)
        XCTAssertEqual(sdnn.state, .current)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(report: mixed, now: now),
            hrSample.addingTimeInterval(2 * 3600),
            "方案五的 HRV 在采样 2 小时后开始改变平滑权重，应先于 4 小时边界复核"
        )
    }

    // MARK: - 边界推进 / 时区

    func testSmoothHRVWeightSchedulesMinuteUpdatesFromTwoHoursWithoutNewSamples() throws {
        let report = try fixtureReport()
        let sampled = try sampledAt(of: .hrvSDNN, in: report)
        let start = sampled.addingTimeInterval(2 * 3600)
        let fourHourBoundary = sampled.addingTimeInterval(window)
        XCTAssertEqual(PhoneStatusCurrentFreshness.nextBoundary(report: report, now: start.addingTimeInterval(-1)), start)
        XCTAssertEqual(PhoneStatusCurrentFreshness.nextBoundary(report: report, now: start), start)
        XCTAssertFalse(PhoneStatusCurrentFreshness.needsAgeReevaluation(report: report, now: start))

        let justAfterStart = start.addingTimeInterval(1)
        XCTAssertTrue(PhoneStatusCurrentFreshness.needsAgeReevaluation(report: report, now: justAfterStart))
        let refreshed = try reportWithAsOf(report,  justAfterStart)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(report: refreshed, now: justAfterStart),
            justAfterStart.addingTimeInterval(60)
        )
        XCTAssertFalse(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(report: refreshed, now: justAfterStart.addingTimeInterval(60)),
            "同一采样同一判断时点不重复重判"
        )
        XCTAssertTrue(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(
                report: refreshed, now: justAfterStart.addingTimeInterval(60.001)
            ),
            "一分钟过去后无新样本也要重算下一档平滑权重"
        )
        let afterMinute = try reportWithAsOf(report,  justAfterStart.addingTimeInterval(61))
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(report: afterMinute, now: justAfterStart.addingTimeInterval(61)),
            justAfterStart.addingTimeInterval(121)
        )
        XCTAssertGreaterThan(fourHourBoundary, justAfterStart)
    }

    func testSmoothHRVWeightStopsAtSixHourLowerBoundAndNeverRevivesPastSamples() throws {
        let report = try fixtureReport()
        let sampled = try sampledAt(of: .hrvSDNN, in: report)
        let end = sampled.addingTimeInterval(6 * 3600)
        let nearEnd = try reportWithAsOf(report,  end.addingTimeInterval(-60))
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(report: nearEnd, now: end.addingTimeInterval(-0.5)), end,
            "到 6 小时下限前安排末次权重更新，随后不再每分钟重算"
        )
        XCTAssertTrue(PhoneStatusCurrentFreshness.needsAgeReevaluation(report: nearEnd, now: end))
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: nearEnd, now: end))

        let settled = try reportWithAsOf(report,  end)
        XCTAssertFalse(PhoneStatusCurrentFreshness.needsAgeReevaluation(report: settled, now: end))
        XCTAssertFalse(PhoneStatusCurrentFreshness.needsAgeReevaluation(report: settled, now: end.addingTimeInterval(3600)))
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: settled, now: end))
        let hrv = try result(.hrvSDNN, in: settled)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrv, policy: settled.policy, now: end.addingTimeInterval(3600)),
            .participatingBeyondWindow
        )
    }

    func testSlowRecomputeUsesCompletionTimeForWeightGraceAndNextMinuteTick() throws {
        let report = try fixtureReport()
        let sampled = try sampledAt(of: .hrvSDNN, in: report)
        let start = sampled.addingTimeInterval(2 * 3600)
        let slowStart = start.addingTimeInterval(30 * 60)
        let startedReport = try reportWithAsOf(report, slowStart)
        let completedAt = slowStart.addingTimeInterval(65)
        let finishedAt = completedAt.addingTimeInterval(1)

        XCTAssertTrue(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(report: startedReport, now: finishedAt),
            "回归：只以起算 asOf 计 60 秒宽限，慢计算刚完成就会被判需重算"
        )
        XCTAssertFalse(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(
                report: startedReport, now: finishedAt, completedAt: completedAt
            ),
            "以成功完成时刻为锚，超过 60 秒的慢计算刚完成仍在本次宽限内"
        )
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.nextBoundary(
                report: startedReport, now: finishedAt, completedAt: completedAt
            ),
            completedAt.addingTimeInterval(60),
            "下一分钟 tick 必须从完成时刻起算，不能沿用已经过去的起算时点 tick"
        )
        XCTAssertFalse(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(
                report: startedReport, now: completedAt.addingTimeInterval(60), completedAt: completedAt
            )
        )
        XCTAssertTrue(
            PhoneStatusCurrentFreshness.needsAgeReevaluation(
                report: startedReport, now: completedAt.addingTimeInterval(60.001), completedAt: completedAt
            )
        )
    }

    func testSmoothStaleHRVParticipatesOnlyWithUsablePeriodScoreAndEffectiveWeight() throws {
        let report = try fixtureReport()
        let sampled = try sampledAt(of: .hrvSDNN, in: report)
        let now = sampled.addingTimeInterval(window + 1)
        let hrv = try result(.hrvSDNN, in: report)
        let hr = try result(.heartRate, in: report)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrv, policy: report.policy, now: now), .participatingBeyondWindow
        )
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hr, policy: report.policy, now: now), .expired,
            "只有 HRV 有超窗平滑计权，心率超过 4 小时仍不可用"
        )
        let items = PhoneStatusCurrentFreshness.items(report: report, now: now)
        XCTAssertEqual(items.first { $0.metric == .hrvSDNN }?.state, .participatingBeyondWindow)
        XCTAssertEqual(items.first { $0.metric == .heartRate }?.state, .expired)
        XCTAssertTrue(items.allSatisfy { $0.expiresAt == nil })

        // 真实重算在 HRV 已超 4 小时时保存 isFresh == false，但平滑权重参与后的周期分/有效权重仍在。
        let scoredBeyond = try edited(report, [.hrvSDNN: ResultEdit(isFresh: false, sampledAt: sampled)])
        let freshFalseHRV = try result(.hrvSDNN, in: scoredBeyond)
        XCTAssertFalse(freshFalseHRV.isFresh)
        XCTAssertNotNil(freshFalseHRV.periodScore)
        XCTAssertNotNil(freshFalseHRV.effectiveWeight)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: freshFalseHRV, policy: scoredBeyond.policy, now: now),
            .participatingBeyondWindow
        )

        let unusable = try unusableHRVReport(report)
        let unusableHRV = try result(.hrvSDNN, in: unusable)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: unusableHRV, policy: unusable.policy, now: now), .expired,
            "只有采样龄或周期分、没有实际有效权重的 HRV 不得被抬成当前参与"
        )
        XCTAssertTrue(PhoneStatusCurrentFreshness.items(report: unusable, now: now).allSatisfy { $0.state == .expired })
        XCTAssertFalse(PhoneStatusCurrentFreshness.needsAgeReevaluation(report: unusable, now: now))
        XCTAssertNil(PhoneStatusCurrentFreshness.nextBoundary(report: unusable, now: now))
    }

    func testWindowIsElapsedTimeAcrossLocalMidnightInShanghai() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let sampled = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 23, minute: 50))!
        let exactlyFourHoursAcrossMidnight = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 17, hour: 3, minute: 50)
        )!
        XCTAssertEqual(exactlyFourHoursAcrossMidnight.timeIntervalSince(sampled), window)
        let report = try fixtureReport()
        let crossDay = try edited(report, [
            .heartRate: ResultEdit(isFresh: true, sampledAt: sampled),
            .hrvSDNN: ResultEdit(isFresh: true, sampledAt: sampled)
        ])
        let hrResult = try result(.heartRate, in: crossDay)
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(for: hrResult, freshnessSeconds: window, now: exactlyFourHoursAcrossMidnight),
            .current, "跨本地自然日不截断 4 小时（含边界）窗口"
        )
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.state(
                for: hrResult, freshnessSeconds: window, now: exactlyFourHoursAcrossMidnight.addingTimeInterval(1)
            ),
            .expired
        )
    }

    // MARK: - 面板文案

    func testPanelLabelsDoNotClaimCurrentForExpiredOrMissing() {
        XCTAssertEqual(PhoneStatusCurrentFreshness.State.current.label, "4 小时窗口内有效")
        XCTAssertEqual(
            PhoneStatusCurrentFreshness.State.participatingBeyondWindow.label,
            "已超过 4 小时 · 仍按采样龄参与当前综合"
        )
        XCTAssertTrue(PhoneStatusCurrentFreshness.State.participatingBeyondWindow.isCurrent)
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.participatingBeyondWindow.label.contains("非当前"))
        XCTAssertEqual(PhoneStatusCurrentFreshness.State.expired.label, "已超窗或无有效采样（非当前）")
        XCTAssertEqual(PhoneStatusCurrentFreshness.State.missing.label, "无有效采样")
        XCTAssertTrue(PhoneStatusCurrentFreshness.State.current.isCurrent)
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.expired.isCurrent)
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.missing.isCurrent)
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.expired.label.contains("4 小时窗口内有效"))
        XCTAssertFalse(PhoneStatusCurrentFreshness.State.missing.label.contains("4 小时窗口内有效"))
    }
}
