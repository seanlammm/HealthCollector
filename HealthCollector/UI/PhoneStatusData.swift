import Foundation
import HealthSyncCore
import SwiftData

/// 011g 首页的待记录入口。它只描述“当前该评一次”，不伪装成已落库的定时任务。
struct PhonePendingPrompt: Codable, Identifiable, Equatable, Sendable {
    let id: String
    /// 011q-11：原提醒时间。没有已生成的提醒（或只有计划催评时间）时为 nil，不伪造。
    let dueAt: Date?
    /// 011q-11：具体提醒的 intent（偏离）或 reminder identifier（定时）；无已生成提醒时为 nil。
    let intentID: String?
    let message: String
    /// 011j 实时偏离待评用 deviationPrompt；011g 固定样例保持 scheduledPrompt。
    let ratingContext: SubjectiveRatingContext

    init(id: String, dueAt: Date?, intentID: String? = nil, message: String, ratingContext: SubjectiveRatingContext = .scheduledPrompt) {
        self.id = id
        self.dueAt = dueAt
        self.intentID = intentID
        self.message = message
        self.ratingContext = ratingContext
    }
}

/// 手机状态首页的数据快照。这里的 live 组装是 011g 的本地展示适配器：
/// 它只从已采集的样本与自评计算；尚未接入跨启动基线账本、提醒调度或真实活动分档。
struct PhoneStatusScreenData: Codable, Equatable, Sendable {
    let asOf: Date
    let calendar: Calendar
    let evaluation: BaselineEvaluation
    let assessment: DeviationAssessment
    let observations: [BaselineObservation]
    let ratings: [SubjectiveRatingRecord]
    let episodes: [DeviationEpisode]
    let activitySpans: [PhoneTimelineActivitySpan]
    let intervals: [PhoneStatusObservationInterval]
    let prompts: [PhoneStatusPromptCompletion]
    let baselineChanges: [PhoneStatusBaselineChange]
    let pendingPrompt: PhonePendingPrompt?
    let wakeAnchorDate: Date?
    let isFixture: Bool
    let confirmedExclusions: [BaselineExcludedInterval]
    /// 011j-1：独立睡眠回答；旧快照没有该键时为空。
    var sleepAnswers: [SubjectiveSleepAnswer]? = nil
    /// 011h-1：当日 00:00→asOf 的重建结果；旧快照没有该键时为空。
    var dayReconstruction: PhoneStatusDayReconstruction? = nil
    /// DEF-011-001：双端提醒轮次账本；旧快照没有该键时视为没有跨设备轮次。
    var deviceRoundLedger: DeviceNotificationRoundLedger? = nil

    var resolvedSleepAnswers: [SubjectiveSleepAnswer] { sleepAnswers ?? [] }

    /// 同一提醒轮次在双端各留原始评分，统计与回顾只取按实际提交时间解析后的有效值；
    /// 无有效值的时间并列冲突本轮不计入，待产品确认。未入账的主动自评原样保留。
    func ledgerCountedRatings(_ ratings: [SubjectiveRatingRecord]) -> [SubjectiveRatingRecord] {
        guard let ledger = deviceRoundLedger else { return ratings }
        return ledger.ratingSelection(from: ratings).countedRatings
    }

    var latestHeartRateObservation: BaselineObservation? {
        observations.filter { $0.metric == .heartRate && $0.quality == .accepted && $0.value.isFinite && $0.sampledAt <= asOf }
            .max { lhs, rhs in
                if lhs.sampledAt != rhs.sampledAt { return lhs.sampledAt < rhs.sampledAt }
                return lhs.id < rhs.id
            }
    }

    var activeEpisode: DeviationEpisode? { episodes.first(where: { $0.isActive }) }

    /// 011p：快照持久化的是计算当时的 episodes/pendingPrompt；展示时用当前 011j 集成状态覆盖，
    /// 保持 011o 的「实时偏离事件/待评卡」行为不因快照回退。
    func withLiveState(episodes: [DeviationEpisode], pendingPrompt: PhonePendingPrompt?) -> PhoneStatusScreenData {
        PhoneStatusScreenData(
            asOf: asOf, calendar: calendar, evaluation: evaluation, assessment: assessment,
            observations: observations, ratings: ratings, episodes: episodes,
            activitySpans: activitySpans, intervals: intervals, prompts: prompts,
            baselineChanges: baselineChanges, pendingPrompt: pendingPrompt,
            wakeAnchorDate: wakeAnchorDate, isFixture: isFixture,
            confirmedExclusions: confirmedExclusions, sleepAnswers: sleepAnswers,
            dayReconstruction: dayReconstruction, deviceRoundLedger: deviceRoundLedger
        )
    }

