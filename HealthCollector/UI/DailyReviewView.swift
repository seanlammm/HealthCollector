import SwiftUI
import HealthSyncCore
import SwiftData

// 011h 每日回顾：只汇总今日已保存的统计；不推送，不写回评分。
// 011h-2：不再作为状态页的分段独立页面；改为状态页内默认折叠的“统计与反馈”区。
struct DailyReviewView: View {
    let isFixture: Bool
    let isActive: Bool
    let navigationTitleText: String
    /// DEF-011-023：状态页已经持有同一输入戳的 PhoneStatusScreenData（含当日重建），
    /// 折叠区直接消费它，避免再次对所有样本逐分钟全量评分。nil 保留独立使用的兼容入口。
    let preloadedData: PhoneStatusScreenData?
    /// DEF-011-022：从本区内发起并保存自评后，通知父状态页重读输入与时间线。
    let onRatingChanged: (() -> Void)?

    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var modelContext
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var scenePhase

    @State private var snapshot: DailyReviewSnapshot?
    @State private var displayCalendar: Calendar = .current
    @State private var loadError: String?
    @State private var feedbackError: String?
    @State private var notice: String?
    @State private var showBedtimeRating = false
    @State private var showDailyReviewRating = false
    @State private var exporting = false
    @State private var exportToken = 0
    @State private var exportOutcome: DailyReviewExportOutcome?
    @State private var exportError: String?
    // 011o：时间线按展开懒加载。首屏只拿非时间线汇总，保留数据源但不计算事件。
    @State private var timelineSource: PhoneStatusScreenData?
    @State private var timelineExpanded = false
    @State private var timelineLoaded = false
    @State private var timelineLoading = false
    @State private var loadGeneration = DailyReviewLoadGate()
    // T-011-11（DEF-011-003）：默认今天；可切到最早记录日起任意本地自然日。
    @State private var selectedDayStart: Date?
    @State private var dayAvailability: DailyReviewDayAvailability?
    @State private var dayHasNoRecords = false
    @State private var showDayPicker = false
    @State private var dayPickerDraft = Date()

    init(
        isFixture: Bool = false,
        isActive: Bool = true,
        navigationTitleText: String = "每日回顾",
        preloadedData: PhoneStatusScreenData? = nil,
        onRatingChanged: (() -> Void)? = nil
    ) {
        self.isFixture = isFixture
        self.isActive = isActive
        self.navigationTitleText = navigationTitleText
        self.preloadedData = preloadedData
        self.onRatingChanged = onRatingChanged
    }

    private var feedbackStore: DailyReviewFeedbackFileStore {
        let name = app.isDemo ? "feedback-demo.json" : "feedback.json"
        return DailyReviewFeedbackFileStore(fileURL: StoragePaths.dailyReviewDirectory.appendingPathComponent(name))
    }

    var body: some View {
        Group {
            if let snapshot {
                mainContent(snapshot)
            } else if dayHasNoRecords, let availability = dayAvailability {
                emptyDayContent(availability)
            } else if let loadError {
                ContentUnavailableView("暂时无法生成回顾", systemImage: "exclamationmark.triangle", description: Text(loadError))
                    .accessibilityIdentifier("dailyReview.loadError")
            } else {
                ProgressView("正在读取所选日期的已保存记录…")
            }
        }
        .task(id: preloadedData?.asOf) { await reload(preservingTimeline: false) }
        .onChange(of: app.isDemo) { _, _ in Task { await reload() } }
        .onChange(of: isActive) { _, active in
            guard active else { return }
            Task { await reload(preservingTimeline: true) }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, isActive else { return }
            Task { await reload(preservingTimeline: true) }
        }
        .sheet(isPresented: $showBedtimeRating, onDismiss: { loadAllAfterRatingSheet() }) {
            NavigationStack {
                SelfRatingEditorView(
                    context: .bedtime,
                    idPrefix: "dailyReview.bedtime",
                    navigationTitleText: "睡前自评"
                )
            }
            .environment(app)
            .environment(coordinator)
        }
        .sheet(isPresented: $showDailyReviewRating, onDismiss: { loadAllAfterRatingSheet() }) {
            NavigationStack {
                SelfRatingEditorView(
                    context: .dailyReview,
                    idPrefix: "dailyReview.dailyReview",
                    navigationTitleText: "每日回顾自评"
                )
            }
            .environment(app)
            .environment(coordinator)
        }
        .sheet(isPresented: $showDayPicker) {
            dayPickerSheet
        }
    }

