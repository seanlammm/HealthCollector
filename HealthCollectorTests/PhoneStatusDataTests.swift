import XCTest
import HealthSyncCore
@testable import HealthCollector

final class PhoneStatusDataTests: XCTestCase {
    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func fixture() -> PhoneStatusScreenData {
        // 011r-5 已把 current 切到双基线+短期；这些回归固定验证仍保留的 011r-4 评分身份。
        PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 12, 0), scorePolicy: .smoothHRVWeightV1)
    }

    func testFixtureHasStableObviousEligibleEpisodeAndCurveGap() {
        let data = fixture()
        let asOf = utcDate(2026, 12, 16, 10, 30)
        XCTAssertEqual(data.asOf, asOf)
        XCTAssertEqual(data.assessment.status, .obviousDeviation)
        XCTAssertEqual(data.assessment.band?.direction, .higher)
        XCTAssertNil(data.assessment.confidence, "011r-1 已停用 011s 的置信度字段")
        XCTAssertNil(data.assessment.maturityPhase, "011r-1 已停用 011s 的成熟度字段")
        XCTAssertTrue(data.assessment.isTriggerEligible)
        XCTAssertEqual(data.assessment.confirmationBasis, .joint)
        XCTAssertNil(data.assessment.requiredSampleCount)
        XCTAssertNil(data.assessment.requiredSpanSeconds)
        XCTAssertEqual(data.assessment.qualifyingSpanSeconds, 0)
        let joint = data.assessment.jointDecision
        XCTAssertEqual(joint?.participatingMetrics, [.heartRate, .hrvSDNN], "011r-1 只由心率与 SDNN 参与综合评分")
        XCTAssertEqual(data.assessment.decisionSampleIDs, ["fixture-current-hr-b", "fixture-current-sdnn"])
        XCTAssertEqual(joint?.latestEvidenceSampledAt, asOf.addingTimeInterval(-60))
        XCTAssertFalse(data.assessment.inputBaselineVersionIDs.isEmpty, "综合评分仍须保留六项动态基线窗口版本")
        XCTAssertEqual(data.assessment.policyVersion, DeviationScorePolicy.smoothHRVWeightV1.policyVersion)
        let report = try! XCTUnwrap(data.assessment.scoreReport)
        XCTAssertEqual(report.band, .obvious)
        XCTAssertEqual(report.direction, .higher)
        XCTAssertEqual(report.availableMetrics, [.heartRate, .hrvSDNN])
        XCTAssertEqual(report.participantSampleIDs, data.assessment.decisionSampleIDs)
        XCTAssertEqual(report.participantWindowIDs, data.assessment.decisionBaselineVersionIDs)
        XCTAssertGreaterThan(report.participantWindowIDs.count, 2, "六个实际选窗版本汇总去重后传入旧字段")
        XCTAssertEqual(data.assessment.heartRateLookbackViews.count, 3)
        let primaryLookback = data.assessment.heartRateLookbackViews.first { $0.lookback == .primary }
        XCTAssertEqual(primaryLookback?.band?.displayName, "明显偏离")
        XCTAssertEqual(primaryLookback?.band?.direction, .higher)
        XCTAssertEqual(data.episodes.count, 1)
        XCTAssertTrue(data.episodes[0].isActive)
        XCTAssertEqual(data.episodes[0].startedAt, asOf, "011r-1 事件从首次达 80 分的判定时点开始")
        XCTAssertEqual(data.episodes[0].observedDurationSeconds, 0)
        XCTAssertEqual(data.episodes[0].qualifyingSampleIDs, data.assessment.decisionSampleIDs)
        XCTAssertEqual(data.activeEpisode?.direction, .higher)
        let primaryView = data.assessment.metricResult(for: .heartRate)?.primaryView
        XCTAssertTrue(primaryView?.isAvailable == true)
        let primaryWindowID = report.metricResult(for: .heartRate)?.periods.first { $0.lookback == .primary }?.selectedWindow?.resultID
        XCTAssertNotNil(primaryWindowID)
        XCTAssertEqual(primaryView?.baselineVersionID, primaryWindowID)
        // 旧百分位个人带停用；新规则的实际窗口与数值由 scoreReport 提供，011t-1 再完整展示。
        XCTAssertNil(data.personalBand(for: .heartRate, range: .sixHours))
        let curve = data.curve(metric: .heartRate, range: .sixHours)
        XCTAssertTrue(curve.hasGap, "10:00 到 10:25 超过 15 分钟，应断线")
        XCTAssertGreaterThanOrEqual(curve.segments.count, 2)
        XCTAssertFalse(curve.points.isEmpty)
        XCTAssertEqual(curve.points.last?.value, 96)
        XCTAssertNil(curve.personalBand)
        XCTAssertNil(PhoneStatusMetricCopy.bandLegend(curve))
    }

    func testTodayStatisticsUseValidMonitoredSecondsAsTheOnlyFractionDenominator() {
        let data = fixture()
        let today = data.statistics(for: .today)
        let windowSeconds = data.asOf.timeIntervalSince(data.calendar.startOfDay(for: data.asOf))
        XCTAssertEqual(today.validMonitoredSeconds, windowSeconds, accuracy: 0.5)
        XCTAssertEqual(today.validMonitoredSeconds + today.abstainedSeconds + today.missingSeconds, windowSeconds, accuracy: 1)
        XCTAssertEqual(today.statusSeconds.values.reduce(0, +), today.validMonitoredSeconds, accuracy: 1)
        XCTAssertEqual(today.statusFractions.values.reduce(0, +), 1, accuracy: 0.0001)
        XCTAssertEqual(today.statusSeconds[.obviousDeviation] ?? 0, 60, accuracy: 1)
        XCTAssertEqual(today.deviationEpisodeCount, 1)
        // 011r-1：事件从首次达到 80 分的判定时点开始；刚触发时观测跨度仍为 0 秒。
        // 三档状态秒数由有效监测区间统计，与事件持续时间的口径分开。
        XCTAssertEqual(today.deviationDurationSeconds, 0, accuracy: 1)
        XCTAssertEqual(today.missingSeconds, 0, accuracy: 0.5)
        XCTAssertEqual(today.abstainedSeconds, 0, accuracy: 0.5)
        XCTAssertEqual(today.coverageFraction, 1, accuracy: 0.0001)
        XCTAssertEqual(today.ratingCount, 1)
        XCTAssertEqual(today.ratingCounts[.moderate], 1)
        XCTAssertEqual(today.physicalFatigueCounts[.mild], 1)
        XCTAssertEqual(today.mentalFatigueCounts[.moderate], 1)
        XCTAssertEqual(today.confirmedFactorCounts[.work], 1)
        XCTAssertEqual(today.confirmedFactorCounts[.sleepDeprivation], 1)
        XCTAssertEqual(today.promptCount, 3)
        XCTAssertEqual(today.completedPromptCount, 1)
        XCTAssertEqual(today.completionFraction ?? -1, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(today.baselineChangeCount, 0)
        XCTAssertEqual(data.statistics(for: .thirtyDays).baselineChangeCount, 1)
    }

    func testSevenAndNinetyDayWindowsHaveTheirOwnDenominatorsAndCounts() {
        let data = fixture()
        for period in PhoneStatusPeriod.allCases {
            let stats = data.statistics(for: period)
            let window = period.interval(asOf: data.asOf, calendar: data.calendar)
            XCTAssertEqual(stats.windowStart, window.start, "\(period) 起点")
            XCTAssertEqual(stats.windowEnd, window.end, "\(period) 终点")
            XCTAssertEqual(stats.validMonitoredSeconds + stats.abstainedSeconds + stats.missingSeconds, window.end.timeIntervalSince(window.start), accuracy: 1, "\(period) 秒数分账")
            XCTAssertEqual(stats.statusSeconds.values.reduce(0, +), stats.validMonitoredSeconds, accuracy: 1)
            if stats.validMonitoredSeconds > 0 {
                XCTAssertEqual(stats.statusFractions.values.reduce(0, +), 1, accuracy: 0.0001, "\(period) 分母")
            }
            XCTAssertEqual(stats.ratingCount, 1, "\(period) 同一自评只计一次")
        }
        let thirty = data.statistics(for: .thirtyDays)
        XCTAssertEqual(thirty.deviationEpisodeCount, 1)
        XCTAssertEqual(thirty.validMonitoredSeconds, 30 * 86_400 - 13 * 3600 - 1800, accuracy: 1)
        XCTAssertEqual(data.statistics(for: .ninetyDays).validMonitoredSeconds, 90 * 86_400 - 13 * 3600 - 1800, accuracy: 1)
    }

    func testSharedTimelineSelectionDoesNotSeeFutureEvidence() {
        let data = fixture()
        let timeline = data.sharedTimeline()
        let early = timeline.selection(at: data.asOf.addingTimeInterval(-600))
        XCTAssertNil(early.deviation, "持续事件 10:25 才开始，10:20 不能看到它")
        XCTAssertEqual(early.latestRating?.psychologicalStress, .moderate)
        XCTAssertEqual(early.latestRating?.physicalFatigue, .mild)
        XCTAssertTrue(early.latestRating?.factorNames.contains("工作") == true)
        let atCurrent = timeline.selection(at: data.asOf)
        XCTAssertNotNil(atCurrent.deviation)
        XCTAssertEqual(atCurrent.deviation?.label, "明显偏离 · 偏高")
        XCTAssertNil(atCurrent.activity, "活动区间 10:30 前已结束，当前不是日常活动区间")
        XCTAssertTrue(atCurrent.metricReadings.contains { $0.metric == .heartRate && $0.value == 96 && $0.isFresh })
        let atActivity = timeline.selection(at: data.asOf.addingTimeInterval(-6300))
        XCTAssertEqual(atActivity.activity?.label, BaselineActivityLevel.typical.displayName)
        XCTAssertNil(timeline.selection(at: data.asOf.addingTimeInterval(-3600)).activity)
        XCTAssertTrue(timeline.selection(at: data.asOf).metricReadings.contains { $0.metric == .hrvSDNN && $0.ageSeconds == 60 })
        let sixHour = data.sharedTimeline(for: .sixHours)
        let sixHourCurve = data.curve(metric: .heartRate, range: .sixHours)
        XCTAssertEqual(sixHour.windowStart, sixHourCurve.windowStart)
        XCTAssertEqual(sixHour.windowEnd, sixHourCurve.windowEnd)
        XCTAssertTrue(sixHour.metricPoints.allSatisfy { $0.at >= sixHour.windowStart && $0.at <= sixHour.windowEnd })
        XCTAssertEqual(sixHour.windowEnd.timeIntervalSince(sixHour.windowStart), 21_600, accuracy: 0.5)
        XCTAssertGreaterThan(sixHour.windowStart, timeline.windowStart, "6 小时窗口起点应晚于全天窗口")
        XCTAssertEqual(timeline.windowStart, data.sharedTimeline(for: .allDay).windowStart)
    }

    // 011q 审查回归：数据适配层先归一单位并挡掉不合格观测；到达时间仍只限制当时可见。
    func testSharedTimelineNormalizesUnitsAndExcludesInvalidOrNotYetArrivedPoints() {
        let original = fixture()
        let initialTimeline = original.sharedTimeline(for: .sixHours)
        let start = initialTimeline.windowStart
        let end = initialTimeline.windowEnd
        let limit = DeviationPolicy.acuteFreshnessWindowSeconds
        let extras = [
            BaselineObservation(
                id: "alias-hr-unit", metric: .heartRate, value: 77.7, unit: " BPM ",
                sampledAt: start.addingTimeInterval(-3600), arrivalAt: start.addingTimeInterval(-3590)
            ),
            BaselineObservation(
                id: "alias-sdnn-unit", metric: .hrvSDNN, value: 43.2, unit: "MILLISECONDS",
                sampledAt: start.addingTimeInterval(-3500), arrivalAt: start.addingTimeInterval(-3490)
            ),
            BaselineObservation(
                id: "at-four-hour-boundary", metric: .hrvRMSSD, value: 55.5, unit: "ms",
                sampledAt: start.addingTimeInterval(-limit), arrivalAt: start.addingTimeInterval(-limit + 60)
            ),
            BaselineObservation(
                id: "beyond-four-hour-lookback", metric: .hrvRMSSD, value: 55.5, unit: "ms",
                sampledAt: start.addingTimeInterval(-limit - 1), arrivalAt: start.addingTimeInterval(-limit)
            ),
            BaselineObservation(
                id: "rejected-quality", metric: .heartRate, value: 77.7, unit: "count/min",
                sampledAt: end.addingTimeInterval(-600), arrivalAt: end.addingTimeInterval(-590), quality: .rejected
            ),
            BaselineObservation(
                id: "non-finite-value", metric: .heartRate, value: .nan, unit: "count/min",
                sampledAt: end.addingTimeInterval(-540), arrivalAt: end.addingTimeInterval(-530)
            ),
            BaselineObservation(
                id: "wrong-unit", metric: .heartRate, value: 77.7, unit: "ms",
                sampledAt: end.addingTimeInterval(-480), arrivalAt: end.addingTimeInterval(-470)
            ),
            BaselineObservation(
                id: "arrives-after-window", metric: .heartRate, value: 77.7, unit: "count/min",
                sampledAt: end.addingTimeInterval(-420), arrivalAt: end.addingTimeInterval(1)
            ),
            BaselineObservation(
                id: "sampling-not-ended", metric: .heartRate, value: 77.7, unit: "count/min",
                sampledAt: end.addingTimeInterval(-360), sampleEndedAt: end.addingTimeInterval(1),
                arrivalAt: end.addingTimeInterval(-350)
            ),
            BaselineObservation(
                id: "arrived-at-10-25", metric: .hrvRMSSD, value: 123.45, unit: "ms",
                sampledAt: end.addingTimeInterval(-600), arrivalAt: end.addingTimeInterval(-300)
            ),
        ]
        let data = PhoneStatusScreenData(
            asOf: original.asOf, calendar: original.calendar, evaluation: original.evaluation,
            assessment: original.assessment, observations: original.observations + extras,
            ratings: original.ratings, episodes: original.episodes, activitySpans: original.activitySpans,
            intervals: original.intervals, prompts: original.prompts, baselineChanges: original.baselineChanges,
            pendingPrompt: original.pendingPrompt, wakeAnchorDate: original.wakeAnchorDate,
            isFixture: original.isFixture, confirmedExclusions: original.confirmedExclusions
        )
        let timeline = data.sharedTimeline(for: .sixHours)
        let lookbackIDs = Set(timeline.lookbackMetricPoints.map(\.id))
        let visibleIDs = Set(timeline.metricPoints.map(\.id))
        XCTAssertTrue(lookbackIDs.contains("alias-hr-unit"))
        XCTAssertTrue(lookbackIDs.contains("alias-sdnn-unit"))
        XCTAssertTrue(lookbackIDs.contains("at-four-hour-boundary"))
        XCTAssertFalse(visibleIDs.contains("alias-hr-unit"), "窗外仍有效的样本只作滑块检索，不能画进曲线")
        XCTAssertFalse(visibleIDs.contains("alias-sdnn-unit"))
        for id in ["beyond-four-hour-lookback", "rejected-quality", "non-finite-value", "wrong-unit", "arrives-after-window", "sampling-not-ended"] {
            XCTAssertFalse(lookbackIDs.contains(id), "\(id) 不得进入候选")
        }
        XCTAssertTrue(lookbackIDs.contains("arrived-at-10-25"), "已到达的合格样本包含在检索池中")

        let early = timeline.selection(at: start).reading(for: .hrvRMSSD)!
        XCTAssertEqual(early.freshSampleCount, 1, "6 小时窗起点前 4 小时边界仍计入该时点的检索池")
        XCTAssertEqual(early.freshnessWindowSeconds, 14_400)
        XCTAssertTrue(early.isFresh)
        let beforeArrival = timeline.selection(at: end.addingTimeInterval(-360)).reading(for: .hrvRMSSD)
        XCTAssertNotEqual(beforeArrival?.value, 123.45, "10:24 不能提前看到 10:25 才到达的样本")
        let atArrival = timeline.selection(at: end.addingTimeInterval(-300)).reading(for: .hrvRMSSD)
        XCTAssertEqual(atArrival?.value, 123.45, "到达之后才能成为所选时点的读数")
        XCTAssertEqual(atArrival?.ageSeconds, 300)
        let arrivedAtSelected = end.addingTimeInterval(-300)
        let arrivedCandidates = timeline.lookbackMetricPoints.filter {
            $0.metric == .hrvRMSSD && $0.at <= arrivedAtSelected && $0.arrivedAt <= arrivedAtSelected
                && arrivedAtSelected.timeIntervalSince($0.at) <= limit
        }
        XCTAssertTrue(arrivedCandidates.contains { $0.id == "arrived-at-10-25" })
        XCTAssertEqual(atArrival?.freshSampleCount, arrivedCandidates.count)
        XCTAssertTrue(atArrival?.isFresh == true)
    }

    func testEmptyObservationsAbstainAndDoNotInventAStatus() throws {
        let calendar = dataCalendar()
        let data = try PhoneStatusDataBuilder.assemble(asOf: utcDate(2026, 12, 16, 10, 30), calendar: calendar, observations: [])
        XCTAssertEqual(data.assessment.status, .abstained)
        XCTAssertNotNil(data.assessment.abstentionReason)
        XCTAssertNil(data.activeEpisode)
        XCTAssertEqual(data.statistics(for: .today).deviationEpisodeCount, 0)
        XCTAssertEqual(data.statistics(for: .today).validMonitoredSeconds, 0, accuracy: 0.5)
        let today = data.statistics(for: .today)
        XCTAssertEqual(today.abstainedSeconds, 900, accuracy: 1, "最近 15 分钟为证据不足，其余是缺测")
        XCTAssertEqual(today.missingSeconds, data.asOf.timeIntervalSince(calendar.startOfDay(for: data.asOf)) - 900, accuracy: 1)
        XCTAssertTrue(today.statusFractions.isEmpty)
        XCTAssertEqual(today.coverageFraction, 0)
        for status in PhoneStatusStatisticsBuilder.monitoringStatuses {
            XCTAssertNil(today.fraction(for: status))
            XCTAssertEqual(PhoneStatusFormat.shareFraction(today.fraction(for: status)), "无法计算（不判定）")
        }
    }

    func testPercentFormattingKeepsSmallNonzeroSharesVisible() throws {
        XCTAssertEqual(PhoneStatusFormat.percent(0), "0%")
        XCTAssertEqual(PhoneStatusFormat.percent(0.000539), "0.05%")
        XCTAssertEqual(PhoneStatusFormat.percent(0.00005), "<0.01%")
        XCTAssertEqual(PhoneStatusFormat.percent(1.0), "100%")
        XCTAssertEqual(PhoneStatusFormat.percent(Double.nan), "—")
        let today = fixture().statistics(for: .today)
        let obvious = try XCTUnwrap(today.fraction(for: .obviousDeviation))
        XCTAssertEqual(PhoneStatusFormat.percent(obvious), "0.16%")
        XCTAssertEqual(PhoneStatusFormat.shareFraction(nil), "无法计算（不判定）")
        XCTAssertEqual(PhoneStatusFormat.shareFraction(Double.nan), "无法计算（不判定）")
        XCTAssertEqual(PhoneStatusFormat.shareFraction(0), "0%")
        XCTAssertEqual(PhoneStatusFormat.shareFraction(0.25), "25%")
    }

    // 011q-2：状态页后台派生缓存必须与旧的一次性派生逐项等价，覆盖全部范围与全部指标。
    func testDisplayStateMatchesDirectDerivationsForEveryRangeAndMetric() {
        let data = fixture()
        for range in PhoneCurveRange.allCases {
            guard let state = PhoneStatusDisplayState.buildIfNotCancelled(data: data, range: range) else {
                XCTFail("\(range) 未取消的派生不应返回 nil")
                continue
            }
            XCTAssertEqual(state.asOf, data.asOf)
            XCTAssertEqual(state.range, range)
            XCTAssertEqual(state.sharedTimeline, data.sharedTimeline(for: range), "\(range) 时间线")
            for metric in PhoneSharedTimeline.visibleMetrics {
                XCTAssertEqual(state.curve(for: metric), data.curve(metric: metric, range: range), "\(range) \(metric) 曲线")
            }
            for metric in BaselineMetric.allCases {
                XCTAssertEqual(state.latestObservation(for: metric)?.id, data.assessmentMetric(metric)?.id,
                               "\(range) \(metric) 最近观测")
                XCTAssertEqual(state.latestObservation(for: metric), data.assessmentMetric(metric),
                               "\(range) \(metric) 最近观测字段")
            }
        }
    }

    // 011q-17：下卡范围与游标独立于上卡，上下两时间线分别按各自范围派生。
    func testDisplayStateBuildsIndependentHistoryTimelineAndRange() throws {
        let data = fixture()
        let combos: [(PhoneCurveRange, PhoneCurveRange)] = [(.sixHours, .allDay), (.allDay, .sixHours)]
        for (upper, lower) in combos {
            let state = try XCTUnwrap(PhoneStatusDisplayState.buildIfNotCancelled(data: data, range: upper, historyRange: lower))
            XCTAssertEqual(state.range, upper)
            XCTAssertEqual(state.historyRange, lower)
            XCTAssertEqual(state.sharedTimeline, data.sharedTimeline(for: upper))
            XCTAssertEqual(state.historyTimeline, data.sharedTimeline(for: lower))
            for metric in PhoneSharedTimeline.visibleMetrics {
                XCTAssertEqual(state.curve(for: metric), data.curve(metric: metric, range: upper))
            }
        }
        let defaulted = try XCTUnwrap(PhoneStatusDisplayState.buildIfNotCancelled(data: data, range: .sixHours))
        XCTAssertEqual(defaulted.historyRange, .sixHours)
        XCTAssertEqual(defaulted.historyTimeline, defaulted.sharedTimeline)
    }

    // 011q-2 复审回归：边界、未来到达、空观测与重复时点的派生必须与旧路径一致，
    // 并且取消检查不能吞掉非取消时的正常构建。
    func testDisplayStateBoundaryFutureEmptyAndTieInputsMatchDirectDerivation() throws {
        let data = fixture()
        let start = data.sharedTimeline(for: .sixHours).windowStart
        let limit = DeviationPolicy.acuteFreshnessWindowSeconds
        let extras = [
            BaselineObservation(
                id: "state-boundary-hrv", metric: .hrvRMSSD, value: 66.6, unit: "ms",
                sampledAt: start.addingTimeInterval(-limit), arrivalAt: start
            ),
            BaselineObservation(
                id: "state-future-arrival", metric: .heartRate, value: 77.7, unit: "count/min",
                sampledAt: start.addingTimeInterval(-120), sampleEndedAt: start.addingTimeInterval(1),
                arrivalAt: start.addingTimeInterval(-60), quality: .accepted
            ),
            BaselineObservation(
                id: "state-rejected", metric: .heartRate, value: 88.8, unit: "count/min",
                sampledAt: data.asOf.addingTimeInterval(-30), arrivalAt: data.asOf.addingTimeInterval(-20),
                quality: .rejected
            ),
            BaselineObservation(
                id: "state-tie-a", metric: .hrvSDNN, value: 51.1, unit: "ms",
                sampledAt: data.asOf.addingTimeInterval(-100), arrivalAt: data.asOf.addingTimeInterval(-90)
            ),
            BaselineObservation(
                id: "state-tie-b", metric: .hrvSDNN, value: 52.2, unit: "ms",
                sampledAt: data.asOf.addingTimeInterval(-100), arrivalAt: data.asOf.addingTimeInterval(-80)
            ),
        ]
        let expanded = PhoneStatusScreenData(
            asOf: data.asOf, calendar: data.calendar, evaluation: data.evaluation,
            assessment: data.assessment, observations: data.observations + extras,
            ratings: data.ratings, episodes: data.episodes, activitySpans: data.activitySpans,
            intervals: data.intervals, prompts: data.prompts, baselineChanges: data.baselineChanges,
            pendingPrompt: data.pendingPrompt, wakeAnchorDate: data.wakeAnchorDate,
            isFixture: data.isFixture, confirmedExclusions: data.confirmedExclusions
        )
        let empty = try PhoneStatusDataBuilder.assemble(asOf: data.asOf, calendar: dataCalendar(), observations: [])
        for input in [expanded, empty] {
            for range in PhoneCurveRange.allCases {
                guard let state = PhoneStatusDisplayState.buildIfNotCancelled(data: input, range: range) else {
                    XCTFail("\(range) 未取消的派生不应返回 nil")
                    continue
                }
                XCTAssertEqual(state.sharedTimeline, input.sharedTimeline(for: range), "\(range) 时间线")
                for metric in PhoneSharedTimeline.visibleMetrics {
                    XCTAssertEqual(state.curve(for: metric), input.curve(metric: metric, range: range), "\(range) \(metric) 曲线")
                }
                for metric in BaselineMetric.allCases {
                    XCTAssertEqual(state.latestObservation(for: metric), input.assessmentMetric(metric), "\(range) \(metric) 最近观测")
                }
            }
        }
        let boundaryState = PhoneStatusDisplayState(data: expanded, range: .sixHours)
        let boundaryPoints = boundaryState.sharedTimeline.lookbackMetricPoints.filter {
            $0.metric == .hrvRMSSD && $0.at <= start && $0.arrivedAt <= start && start.timeIntervalSince($0.at) <= limit
        }
        XCTAssertTrue(boundaryPoints.contains { $0.id == "state-boundary-hrv" }, "恰好 4 小时边界的样本应留在检索池")
        XCTAssertEqual(boundaryState.sharedTimeline.selection(at: start).reading(for: .hrvRMSSD)?.freshSampleCount, boundaryPoints.count,
                       "缓存计算的新鲜条数必须与 4 小时含边界口径一致")
    }

    // 011h-2：共同时间线必须读取当日重建的覆盖带和偏差元数据，而不是只画旧顶层观测。
    func testSharedTimelineUsesDayReconstructionCoverageAndInstantEventMetadata() throws {
        let data = fixture()
        let window = data.sharedTimeline(for: .allDay)
        let start = window.windowStart
        let end = window.windowEnd
        let intervals = [
            PhoneStatusObservationInterval(start: start, end: start.addingTimeInterval(3_600), status: .similar),
            PhoneStatusObservationInterval(start: start.addingTimeInterval(3_600), end: start.addingTimeInterval(5_400), status: .abstained)
        ]
        let episode = try XCTUnwrap(data.episodes.first)
        let event = PhoneStatusDayDeviationEvent(
            id: episode.id, evidenceStartedAt: episode.startedAt, endedAt: data.asOf,
            windowStart: start, windowEnd: end, direction: .higher,
            triggerMetrics: [.heartRate, .hrvSDNN], endReason: .recovered, isCarriedIn: false
        )
        let reconstruction = PhoneStatusDayReconstruction(
            windowStart: start, windowEnd: end, intervals: intervals, uncomputedSeconds: 600,
            isComplete: false, evaluatedSegmentCount: 1, metricSummaries: [],
            deviationEvents: [event], episodes: data.episodes
        )
        let enriched = PhoneStatusScreenData(
            asOf: data.asOf, calendar: data.calendar, evaluation: data.evaluation,
            assessment: data.assessment, observations: data.observations,
            ratings: data.ratings, episodes: data.episodes, activitySpans: data.activitySpans,
            intervals: data.intervals, prompts: data.prompts, baselineChanges: data.baselineChanges,
            pendingPrompt: data.pendingPrompt, wakeAnchorDate: data.wakeAnchorDate,
            isFixture: data.isFixture, confirmedExclusions: data.confirmedExclusions,
            sleepAnswers: data.sleepAnswers, dayReconstruction: reconstruction
        )
        let timeline = enriched.sharedTimeline(for: .allDay)
        XCTAssertEqual(timeline.coverageBands.map(\.kind), [.insufficientEvidence, .missing, .uncomputed])
        XCTAssertEqual(timeline.coverageBands.map(\.start), [
            start.addingTimeInterval(3_600), start.addingTimeInterval(5_400), end.addingTimeInterval(-600)
        ])
        XCTAssertEqual(timeline.coverageBands.map(\.end), [
            start.addingTimeInterval(5_400), end.addingTimeInterval(-600), end
        ])
        XCTAssertNil(timeline.coverage(at: start.addingTimeInterval(600)), "全量重建外层的旧 intervals 不得覆盖当日重建")
        XCTAssertEqual(timeline.coverage(at: start.addingTimeInterval(3_600))?.kind, .insufficientEvidence)
        XCTAssertEqual(timeline.coverage(at: data.asOf)?.kind, .uncomputed)
        let span = try XCTUnwrap(timeline.deviationSpans.first { $0.id == episode.id })
        XCTAssertEqual(span.dayDeviationEvent, event)
        XCTAssertTrue(span.isInstant)
        XCTAssertEqual(span.dayDeviationEvent?.triggerMetrics, [.heartRate, .hrvSDNN])
    }

    // 011r-2（DEF-011-020）：跨午夜短窗的覆盖分类只从当日重建起点开始，昨日夜间保持未分类。
    func testCrossMidnightShortWindowCoverageStartsAtDayReconstructionBoundary() throws {
        let base = fixture()
        let asOf = utcDate(2026, 12, 22, 0, 30)
        let midnight = utcDate(2026, 12, 22, 0, 0)
        let firstEvaluated = midnight.addingTimeInterval(900)
        let reconstruction = PhoneStatusDayReconstruction(
            windowStart: midnight, windowEnd: asOf,
            intervals: [PhoneStatusObservationInterval(start: firstEvaluated, end: asOf, status: .similar)],
            uncomputedSeconds: 0, isComplete: true, evaluatedSegmentCount: 1, metricSummaries: [],
            deviationEvents: [], episodes: []
        )
        let data = PhoneStatusScreenData(
            // 本用例把 asOf 定为 UTC 00:30，必须用同一时区的日历；不能沿用
            // fixture 的本机时区（+08）日历，否则 6 小时窗起点会是 18:30 UTC 而不是 18:00。
            asOf: asOf, calendar: dataCalendar(), evaluation: base.evaluation,
            assessment: base.assessment, observations: base.observations,
            ratings: base.ratings, episodes: [], activitySpans: base.activitySpans,
            intervals: base.intervals, prompts: base.prompts, baselineChanges: base.baselineChanges,
            pendingPrompt: base.pendingPrompt, wakeAnchorDate: nil, isFixture: true,
            confirmedExclusions: base.confirmedExclusions, sleepAnswers: base.sleepAnswers,
            dayReconstruction: reconstruction
        )
        let timeline = data.sharedTimeline(for: .sixHours)
        // 6 小时窗相对 asOf 固定回看：00:30 的窗从 18:30 开始，不是从零点回看。
        XCTAssertEqual(timeline.windowStart, asOf.addingTimeInterval(-6 * 3_600))
        XCTAssertEqual(timeline.windowEnd, asOf)
        XCTAssertEqual(timeline.coverageDomainStart, midnight, "显式采用当日重建起点，而不是首个评估区间")
        XCTAssertEqual(timeline.coverageBands.map(\.kind), [.missing])
        XCTAssertEqual(timeline.coverageBands.map(\.start), [midnight])
        XCTAssertEqual(timeline.coverageBands.map(\.end), [firstEvaluated])
        XCTAssertTrue(timeline.coverageBands.allSatisfy { $0.start >= midnight }, "不得为昨日未重建时段生成缺测带")
        XCTAssertFalse(timeline.isCoverageClassified(at: utcDate(2026, 12, 21, 23, 0)))
        XCTAssertNil(timeline.coverage(at: utcDate(2026, 12, 21, 23, 0)), "昨日未重建不是缺测")
        XCTAssertEqual(timeline.coverage(at: midnight)?.kind, .missing)
        XCTAssertNil(timeline.coverage(at: asOf), "已计算的正常状态没有覆盖带")
        XCTAssertEqual(timeline.coverageBands.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }, 900, accuracy: 0.01)
    }

    func testSmoothFixtureWeightsBothMetricsByActualHRVAge() throws {
        let data = fixture()
        let report = try XCTUnwrap(data.assessment.scoreReport)
        let calendar = dataCalendar()
        XCTAssertEqual(report.policyVersion, DeviationScorePolicy.smoothHRVWeightV1.policyVersion)
        XCTAssertEqual(try XCTUnwrap(report.score), 93.10770945831905, accuracy: 0.000001)
        XCTAssertEqual(report.totalEffectiveWeight, 1, accuracy: 0.000001)
        let heartRate = try XCTUnwrap(report.metricResult(for: .heartRate))
        let hrv = try XCTUnwrap(report.metricResult(for: .hrvSDNN))
        XCTAssertEqual(try XCTUnwrap(heartRate.effectiveWeight), 0.30, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(hrv.effectiveWeight), 0.70, accuracy: 0.000001)
        XCTAssertNil(heartRate.decayFactor, "011r-4 平滑权重不再乘旧指数衰减")
        XCTAssertNil(hrv.decayFactor, "011r-4 平滑权重不再乘旧指数衰减")
        XCTAssertEqual(hrv.ageSeconds, 60)
        let expectedWeightTexts = [
            "可用周期 3/3 · 周期权重和 100% · 完整度 100% · 平滑权重 30% = 有效权重 30% · 归一权重 30% · 贡献 27.7 分",
            "可用周期 3/3 · 周期权重和 100% · 完整度 100% · 平滑权重 70% = 有效权重 70% · 归一权重 70% · 贡献 65.4 分",
        ]
        for (result, expectedText) in zip([heartRate, hrv], expectedWeightTexts) {
            let text = DeviationScoreExplanationText.metricWeightText(result, policy: report.policy)
            XCTAssertEqual(text, expectedText)
            let freshness = DeviationScoreExplanationText.metricFreshnessText(result, policy: report.policy, asOf: data.asOf, calendar: calendar)
            XCTAssertTrue(freshness.contains("采样龄 1 分钟") && freshness.contains("按实际采样龄平滑计权（超过 4 小时仍参与）"), freshness)
            XCTAssertFalse(freshness.contains("衰减"), "011r-4 新规则不应再显示旧衰减文案：" + freshness)
        }
        XCTAssertNil(DeviationScoreExplanationText.hrvStaleNotice(report: report, calendar: calendar), "样例 HRV 新鲜，不应提示已过期")
    }

    func testStaleHRVFixtureKeepsBothMetricsScoredAndExposesOriginalSampleAge() throws {
        let data = PhoneStatusDataBuilder.fixture(
            asOf: utcDate(2026, 12, 16, 12, 0), staleHRV: true, scorePolicy: .smoothHRVWeightV1
        )
        let report = try XCTUnwrap(data.assessment.scoreReport, "提前 HRV 采样时刻后仍应能形成当前综合")
        XCTAssertEqual(data.assessment.status, .obviousDeviation)
        XCTAssertEqual(report.band, .obvious)
        XCTAssertEqual(try XCTUnwrap(report.score), 92.06976795282372, accuracy: 0.000001)
        let hrv = try XCTUnwrap(report.metricResult(for: .hrvSDNN))
        XCTAssertFalse(hrv.isFresh)
        XCTAssertEqual(try XCTUnwrap(hrv.ageSeconds), 86_460, accuracy: 1e-9)
        XCTAssertNotNil(hrv.periodScore)
        XCTAssertEqual(try XCTUnwrap(hrv.effectiveWeight), 0.30, accuracy: 1e-12)
        let notice = try XCTUnwrap(DeviationScoreExplanationText.hrvStaleNotice(report: report, calendar: dataCalendar()))
        XCTAssertEqual(notice.title, "HRV 数据已过期，仍参与计算")
        XCTAssertTrue(notice.detail.contains("原 HRV 采样时间：12月15日 10:29"), notice.detail)
        XCTAssertTrue(notice.detail.contains("采样龄 24 小时 1 分钟"), notice.detail)
        XCTAssertTrue(notice.detail.contains("按实际采样龄平滑计权"), notice.detail)
        // UI 样例的过期 HRV 必须真的是最新 HRV：否则今天更晚的普通基线点会遮住它，警告就不会出现。
        XCTAssertEqual(hrv.latestSampledAt, utcDate(2026, 12, 15, 10, 29))
    }

    private func dataCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }
}