    /// 基线质量模块仍展示最成熟的主要 30 天版本；曲线叠图另走当前评估实际选中的同情境版本。
    func primaryVersion(for metric: BaselineMetric) -> BaselineVersion? {
        evaluation.versions
            .filter { $0.metric == metric && $0.lookback == .primary && $0.effectiveMaturityPhase != .accumulating }
            .sorted { lhs, rhs in
                if lhs.effectiveMaturityPhase.rank != rhs.effectiveMaturityPhase.rank {
                    return lhs.effectiveMaturityPhase.rank > rhs.effectiveMaturityPhase.rank
                }
                return lhs.id < rhs.id
            }
            .first
    }

    /// 浅蓝底必须跟当前评估选中的同一时间/活动情境；不能借用别的情境，也不宣称是医学标准。
    func personalBand(for metric: BaselineMetric, range: PhoneCurveRange) -> PhoneCurvePersonalBand? {
        // 011r-1：综合评分改用六项动态基线，旧 011s 的 30 天同时段 P10–P90 个人带不再参与新判定。
        // 只有旧解码快照（scoreReport == nil）仍按其当时保存的版本绘制。
        guard assessment.scoreReport == nil else { return nil }
        guard let view = assessment.metricResult(for: metric)?.primaryView,
              view.isAvailable,
              let versionID = view.baselineVersionID,
              let version = evaluation.version(id: versionID),
              let personalRange = PhonePersonalRange(distribution: version.distribution)
        else { return nil }
        let window = range.interval(asOf: asOf, calendar: calendar, wakeAnchor: wakeAnchorDate)
        return PhoneCurvePersonalBandBuilder.build(
            context: version.context,
            range: personalRange,
            window: window,
            calendar: calendar,
            wakeAnchorDate: wakeAnchorDate,
            policy: version.policy
        )
    }

    /// 011r-2（DEF-011-003）：按所选窗口构造一次观测索引；只索引窗口内容与共享时间线回看区。
    func curveWindowIndex(for range: PhoneCurveRange) -> PhoneCurveWindowIndex {
        PhoneCurveWindowIndex(
            observations: observations,
            range: range,
            asOf: asOf,
            calendar: calendar,
            wakeAnchor: wakeAnchorDate,
            lookbackSeconds: DeviationPolicy.acuteFreshnessWindowSeconds
        )
    }

    func curve(metric: BaselineMetric, range: PhoneCurveRange) -> PhoneMetricCurve {
        PhoneMetricCurveBuilder.build(
            metric: metric,
            windowIndex: curveWindowIndex(for: range),
            personalBand: personalBand(for: metric, range: range)
        )
    }

    func statistics(for period: PhoneStatusPeriod, prompts overridePrompts: [PhoneStatusPromptCompletion]? = nil) -> PhoneStatusPeriodStatistics {
        let effectivePrompts = overridePrompts ?? prompts
        if period == .today, let day = dayReconstruction {
            return PhoneStatusStatisticsBuilder.build(
                period: period, asOf: asOf, calendar: calendar, intervals: day.intervals,
                ratings: ratings, prompts: effectivePrompts, episodes: day.episodes,
                baselineChanges: baselineChanges, sleepAnswers: resolvedSleepAnswers,
                uncomputedSeconds: day.uncomputedSeconds, metricSummaries: day.metricSummaries,
                deviationEvents: day.deviationEvents, deviceRoundLedger: deviceRoundLedger
            )
        }
        return PhoneStatusStatisticsBuilder.build(
            period: period, asOf: asOf, calendar: calendar, intervals: intervals,
            ratings: ratings, prompts: effectivePrompts, episodes: episodes,
            baselineChanges: baselineChanges, sleepAnswers: resolvedSleepAnswers,
            deviceRoundLedger: deviceRoundLedger
        )
    }

    func sharedTimeline(for range: PhoneCurveRange = .allDay) -> PhoneSharedTimeline {
        sharedTimeline(windowIndex: curveWindowIndex(for: range))
    }