    private func mainContent(_ snapshot: DailyReviewSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
                Text("每日回顾汇总")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("dailyReview.home")
                dayHeader(snapshot.localDate, isFixtureSnapshot: snapshot.isFixture)
                Text("\(timeText(snapshot.windowStart)) 至 \(timeText(snapshot.windowEnd)) · \(snapshot.timeZoneIdentifier)")
                    .font(.caption).foregroundStyle(.secondary)
                Text("这里只汇总所选日期已经保存的监测、自评与因素。不会在睡前推送通知，也不会修改你的评分。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(.teal)
                        .accessibilityIdentifier("dailyReview.notice")
                }
                coverageCard(snapshot)
                deviationCard(snapshot)
                subjectiveCard(snapshot)
                factorsCard(snapshot)
                unfinishedCard(snapshot)
                feedbackCard(snapshot)
                selfRatingCard(snapshot)
                exportCard(snapshot)
                 Text("回顾依赖个人基线与判定规则；不是医学诊断，也不推断原因，不是医学标准。")
                    .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 16)
    }

    /// 当天无记录：只保留日期标题与日期导航，并明确显示空态；不展示上一日的任何内容。
    private func emptyDayContent(_ availability: DailyReviewDayAvailability) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("每日回顾汇总")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("dailyReview.home")
            dayHeader(localDateText(selectedDayStart ?? availability.todayStart), isFixtureSnapshot: false)
            Text("当天暂无记录")
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("dailyReview.emptyDay")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.bottom, 16)
    }

    private func localDateText(_ day: Date) -> String {
        DailyReviewBuilder.localDate(for: day, calendar: displayCalendar)
    }

    @ViewBuilder
    private func dayHeader(_ localDate: String, isFixtureSnapshot: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if isFixtureSnapshot {
                Text("固定样例 · 合成数据 · 仅用于界面演示，不代表真实用户")
                    .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    .accessibilityIdentifier("dailyReview.fixtureBanner")
            }
            Button {
                dayPickerDraft = selectedDayStart
                    ?? dayAvailability?.todayStart
                    ?? Date()
                showDayPicker = true
            } label: {
                HStack(spacing: 6) {
                    Text("每日回顾 · \(localDate)")
                        .font(.title2.weight(.semibold))
                    Image(systemName: "calendar")
                }
            }
            .buttonStyle(.plain)
            .disabled(dayAvailability == nil)
            .accessibilityIdentifier("dailyReview.date")
            .accessibilityValue("reloadGeneration=\(loadGeneration.generation)")
            if let availability = dayAvailability, let day = selectedDayStart {
                let previous = availability.previousDay(from: day)
                let next = availability.nextDay(from: day)
                HStack(spacing: 8) {
                    Button("前一天") { moveDay(previous) }
                        .disabled(previous == nil)
                        .accessibilityIdentifier("dailyReview.day.previous")
                    Button("后一天") { moveDay(next) }
                        .disabled(next == nil)
                        .accessibilityIdentifier("dailyReview.day.next")
                    Button("返回今天") { moveDay(availability.todayStart) }
                        .disabled(day == availability.todayStart)
                        .accessibilityIdentifier("dailyReview.day.today")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var dayPickerSheet: some View {
        NavigationStack {
            VStack(spacing: 14) {
                if let availability = dayAvailability {
                    DatePicker(
                        "选择回顾日期",
                        selection: $dayPickerDraft,
                        in: availability.selectableRange,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    .accessibilityIdentifier("dailyReview.dayPicker")
                    Text("可选范围：\(localDateText(availability.lowestSelectableDay)) 至今天（\(localDateText(availability.todayStart))）")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("查看这一天") { moveDay(dayPickerDraft) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("dailyReview.dayPicker.confirm")
                } else {
                    Text("正在读取可选日期…")
                }
            }
            .padding()
            .navigationTitle("选择回顾日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showDayPicker = false }
                        .accessibilityIdentifier("dailyReview.dayPicker.cancel")
                }
            }
        }
    }

    /// 换日：立即清空上一日的内容，再按代次加载目标日；旧异步结果由 reload 的代次守卫丢弃。
    private func moveDay(_ day: Date?) {
        guard let day, let availability = dayAvailability else { return }
        let normalized = availability.clampedSelection(day)
        selectedDayStart = normalized
        dayPickerDraft = normalized
        showDayPicker = false
        loadGeneration.begin()
        exportToken += 1
        exporting = false
        snapshot = nil
        dayHasNoRecords = false
        notice = nil
        feedbackError = nil
        exportOutcome = nil
        exportError = nil
        timelineSource = nil
        timelineLoaded = false
        timelineLoading = false
        timelineExpanded = false
        loadError = nil
        Task { await reload(preservingTimeline: false) }
    }

    private func card<Content: View>(
        _ title: String, id: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityIdentifier(id)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func coverageCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("覆盖与完成", id: "dailyReview.coverage") {
            let window = snapshot.coverage.windowSeconds
            let coverageText = window > 0
                ? PhoneStatusFormat.percent(snapshot.coverage.coverageFraction)
                : "无法计算（窗口为 0）"
            Text("有效监测 \(PhoneStatusFormat.duration(snapshot.coverage.validMonitoredSeconds)) · 覆盖 \(coverageText)")
                .font(.callout.weight(.medium))
            if window > 0 {
                ProgressView(value: max(0, min(1, snapshot.coverage.coverageFraction)))
            } else {
                Text("全天窗口为 0 秒，覆盖率无法计算。")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("dailyReview.coverage.zeroWindow")
            }
            Text("全天窗口 \(PhoneStatusFormat.duration(window))。覆盖率 = 有效监测秒数 ÷ 全天窗口秒数。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(snapshot.deviation.statusShares) { share in
                Text("\(share.status.displayName) \(PhoneStatusFormat.duration(share.seconds)) · \(PhoneStatusFormat.shareFraction(share.fraction))")
                    .font(.caption)
                    .accessibilityIdentifier("dailyReview.coverage.tier.\(share.status.rawValue)")
            }
            if snapshot.coverage.validMonitoredSeconds == 0 {
                Text("有效监测为 0 秒，三档占比无法计算（不判定），不能当作 0%。")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("dailyReview.coverage.zeroValid")
            }
            let tierSeconds = snapshot.deviation.statusShares.reduce(0) { $0 + $1.seconds }
            Text("三档合计 \(PhoneStatusFormat.duration(tierSeconds)) = 有效监测 \(PhoneStatusFormat.duration(snapshot.coverage.validMonitoredSeconds))。三档占比的分母是有效监测秒数；缺测、尚未计算与证据不足不计入三档占比。")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("dailyReview.coverage.tiers")
            Text("尚未计算 \(PhoneStatusFormat.duration(snapshot.coverage.uncomputedSeconds ?? 0))（单列，不进入三档占比分母）")
                .font(.caption)
                .accessibilityIdentifier("dailyReview.coverage.uncomputed")
            if snapshot.isReconstructionComplete == false || (snapshot.coverage.uncomputedSeconds ?? 0) > 0 {
                Text("当天历史尚未算全：已算时段照常汇总，未计算区间不当作缺测，也不计入三档占比。")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("dailyReview.coverage.incomplete")
            }
            Text("缺测 \(PhoneStatusFormat.duration(snapshot.coverage.missingSeconds))（单列，不进入三档占比分母）")
                .font(.caption)
            Text("证据不足 / 基线不足 \(PhoneStatusFormat.duration(snapshot.coverage.abstainedSeconds))（独立单列）")
                .font(.caption)
            Text("可评分提醒完成 \(snapshot.completedPromptCount) / \(snapshot.promptCount) · \(PhoneStatusFormat.fraction(snapshot.completionFraction))（分母已排除睡眠回答）")
                .font(.caption)
                .accessibilityIdentifier("dailyReview.coverage.completion")
            if let sleepAnswers = snapshot.sleepAnswers, !sleepAnswers.isEmpty {
                Text("睡眠回答 \(sleepAnswers.count) 次（单列，不进入可评分完成率分母）")
                    .font(.caption)
                    .accessibilityIdentifier("dailyReview.coverage.sleep")
            }
            Text("基线变化 \(snapshot.baselineChangeCount) 次")
                .font(.caption).foregroundStyle(.secondary)
            dayMetricsSection(snapshot)
        }
    }

    @ViewBuilder
    private func dayMetricsSection(_ snapshot: DailyReviewSnapshot) -> some View {
        if let metrics = snapshot.dayMetrics, !metrics.isEmpty {
            Divider()
            Text("今日三项指标 · 可用样本与变化（按采样时间）")
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("dailyReview.metrics")
            ForEach(metrics, id: \.metric) { summary in
                Text(metricSummaryText(summary))
                    .font(.caption)
                    .accessibilityIdentifier("dailyReview.metrics.\(summary.metric.rawValue)")
            }
            Text("只汇总窗口内已可用的原样样本；没有样本不等于 0，也不以佩戴推定。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func metricSummaryText(_ summary: PhoneStatusDayMetricSummary) -> String {
        let unit = PhoneStatusFormat.unit(summary.unit)
        guard summary.sampleCount > 0, let first = summary.firstValue, let latest = summary.latestValue else {
            return "\(summary.metric.displayName)：0 条可用样本"
        }
        var text = "\(summary.metric.displayName)：\(summary.sampleCount) 条可用 · 首次 \(PhoneStatusFormat.number(first)) \(unit) · 最新 \(PhoneStatusFormat.number(latest)) \(unit)"
        if let change = summary.change {
            let sign = change > 0 ? "+" : ""
            text += " · 变化 \(sign)\(PhoneStatusFormat.number(change)) \(unit)"
        } else {
            text += " · 变化：样本不足"
        }
        return text
    }

    private func deviationCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("偏离概览", id: "dailyReview.deviation") {
            let deviation = snapshot.deviation
            let timing = deviation.effectiveDeviationSeconds.flatMap { effective in
                deviation.interruptionSeconds.map { " · 有效偏离时长 \(PhoneStatusFormat.duration(effective)) · 证据中断时长 \(PhoneStatusFormat.duration($0))" }
            } ?? " · 有效偏离时长 / 证据中断时长：旧导出未记录"
            Text("偏离次数 \(deviation.episodeCount) 次 · 事件跨度 \(PhoneStatusFormat.duration(deviation.durationSeconds))\(timing)")
                .font(.callout.weight(.medium))
                .accessibilityIdentifier("dailyReview.deviation.summary")
            ForEach(snapshot.deviation.statusShares) { share in
                HStack {
                    Text(share.status.displayName)
                    Spacer()
                    Text("\(PhoneStatusFormat.shareFraction(share.fraction)) · \(PhoneStatusFormat.duration(share.seconds))")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("dailyReview.deviation.share.\(share.status.rawValue)")
            }
            Text("分母是有效监测秒数；缺测、尚未计算与证据不足不计入三档占比。对外只显示三档，不计算压力分数。")
                .font(.caption).foregroundStyle(.secondary)
            if snapshot.isReconstructionComplete != nil {
                deviationEventsSection(snapshot)
            }
        }
    }

    @ViewBuilder
    private func deviationEventsSection(_ snapshot: DailyReviewSnapshot) -> some View {
        let events = snapshot.dayDeviationEvents ?? []
        let newEvents = events.filter { !$0.isCarriedIn }
        let carriedEvents = events.filter { $0.isCarriedIn }
        Divider()
        Text("明显偏离事件：当日新开 \(newEvents.count) 次（窗口内跨度 \(PhoneStatusFormat.duration(episodeUnionSeconds(newEvents)))）；跨日延续 \(carriedEvents.count) 次（窗口内跨度 \(PhoneStatusFormat.duration(episodeUnionSeconds(carriedEvents)))）")
            .font(.callout.weight(.medium))
            .accessibilityIdentifier("dailyReview.deviation.events.summary")
        if events.isEmpty {
            Text("今天没有明显偏离事件。")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("dailyReview.deviation.events.empty")
        }
        ForEach(events) { event in
            Text(deviationEventText(event))
                .font(.caption)
                .accessibilityIdentifier("dailyReview.deviation.event.\(event.id)")
        }
        Text("事件跨度为窗口裁剪后的记录跨度（含证据中断），与有效偏离时长和证据中断时长分开统计，不相加；证据中断不计入有效偏离或正常时长。旧导出未记录后两项时不回填；跨日延续只展示今天窗口内的部分。")
            .font(.caption2).foregroundStyle(.secondary)
            .accessibilityIdentifier("dailyReview.deviation.event.note")
    }

    private func deviationEventText(_ event: PhoneStatusDayDeviationEvent) -> String {
        let kind = event.isCarriedIn ? "跨日延续" : "当日新开"
        let endText = event.isOngoing ? "进行中" : timeText(event.clippedEnd)
        let origin = event.isCarriedIn
            ? "（原开始 \(PhoneStatusFormat.dateTime(event.evidenceStartedAt, calendar: displayCalendar))）"
            : ""
        let triggers = event.triggerMetrics?.map(\.displayName).joined(separator: "、") ?? "无法核实"
        let reason = event.isOngoing ? "进行中" : (event.endReason?.displayName ?? "已结束（原因未记录）")
        let source = event.source?.displayName ?? "未记录"
        return "\(kind)\(origin) · 来源：\(source) · \(event.direction.displayName) · \(timeText(event.clippedStart))–\(endText) · 触发指标：\(triggers) · \(reason) · 窗口内跨度 \(PhoneStatusFormat.duration(event.spanSeconds)) · 证据中断：\(interruptionsText(event.clippedEvidenceInterruptions()))"
    }

    private func interruptionsText(_ interruptions: [DeviationEvidenceInterruption]?) -> String {
        guard let interruptions else { return "未记录" }
        if interruptions.isEmpty { return "无" }
        return interruptions.map { interruption in
            let start = timeText(interruption.startedAt)
            let marker = interruption.markedAt == nil ? "未满30分钟未标记" : "已标记数据中断"
            if let endedAt = interruption.endedAt {
                return "\(start)–\(timeText(endedAt))（\(marker)）"
            }
            return "\(start) 起进行中（\(marker)）"
        }.joined(separator: "；")
    }

    private func episodeUnionSeconds(_ events: [PhoneStatusDayDeviationEvent]) -> TimeInterval {
        let ranges = events.map { ($0.clippedStart, $0.clippedEnd) }.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        guard var currentStart = ranges.first?.0, var currentEnd = ranges.first?.1 else { return 0 }
        var total: TimeInterval = 0
        for (start, end) in ranges.dropFirst() {
            if start <= currentEnd {
                currentEnd = max(currentEnd, end)
            } else {
                total += currentEnd.timeIntervalSince(currentStart)
                currentStart = start
                currentEnd = end
            }
        }
        return total + currentEnd.timeIntervalSince(currentStart)
    }

    private func countsLine(_ title: String, _ counts: [DailyReviewLevelCount]) -> String {
        title + "：" + counts.map { "\($0.level.displayName) \($0.count)" }.joined(separator: " · ")
    }

    private func subjectiveCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("主观评分与变化", id: "dailyReview.subjective") {
            let sleepAnswers = snapshot.sleepAnswers ?? []
            Text(snapshot.subjective.changeSummary)
                .font(.callout.weight(.medium))
                .accessibilityIdentifier("dailyReview.subjective.change")
            Text("有效自评 \(snapshot.subjective.ratingCount) 次").font(.caption)
            if let first = snapshot.subjective.firstRatingAt, let last = snapshot.subjective.lastRatingAt {
                Text("首次 \(timeText(first)) · 最近 \(timeText(last))").font(.caption).foregroundStyle(.secondary)
            }
            Text(countsLine("心理压力", snapshot.subjective.psychologicalStressCounts))
                .font(.caption)
            Text(countsLine("身体疲劳", snapshot.subjective.physicalFatigueCounts))
                .font(.caption)
            Text(countsLine("精神疲劳", snapshot.subjective.mentalFatigueCounts))
                .font(.caption)
            Text("分布只统计当天有效且未撤回的自评；跨设备同轮只计一次，有冲突时按实际提交时间取最后一次，提交时间并列且评分不同时暂不计入。撤回的记录不参与分母。")
                .font(.caption2).foregroundStyle(.secondary)
            let conflicts = snapshot.ratingConflicts ?? []
            if !conflicts.isEmpty {
                Divider()
                ForEach(conflicts, id: \.roundID) { resolution in
                    if let presentation = resolution.conflictPresentation(calendar: displayCalendar) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(presentation.title).font(.caption.weight(.semibold))
                            Text(presentation.detail).font(.caption2).foregroundStyle(.secondary)
                            ForEach(presentation.submissionLines, id: \.self) { line in
                                Text(line).font(.caption2)
                            }
                            if let effectiveLine = presentation.effectiveLine {
                                Text(effectiveLine).font(.caption2.weight(.medium))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("dailyReview.subjective.conflict")
                    }
                }
            }
            if !sleepAnswers.isEmpty {
                Divider()
                Text("睡眠回答 \(sleepAnswers.count) 次｜只记录当时正在睡觉，不生成压力评分，也不计入可评分完成率分母")
                    .font(.caption)
                    .accessibilityIdentifier("dailyReview.subjective.sleep")
                ForEach(sleepAnswers) { answer in
                    Text("\(answer.originalReminderAt.map { "原提醒 \(timeText($0))" } ?? "原提醒时间未知") · 回答 \(timeText(answer.answeredAt)) · 正在睡觉")
                        .font(.caption2)
                        .accessibilityIdentifier("dailyReview.subjective.sleep.answer")
                }
            }
        }
    }

    private func factorsCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("已确认的因素", id: "dailyReview.factors") {
            if snapshot.confirmedFactors.isEmpty {
                Text("今天还没有已确认的因素。").font(.callout).foregroundStyle(.secondary)
            } else {
                Text(snapshot.confirmedFactors.map { "\($0.factor.displayName) ×\($0.count)" }.joined(separator: "、"))
                    .font(.callout)
            }
            Text("因素只来自你确认过的自评，不由传感器推断。").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func unfinishedCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("未完成项", id: "dailyReview.unfinished") {
            if snapshot.unfinishedItems.isEmpty {
                Text("没有未完成项。").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(snapshot.unfinishedItems) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "circle").font(.caption2).foregroundStyle(.orange)
                        Text(item.label).font(.callout)
                        Spacer()
                        if let dueAt = item.dueAt {
                            Text(timeText(dueAt)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text("未完成只说明缺少记录，不代表任何健康结论。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func timelineCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card(timelineLoaded ? "全天时间线 · \(snapshot.timeline.count) 条" : "全天时间线", id: "dailyReview.timeline") {
            Button {
                timelineExpanded.toggle()
                if timelineExpanded { loadTimelineIfNeeded() }
            } label: {
                HStack {
                    Text(timelineExpanded ? "收起全天时间线" : "展开全天时间线")
                    Spacer()
                    Image(systemName: timelineExpanded ? "chevron.up" : "chevron.down")
                }
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("dailyReview.timeline.toggle")
            if timelineExpanded {
                if timelineLoading {
                    ProgressView("正在按需读取全天时间线…").font(.callout)
                } else {
                    Text("已按需加载 \(snapshot.timeline.count) 条").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("dailyReview.timeline.loaded")
                    if snapshot.timeline.isEmpty {
                        Text("今天还没有可显示的时间线事件。").font(.callout).foregroundStyle(.secondary)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 9) {
                            ForEach(snapshot.timeline) { event in
                                HStack(alignment: .top, spacing: 9) {
                                    Text(timeText(event.at))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 36, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(event.title).font(.callout.weight(.medium))
                                        Text(event.detail).font(.caption).foregroundStyle(.secondary)
                                        if let endAt = event.endAt {
                                            Text("至 \(timeText(endAt))").font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                }
            } else {
                Text("时间线默认折叠，展开时才读取今天的事件，不阻塞首屏。").font(.caption).foregroundStyle(.secondary)
            }
            Text("偏离、活动情境、自评与指标共用这一条时间线；空缺不会被补零。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func feedbackCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("这次回顾有帮助吗？（选填）", id: "dailyReview.feedback") {
            let columns = [GridItem(.flexible()), GridItem(.flexible())]
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(DailyReviewFeedback.allCases) { value in
                    let isSelected = snapshot.feedback == value
                    Button { saveFeedback(value) } label: {
                        HStack(spacing: 5) {
                            if isSelected { Image(systemName: "checkmark.circle.fill") }
                            Text(value.displayName)
                        }
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(isSelected ? Color.teal.opacity(0.16) : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("dailyReview.feedback.\(value.rawValue)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            if let feedback = snapshot.feedback {
                Text("已保存反馈：\(feedback.displayName)")
                    .font(.footnote).foregroundStyle(.teal)
                    .accessibilityIdentifier("dailyReview.feedback.saved")
            } else {
                Text("尚未选择反馈；它只保存在本机，可随时改选或跳过。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let feedbackError {
                Text(feedbackError).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func selfRatingCard(_ snapshot: DailyReviewSnapshot) -> some View {
        card("补一笔自评", id: "dailyReview.selfRating") {
            HStack(spacing: 8) {
                Button("睡前自评") { showBedtimeRating = true }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("dailyReview.bedtime.rate")
                Button("每日回顾自评") { showDailyReviewRating = true }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("dailyReview.dailyReview.rate")
            }
            Text("打开同一页自评：心理压力必填，疲劳、因素、时间与备注选填。首次选档保存整份草稿，之后改动自动保存；点「确认退出」回到回顾并刷新。")
                .font(.caption).foregroundStyle(.secondary)
            Text("这两处入口不会发送通知，也不会在睡前额外提醒你。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func exportCard(_ snapshot: DailyReviewSnapshot) -> some View {
        // DEF-011-011：普通演示模式（无固定样例标记）只含合成数据，不提供独立导出。
        let demoBlocked = app.isDemo && !snapshot.isFixture
        return card("独立导出副本", id: "dailyReview.export") {
            Text("生成一个独立目录（manifest.json + daily_reviews.json），可在 App 外用普通工具读取，并按清单里的字节数与 SHA-256 校验。")
                .font(.caption).foregroundStyle(.secondary)
            Button { exportNow() } label: {
                Label(exporting ? "正在生成…" : "生成独立导出副本", systemImage: "square.and.arrow.up.on.square")
            }
            .buttonStyle(.borderedProminent)
            .disabled(exporting || demoBlocked)
            .accessibilityIdentifier("dailyReview.export.generate")
            if demoBlocked {
                Text("演示模式使用合成数据，不生成每日回顾导出副本；请切换到真实采集模式。")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("dailyReview.export.demoBlocked")
            }
            if let exportError {
                Text(exportError).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("dailyReview.export.error")
            }
            if !demoBlocked, let outcome = exportOutcome {
                Text("导出状态：\(outcome.manifest.status == .complete ? "完整" : "不完整（partial）")")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("dailyReview.export.status")
                if outcome.manifest.status == .partial {
                    ForEach(Array(outcome.manifest.statusReasons.enumerated()), id: \.offset) { _, reason in
                        Text("• \(reason)").font(.caption).foregroundStyle(.orange)
                    }
                }
                Text(outcome.manifest.watchSync.notice).font(.caption)
                ForEach(outcome.manifest.files, id: \.path) { file in
                    Text("\(file.path) · \(file.bytes) 字节 · SHA-256 \(file.sha256.prefix(16))…")
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                Text("副本目录：\(outcome.directoryURL.lastPathComponent)")
                    .font(.caption2).foregroundStyle(.secondary)
                Text("副本包含自评、因素和监测数值，属于健康相关信息；分享前请确认对象。")
                    .font(.caption).foregroundStyle(.secondary)
                ShareLink(items: [outcome.manifestURL, outcome.payloadURL]) {
                    Label("分享导出副本文件", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("dailyReview.export.share")
            }
        }
    }

    private func timeText(_ date: Date) -> String {
        PhoneStatusFormat.time(date, calendar: displayCalendar)
    }

    private func load() {
        Task { await reload(preservingTimeline: true) }
    }

    /// DEF-011-022：先重读本区（反馈/统计），同时通知状态页父视图刷新时间线与快照。
    private func loadAllAfterRatingSheet() {
        load()
        onRatingChanged?()
    }

    /// 011o P0：读取 90 天 SwiftData 与基线/偏离重算移出主线程；只让当前代次的结果写回页面。
    /// 011h-1：每次打开、切回或刷新都以本次查看时刻重建今天 00:00 至现在的全部时段。
    @MainActor
    private func reload(preservingTimeline: Bool = false) async {
        let generation = loadGeneration.begin()
        if exporting {
            exportToken += 1
            exporting = false
        }
        let demo = app.isDemo
        let now = Date()
        let wasTimelineExpanded = timelineExpanded
        do {
            let data: PhoneStatusScreenData
            if let preloadedData {
                // 011h-2/DEF-011-023：直接使用状态页已显示的那份数据。它的 asOf、
                // 当日重建、覆盖与偏离事件都和页头同一输入戳；不要重跑 1440 段全量评分。
                data = preloadedData
            } else if isFixture {
                data = PhoneStatusDataBuilder.fixture(asOf: now)
            } else {
                guard let container = app.container else {
                    snapshot = nil
                    loadError = "尚未配置本地数据库。"
                    return
                }
                let exclusions: [BaselineExcludedInterval] = demo
                    ? [] : LiveStatusIntegrationCoordinator.shared.state.tracker.motionExclusions(asOf: now)
                let stored = try await Task.detached(priority: .userInitiated) {
                    try await PhoneStatusSnapshotService.computeForCurrentView(
                        container: container, isDemo: demo, now: now,
                        confirmedExclusions: exclusions
                    )
                }.value
                guard loadGeneration.accepts(generation), app.isDemo == demo else { return }
                data = stored.data
            }
            let availability = DailyReviewDayAvailability(data: data)
            let day = availability.clampedSelection(selectedDayStart)
            dayAvailability = availability
            displayCalendar = data.calendar
            selectedDayStart = day
            if !availability.hasRecords(on: day) {
                snapshot = nil
                dayHasNoRecords = true
                notice = nil
                feedbackError = nil
                exportOutcome = nil
                exportError = nil
                timelineSource = nil
                timelineLoaded = false
                timelineLoading = false
                timelineExpanded = false
                loadError = nil
                return
            }
            let reviewPrompts: [PhoneStatusPromptCompletion]
            if data.isFixture {
                reviewPrompts = data.prompts
            } else {
                let schedule = LiveStatusIntegrationCoordinator.shared.state.scheduledSelfRating
                reviewPrompts = ScheduledSelfRatingReviewPrompts.make(
                    schedule: schedule,
                    ratings: data.ratings,
                    asOf: data.asOf,
                    calendar: data.calendar
                )
            }
            let localDate = DailyReviewBuilder.localDate(for: day, calendar: data.calendar)
            var storedFeedback: DailyReviewFeedback?
            do {
                storedFeedback = try feedbackStore.feedback(for: localDate)
                feedbackError = nil
            } catch {
                feedbackError = "无法读取已保存的回顾反馈：\(error.localizedDescription)"
            }
            let built: DailyReviewSnapshot
            if day == availability.todayStart {
                let statistics = data.statistics(for: .today, prompts: reviewPrompts)
                built = DailyReviewBuilder.build(
                    statistics: statistics,
                    timeline: nil, // 011o：首屏不计算全天时间线；展开或导出再生成。
                    ratings: data.ratings,
                    prompts: reviewPrompts,
                    sleepAnswers: data.resolvedSleepAnswers,
                    feedback: storedFeedback,
                    isFixture: data.isFixture,
                    generatedAt: data.asOf,
                    timeZoneIdentifier: data.calendar.timeZone.identifier,
                    calendar: data.calendar,
                    deviceRoundLedger: data.deviceRoundLedger
                )
            } else {
                // DEF-011-003：历史自然日按 [当天 00:00, 次日 00:00) 独立重建，
                // 在后台完成并受代次守卫保护，快速换日时旧结果不会覆盖新日期。
                let historical = await Task.detached(priority: .userInitiated) {
                    DailyReviewDayBuilder.build(
                        dayStart: day,
                        data: data,
                        reviewPrompts: reviewPrompts,
                        feedback: storedFeedback,
                        shouldCancel: { Task.isCancelled }
                    )
                }.value
                guard loadGeneration.accepts(generation), app.isDemo == demo else { return }
                guard let historical else {
                    snapshot = nil
                    dayHasNoRecords = false
                    loadError = "无法生成所选日期的每日回顾。"
                    return
                }
                built = historical
            }
            snapshot = built
            dayHasNoRecords = false
            timelineSource = data
            timelineLoaded = false
            timelineLoading = false
            if preservingTimeline {
                timelineExpanded = wasTimelineExpanded
                if wasTimelineExpanded { loadTimelineIfNeeded() }
            } else {
                timelineExpanded = false
            }
            loadError = nil
            exportOutcome = nil
            exportError = nil
        } catch {
            guard loadGeneration.accepts(generation) else { return }
            snapshot = nil
            dayHasNoRecords = false
            loadError = "读取本机样本失败：\(error.localizedDescription)"
        }
    }

    private func saveFeedback(_ feedback: DailyReviewFeedback) {
        guard let snapshot else { return }
        do {
            _ = try feedbackStore.setFeedback(feedback, for: snapshot.localDate, at: Date())
            notice = "已保存反馈：\(feedback.displayName)"
            load()
        } catch {
            feedbackError = "保存反馈失败：\(error.localizedDescription)"
        }
    }

    private func exportNow() {
        guard let current = snapshot, !exporting else { return }
        guard !(app.isDemo && !current.isFixture) else { return }
        exportToken += 1
        let token = exportToken
        let generation = loadGeneration.generation
        exporting = true
        exportError = nil
        let needsTimeline = !timelineLoaded
        let source = timelineSource
        let selectedDay = selectedDayStart
        let isToday = dayAvailability.map { selectedDay == $0.todayStart } ?? true
        Task { @MainActor in
            var exportSnapshot = current
            if needsTimeline, let source {
                // 导出才按需生成所选日期的明细：今天用状态页共享时间线，历史日按自然日重建。
                let events = await Task.detached(priority: .userInitiated) { () -> [DailyReviewTimelineEvent]? in
                    if isToday {
                        return DailyReviewBuilder.timelineEvents(
                            timeline: source.sharedTimeline(for: .allDay),
                            windowStart: current.windowStart,
                            windowEnd: current.windowEnd
                        )
                    }
                    guard let selectedDay else { return nil }
                    return DailyReviewDayBuilder.timelineEvents(dayStart: selectedDay, data: source)
                }.value
                guard loadGeneration.accepts(generation), token == exportToken else { return }
                if let events {
                    exportSnapshot.timeline = events
                    if var updated = self.snapshot,
                       updated.windowStart == current.windowStart,
                       updated.windowEnd == current.windowEnd {
                        updated.timeline = events
                        self.snapshot = updated
                        timelineLoaded = true
                    }
                }
            }
            let watchSync = await WatchSyncRuntime.shared.exportSnapshot()
            guard loadGeneration.accepts(generation), token == exportToken else { return }
            do {
                exportOutcome = try DailyReviewExportService.export(
                    reviews: [exportSnapshot],
                    watchSync: watchSync,
                    generatedAt: Date(),
                    appVersion: DataContract.appVersion,
                    timeZoneIdentifier: exportSnapshot.timeZoneIdentifier,
                    isDemoMode: app.isDemo
                )
                notice = "独立导出副本已生成；可在 Files 中打开并校验。"
            } catch {
                exportOutcome = nil
                exportError = "导出失败：\(error.localizedDescription)"
            }
            exporting = false
        }
    }

    private func loadTimelineIfNeeded() {
        guard !timelineLoaded, !timelineLoading, let source = timelineSource, let snapshot else { return }
        timelineLoading = true
        let generation = loadGeneration.generation
        let windowStart = snapshot.windowStart
        let windowEnd = snapshot.windowEnd
        Task { @MainActor in
            let events = await Task.detached(priority: .userInitiated) {
                let timeline = source.sharedTimeline(for: .allDay)
                return DailyReviewBuilder.timelineEvents(
                    timeline: timeline, windowStart: windowStart, windowEnd: windowEnd
                )
            }.value
            guard loadGeneration.accepts(generation) else { return }
            if var updated = self.snapshot, updated.windowStart == windowStart, updated.windowEnd == windowEnd {
                updated.timeline = events
                self.snapshot = updated
            }
            timelineLoading = false
            timelineLoaded = true
        }
    }
}