    /// 011r-2：共享时间线只读同一窗口索引的回看区与窗口内观测，不再另行筛选全量观测。
    func sharedTimeline(windowIndex index: PhoneCurveWindowIndex) -> PhoneSharedTimeline {
        let window = index.window
        let metricPoints = index.lookbackObservations().map {
            PhoneTimelineMetricPoint(
                id: $0.id, metric: $0.metric, at: $0.sampledAt, value: $0.value,
                arrivedAt: $0.arrivalAt
            )
        }
        return PhoneSharedTimelineBuilder.build(
            window: window,
            episodes: episodes,
            ratings: ledgerCountedRatings(ratings),
            activities: activitySpans,
            metricPoints: metricPoints,
            freshnessWindowSeconds: DeviationPolicy.acuteFreshnessWindowSeconds,
            coverageIntervals: dayReconstruction?.intervals ?? intervals,
            uncomputedSeconds: dayReconstruction?.uncomputedSeconds ?? 0,
            dayDeviationEvents: dayReconstruction?.deviationEvents ?? [],
            coverageDomainStart: dayReconstruction?.windowStart ?? window.start
        )
    }

    /// 011o 诊断对账只读取同一评估快照与已确认排除，不计算新判定，也不响应当前滑块。
    func baselineReconciliation(
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> [BaselineReconciliationRow] {
        guard let context = assessment.selectedContext else { return [] }
        return BaselineReconciliationEngine.build(
            observations: observations,
            evaluation: evaluation,
            primaryContext: context,
            calendar: calendar,
            confirmedExclusions: confirmedExclusions,
            shouldCancel: shouldCancel
        )
    }

    func assessmentMetric(_ metric: BaselineMetric) -> BaselineObservation? {
        observations
            .filter { $0.metric == metric && $0.quality == .accepted && $0.value.isFinite && $0.sampledAt <= asOf }
            .max { $0.sampledAt < $1.sampledAt }
    }
}

/// 011q-2：状态页随所选滑块时点实时变化的曲线、时间线与最近观测，只在数据或范围变化时后台派生一次。
/// 拖动滑块只改变 selectedAt，不再扫描全量 observations，也不重新生成判定。
struct PhoneStatusDisplayState: Sendable {
    let asOf: Date
    let range: PhoneCurveRange
    /// 011q-17：下卡「历史状态与时间线」独立范围及其同窗时间线，与上卡互不覆盖。
    let historyRange: PhoneCurveRange
    let historyTimeline: PhoneSharedTimeline
    /// 011r-2：该显示状态只持有、只读取当前窗口的观测索引；曲线与共享时间线共用它。
    let windowIndex: PhoneCurveWindowIndex
    let sharedTimeline: PhoneSharedTimeline
    let curves: [BaselineMetric: PhoneMetricCurve]
    let latestObservations: [BaselineMetric: BaselineObservation]
    /// 只覆盖当前可视窗口的 HR/SDNN 动态基线网格；拖动不重算，选中非网格分钟时图表按需精确评估并缓存。
    let dynamicBaselines: [BaselineMetric: PhoneDynamicBaselineSeries]
    /// 生成网格时建立的静态索引。精确选中非网格秒时复用同一索引，避免每次拖动重建
    /// 全量观测排序/去重结构；它只读、不包含评分结果，也不改变判定时刻的可见性规则。
    let dynamicPrepared: PhoneDynamicBaselinePrepared?
    /// 011q-13：同一次派生拥有同一身份；同一显示状态内拖动不改身份，数据/范围重建即换新身份。
    let identity: UUID

    private init(
        asOf: Date, range: PhoneCurveRange,
        historyRange: PhoneCurveRange, historyTimeline: PhoneSharedTimeline,
        windowIndex: PhoneCurveWindowIndex,
        sharedTimeline: PhoneSharedTimeline,
        curves: [BaselineMetric: PhoneMetricCurve], latestObservations: [BaselineMetric: BaselineObservation],
        dynamicBaselines: [BaselineMetric: PhoneDynamicBaselineSeries],
        dynamicPrepared: PhoneDynamicBaselinePrepared?, identity: UUID = UUID()
    ) {
        self.asOf = asOf
        self.range = range
        self.historyRange = historyRange
        self.historyTimeline = historyTimeline
        self.windowIndex = windowIndex
        self.sharedTimeline = sharedTimeline
        self.curves = curves
        self.latestObservations = latestObservations
        self.dynamicBaselines = dynamicBaselines
        self.dynamicPrepared = dynamicPrepared
        self.identity = identity
    }

    init(data: PhoneStatusScreenData, range: PhoneCurveRange, historyRange: PhoneCurveRange? = nil) {
        let lowerRange = historyRange ?? range
        self.asOf = data.asOf
        self.range = range
        self.historyRange = lowerRange
        self.identity = UUID()
        let index = data.curveWindowIndex(for: range)
        self.windowIndex = index
        let upperTimeline = data.sharedTimeline(windowIndex: index)
        self.sharedTimeline = upperTimeline
        self.historyTimeline = lowerRange == range ? upperTimeline : data.sharedTimeline(for: lowerRange)
        var builtCurves: [BaselineMetric: PhoneMetricCurve] = [:]
        for metric in PhoneSharedTimeline.visibleMetrics {
            builtCurves[metric] = PhoneMetricCurveBuilder.build(
                metric: metric, windowIndex: index,
                personalBand: data.personalBand(for: metric, range: range)
            )
        }
        self.curves = builtCurves
        var latest: [BaselineMetric: BaselineObservation] = [:]
        for metric in BaselineMetric.allCases {
            if let observation = data.assessmentMetric(metric) { latest[metric] = observation }
        }
        self.latestObservations = latest
        let window = range.interval(asOf: data.asOf, calendar: data.calendar, wakeAnchor: data.wakeAnchorDate)
        let prepared = PhoneDynamicBaseline.prepare(observations: data.observations, calendar: data.calendar)
        self.dynamicBaselines = PhoneDynamicBaselineSeriesBuilder.buildSeries(
            window: window, observations: data.observations, calendar: data.calendar,
            confirmedExclusions: data.confirmedExclusions, prepared: prepared
        ) ?? [:]
        self.dynamicPrepared = self.dynamicBaselines.isEmpty ? nil : prepared
    }

    /// 011q-2 复审：快速连切范围时可取消尚未完成的旧构建，避免在旧结果上白白占用 CPU。
    /// 取消只丢弃派生中间态，不改判定或已保存的证据；完全取消时返回 nil，调用方保留上一次显示状态。
    static func buildIfNotCancelled(
        data: PhoneStatusScreenData,
        range: PhoneCurveRange,
        historyRange: PhoneCurveRange? = nil
    ) -> PhoneStatusDisplayState? {
        let lowerRange = historyRange ?? range
        guard !Task.isCancelled else { return nil }
        let index = data.curveWindowIndex(for: range)
        guard !Task.isCancelled else { return nil }
        let timeline = data.sharedTimeline(windowIndex: index)
        guard !Task.isCancelled else { return nil }
        let lowerTimeline = lowerRange == range ? timeline : data.sharedTimeline(for: lowerRange)
        guard !Task.isCancelled else { return nil }
        var builtCurves: [BaselineMetric: PhoneMetricCurve] = [:]
        for metric in PhoneSharedTimeline.visibleMetrics {
            guard !Task.isCancelled else { return nil }
            builtCurves[metric] = PhoneMetricCurveBuilder.build(
                metric: metric, windowIndex: index,
                personalBand: data.personalBand(for: metric, range: range)
            )
        }
        var latest: [BaselineMetric: BaselineObservation] = [:]
        for metric in BaselineMetric.allCases {
            guard !Task.isCancelled else { return nil }
            if let observation = data.assessmentMetric(metric) { latest[metric] = observation }
        }
        // 011r-1：只为当前范围后台预计算稀疏网格，携带取消检查；不改变既有判定/评分/采集。
        let window = range.interval(asOf: data.asOf, calendar: data.calendar, wakeAnchor: data.wakeAnchorDate)
        let prepared = PhoneDynamicBaseline.prepare(observations: data.observations, calendar: data.calendar)
        guard let dynamicBaselines = PhoneDynamicBaselineSeriesBuilder.buildSeries(
            window: window, observations: data.observations, calendar: data.calendar,
            confirmedExclusions: data.confirmedExclusions, prepared: prepared,
            shouldCancel: { Task.isCancelled }
        ) else { return nil }
        return PhoneStatusDisplayState(
            asOf: data.asOf, range: range,
            historyRange: lowerRange, historyTimeline: lowerTimeline,
            windowIndex: index, sharedTimeline: timeline,
            curves: builtCurves, latestObservations: latest, dynamicBaselines: dynamicBaselines,
            dynamicPrepared: dynamicBaselines.isEmpty ? nil : prepared
        )
    }

    func curve(for metric: BaselineMetric) -> PhoneMetricCurve? { curves[metric] }
    func dynamicBaseline(for metric: BaselineMetric) -> PhoneDynamicBaselineSeries? { dynamicBaselines[metric] }

    func latestObservation(for metric: BaselineMetric) -> BaselineObservation? { latestObservations[metric] }
}

enum PhoneStatusDataBuilder {
    private static let metricByTypeIdentifier: [String: BaselineMetric] = {
        var result: [String: BaselineMetric] = [:]
        for metric in BaselineMetric.allCases {
            if let identifier = metric.typeIdentifier { result[identifier] = metric }
        }
        return result
    }()

    static func observation(from sample: SampleEntity) -> BaselineObservation? {
        guard let metric = metricByTypeIdentifier[sample.typeIdentifier],
              let value = sample.rawValue,
              value.isFinite else { return nil }
        let source = DataQualitySource(
            sourceKey: sample.sourceKey.isEmpty ? nil : sample.sourceKey,
            name: sample.sourceName,
            bundleIdentifier: sample.sourceBundleIdentifier,
            deviceName: sample.deviceName
        )
        return BaselineObservation(
            id: sample.uuid,
            metric: metric,
            value: value,
            unit: sample.rawUnit ?? metric.canonicalUnit,
            sampledAt: sample.startDate,
            sampleEndedAt: sample.endDate,
            arrivalAt: sample.observedAt,
            source: source,
            activity: .unknown,
            quality: sample.payloadStatus == PayloadStatus.complete.rawValue ? .accepted : .rejected
        )
    }

    static func assemble(
        asOf: Date,
        calendar: Calendar,
        observations: [BaselineObservation],
        ratings: [SubjectiveRatingRecord] = [],
        episodes: [DeviationEpisode]? = nil,
        activitySpans: [PhoneTimelineActivitySpan] = [],
        intervals: [PhoneStatusObservationInterval]? = nil,
        prompts: [PhoneStatusPromptCompletion] = [],
        baselineChanges: [PhoneStatusBaselineChange] = [],
        pendingPrompt: PhonePendingPrompt? = nil,
        wakeAnchorDate: Date? = nil,
        isFixture: Bool = false,
        scorePolicy: DeviationScorePolicy = .current,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        sleepAnswers: [SubjectiveSleepAnswer] = [],
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> PhoneStatusScreenData {
        let anchors: [BaselineWakeAnchor] = wakeAnchorDate.map {
            [BaselineWakeAnchor(id: "status-display-current-wake", wakeAt: $0, confirmedAt: asOf)]
        } ?? []
        let evaluation = BaselineEngine.build(
            observations: observations,
            wakeAnchors: anchors,
            asOf: asOf,
            calendar: calendar,
            confirmedExclusions: confirmedExclusions,
            shouldCancel: shouldCancel
        )
        if shouldCancel() { throw CancellationError() }
        // 011r-1：六条日常基线 + 两层加权评分；已确认运动区间只从基线排除，仍参与当前状态读数。
        let assessment = DeviationDetector.assess(
            observations: observations,
            asOf: asOf,
            calendar: calendar,
            confirmedExclusions: confirmedExclusions,
            scorePolicy: scorePolicy
        )
        if shouldCancel() { throw CancellationError() }
        let reconstruction: PhoneStatusDayReconstruction? = intervals == nil
            ? PhoneStatusDayReconstructionBuilder.build(
                observations: observations, asOf: asOf, calendar: calendar,
                baselinePolicy: .candidateV1, deviationPolicy: .candidateV1,
                wakeAnchors: anchors, confirmedExclusions: confirmedExclusions,
                scorePolicy: scorePolicy, shouldCancel: shouldCancel
            )
            : nil
        if shouldCancel() { throw CancellationError() }
        let resolvedEpisodes: [DeviationEpisode] = {
            if let episodes { return episodes }
            if let reconstruction { return reconstruction.episodes }
            var tracker = DeviationEpisodeTracker()
            _ = tracker.consume(assessment)
            return tracker.episodes
        }()
        let resolvedIntervals: [PhoneStatusObservationInterval] = {
            if let intervals { return intervals }
            return reconstruction?.intervals ?? []
        }()
        return PhoneStatusScreenData(
            asOf: asOf,
            calendar: calendar,
            evaluation: evaluation,
            assessment: assessment,
            observations: observations,
            ratings: ratings,
            episodes: resolvedEpisodes,
            activitySpans: activitySpans,
            intervals: resolvedIntervals,
            prompts: prompts,
            baselineChanges: baselineChanges,
            pendingPrompt: pendingPrompt,
            wakeAnchorDate: wakeAnchorDate,
            isFixture: isFixture,
            confirmedExclusions: confirmedExclusions,
            sleepAnswers: sleepAnswers,
            dayReconstruction: reconstruction
        )
    }

    /// 读取本机真实模式的已保存样本。isDemo 隔离沿用现有模型；日期范围取 90 天窗口。
    @MainActor
    static func live(
        modelContext: ModelContext,
        isDemo: Bool,
        now: Date = .now,
        episodes: [DeviationEpisode]? = nil,
        pendingPrompt: PhonePendingPrompt? = nil,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> PhoneStatusScreenData {
        try live(
            context: modelContext,
            isDemo: isDemo,
            now: now,
            episodes: episodes,
            pendingPrompt: pendingPrompt,
            confirmedExclusions: confirmedExclusions,
            shouldCancel: shouldCancel
        )
    }

    /// 011o：后台读取自带 ModelContext 入口。调用方把 container（Sendable）交给 Task.detached，
    /// 上下文本身只在执行线程内创建和使用，不能把主线程的 ModelContext 带过去。
    static func live(
        container: ModelContainer,
        isDemo: Bool,
        now: Date = .now,
        episodes: [DeviationEpisode]? = nil,
        pendingPrompt: PhonePendingPrompt? = nil,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> PhoneStatusScreenData {
        try live(
            context: ModelContext(container),
            isDemo: isDemo,
            now: now,
            episodes: episodes,
            pendingPrompt: pendingPrompt,
            confirmedExclusions: confirmedExclusions,
            shouldCancel: shouldCancel
        )
    }

    /// 同一上下文入口，供 011p 快照计算在后台上下文里一次读完样本并写回快照。
    static func live(
        context: ModelContext,
        isDemo: Bool,
        now: Date,
        episodes: [DeviationEpisode]?,
        pendingPrompt: PhonePendingPrompt?,
        confirmedExclusions: [BaselineExcludedInterval],
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> PhoneStatusScreenData {
        PerformanceCounter011p.noteLiveFullCompute(isDemo: isDemo)
        let calendar = Calendar.current
        // 011r-1：历史动态基线在滑块 t 的当地日向前取 90 天。固定时长视图在午夜后不久会跨到前一日，
        // 所以先找全部显示窗口最早时刻所在当地日的零点，再退 90 个自然日（不用 86400 秒近似）。
        // 这保留了 isDemo、startDate 升序及其余取数语义，不会扩大到全库扫描或引入新存储模型。
        let historyDays = max(BaselineLookback.longTerm.rawValue, BaselinePolicy.candidateV1.maturityHistoryDays)
        let earliestDisplayDay = PhoneCurveRange.allCases.map {
            calendar.startOfDay(for: $0.interval(asOf: now, calendar: calendar).start)
        }.min() ?? calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -historyDays, to: earliestDisplayDay)
            ?? earliestDisplayDay.addingTimeInterval(-Double(historyDays) * 86_400)
        let demo = isDemo
        let descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.isDemo == demo && $0.startDate >= start },
            sortBy: [SortDescriptor(\.startDate)]
        )
        let samples = try context.fetch(descriptor)
        if shouldCancel() { throw CancellationError() }
        var observations: [BaselineObservation] = []
        observations.reserveCapacity(samples.count)
        for (index, sample) in samples.enumerated() {
            if index.isMultiple(of: 2048), shouldCancel() { throw CancellationError() }
            if let observation = observation(from: sample) { observations.append(observation) }
        }
        if shouldCancel() { throw CancellationError() }
        let ratings = try SubjectiveRatingRepository.allRecords(context: context, isDemo: isDemo)
        let sleepAnswers = try SubjectiveSleepAnswerRepository.allAnswers(context: context, isDemo: isDemo)
        if shouldCancel() { throw CancellationError() }
        return try assemble(
            asOf: now, calendar: calendar, observations: observations, ratings: ratings,
            episodes: episodes, pendingPrompt: pendingPrompt, isFixture: false,
            confirmedExclusions: confirmedExclusions, sleepAnswers: sleepAnswers,
            shouldCancel: shouldCancel
        )
    }

    /// 固定样例供 011g UI 验收和 Smoke UI 使用，全部为合成数据，不代表真实用户。
    /// 它刻意注入 30 天稳定基线、当前明显偏高心率持续事件、一条待评和一个已知时间自评。
    static func fixture(asOf reference: Date = Date(), staleHRV: Bool? = nil, scorePolicy: DeviationScorePolicy = .current) -> PhoneStatusScreenData {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: reference)
        let asOf = calendar.date(from: DateComponents(year: parts.year, month: parts.month, day: parts.day, hour: 10, minute: 30)) ?? reference
        let typical = BaselineActivityContext(level: .typical)
        let staleHRVFixture = staleHRV
            ?? ProcessInfo.processInfo.arguments.contains("-UITestStatusStaleHRVFixture")
        // UI 烟测保留 011r-4 的冻结样例入口：只把合成样例钉在旧规则，用于核对旧快照显示与既有界面回归；
        // 生产默认仍为 .current，新的 011r-5 样例不传此参数。
        let effectiveScorePolicy: DeviationScorePolicy =
            scorePolicy == .current
            && ProcessInfo.processInfo.arguments.contains("-UITestStatusLegacyR4Fixture")
            ? .smoothHRVWeightV1 : scorePolicy
        var observations: [BaselineObservation] = []
        // 011r：样例含今日点供曲线/时分统计；基线只从 1...30 取截至昨天的 30 个完整历史日。
        // 011r-1：每个时钟窗口至少要有 6 个 5 分钟格，7 天近期窗口才达到 40 格门槛。
        let slotMinuteOffsets = [0, 10, 15, 20, 25, 30]
        for day in 0...30 {
            for slot in slotMinuteOffsets.indices {
                let time = historyTime(dayOffset: day, minuteOfHour: 9 * 60 + 30 + slotMinuteOffsets[slot], asOf: asOf, calendar: calendar)
                let index = day * slotMinuteOffsets.count + slot
                observations.append(BaselineObservation(
                    id: "fixture-\(day)-\(slot)-hr", metric: .heartRate,
                    value: 60 + Double(index % 21), unit: "count/min", sampledAt: time, activity: typical
                ))
                if !(staleHRVFixture && day == 0) {
                    observations.append(BaselineObservation(
                        id: "fixture-\(day)-\(slot)-sdnn", metric: .hrvSDNN,
                        value: 40 + Double(index % 16), unit: "ms", sampledAt: time, activity: typical
                    ))
                }
                observations.append(BaselineObservation(
                    id: "fixture-\(day)-\(slot)-rmssd", metric: .hrvRMSSD,
                    value: 30 + Double(index % 12), unit: "ms", sampledAt: time, activity: typical
                ))
                observations.append(BaselineObservation(
                    id: "fixture-\(day)-\(slot)-resp", metric: .respiratoryRate,
                    value: 14 + Double(index % 5), unit: "count/min", sampledAt: time, activity: typical
                ))
            }
        }
        let historyEvaluation = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        func median(_ metric: BaselineMetric) -> Double {
            historyEvaluation.versions.first {
                $0.metric == metric && $0.lookback == .primary && $0.context.activity == .typical
            }?.distribution.median ?? 0
        }
        let currentTime = asOf.addingTimeInterval(-60)
        let earlierTime = asOf.addingTimeInterval(-300)
        // 011r-4：仅通过 UI 烟测参数把 HRV 的实际采样时刻提前 24 小时；
        // 心率仍新鲜，HRV 超过 4 小时按实际采样龄保留计权，便于核对页内过期提示与原采样时间。
        let hrvLatestTime = staleHRVFixture ? currentTime.addingTimeInterval(-86_400) : currentTime
        observations.append(BaselineObservation(id: "fixture-current-hr-a", metric: .heartRate, value: 95, unit: "count/min", sampledAt: earlierTime, activity: typical))
        observations.append(BaselineObservation(id: "fixture-current-hr-b", metric: .heartRate, value: 96, unit: "count/min", sampledAt: currentTime, activity: typical))
        observations.append(BaselineObservation(id: "fixture-current-sdnn", metric: .hrvSDNN, value: median(.hrvSDNN) + 20, unit: "ms", sampledAt: hrvLatestTime, activity: typical))
        observations.append(BaselineObservation(id: "fixture-current-rmssd", metric: .hrvRMSSD, value: median(.hrvRMSSD), unit: "ms", sampledAt: currentTime, activity: typical))
        observations.append(BaselineObservation(id: "fixture-current-resp", metric: .respiratoryRate, value: median(.respiratoryRate), unit: "count/min", sampledAt: currentTime, activity: typical))

        var intervals: [PhoneStatusObservationInterval] = []
        for day in 0..<90 {
            let dayStart = historyTime(dayOffset: day, minuteOfHour: 0, asOf: asOf, calendar: calendar)
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
            if dayStart < asOf {
                intervals.append(PhoneStatusObservationInterval(start: dayStart, end: min(dayEnd, asOf), status: .similar))
            }
        }
        intervals.append(PhoneStatusObservationInterval(start: currentTime, end: asOf, status: .obviousDeviation))

        let activity = PhoneTimelineActivitySpan(
            id: "fixture-activity", start: asOf.addingTimeInterval(-7200), end: asOf.addingTimeInterval(-5400),
            level: .typical, detail: "固定样例：日常活动（仅供界面演示，非真实判定）"
        )
        let prompt = PhonePendingPrompt(id: "fixture-pending-prompt", dueAt: asOf.addingTimeInterval(-120), message: "现在感觉怎么样？这是一次固定样例待评。")
        var prompts: [PhoneStatusPromptCompletion] = [
            PhoneStatusPromptCompletion(id: "fixture-prompt-done", dueAt: asOf.addingTimeInterval(-3600), completedAt: asOf.addingTimeInterval(-3540)),
            PhoneStatusPromptCompletion(id: "fixture-prompt-missed", dueAt: asOf.addingTimeInterval(-14_400))
        ]
        if let dueAt = prompt.dueAt {
            prompts.append(PhoneStatusPromptCompletion(id: prompt.id, dueAt: dueAt))
        }
        let baselineChanges = [PhoneStatusBaselineChange(at: asOf.addingTimeInterval(-86_400 * 2), metric: .heartRate, summary: "固定样例：心率基线在 30 天窗口内进入稳定（自动）")]
        let ratings: [SubjectiveRatingRecord] = [
            SubjectiveRatingRecord(createdAt: asOf.addingTimeInterval(-7200), occurredAt: asOf.addingTimeInterval(-7500), psychologicalStress: .moderate, physicalFatigue: .mild, mentalFatigue: .moderate, factors: [SubjectiveFactor(kind: .work), SubjectiveFactor(kind: .sleepDeprivation)], note: "固定样例：已记录一条自评", context: .spontaneous, source: .phone)
        ]
        return try! assemble(
            asOf: asOf, calendar: calendar, observations: observations, ratings: ratings,
            activitySpans: [activity],
            // 011h-1：专用于 UI 烟测的重建样例；默认固定样例继续沿用已知的有界 intervals，
            // 避免旧测试的精确覆盖率断言被新的全天重建口径改写。
            intervals: ProcessInfo.processInfo.arguments.contains("-UITestStatusReconstructionFixture") ? nil : intervals,
            prompts: prompts,
            baselineChanges: baselineChanges, pendingPrompt: prompt, isFixture: true, scorePolicy: effectiveScorePolicy
        )
    }

    private static func historyTime(dayOffset: Int, minuteOfHour: Int, asOf: Date, calendar: Calendar) -> Date {
        let startOfDay = calendar.startOfDay(for: asOf)
        let adjustedDay = calendar.date(byAdding: .day, value: -dayOffset, to: startOfDay) ?? startOfDay
        let hour = minuteOfHour / 60
        let minute = minuteOfHour % 60
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: adjustedDay) ?? adjustedDay
    }
}

/// 011o P0 热返回用的进程内快照。只缓存本机已计算好的展示快照；切换演示/真机模式分别合键，
/// 不落盘、不跨模式复用。后台刷新完成后覆盖；读取以 app.isDemo 为键避免短暂把另一模式当当前模式。
@MainActor
final class PhoneStatusSnapshotCache {
    static let shared = PhoneStatusSnapshotCache()
    private var snapshots: [Bool: PhoneStatusScreenData] = [:]

    private init() {}

    func snapshot(isDemo: Bool) -> PhoneStatusScreenData? { snapshots[isDemo] }

    func store(_ snapshot: PhoneStatusScreenData, isDemo: Bool) {
        snapshots[isDemo] = snapshot
    }
}
