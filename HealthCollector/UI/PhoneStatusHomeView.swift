import SwiftUI
import HealthSyncCore
import SwiftData

/// 011p：状态页展示的快照元数据（生成时间、所属日、新鲜度）。
struct PhoneStatusSnapshotPresentation: Equatable, Sendable {
    let generatedAt: Date
    let dayKey: String
    let staleness: PhoneStatusSnapshotStaleness
    /// 011r-4：慢计算成功后的权重复核宽限与下一 tick 以完成时刻为锚。
    var completedAt: Date? = nil
}

/// 011q-7：当前偏离事件与待评是两组独立的条件模块；没有内容时两者都不占位。
struct PhoneStatusConditionalPresentation: Equatable, Sendable {
    let showsActiveEpisode: Bool
    let showsPendingEntry: Bool

    init(hasActiveEpisode: Bool, hasUnresolvedPendingPrompt: Bool) {
        showsActiveEpisode = hasActiveEpisode
        showsPendingEntry = hasUnresolvedPendingPrompt
    }

    var hasAnyConditionalModule: Bool { showsActiveEpisode || showsPendingEntry }
}

// 011g 手机状态首页：七模块顺序固定，所有对外状态只有三档加方向；证据不足独立。
struct PhoneStatusHomeView: View {
    let isFixture: Bool
    let isActive: Bool
    let navigationTitleText: String

    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var modelContext
    @Environment(CollectionCoordinator.self) private var coordinator
    @State private var integration = LiveStatusIntegrationCoordinator.shared

    @State private var data: PhoneStatusScreenData?
    @State private var loadError: String?
    @State private var resolvedPromptIDs: Set<String> = []
    /// 011j-3：用户进入待评后固定这一条编辑页，选档或保存其它字段后不因快照刷新被换回首页。
    @State private var pendingEditorPrompt: PhonePendingPrompt?
    @State private var notice: String?
    @State private var isSavingPending = false
    @State private var curveRange: PhoneCurveRange = .sixHours
    @State private var timelineAt: Date?
    /// 011q-19：显示状态派生仍保留统一的内部范围；下卡展示已固定全天，不再有第二个时段选择或游标。
    @State private var historyRange: PhoneCurveRange = .sixHours
    @State private var activeRatingPresented = false
    @State private var loadGeneration = 0
    @State private var snapshotPresentation: PhoneStatusSnapshotPresentation?
    @State private var isComputingSnapshot = false
    /// 011q-9：在途计算期间的新刷新请求不能丢；完成后再按最新输入算一次。
    @State private var pendingSnapshotRefresh = false
    @State private var snapshotErrorMessage: String?
    /// 011q-9 / DEF-011-026：仅在自动续算时累计连续失效次数，避免输入持续变化时无上限重算。
    @State private var snapshotAutoRetryCount = 0
    private static let maximumAutomaticSnapshotRetries = 3
    /// 011q-9：状态页下拉/重试时先实际尝试同步获准数据，再按当前时间重算快照。
    @State private var manualRefreshResult: ManualSyncResult?
    @State private var isUserRefreshRunning = false
    @State private var manualRefreshRequestID = 0
    @State private var statusHistory: [PhoneStatusHistoryPoint] = []
    /// 011q-20：只缓存由数据决定的合并时间线；滑杆、选区和滚动状态变化不重新解码补算行。
    @State private var historyTimelineMemo = PhoneStatusHistoryTimelineMemo()
    /// 011q-16：首图合并实时与只读补算；按当前规则指纹读取，isDemo 在求值时过滤。
    @Query private var historyBackfillRows: [PhoneStatusHistoryBackfillEntity]
    /// 011q-10：全部来源的评估历史（旧快照、事后复算、实时、失败/取消）；只有实时完成行可画图。
    @State private var evaluationHistory: [PhoneStatusEvaluationJournalEntry] = []
    @State private var historySelectedAt: Date?
    @State private var historySelectionIsManual = false
    /// 011x DEF-011-005：与 displayState 同一代派生的屏幕数据。
    /// 新快照到达时不能把新 data 与旧 displayState 交给主内容重算，否则隐藏树会先做完整 body/图表无障碍求值。
    @State private var renderedData: PhoneStatusScreenData?
    /// 011x DEF-011-005：首帧只渲染当前状态主卡；其余模块等首帧落地后再加入，
    /// 把一次超过 500ms 的主线程 SwiftUI/AttributeGraph 更新拆到两个可响应时间片。
    @State private var deferredModulesVisible = false
    @State private var displayState: PhoneStatusDisplayState?
    @State private var displayStateGeneration = 0
    @State private var displayStateBuildTask: Task<PhoneStatusDisplayState?, Never>?
    /// 011q-20：仅非关键自动刷新经过 300ms 合并与范围节流；滚动时挂起，静止后处理尾次。
    @State private var autoRefresh = PhoneStatusAutoRefreshController()
    /// 011h-2：统计、反馈、补评与日级导出仍在状态页，但默认折叠；不再有独立每日回顾分段。
    @State private var reviewDetailsExpanded = false
    /// DEF-011-005：协调器的观察隔离在极小的 `LiveIntegrationHomeObserver` 中；
    /// 这里只保留它写回的纯值，Home 自己的 body 不直接读取共享 @Observable 的属性。
    @State private var livePendingPromptID: String?
    @State private var liveIntegrationFailureMessage: String?

    init(isFixture: Bool = false, isActive: Bool = true, navigationTitleText: String = "状态") {
        self.isFixture = isFixture
        self.isActive = isActive
        self.navigationTitleText = navigationTitleText
        let backfillRule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        // 011q-20：状态页只显示 6 小时或一个自然日的历史；查询最多取近 48 小时，
        // 不再让每次 body 更新都遍历约 7 天的全部补算行。滑块的精确窗口仍在投影键内。
        let backfillCutoff = Date().addingTimeInterval(-PhoneStatusHistoryQueryWindow.lookbackSeconds)
        let backfillLimit = Date().addingTimeInterval(PhoneStatusHistoryQueryWindow.lookaheadSeconds)
        _historyBackfillRows = Query(
            filter: #Predicate<PhoneStatusHistoryBackfillEntity> {
                $0.ruleFingerprint == backfillRule && $0.targetAt >= backfillCutoff && $0.targetAt <= backfillLimit
            },
            sort: [SortDescriptor(\PhoneStatusHistoryBackfillEntity.targetAt)]
        )
    }

    /// 011q-1 回归探针：只在 UI 测试带专用参数时显示 reload 代次，
    /// 让分段往返的状态保持与「不重新触发读取/重算」可被 XCUITest 核对。
    private var isRegressionProbeEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-UITestStatusRegressionProbe")
    }

    /// 011h-2：当日统计和反馈默认收起，不占用共同时间线的首屏；展开后按需重建。
    private func reviewDetailsDisclosure(_ data: PhoneStatusScreenData, displayState: PhoneStatusDisplayState, snapshotPresentation: PhoneStatusSnapshotPresentation?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                reviewDetailsExpanded.toggle()
            } label: {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("统计与反馈")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("覆盖与重建、因素、未完成补评、反馈和独立导出")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: reviewDetailsExpanded ? "chevron.up" : "chevron.down")
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("status.reviewDetails.toggle")
            .accessibilityValue(reviewDetailsExpanded ? "expanded" : "collapsed")

            if reviewDetailsExpanded {
                if !data.isFixture, let snapshotPresentation {
                    snapshotBanner(
                        snapshotPresentation,
                        baselinePolicyVersion: data.assessment.scoreReport == nil
                            ? data.evaluation.policy.policyVersion
                            : DeviationScorePolicy.sixWindowBaselinePolicyVersion,
                        deviationPolicyVersion: data.assessment.scoreReport?.policyVersion ?? data.assessment.policyVersion
                    )
                    Divider()
                }
                PhonePeriodStatisticsCard(data: data)
                PhoneBodyBackgroundCard(data: data, displayState: displayState)
                PhoneLongTermTrendCard(data: data)
                PhoneBaselineQualityCard(data: data)
                Divider()
                DailyReviewView(
                    isFixture: isFixture,
                    isActive: isActive && reviewDetailsExpanded,
                    navigationTitleText: "统计与反馈",
                    preloadedData: data,
                    onRatingChanged: { load() }
                )
                Text("本页只展示个人基线与规则：不生成自动心理压力评分，不推断原因，也不作医学警报；不是医学标准。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .card()
    }

    var body: some View {
        Group {
            if let data {
                if let pending = pendingEditorPrompt {
                    pendingScreen(pending)
                } else if let displayState {
                    let isCurrent = displayState.range == curveRange
                        && displayState.historyRange == historyRange
                        && displayState.asOf == data.asOf
                    ZStack {
                        // 011q-2 复审：保留 ScrollView 的视图身份。刷新或切换范围时先隐藏旧内容、
                        // 等后台派生完成后再原子替换；不插入、不销毁子树，展开态与滚动位置不丢。
                        // 只用同一代派生完成的 data + displayState；新数据先等待后台派生，
                        // 期间保留旧的一对隐藏展示，不把不匹配的新旧输入送进整页 body。
                        mainContent(renderedData ?? data, displayState: displayState)
                            .opacity(isCurrent ? 1 : 0)
                            .allowsHitTesting(isCurrent)
                            .accessibilityHidden(!isCurrent)
                        if !isCurrent { displayPreparingView }
                    }
                } else {
                    displayPreparingView
                }
            } else if let loadError {
                ContentUnavailableView("暂时无法显示状态", systemImage: "exclamationmark.triangle", description: Text(loadError))
                    .accessibilityIdentifier("status.loadError")
            } else {
                snapshotPendingView
            }
        }
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isActive {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("主动自评") { activeRatingPresented = true }
                        .accessibilityIdentifier("status.activeRating")
                }
            }
        }
        .sheet(isPresented: $activeRatingPresented, onDismiss: { load() }) {
            SubjectiveRatingView()
                .environment(app)
                .environment(coordinator)
        }
        // 011q-20：隐藏页不跑普通展示读取/刷新；isActive 变化才重启任务，切回本页恰好一次 reload。
        .task(id: isActive) { guard isActive else { return }; await reload() }
        // 011q-9：前台无新样本也要在最早的采样 4h 到期边界自动重判；后台时刻由系统调度，不承诺固定频率。
        .task(id: isActive ? nextFreshnessBoundary : nil) {
            guard isActive, let boundary = nextFreshnessBoundary else { return }
            let delay = boundary.timeIntervalSinceNow
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay + 0.05))
            }
            guard !Task.isCancelled else { return }
            await reload(forceRecompute: true)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, isActive else { return }
            scheduleAutomaticReload()
        }
        .onChange(of: app.isDemo) { _, _ in Task { await reload() } }
        // DEF-011-005：只有极小的观察者读取共享协调器；pending id 改变时写回 @State 并重读，
        // lastEvaluatedAt / enabled 只触发 reload（其中 lastEvaluatedAt 仍记原探针），不写大状态；
        // 失败文案只在 outcome == .failed 且 lastError 变化时镜像。初始只在观察者内补纯值，不重复 reload。
        .observeLiveIntegrationForHome(
            pendingPromptID: $livePendingPromptID,
            failureMessage: $liveIntegrationFailureMessage,
            onReload: { Task { await reload() } }
        )
        .onChange(of: curveRange) { _, newRange in
            guard let data else { return }
            let interval = newRange.interval(asOf: data.asOf, calendar: data.calendar, wakeAnchor: data.wakeAnchorDate)
            if let selected = timelineAt {
                timelineAt = min(max(selected, interval.start), interval.end)
            }
            scheduleDisplayStateBuild(for: data, range: newRange, historyRange: historyRange)
        }
    }

    private func unresolvedPrompt(in data: PhoneStatusScreenData) -> PhonePendingPrompt? {
        guard let prompt = data.pendingPrompt else { return nil }
        // 通知入口保存/跳过后，快照中的 pendingPrompt 在读完前仍是旧值；
        // 真实模式以观察者写回的当前待评 id 为准，旧事件不能再次变为可评分待评。
        if !isFixture, !app.isDemo, livePendingPromptID != prompt.id { return nil }
        return resolvedPromptIDs.contains(prompt.id) ? nil : prompt
    }

    private func mainContent(_ data: PhoneStatusScreenData, displayState: PhoneStatusDisplayState) -> some View {
        let selectedAt = timelineBinding(for: data)
        // 011q-2 复审：每次 body 只求值一次选择（selection 仍是对点数的一次线性扫描），
        // 将同一结果传给三行指标与共同时间线，避免原先约 7 次重复扫描。
        let selection = displayState.sharedTimeline.selection(at: selectedAt.wrappedValue)
        // 011q-19：固定 asOf 所在本地自然日；今天最大到现在，未来留白。
        let historyContext = PhoneHistorySelectionLogic.dayContext(
            asOf: data.asOf, now: Date(), calendar: data.calendar, isFixture: data.isFixture
        )
        let historyWindow = historyContext.window
        let historyPoints = historyTimeline(for: data, window: historyWindow)
        let historyBinding = historySelectionBinding(points: historyPoints, context: historyContext)
        let pendingPrompt = unresolvedPrompt(in: data)
        let conditional = PhoneStatusConditionalPresentation(
            hasActiveEpisode: data.activeEpisode != nil,
            hasUnresolvedPendingPrompt: pendingPrompt != nil
        )
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if data.isFixture {
                    Text("固定样例 · 合成数据 · 用于界面演示，不代表任何真实用户")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("status.fixtureBanner")
                }
                if isRegressionProbeEnabled {
                    Text("reloads=\(loadGeneration)")
                        .font(.caption2)
                        .accessibilityIdentifier("status.regressionProbe")
                        .accessibilityValue("derives=\(displayStateGeneration)")
                }
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(.teal).accessibilityIdentifier("status.notice")
                }
                if !data.isFixture {
                    snapshotRefreshPanel(data)
                }
                PhoneCurrentStatusCard(data: data, displayState: displayState, curveRange: $curveRange, selectedAt: selectedAt, selection: selection, snapshotStaleness: snapshotPresentation?.staleness)
                if conditional.showsActiveEpisode {
                    activeDeviationModule(data)
                }
                if conditional.showsPendingEntry, let pendingPrompt {
                    pendingEntryModule(pendingPrompt, data: data)
                }
                if deferredModulesVisible {
                    // 011q-20：下方历史图与统计重卡首次接近视口才挂载，之后保持同一子树，
                    // 离屏再入不卸载、不丢选择/展开状态；上方结论与回归探针始终挂载。
                    PhoneHistoryStatusCard(
                        data: data, points: historyPoints, evaluationHistory: evaluationHistory,
                        dataIdentity: displayState.identity,
                        window: historyWindow, dayContext: historyContext,
                        selectedAt: historyBinding
                    )
                    reviewDetailsDisclosure(data, displayState: displayState, snapshotPresentation: snapshotPresentation)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 30)
            // 必须挂在滚动内容内部：挂到 ScrollView 自身的 background 是滚动视图的外层兄弟，
            // 其父链找不到 UIScrollView，KVO 不会附着。内容内背景的父链包含真实滚动视图。
            .background(PhoneScrollActivityObserver(
                onChange: { active in autoRefresh.setScrolling(active) },
                onOffset: { offset in
                    // 首次接近下方卡片才挂载；一次写入后不再卸载，保持同一子树身份。
                    if !deferredModulesVisible, offset >= PhoneScrollActivityObserver.deferredMountOffset {
                        PerformanceProbe011p.event("status.deferred.mount", ["offset": offset])
                        deferredModulesVisible = true
                    }
                }
            ))
        }
        .accessibilityIdentifier("status.home")
        .refreshable { await refreshFromUser() }
    }

    @MainActor
    private func scheduleAutomaticReload() {
        autoRefresh.request(
            minimumInterval: PhoneStatusAutoRefreshController.minimumInterval(for: curveRange)
        ) { await reload() }
    }

    /// 011q-9：常驻显示快照/判定/生成时点与逐项采样时间，旧结论明确标为历史；
    /// 不用“刷新成功”掩盖后台重算失败，始终提供可见的重算/重试入口。
    @ViewBuilder
    private func snapshotRefreshPanel(_ data: PhoneStatusScreenData) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("状态快照与数据新鲜度").font(.subheadline.weight(.semibold))
                Spacer(minLength: 6)
                if isComputingSnapshot {
                    ProgressView().controlSize(.small)
                    Text("后台重算中").font(.caption).foregroundStyle(.orange)
                }
            }
            if let snapshot = snapshotPresentation {
                Text("判定截止 \(PhoneStatusFormat.dateTime(data.asOf, calendar: data.calendar)) · 快照生成 \(PhoneStatusFormat.dateTime(snapshot.generatedAt, calendar: data.calendar))")
                    .font(.caption)
                    .accessibilityIdentifier("status.snapshot.times")
                Text(snapshotStatusText(snapshot))
                    .font(.caption)
                    .foregroundStyle(snapshot.staleness == .fresh ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status.snapshot.state")
            }
            if let report = data.assessment.scoreReport {
                // 011q-9 / DEF-011-025：按此刻逐项计龄，不再直接沿用评分当时保存的 isFresh。
                let now = Date()
                ForEach(report.metricResults, id: \.metric) { result in
                    let sampled = result.latestSampledAt.map { PhoneStatusFormat.dateTime($0, calendar: data.calendar) } ?? "无采样"
                    let freshness = PhoneStatusCurrentFreshness.state(
                        for: result, policy: report.policy, now: now
                    )
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(result.metric.displayName).font(.caption)
                        Spacer(minLength: 4)
                        Text("最新采样 \(sampled) · \(freshness.label)")
                            .font(.caption2)
                            .foregroundStyle(freshness.isCurrent ? Color.secondary : Color.orange)
                            .multilineTextAlignment(.trailing)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("status.sampled.\(result.metric.rawValue)")
                }
                Text(report.policy.usesSmoothHRVWeight
                    ? "各指标按各自最新采样时间计龄。心率超过 4 小时不再计权；HRV 超过 4 小时仍按实际采样龄平滑计权，并用橙色提示原采样时间。两项均可评分才合成，不用另一指标或 0 补位。"
                    : "各指标按各自最新采样时间计龄；超过 4 小时即失效，不用另一指标或 0 补位。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let message = visibleSnapshotErrorMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status.snapshot.error")
            }
            if isUserRefreshRunning {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在检查采集并尝试同步获准读取的数据；完成后按当前时间判断。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("status.snapshot.syncInProgress")
                .accessibilityValue("inProgress")
            } else if let result = manualRefreshResult {
                VStack(alignment: .leading, spacing: 3) {
                    Text(manualRefreshTitle(result))
                        .font(.caption.weight(.semibold))
                    if !result.message.isEmpty {
                        Text(result.message).font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(data.assessment.scoreReport?.policy.usesSmoothHRVWeight == true
                        ? "同步结束后的判定仍以各指标最新采样时间为准；心率超过 4 小时不再计权，HRV 超过 4 小时仍按实际采样龄平滑计权，不补零、不单用一项兜底。"
                        : "同步结束后的判定仍以各指标最新采样时间为准；超窗指标只作历史回看。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("status.snapshot.syncResult")
                .accessibilityValue(result.status.rawValue)
            }
            Button(isComputingSnapshot ? "排队再算一次" : "立即重算状态快照") {
                requestSnapshotRefreshFromUser()
            }
            .font(.caption.weight(.medium))
            .accessibilityIdentifier("status.snapshot.refresh")
            if let result = manualRefreshResult, result.canRetry, !isUserRefreshRunning {
                Button("重新同步获准数据") {
                    Task { await refreshFromUser() }
                }
                .font(.caption.weight(.medium))
                .accessibilityIdentifier("status.snapshot.syncRetry")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
    private var snapshotPendingDescription: String {
        if let visibleSnapshotErrorMessage { return visibleSnapshotErrorMessage }
        return isComputingSnapshot
            ? "还没有可复用的状态快照。正在后台计算，你可以先前往其他页面。"
            : "还没有可复用的状态快照。"
    }

    /// 首页自己的计算错误优先；实时评估在后台三次复核后失败时也必须可见，不能只留在集成状态里。
    private var visibleSnapshotErrorMessage: String? {
        if let snapshotErrorMessage { return snapshotErrorMessage }
        return liveIntegrationFailureMessage
    }

    /// 当前快照中仍有效指标的最早 4 小时到期时刻；刷新后全过期时返回 nil，避免紧循环。
    private var nextFreshnessBoundary: Date? {
        guard !isFixture, let report = data?.assessment.scoreReport else { return nil }
        // 只有“评分时曾有效且按此刻计龄仍在窗内”的项才安排边界唤醒；到期边界本身仍是有效。
        return PhoneStatusCurrentFreshness.nextBoundary(
            report: report, now: Date(), completedAt: snapshotPresentation?.completedAt
        )
    }

    /// 011p：没有可复用快照时明确显示「待算」，并说明计算在后台进行、不阻塞其他页面。
    private var displayPreparingView: some View {
        ContentUnavailableView {
            Label("正在准备所选范围", systemImage: "chart.xyaxis.line")
        } description: {
            Text("在后台整理曲线、时间线与所选时点的读数，不重新判定当前状态。")
        }
        .accessibilityIdentifier("status.displayPreparing")
    }

    private var snapshotPendingView: some View {
        ContentUnavailableView {
            Label("状态快照待算", systemImage: "clock.arrow.circlepath")
        } description: {
            Text(snapshotPendingDescription)
        } actions: {
            if !isComputingSnapshot {
                Button("现在计算") { requestSnapshotRefreshFromUser() }
            }
        }
        .accessibilityIdentifier("status.snapshotPending")
    }

    private func snapshotBanner(
        _ snapshot: PhoneStatusSnapshotPresentation,
        baselinePolicyVersion: String,
        deviationPolicyVersion: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("状态快照 · 生成于 \(snapshot.generatedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption.weight(.semibold))
            Text("规则版本：基线 \(baselinePolicyVersion) · 判定 \(deviationPolicyVersion) · 快照结构 v\(PhoneStatusSnapshotStore.payloadSchemaVersion)")
                .font(.caption2)
            Text(snapshotStatusText(snapshot))
                .font(.caption2)
                .foregroundStyle(snapshot.staleness == .fresh ? Color.secondary : Color.orange)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("status.snapshotBanner")
    }

    private func snapshotStatusText(_ snapshot: PhoneStatusSnapshotPresentation) -> String {
        switch snapshot.staleness {
        case .fresh: return "今日已按最新数据计算，无需重算。"
        case .newDay: return "沿用 \(snapshot.dayKey) 的上一份快照；重算完成前仅作历史回看，正在后台补算今日。"
        case .inputChanged: return "样本或自评有更新（补录/删除/修改）；旧结论仅作历史回看，正在后台按需重算。"
        case .ruleChanged: return "规则版本已变化；旧结论仅作历史回看，正在后台按需重算。"
        case .sampleExpired: return "指标最新采样已超过 4 小时窗口；旧结论仅作历史回看，正在按当前时刻重判，不补零、不沿用为当前结论。"
        case .weightAging: return "HRV 实际采样龄增长，正按当前时刻更新平滑权重；无需新样本，不补零、不单独触发事件。"
        case .missing: return "待算。"
        }
    }

    private func timelineBinding(for data: PhoneStatusScreenData) -> Binding<Date> {
        let interval = curveRange.interval(asOf: data.asOf, calendar: data.calendar, wakeAnchor: data.wakeAnchorDate)
        let start = interval.start
        let end = interval.end
        let fallback = max(start, min(end, data.asOf))
        return Binding(
            get: { min(max(timelineAt ?? fallback, start), end) },
            set: { timelineAt = min(max($0, start), end) }
        )
    }

    /// 011q-19：全天总览下只有一个选点滑块；空日也可选，所选时点不改主指标游标或顶部状态。
    /// 自动选点今日为当前、历史取最后有效点、空日居中；手动选点在可选范围内（含缺测）保留。
    private func historySelectionBinding(
        points: [PhoneStatusTimelinePoint], context: PhoneHistoryDayContext
    ) -> Binding<Date> {
        let fallback = PhoneHistorySelectionLogic.reconcile(
            current: historySelectedAt, isManual: historySelectionIsManual,
            points: points, context: context
        ).selectedAt ?? context.window.start
        return Binding(
            get: {
                PhoneHistorySelectionLogic.reconcile(
                    current: historySelectedAt, isManual: historySelectionIsManual,
                    points: points, context: context
                ).selectedAt ?? fallback
            },
            set: { newValue in
                historySelectedAt = min(max(newValue, context.window.start), context.selectableEnd)
                historySelectionIsManual = true
            }
        )
    }

    private func reconcileHistorySelection(for data: PhoneStatusScreenData, now: Date = Date()) {
        let context = PhoneHistorySelectionLogic.dayContext(
            asOf: data.asOf, now: now, calendar: data.calendar, isFixture: data.isFixture
        )
        let points = historyTimeline(for: data, window: context.window)
        let outcome = PhoneHistorySelectionLogic.reconcile(
            current: historySelectedAt, isManual: historySelectionIsManual,
            points: points, context: context
        )
        historySelectedAt = outcome.selectedAt
        historySelectionIsManual = outcome.isManual
    }

    /// 011q-16：同一首图只读合并实时评估与历史补算；同刻实时优先，缺口/证据不足由趋势只读层断开。
    private func historyTimeline(for data: PhoneStatusScreenData, window: DateInterval) -> [PhoneStatusTimelinePoint] {
        let realtime = PhoneHistorySelectionLogic.visiblePoints(
            history: statusHistory, policyVersion: data.assessment.policyVersion, window: window
        ).filter { $0.source.isRealtime }.map { point in
            PhoneStatusHistoryRealtimePoint(
                asOf: point.asOf, statusRaw: point.status.rawValue,
                recordKey: point.recordKey.isEmpty
                    ? "realtime-\(HealthSyncDate.milliseconds(from: point.asOf))" : point.recordKey,
                recordedAt: point.recordedAt,
                computedAt: point.evaluatedAt ?? point.completedAt ?? point.recordedAt
            )
        }
        let demo = app.isDemo
        let rule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        let arguments = ProcessInfo.processInfo.arguments
        let fixtureVariant = arguments.contains("-UITestStatusEmptyHistory") ? "empty"
            : (arguments.contains("-UITestStatusOutOfRangeHistory") ? "outOfRange" : "normal")
        let signature: PhoneStatusHistoryBackfillMemoSignature? = isFixture ? nil
            : PhoneStatusHistoryBackfillMemoSignature(
                rows: historyBackfillRows, isDemo: demo, ruleFingerprint: rule,
                windowStart: window.start, windowEnd: window.end
            )
        let key = PhoneStatusHistoryTimelineMemoKey(
            windowStart: window.start, windowEnd: window.end, asOf: data.asOf,
            policyVersion: data.assessment.policyVersion, isFixture: isFixture,
            fixtureVariant: fixtureVariant, isDemo: demo, ruleFingerprint: rule,
            realtime: realtime, backfillCount: signature?.count ?? 0,
            backfillDigest: signature?.digest ?? 0
        )
        let wasHit = historyTimelineMemo.wouldHit(key)
        let points = historyTimelineMemo.points(for: key) {
            let backfill: [PhoneStatusBackfillPoint]
            if isFixture {
                backfill = fixtureBackfillPoints(for: data)
            } else {
                // 只解码这个窗口内的行；窗口内容已由上面的签名完整覆盖。
                backfill = historyBackfillRows
                    .filter { $0.isDemo == demo && $0.ruleFingerprint == rule
                        && $0.targetAt >= window.start && $0.targetAt <= window.end && $0.targetAt <= data.asOf }
                    .map { PhoneStatusHistoryBackfillStore.point(from: $0) }
            }
            return PhoneStatusHistoryTimeline.merge(
                backfill: backfill.filter { $0.targetAt >= window.start && $0.targetAt <= window.end && $0.targetAt <= data.asOf },
                realtime: realtime
            )
        }
        if wasHit {
            PerformanceCounter011p.noteHistoryTimelineMemoHit()
        } else {
            PerformanceCounter011p.noteHistoryTimelineMemoBuild(decodedBackfillRows: isFixture ? 0 : (signature?.count ?? 0))
        }
        return points
    }

    /// 011j-3：状态首页待评与其他入口共用同一份留页自评；这里的关闭动作才解析旧提醒并回到状态页。
    private func pendingScreen(_ prompt: PhonePendingPrompt) -> some View {
        SelfRatingEditorView(
            prompt: prompt,
            idPrefix: "status.pending",
            navigationTitleText: navigationTitleText,
            allowsCancel: false,
            externalBusy: isSavingPending,
            externalNotice: notice,
            isPromptCurrent: {
                if isFixture || app.isDemo { return true }
                return integration.currentPendingPrompt()?.id == prompt.id
            },
            onSleep: { answerPendingSleep(prompt) },
            onSkip: { skipPending(prompt) },
            onClose: {
                pendingEditorPrompt = nil
                resolvedPromptIDs.insert(prompt.id)
                load()
            },
            onMotion: { confirmPendingMotion(prompt) },
            onManualEnd: { endPendingEpisodeManually(prompt) }
        )
        .onAppear {
            if pendingEditorPrompt == nil { pendingEditorPrompt = prompt }
        }
    }

    private func skipPending(_ prompt: PhonePendingPrompt) {
        guard !isSavingPending else { return }
        if !isFixture, !app.isDemo {
            isSavingPending = true
            defer { isSavingPending = false }
            guard integration.recordSkip(eventID: prompt.id, at: Date()) else {
                notice = "此提醒已处理或已失效。"
                return
            }
        }
        pendingEditorPrompt = nil
        resolvedPromptIDs.insert(prompt.id)
        load()
    }

    /// 011r-1：待评页「我正在运动」。保留原事件编号、原判定、峰值、结束时间；不填压力等级。
    private func confirmPendingMotion(_ prompt: PhonePendingPrompt) {
        guard !isSavingPending else { return }
        if isFixture || app.isDemo {
            pendingEditorPrompt = nil
            resolvedPromptIDs.insert(prompt.id)
            return
        }
        guard prompt.ratingContext == .deviationPrompt,
              integration.confirmMotion(eventID: prompt.id, at: Date()) else {
            notice = "此提醒已确认过运动或已失效。"
            return
        }
        pendingEditorPrompt = nil
        resolvedPromptIDs.insert(prompt.id)
        notice = "已记为正在运动：保留原判定，不填写压力等级；该事件后续提醒已停止。"
        load()
    }

    /// 011r-1：待评页「手动结束这次偏离」。只结束当前活动事件并停止其后续提醒。
    private func endPendingEpisodeManually(_ prompt: PhonePendingPrompt) {
        guard !isSavingPending else { return }
        if isFixture || app.isDemo {
            pendingEditorPrompt = nil
            resolvedPromptIDs.insert(prompt.id)
            return
        }
        guard prompt.ratingContext == .deviationPrompt,
              integration.state.tracker.activeEpisodeID == prompt.id,
              integration.endActiveEpisode(at: Date()) else {
            notice = "当前没有可手动结束的活动偏离事件。"
            return
        }
        pendingEditorPrompt = nil
        resolvedPromptIDs.insert(prompt.id)
        notice = "已手动结束这次偏离；已采集的数据与已保存的评分仍保留。"
        load()
    }

    /// 011r-1：首页当前活动偏离事件的「我正在运动」与「手动结束」入口（真实模式）。
    @ViewBuilder
    private func activeDeviationModule(_ data: PhoneStatusScreenData) -> some View {
        if let episode = data.activeEpisode {
            VStack(alignment: .leading, spacing: 8) {
                Text("当前偏离事件").font(.headline)
                    .accessibilityIdentifier("status.activeEpisode.title")
                Text("首次异常 \(PhoneStatusFormat.dateTime(episode.startedAt, calendar: data.calendar)) · 峰值 \(episode.peakScore.map { String(format: "%.1f", $0) } ?? "—") 分")
                    .font(.callout)
                if let confirmedAt = episode.motionConfirmedAt {
                    Text("已确认为运动（确认于 \(PhoneStatusFormat.dateTime(confirmedAt, calendar: data.calendar))）")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("status.activeEpisode.motionConfirmed")
                } else {
                    Text("尚未确认是否为运动")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("我正在运动") { confirmActiveEpisodeMotion(episodeID: episode.id) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("status.activeEpisode.motion")
                }
                Button("手动结束") { endActiveEpisodeManually() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("status.activeEpisode.end")
                Text("确认运动：保留原判定与事件，停止该事件后续提醒，并从日常基线排除运动区间；手动结束：结束当前偏离事件并停止其后续提醒。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).card()
        }
    }

    private func confirmActiveEpisodeMotion(episodeID: String) {
        guard !isSavingPending else { return }
        if isFixture || app.isDemo {
            notice = "演示模式只展示当前偏离事件的操作入口，不改写固定样例。"
            return
        }
        isSavingPending = true
        defer { isSavingPending = false }
        guard integration.confirmMotion(eventID: episodeID, at: Date()) else {
            notice = "这条偏离已确认过运动或已失效。"
            return
        }
        notice = "已记为正在运动：保留原判定，不填写压力等级；该事件后续提醒已停止。"
        load()
    }

    private func endActiveEpisodeManually() {
        guard !isSavingPending else { return }
        if isFixture || app.isDemo {
            notice = "演示模式只展示当前偏离事件的操作入口，不改写固定样例。"
            return
        }
        isSavingPending = true
        defer { isSavingPending = false }
        guard integration.endActiveEpisode(at: Date()) else {
            notice = "当前没有可手动结束的活动偏离事件。"
            return
        }
        notice = "已手动结束这次偏离；已采集的数据与已保存的评分仍保留。"
        load()
    }

    /// 011j-1：睡眠回答独立于五档自评；原提醒时刻取 prompt.dueAt，而不是点击时间。
    private func answerPendingSleep(_ prompt: PhonePendingPrompt) {
        guard !isSavingPending else { return }
        if let blocked = SnapshotWritePolicy.subjectiveRatingSaveBlockedReason(isExportingSnapshot: coordinator.isExportingSnapshot) {
            notice = blocked; return
        }
        isSavingPending = true
        defer { isSavingPending = false }
        if !isFixture, !app.isDemo, integration.currentPendingPrompt()?.id != prompt.id {
            notice = "此提醒已处理或已失效。"; return
        }
        let now = Date()
        do {
            let answer = try SubjectiveSleepAnswerRepository(context: modelContext, isDemo: app.isDemo).record(
                promptID: prompt.id, context: prompt.ratingContext, reminderAt: prompt.dueAt, at: now,
                promptEventID: prompt.id, promptIntentID: prompt.intentID
            )
            if !isFixture, !app.isDemo {
                guard integration.recordSleepingAtReminder(eventID: prompt.id, answerID: answer.id, at: now) else {
                    notice = "此提醒已处理或已失效。"; return
                }
            }
            pendingEditorPrompt = nil
            resolvedPromptIDs.insert(prompt.id)
            notice = "已记录：当时正在睡觉。没有生成压力评分。"
            load()
        } catch {
            notice = "保存失败：\(error.localizedDescription)"
        }
    }


    /// 011q-7：只有存在未处理待评时才显示这一入口；处理或被跳过就从首页移除，不保留空占位。
    private func pendingEntryModule(_ prompt: PhonePendingPrompt, data: PhoneStatusScreenData) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("待评提醒").font(.headline).accessibilityIdentifier("status.pending.title")
            Text(prompt.message).font(.callout)
            if let dueAt = prompt.dueAt {
                Text("提醒时间 \(PhoneStatusFormat.dateTime(dueAt, calendar: data.calendar))")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("原提醒时间未知")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("去待评") { pendingEditorPrompt = prompt }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("status.pending.enter")
            Text("选择后记录你的主观压力感受；也可以跳过。状态页不会自动打开这项待评。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).card()
    }

    private func load() {
        Task { await reload() }
    }

    /// 011q-9 / DEF-011-026：用户在计算期间再次点重算时只保留一个明确的排队请求；
    /// 普通状态重读不设置它，避免自动刷新互相触发无上限续算。
    @MainActor
    private func requestSnapshotRefreshFromUser() {
        snapshotAutoRetryCount = 0
        if isComputingSnapshot {
            pendingSnapshotRefresh = true
            return
        }
        Task { await reload(forceRecompute: true) }
    }

    /// 011q-9：下拉刷新或失败重试真实尝试同步（演示仅返回不调用 HealthKit 的结果），
    /// 等待本轮结束后再按当前输入/时刻重算；即使不能采集，仍按当前时间重判本地已有输入。
    /// 并发刷新只由最新请求发布结果；旧请求不得覆盖最新结果或清零进行中状态。
    @MainActor
    private func refreshFromUser() async {
        manualRefreshRequestID += 1
        let requestID = manualRefreshRequestID
        isUserRefreshRunning = true
        manualRefreshResult = nil
        let result = await coordinator.syncNow()
        if requestID == manualRefreshRequestID { manualRefreshResult = result }
        await reload(forceRecompute: true)
        if requestID == manualRefreshRequestID { isUserRefreshRunning = false }
    }

    private func manualRefreshTitle(_ result: ManualSyncResult) -> String {
        switch result.status {
        case .succeeded:
            return result.stored > 0
                ? "同步成功 · 新增或更新 \(result.stored) 条"
                : "同步成功 · 无新增（已处理 \(result.processed)/\(result.total) 个类型）"
        case .noReadableSamples: return "同步结束 · 未读到可读取样本"
        case .partialFailure: return "部分同步失败 · \(result.failed) 个类型失败，可重试"
        case .failed: return "同步失败，可重试"
        case .cancelled: return "同步已取消，可重试"
        case .notExecutable: return result.canRetry ? "本次无法同步，可重试" : "本次无法同步"
        case .demo: return "演示模式不调用 HealthKit"
        }
    }

    /// 011o P0：只读取当前模式的进程内快照做热返回，SwiftData 读取与基线/偏离重算放到后台。
    /// 同一模式的旧结果可在未完成时立即出现（随后被新结果覆盖）；模式切换以代次检查丢弃过期结果。
    @MainActor
    private func reload(forceRecompute: Bool = false) async {
        if forceRecompute { snapshotAutoRetryCount = 0 }
        loadGeneration += 1
        let generation = loadGeneration
        let probeStart = ProcessInfo.processInfo.systemUptime
        PerformanceProbe011p.event("def005.reload.begin", ["gen": generation])
        let demo = app.isDemo
        let now = Date()

        if isFixture {
            let next = PhoneStatusDataBuilder.fixture()
            guard generation == loadGeneration else { return }
            snapshotPresentation = nil
            isComputingSnapshot = false
            pendingSnapshotRefresh = false
            snapshotErrorMessage = nil
            statusHistory = fixtureHistory(for: next)
            evaluationHistory = []
            apply(next)
            return
        }

        if data == nil, let cached = PhoneStatusSnapshotCache.shared.snapshot(isDemo: demo) {
            apply(cached, cache: false)
        }

        guard let container = app.container else {
            loadError = "尚未配置本地数据库。"
            return
        }
        // 011p：先读持久化快照 + 输入指纹（只做 count / limit 1，不是 90 天全读）。
        // 已有画面时，切回标签页/回前台的重读是后台校正，不抢占主线程渲染的调度优先级。
        let loadPriority: TaskPriority = data == nil ? .userInitiated : .utility
        let loaded: Result<(PhoneStatusStoredSnapshot?, String, [PhoneStatusHistoryPoint], [PhoneStatusEvaluationJournalEntry]), Error> = await Task.detached(priority: loadPriority) {
            Result {
                let context = ModelContext(container)
                let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: demo)
                let stored = try PhoneStatusSnapshotStore.load(context: context, isDemo: demo)
                // 011q-10：图表只接实时完成点；旧快照/事后复算与失败/取消在可追溯评估列表单列。
                let history = try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: demo)
                let evaluations = try PhoneStatusEvaluationJournal.entries(context: context, isDemo: demo, policyVersion: nil)
                return (stored, stamp, history, evaluations)
            }
        }.value
        PerformanceProbe011p.event("def005.reload.loaded", [
            "gen": generation, "ms": (ProcessInfo.processInfo.systemUptime - probeStart) * 1000
        ])
        guard generation == loadGeneration, app.isDemo == demo else { return }
        switch loaded {
        case .failure(let error):
            if data == nil { loadError = "读取状态快照失败：\(error.localizedDescription)" }
            return
        case .success(let value):
            statusHistory = value.2
            evaluationHistory = value.3
            guard let stored = value.0 else {
                snapshotPresentation = nil
                snapshotErrorMessage = nil
                startSnapshotCompute(container: container, demo: demo)
                return
            }
            let exclusions: [BaselineExcludedInterval] = demo ? [] : integration.state.tracker.motionExclusions(asOf: now)
            let staleness = PhoneStatusSnapshotStore.staleness(
                stored: stored, now: now, currentInputStamp: value.1, confirmedExclusions: exclusions
            )
            // 011q-14：即使快照新鲜不重算，也复用已加载观测在后台补算历史（不阻塞画面）。
            PhoneStatusHistoryBackfillScheduler.enqueue(
                container: container, isDemo: demo, observations: stored.data.observations,
                exclusions: exclusions, calendar: stored.data.calendar, now: now
            )
            snapshotPresentation = PhoneStatusSnapshotPresentation(
                generatedAt: stored.generatedAt, dayKey: stored.dayKey, staleness: staleness,
                completedAt: stored.completedAt
            )
            apply(displayData(from: stored.data, demo: demo))
            if forceRecompute || staleness.needsRecompute {
                startSnapshotCompute(container: container, demo: demo)
            } else if !isComputingSnapshot {
                snapshotAutoRetryCount = 0
            }
        }
    }

    @MainActor
    private func displayData(from snapshot: PhoneStatusScreenData, demo: Bool) -> PhoneStatusScreenData {
        guard !demo else { return snapshot }
        return snapshot.withLiveState(
            episodes: integration.state.tracker.episodes,
            pendingPrompt: integration.currentPendingPrompt()
        )
    }

    /// 011p：后台补算不阻塞首屏；完成后写入快照并更新界面。已有计算在途时不重复启动。
    @MainActor
    private func startSnapshotCompute(container: ModelContainer, demo: Bool) {
        guard !isComputingSnapshot else {
            // 普通状态重读无需排队；明确的手动排队由 requestSnapshotRefreshFromUser 登记。
            return
        }
        isComputingSnapshot = true
        pendingSnapshotRefresh = false
        snapshotErrorMessage = nil
        let episodes: [DeviationEpisode]? = demo ? nil : integration.state.tracker.episodes
        let pending: PhonePendingPrompt? = demo ? nil : integration.currentPendingPrompt()
        let now = Date()
        let exclusions: [BaselineExcludedInterval] = demo ? [] : integration.state.tracker.motionExclusions(asOf: now)
        let probeStarted = ProcessInfo.processInfo.systemUptime
        PerformanceProbe011p.event("snapshotCompute.begin", ["isDemo": demo])
        Task {
            do {
                let stored = try await Task.detached(priority: .utility) {
                    try await PhoneStatusSnapshotService.computeAndStore(
                        container: container, isDemo: demo, now: now,
                        episodes: episodes, pendingPrompt: pending, confirmedExclusions: exclusions
                    )
                }.value
                PerformanceProbe011p.event("snapshotCompute.end", [
                    "isDemo": demo, "succeeded": true,
                    "ms": (ProcessInfo.processInfo.systemUptime - probeStarted) * 1000
                ])
                guard app.isDemo == demo else {
                    isComputingSnapshot = false
                    pendingSnapshotRefresh = false
                    await reload()
                    return
                }
                // 011q-3 review M1：先读入与新快照同一时刻的历史，再 apply/reconcile，避免用旧点集选择新窗口。
                let freshHistory: [PhoneStatusHistoryPoint]
                let freshEvaluations: [PhoneStatusEvaluationJournalEntry]
                do {
                    let fresh = try await Task.detached(priority: .utility) {
                        let context = ModelContext(container)
                        let history = try PhoneStatusSnapshotStore.realtimeHistory(context: context, isDemo: demo)
                        let evaluations = try PhoneStatusEvaluationJournal.entries(context: context, isDemo: demo, policyVersion: nil)
                        return (history, evaluations)
                    }.value
                    freshHistory = fresh.0
                    freshEvaluations = fresh.1
                } catch {
                    // 不用旧历史对新快照 reconcile；快照已保存，下一次下拉可从读取路径恢复。
                    isComputingSnapshot = false
                    pendingSnapshotRefresh = false
                    snapshotErrorMessage = "状态快照已保存，但历史判定读取失败；请重试或下拉刷新。"
                    return
                }
                guard app.isDemo == demo else {
                    isComputingSnapshot = false
                    pendingSnapshotRefresh = false
                    await reload()
                    return
                }
                // 011q-9：迟返回的结果不得直接标为新鲜。重新读取实际持久快照/输入指纹，并按当前时钟复核。
                let verified = try await Task.detached(priority: .utility) {
                    let context = ModelContext(container)
                    let current = try PhoneStatusSnapshotStore.load(context: context, isDemo: demo) ?? stored
                    let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: demo)
                    return (current, stamp)
                }.value
                guard app.isDemo == demo else {
                    isComputingSnapshot = false
                    pendingSnapshotRefresh = false
                    await reload()
                    return
                }
                let checkNow = Date()
                let checkExclusions: [BaselineExcludedInterval] = demo ? [] : integration.state.tracker.motionExclusions(asOf: checkNow)
                let verifiedStaleness = PhoneStatusSnapshotStore.staleness(
                    stored: verified.0, now: checkNow, currentInputStamp: verified.1,
                    calendar: verified.0.data.calendar, confirmedExclusions: checkExclusions
                )
                let hadQueuedUserRefresh = pendingSnapshotRefresh
                // 计算完成并以最新持久化数据/当前时钟复核后，本次结果即最新有效结果。
                // 使更早启动、尚未完成的普通 reload 失效，避免它再用旧内存快照覆盖。
                loadGeneration += 1
                statusHistory = freshHistory
                evaluationHistory = freshEvaluations
                isComputingSnapshot = false
                pendingSnapshotRefresh = false
                snapshotPresentation = PhoneStatusSnapshotPresentation(
                    generatedAt: verified.0.generatedAt, dayKey: verified.0.dayKey, staleness: verifiedStaleness,
                    completedAt: verified.0.completedAt
                )
                apply(displayData(from: verified.0.data, demo: demo))
                PerformanceProbe011p.event("snapshotCompute.applied", [
                    "isDemo": demo, "fresh": verifiedStaleness == .fresh,
                    "ms": (ProcessInfo.processInfo.systemUptime - probeStarted) * 1000
                ])
                // 011q-9 / DEF-011-026：只有明确的用户排队请求强制再算一轮；
                // 自动续算只因复核仍失效，并限制连续次数，持续写入时给明确可重试错误。
                if hadQueuedUserRefresh {
                    snapshotAutoRetryCount = 0
                    startSnapshotCompute(container: container, demo: demo)
                } else if verifiedStaleness.needsRecompute {
                    guard snapshotAutoRetryCount < Self.maximumAutomaticSnapshotRetries else {
                        snapshotErrorMessage = "状态数据在计算期间持续变化，已自动重算 \(Self.maximumAutomaticSnapshotRetries) 次仍未得到当前快照；旧快照仅供历史回看，请稍后点「立即重算状态快照」重试。"
                        return
                    }
                    snapshotAutoRetryCount += 1
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        guard !Task.isCancelled, app.isDemo == demo,
                              !isComputingSnapshot, !isFixture else { return }
                        startSnapshotCompute(container: container, demo: demo)
                    }
                } else {
                    snapshotAutoRetryCount = 0
                }
            } catch {
                PerformanceProbe011p.event("snapshotCompute.end", [
                    "isDemo": demo, "succeeded": false,
                    "ms": (ProcessInfo.processInfo.systemUptime - probeStarted) * 1000
                ])
                guard app.isDemo == demo else {
                    isComputingSnapshot = false
                    pendingSnapshotRefresh = false
                    await reload()
                    return
                }
                isComputingSnapshot = false
                pendingSnapshotRefresh = false
                snapshotErrorMessage = "状态快照重算失败：\(error.localizedDescription)。旧快照仅供历史回看，请重试。"
                if data == nil { loadError = "计算状态快照失败：\(error.localizedDescription)" }
            }
        }
    }

    @MainActor
    private func apply(_ next: PhoneStatusScreenData, cache: Bool = true) {
        // DEF-011-001：每次应用快照都携带最新双端轮次账本；账本变化时观察者会触发重读。
        var next = next
        if !app.isDemo { next.deviceRoundLedger = integration.state.deviceRoundLedger }
        let previousData = data
        let previousAsOf = data?.asOf
        let switchedLocalDay = previousData.map {
            $0.calendar.startOfDay(for: $0.asOf) != next.calendar.startOfDay(for: next.asOf)
        } ?? false
        let probeStart = ProcessInfo.processInfo.systemUptime
        PerformanceProbe011p.event("def005.apply.begin")
        data = next
        loadError = nil
        let previousTimelineAt = timelineAt
        // 跟随时点才随新快照前进；用户手动选过的历史时点不能被同页刷新冲回最新。
        let wasFollowingLatest = previousTimelineAt == nil || previousTimelineAt == previousAsOf
        if wasFollowingLatest {
            timelineAt = next.asOf
        } else if let previousTimelineAt, previousAsOf != next.asOf {
            let interval = curveRange.interval(
                asOf: next.asOf, calendar: next.calendar, wakeAnchor: next.wakeAnchorDate
            )
            timelineAt = min(max(previousTimelineAt, interval.start), interval.end)
        }
        // 011q-19：切日不能沿用昨天的选点、滚动位置所依赖的旧读数或手动状态；同日刷新保留手动选点并夹到如今可选范围。
        if switchedLocalDay {
            historySelectedAt = nil
            historySelectionIsManual = false
        }
        reconcileHistorySelection(for: next)
        if cache {
            PhoneStatusSnapshotCache.shared.store(next, isDemo: app.isDemo)
        }
        // 011q-9 / DEF-011-005：切回状态页、回前台或实时评估只会重读同一快照。
        // 派生曲线/时间线/动态基线全部未变时复用内存结果，不再每次重做 90 天预索引。
        let canReuseDerivedDisplay = Self.canReuseDerivedDisplay(
            previousData: previousData, next: next, hasRenderedData: renderedData != nil,
            renderedAsOf: displayState?.asOf, renderedRange: displayState?.range, range: curveRange,
            renderedHistoryRange: displayState?.historyRange, historyRange: historyRange
        )
        if !canReuseDerivedDisplay {
            scheduleDisplayStateBuild(for: next, range: curveRange, historyRange: historyRange)
        }
        PerformanceProbe011p.event("def005.apply.end", [
            "ms": (ProcessInfo.processInfo.systemUptime - probeStart) * 1000
        ])
    }

    /// 纯策略：仅输入快照和显示范围都没变且已有派生结果时才复用；其余情况仍后台重建。
    nonisolated static func canReuseDerivedDisplay(
        previousData: PhoneStatusScreenData?,
        next: PhoneStatusScreenData,
        hasRenderedData: Bool,
        renderedAsOf: Date?,
        renderedRange: PhoneCurveRange?,
        range: PhoneCurveRange,
        renderedHistoryRange: PhoneCurveRange? = nil,
        historyRange: PhoneCurveRange? = nil
    ) -> Bool {
        let requestedHistoryRange = historyRange ?? range
        let displayedHistoryRange = renderedHistoryRange ?? renderedRange
        return previousData == next && hasRenderedData
            && renderedAsOf == next.asOf && renderedRange == range
            && displayedHistoryRange == requestedHistoryRange
    }

    /// 011q-2：全量样本的曲线/时间线派生不再在 SwiftUI body 中按每个子视图重复执行。
    /// 仅当新的数据快照到达或曲线范围改变时后台重建；拖动滑块和打开明细不改这些输入。
    @MainActor
    private func scheduleDisplayStateBuild(
        for data: PhoneStatusScreenData, range: PhoneCurveRange, historyRange: PhoneCurveRange? = nil
    ) {
        let lowerRange = historyRange ?? range
        displayStateGeneration += 1
        let probeStart = ProcessInfo.processInfo.systemUptime
        PerformanceProbe011p.event("def005.displayState.begin", ["gen": displayStateGeneration])
        let generation = displayStateGeneration
        displayStateBuildTask?.cancel()
        let task = Task.detached(priority: .utility) {
            PhoneStatusDisplayState.buildIfNotCancelled(data: data, range: range, historyRange: lowerRange)
        }
        displayStateBuildTask = task
        Task { @MainActor in
            let built = await task.value
            guard generation == displayStateGeneration,
                  curveRange == range,
                  self.historyRange == lowerRange,
                  self.data?.asOf == data.asOf,
                  let built else { return }
            renderedData = data
            displayState = built
            PerformanceProbe011p.event("def005.displayState.built", [
                "gen": generation, "ms": (ProcessInfo.processInfo.systemUptime - probeStart) * 1000
            ])
        }
    }

    /// 仅固定样例使用的合成已记录状态；真实模式只显示实际保存过的历史。
    private func fixtureHistory(for data: PhoneStatusScreenData) -> [PhoneStatusHistoryPoint] {
        // 011q-3 UI 空态回归：只在固定样例下清空展示点，不改变真实历史存储或指标判定。
        if ProcessInfo.processInfo.arguments.contains("-UITestStatusEmptyHistory") { return [] }
        let samples: [(TimeInterval, DeviationStatus)] = [
            (-9_600, .similar), (-7_200, .mildDeviation), (-4_500, .abstained),
            (-2_100, .similar), (-480, .obviousDeviation), (-120, .mildDeviation)
        ]
        let policyVersion = data.assessment.policyVersion
        // 011q-3 review L5：确有点被过滤掉的场景（而非历史为空）也走真实可见窗口空态。
        if ProcessInfo.processInfo.arguments.contains("-UITestStatusOutOfRangeHistory") {
            let oldAsOf = data.asOf.addingTimeInterval(-36_000)
            return [PhoneStatusHistoryPoint(
                asOf: oldAsOf, recordedAt: oldAsOf.addingTimeInterval(90),
                status: .similar, policyVersion: policyVersion, source: .realtimeAssessment
            )]
        }
        var result = samples.enumerated().map { index, sample in
            let (offset, status) = sample
            let asOf = data.asOf.addingTimeInterval(offset)
            return PhoneStatusHistoryPoint(
                asOf: asOf, recordedAt: min(data.asOf, asOf.addingTimeInterval(90)),
                status: status, policyVersion: policyVersion,
                recordKey: "fixture-realtime-\(index)", source: .realtimeAssessment,
                evaluatedAt: asOf.addingTimeInterval(15), completedAt: asOf.addingTimeInterval(75),
                evidenceCount: status == .abstained ? 0 : 3
            )
        }
        result.append(PhoneStatusHistoryPoint(
            asOf: data.asOf, recordedAt: data.asOf,
            status: data.assessment.status, policyVersion: policyVersion,
            recordKey: "fixture-realtime-latest", source: .realtimeAssessment,
            evaluatedAt: data.asOf, completedAt: data.asOf, evidenceCount: 3
        ))
        return result
    }

    /// 011q-16 固定样例的只读补算点，仅用于模拟器验收合并趋势、同刻实时优先、证据不足断线与窗口切换。
    /// 不写入 SwiftData，也不代表真实用户数据。
    private func fixtureBackfillPoints(for data: PhoneStatusScreenData) -> [PhoneStatusBackfillPoint] {
        // 011q-3 的空态/范围外夹具只能验证“范围里没有历史点”，不能混入 011q-16 合并图用的补算点。
        if ProcessInfo.processInfo.arguments.contains("-UITestStatusEmptyHistory")
            || ProcessInfo.processInfo.arguments.contains("-UITestStatusOutOfRangeHistory") { return [] }
        let samples: [(TimeInterval, DeviationStatus)] = [
            (-18_000, .mildDeviation), (-17_700, .similar),
            (-10_500, .similar), (-10_200, .similar), (-9_900, .similar),
            (-9_600, .obviousDeviation), (-9_300, .mildDeviation), (-9_000, .mildDeviation),
            (-7_500, .mildDeviation), (-7_200, .obviousDeviation),
            (-6_900, .obviousDeviation), (-6_600, .obviousDeviation),
            (-4_200, .abstained), (-3_900, .similar), (-3_600, .similar),
            (-3_300, .mildDeviation), (-2_400, .similar), (-300, .mildDeviation)
        ]
        let rule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        return samples.enumerated().map { index, sample in
            let (offset, status) = sample
            let target = data.asOf.addingTimeInterval(offset)
            return PhoneStatusBackfillPoint(
                targetAt: target, computedAt: data.asOf.addingTimeInterval(120),
                statusRaw: status.rawValue, abstentionReasonRaw: nil, score: nil, bandRaw: nil,
                policyVersion: data.assessment.policyVersion, ruleFingerprint: rule,
                inputFingerprint: "fixture-backfill-\(index)",
                evidenceCount: status == .abstained ? 0 : 3,
                latestEvidenceAt: status == .abstained ? nil : target
            )
        }
    }
}

private func phoneStatusModule<Content: View>(_ title: String, id: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10) {
        Text(title).font(.headline).accessibilityIdentifier(id)
        content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .card()
}

private struct PhoneCurrentStatusCard: View {
    let data: PhoneStatusScreenData
    let displayState: PhoneStatusDisplayState
    @Binding var curveRange: PhoneCurveRange
    @Binding var selectedAt: Date
    let selection: PhoneSharedTimelineSelection
    var snapshotStaleness: PhoneStatusSnapshotStaleness? = nil

    private var assessment: DeviationAssessment { data.assessment }
    private var isHistorical: Bool { snapshotStaleness?.isHistorical == true }
    private var accent: Color {
        switch assessment.status {
        case .abstained: return .gray
        case .similar: return .green
        case .mildDeviation: return .orange
        case .obviousDeviation: return .red
        }
    }

    private var currentValueText: some View {
        Text(assessment.directionalDisplayName)
            .font(.title2.weight(.bold))
            .foregroundStyle(accent)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("status.current.value")
    }

    /// 011q-5：顶部结论旁另列综合偏离分。这里是无符号原分，不是方向条的有符号周期分。
    private var originalCompositeScore: some View {
        let value = PhoneStatusFormat.scoreNumber(assessment.scoreReport?.score)
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("综合偏离分")
                .font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
            Text("分")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((isHistorical ? "历史综合偏离分 " : "综合偏离分 ") + value + " 分")
        .accessibilityIdentifier("status.current.compositeScore")
    }

    var body: some View {
        phoneStatusModule(isHistorical ? "历史生理状态（旧快照，非当前可用）" : "当前生理状态", id: "status.module.current") {
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(accent).frame(width: 12, height: 12).padding(.top, 8)
                VStack(alignment: .leading, spacing: 4) {
                    if assessment.scoreReport != nil {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                currentValueText
                                Spacer(minLength: 8)
                                originalCompositeScore
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                currentValueText
                                originalCompositeScore
                            }
                        }
                    } else {
                        currentValueText
                    }
                    Text(summaryText).font(.callout)
                }
            }
            if let report = assessment.scoreReport,
               let notice = DeviationScoreExplanationText.hrvStaleNotice(report: report, calendar: data.calendar) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("status.current.hrvStaleWarning")
                    Text(notice.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("status.current.hrvStaleWarningDetail")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Text("这是按心率与 SDNN 判断的生理偏离，不是心理压力分数。心理压力以你在「自评」中保存的五档自评单独记录，两者不互相换算。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("status.current.scope")

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(isHistorical ? "历史对比（旧快照）" : "当前对比").font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("status.comparison.title")
                    Spacer(minLength: 8)
                    Text("快照 \(PhoneStatusFormat.dateTime(data.asOf, calendar: data.calendar))")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("status.comparison.snapshot")
                }
                if let report = assessment.scoreReport {
                    // 011q-5：同一快照分心率、SDNN 两组，每组三条周期行共用 −100 / 0 / +100 刻度。
                    PhoneScoreComparisonGroups(report: report, calendar: data.calendar, isHistorical: isHistorical)
                } else {
                    Text("旧版快照无三周期评分：不填零，不借用其他周期。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("status.comparison.legacyNote")
                    if assessment.heartRateLookbackViews.isEmpty {
                        Text("数据不足").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(assessment.heartRateLookbackViews, id: \.lookback) { view in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(view.lookback.displayName)
                                    .font(.caption.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                Text(PhoneStatusMetricCopy.comparisonResult(view))
                                    .font(.caption.weight(.medium))
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("status.comparison.row.\(view.lookback.rawValue)")
                        }
                    }
                }
            }

            Divider()
            Picker("心率曲线范围", selection: $curveRange) {
                ForEach(PhoneCurveRange.allCases) { range in Text(range.displayName).tag(range) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("status.rangePicker")
            let curve = displayState.curves[.heartRate]!
            Text("顶部结论固定，不随滑块重新判定；滑块只改变下方查看时点。")
                .font(.caption2).foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { selectedAt.timeIntervalSince1970 },
                    set: { selectedAt = Date(timeIntervalSince1970: $0) }
                ),
                in: curve.windowStart.timeIntervalSince1970...max(curve.windowEnd.timeIntervalSince1970, curve.windowStart.timeIntervalSince1970 + 1)
            )
                .accessibilityIdentifier("status.timeline.slider")
                .accessibilityLabel("趋势图所选时点")
            Text("查看 \(PhoneStatusFormat.time(selectedAt, calendar: data.calendar)) · 竖线所示时点 · 只使用该时点以前已到达的数据")
                .font(.caption.weight(.medium)).accessibilityIdentifier("status.timeline.selected")
            Text(curveCaption(for: curve))
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.curve.caption")
            ForEach(PhoneSharedTimeline.visibleMetrics, id: \.self) { metric in
                PhoneMetricDetailRow(data: data, displayState: displayState, metric: metric, selectedAt: selectedAt, selection: selection, snapshotStaleness: snapshotStaleness)
            }
            Divider()
            PhoneStatusDecisionProcessView(data: data)
        }
    }

    private func scorePeriodText(_ period: DeviationScorePeriod?) -> String {
        guard let period, let score = period.score else {
            let failures = period?.failures.map(\.displayName).joined(separator: "、") ?? ""
            return failures.isEmpty ? "数据不足" : "数据不足（\(failures)）"
        }
        return "\(PhoneStatusFormat.scoreBandText(period.band, direction: period.direction)) · \(PhoneStatusFormat.scoreNumber(score)) 分"
    }

    private var summaryText: String {
        if isHistorical {
            return "以下为旧快照在 \(PhoneStatusFormat.dateTime(data.asOf, calendar: data.calendar)) 的判定记录；样本、规则或采样已超出 4 小时窗口，正在重算或等待重试，暂不代表当前状态。"
        }
        if let report = assessment.scoreReport {
            switch report.band {
            case nil: return "当前证据不足以给出三档结论；不会沿用上次结果。"
            case .similar?: return "心率与 SDNN 的综合评分与平时相近。"
            case .mild?:
                return "心率与 SDNN 的综合评分出现轻微偏离\(scoreDirectionSuffix)。轻微偏离只展示，不触发提醒。"
            case .obvious?:
                return "心率与 SDNN 的综合评分出现明显偏离\(scoreDirectionSuffix)。这是当前已到达合格样本的判定，不推断持续，也不作医学结论。"
            }
        }
        switch assessment.status {
        case .abstained: return "当前证据不足以给出三档结论；不会沿用上次结果。"
        case .similar: return "参与判定的急性指标均与个人范围相近。"
        case .mildDeviation: return "出现轻微偏离\(directionSuffix)。轻微偏离只展示，不触发提醒。"
        case .obviousDeviation: return "出现明显偏离\(directionSuffix)。这是当前已到达合格样本的判定，不推断持续，也不作医学结论。"
        }
    }

    private var scoreDirectionSuffix: String {
        guard let direction = assessment.scoreReport?.direction, direction != .centered else { return "" }
        return "（\(direction.displayName)）"
    }

    private var directionSuffix: String {
        guard let band = assessment.band, band.direction != .within else { return "" }
        return "（\(band.direction.displayName)）"
    }

    private func curveCaption(for curve: PhoneMetricCurve) -> String {
        let start = PhoneStatusFormat.time(curve.windowStart, calendar: data.calendar)
        let end = PhoneStatusFormat.time(curve.windowEnd, calendar: data.calendar)
        let gap = curve.hasGap ? "有断线" : "没有断线"
        return "心率曲线 · 次/分 · \(start)–\(end) · \(gap)。超过 15 分钟无新样本即断线，不连线、不补零。"
    }
}

private struct PhoneMetricDetailRow: View {
    let data: PhoneStatusScreenData
    let displayState: PhoneStatusDisplayState
    let metric: BaselineMetric
    let selectedAt: Date
    let selection: PhoneSharedTimelineSelection
    var snapshotStaleness: PhoneStatusSnapshotStaleness? = nil
    @State private var expanded = false

    private var reading: PhoneTimelineMetricReading? {
        selection.reading(for: metric)
    }

    /// 011q-9 / DEF-011-025：旧快照或该指标此刻已超窗时，时间线读数只作历史回看。
    private var readingIsCurrent: Bool {
        guard snapshotStaleness?.isHistorical != true else { return false }
        if let report = data.assessment.scoreReport,
           let result = report.metricResults.first(where: { $0.metric == metric }) {
            let freshness = PhoneStatusCurrentFreshness.state(
                for: result, policy: report.policy, now: Date()
            )
            if freshness == .participatingBeyondWindow {
                // 超窗但仍计权的 HRV 只有其最新样本本身不再被读成“非当前”；
                // 不把时间线选中的旧样本一起加上当前有效说明。
                return reading?.at == result.latestSampledAt
            }
            return reading?.isFresh == true && freshness.isCurrent
        }
        // report 存在却找不到该指标结果时不可证实当前有效，按非当前回看显示。
        return data.assessment.scoreReport == nil && reading?.isFresh == true
    }

    /// 时间线“有效/已过期”是所选时点语义；旧快照/超窗时追加说明，避免被读成当前有效。
    private var readingCaption: String {
        let caption = PhoneStatusMetricCopy.readingCaption(
            selectedAt: selectedAt, reading: reading, calendar: data.calendar
        )
        guard !readingIsCurrent else { return caption }
        return caption + " · 仅所选时点，非当前有效"
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            let curve = displayState.curves[metric]!
            PhoneMetricCurveChart(
                curve: curve, height: 92, selectedAt: selectedAt, calendar: data.calendar,
                accessibilityID: "status.metricChart.\(metric.rawValue)", highlightedSampleAt: reading?.at,
                dynamicSeries: displayState.dynamicBaseline(for: metric),
                dynamicPrepared: displayState.dynamicPrepared,
                dataIdentity: displayState.identity,
                observations: data.observations, confirmedExclusions: data.confirmedExclusions,
                scoringLookbacks: data.assessment.scoreReport?.policy.effectiveScoringLookbacks ?? BaselineLookback.allCases
            )
            if let reading, reading.at < curve.windowStart {
                Text("所选合格样本在可视范围外，仍按上方读取值显示。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text("传感器曲线不代表心理压力分数；缺测断线不补零。")
                .font(.caption2).foregroundStyle(.secondary)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        metricTitle
                        Spacer(minLength: 8)
                        valueLabel
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        metricTitle
                        valueLabel
                    }
                }
                Text(readingCaption)
                    .font(.caption2)
                    .foregroundStyle(readingIsCurrent ? Color.secondary : Color.gray)
                    .accessibilityIdentifier("status.metricFreshness.\(metric.rawValue)")
            }
            .accessibilityIdentifier("status.metricRow.\(metric.rawValue)")
        }
        .accessibilityIdentifier("status.metricDisclosure.\(metric.rawValue)")
    }

    private var metricTitle: some View {
        Text(metric.displayName)
            .font(.callout.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var valueLabel: some View {
        Text(valueText)
            .font(.callout.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(readingIsCurrent ? Color.primary : Color.secondary)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("status.metricValue.\(metric.rawValue)")
    }

    private var valueText: String {
        guard let reading else { return "无读数" }
        return "\(PhoneStatusFormat.number(reading.value)) \(PhoneStatusFormat.unit(metric.canonicalUnit))"
    }
}

/// 基线与质量卡仍保留版本成熟度；指标图卡已按 011q-4 精简，不再展示。
private func phoneMaturity(_ phase: BaselineMaturityPhase?, source: BaselineMaturitySource?) -> String {
    guard let phase else { return "—" }
    let sourceText: String
    switch source {
    case .developerManual: sourceText = "人工"
    case .automatic: sourceText = "自动"
    case nil: sourceText = "—"
    }
    return "\(phase.displayName)（\(sourceText)）"
}

private struct PhoneMetricCurveChart: View {
    let curve: PhoneMetricCurve
    var height: CGFloat = 112
    var selectedAt: Date? = nil
    var calendar: Calendar = .current
    var accessibilityID: String = "status.curve.chart"
    var highlightedSampleAt: Date? = nil
    var dynamicSeries: PhoneDynamicBaselineSeries? = nil
    /// 同一显示状态生成的只读索引；非网格秒选点复用，不按邻近分钟取值。
    var dynamicPrepared: PhoneDynamicBaselinePrepared? = nil
    /// 011q-13：仅数据或范围重建后改变，选点/拖动保持同一身份。
    var dataIdentity: UUID
    var observations: [BaselineObservation] = []
    var confirmedExclusions: [BaselineExcludedInterval] = []
    /// 011r-5：只限制呈现与绘制，不缩短历史回看、成熟度或回放所需要的 90 天原料。
    var scoringLookbacks: [BaselineLookback] = BaselineLookback.allCases

    @State private var exactResult: ExactDynamicBaselineResult?
    @State private var staticDrawingCache = PhoneMetricChartStaticCache()

    private struct ExactDynamicBaselineResult: Equatable {
        let request: PhoneDynamicExactBaselineRequest
        let bucket: PhoneDynamicBaselineBucket
    }

    private var isDynamicMetric: Bool { curve.metric != .hrvRMSSD }

    private var clampedSelected: Date? {
        selectedAt.map { min(max($0, curve.windowStart), curve.windowEnd) }
    }

    /// 只有所选评估时刻与网格点的 evaluationAt 完全相同才复用网格桶；否则按实际所选时刻（含秒）精确评估。
    private var exactRequest: PhoneDynamicExactBaselineRequest? {
        guard isDynamicMetric, let series = dynamicSeries, let selected = clampedSelected else { return nil }
        if series.bucket(exactlyAt: selected) != nil { return nil }
        return PhoneDynamicExactBaselineRequest(
            dataIdentity: dataIdentity,
            selectedAt: selected,
            windowStart: series.windowStart,
            windowEnd: series.windowEnd,
            stepMinutes: series.stepMinutes
        )
    }

    private var selectedBucket: PhoneDynamicBaselineBucket? {
        guard isDynamicMetric, let series = dynamicSeries, let selected = clampedSelected else { return nil }
        if let bucket = series.bucket(exactlyAt: selected) { return bucket }
        guard let request = exactRequest, let result = exactResult,
              result.request == request, result.bucket.evaluationAt == request.selectedAt else { return nil }
        return result.bucket
    }

    private var isLoadingSelectedMinute: Bool {
        isDynamicMetric && dynamicSeries != nil && clampedSelected != nil && selectedBucket == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if curve.points.isEmpty {
                Text("所选范围内暂无 \(curve.metric.displayName) 观测。")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: dynamicSeries == nil ? height : 28, alignment: .center)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier(dynamicSeries == nil ? accessibilityID : accessibilityID + ".empty")
            }
            if !curve.points.isEmpty || dynamicSeries != nil {
                Canvas { context, size in
                    draw(context: &context, size: size)
                }
                .frame(height: height)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue(plotAccessibilityValue)
                .accessibilityIdentifier(accessibilityID)
                HStack {
                    Text(PhoneStatusFormat.time(curve.windowStart, calendar: calendar)).font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(PhoneStatusFormat.time(curve.windowEnd, calendar: calendar)).font(.caption2).foregroundStyle(.secondary)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        sampleLegend
                        timeLegend
                        windowLegend
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        sampleLegend
                        timeLegend
                        windowLegend
                    }
                }
                if let bandLegend = PhoneStatusMetricCopy.bandLegend(curve) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        bandLegendSwatch
                        Text(bandLegend)
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("status.metricLegend.band.\(curve.metric.rawValue)")
                    }
                }
            }
            baselineSection
        }
        .task(id: exactRequest) {
            await resolveExactBaseline()
        }
    }

    /// 011r-1：按所选滑块时刻显示三条动态参考线；不再展示整图固定快照基线。
    @ViewBuilder
    private var baselineSection: some View {
        let content = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: curve.metric, points: selectedBucket?.points,
            selectedAt: clampedSelected, calendar: calendar,
            isLoading: isLoadingSelectedMinute, scoringLookbacks: scoringLookbacks
        )
        VStack(alignment: .leading, spacing: 6) {
            if let message = content.message {
                Text(message)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(baselineMessageIdentifier(content.state))
            }
            if let selectedLine = content.selectedAtLine {
                Text(selectedLine)
                    .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status.metricBaseline.selected.\(curve.metric.rawValue)")
            }
            ForEach(content.lines) { line in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        baselineLineSwatch(PhoneStatusScorePresentation.baselineLineStyle(for: line.lookback))
                        Text(line.title)
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("status.metricBaseline.legend.\(curve.metric.rawValue).\(line.lookback.rawValue).title")
                    }
                    ForEach(line.details.indices, id: \.self) { index in
                        Text(line.details[index])
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 30)
                            .accessibilityIdentifier("status.metricBaseline.legend.\(curve.metric.rawValue).\(line.lookback.rawValue).detail.\(index)")
                    }
                }
            }
        }
    }

    private func baselineMessageIdentifier(_ state: PhoneDynamicBaselineLegendContent.State) -> String {
        switch state {
        case .unavailable: return "status.metricBaseline.unavailable.\(curve.metric.rawValue)"
        case .loading: return "status.metricBaseline.loading.\(curve.metric.rawValue)"
        case .noSelection: return "status.metricBaseline.noSelection.\(curve.metric.rawValue)"
        case .results: return "status.metricBaseline.results.\(curve.metric.rawValue)"
        }
    }

    private func baselineLineSwatch(_ style: PhoneMetricBaselineLineStyle) -> some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 4))
            path.addLine(to: CGPoint(x: 24, y: 4))
        }
        .stroke(style.color, style: StrokeStyle(lineWidth: 1.5, dash: style.dash))
        .frame(width: 24, height: 8)
        .accessibilityHidden(true)
    }

    private var sampleLegend: some View {
        HStack(spacing: 4) {
            Circle().fill(Color.orange).frame(width: 6, height: 6).accessibilityHidden(true)
            Text("采样")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.metricLegend.sample.\(curve.metric.rawValue)")
        }
    }

    private var timeLegend: some View {
        HStack(spacing: 4) {
            Rectangle().fill(Color.orange).frame(width: 1.5, height: 10).accessibilityHidden(true)
            Text("所选时间")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.metricLegend.time.\(curve.metric.rawValue)")
        }
    }

    private var windowLegend: some View {
        HStack(spacing: 4) {
            Rectangle().fill(Color.blue.opacity(0.14)).frame(width: 12, height: 8).accessibilityHidden(true)
            Text("前 4 小时")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.metricLegend.window.\(curve.metric.rawValue)")
        }
    }

    private var bandLegendSwatch: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 4))
            path.addLine(to: CGPoint(x: 16, y: 4))
        }
        .stroke(Color.indigo, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        .frame(width: 16, height: 8)
        .accessibilityHidden(true)
    }

    private var accessibilityLabel: String {
        let sampling = curve.hasGap ? "有断线，缺口不补" : "没有超过阈值的断线，缺口不补"
        var text = "\(curve.metric.displayName)曲线，\(curve.points.count) 个点，\(sampling)，橙点为采样"
        let hasTimedBaseline = curve.metric == .heartRate || curve.metric == .hrvSDNN
        if let selectedAt {
            let clamped = min(max(selectedAt, curve.windowStart), curve.windowEnd)
            if hasTimedBaseline {
                text += "，游标（竖线）指示当前所选时间"
            } else {
                text += "，游标（竖线）\(PhoneStatusFormat.time(clamped, calendar: calendar)) 为所选时间"
            }
        }
        text += "，前 4 小时为浅蓝底"
        if let bandLegend = PhoneStatusMetricCopy.bandLegend(curve) {
            text += "，虚线为\(bandLegend)"
        }
        if let highlightedSampleAt {
            text += "，选中点 \(PhoneStatusFormat.time(highlightedSampleAt, calendar: calendar))"
        }
        text += "。"
        let content = PhoneStatusScorePresentation.dynamicBaselineLegendContent(
            metric: curve.metric, points: selectedBucket?.points,
            selectedAt: clampedSelected, calendar: calendar,
            isLoading: isLoadingSelectedMinute, scoringLookbacks: scoringLookbacks
        )
        text += content.accessibilityText
        return text
    }

    /// 011q-13：只读暴露实际绘图所用的固定网格与纵轴，选点精确值不得混入。
    private var fixedPlotBuckets: [PhoneDynamicBaselineBucket] {
        isDynamicMetric ? (dynamicSeries?.buckets ?? []) : []
    }

    private var plotAccessibilityValue: String {
        let scale = PhoneMetricChartPlot.scale(curve: curve, buckets: fixedPlotBuckets)
        let locale = Locale(identifier: "en_US_POSIX")
        let lower = String(format: "%.2f", locale: locale, scale.lower)
        let upper = String(format: "%.2f", locale: locale, scale.lower + scale.span)
        return "固定网格 \(fixedPlotBuckets.count) 桶，纵轴 \(lower) 至 \(upper)"
    }

    @MainActor
    private func resolveExactBaseline() async {
        guard let request = exactRequest else { return }
        let debounce = UInt64(max(0, PhoneDynamicBaselineSeriesBuilder.selectionDebounceMilliseconds)) * 1_000_000
        try? await Task.sleep(nanoseconds: debounce)
        guard !Task.isCancelled else { return }
        let metric = curve.metric
        let observations = self.observations
        let calendar = self.calendar
        let exclusions = self.confirmedExclusions
        let selectedAt = request.selectedAt
        let prepared = self.dynamicPrepared
        let bucket = await Task.detached(priority: .utility) {
            let prepared = prepared ?? PhoneDynamicBaseline.prepare(
                observations: observations, calendar: calendar
            )
            return PhoneDynamicBaselineSeriesBuilder.evaluateExactBucket(
                metric: metric, at: selectedAt, observations: observations,
                calendar: calendar, confirmedExclusions: exclusions, prepared: prepared
            )
        }.value
        guard !Task.isCancelled, exactRequest == request, bucket.evaluationAt == selectedAt else { return }
        exactResult = ExactDynamicBaselineResult(request: request, bucket: bucket)
    }

    private func draw(context: inout GraphicsContext, size: CGSize) {
        let width = max(1, size.width - 12)
        let chartHeight = max(1, size.height - 16)
        let left = PhoneMetricChartPlot.leftInset, top = PhoneMetricChartPlot.topInset
        // 011q-13：曲线、断线与纵轴只读取固定网格。精确选点值仅用于下方图例/读屏和游标高亮。
        let plotBuckets = fixedPlotBuckets
                let staticKey = PhoneMetricChartStaticKey(
            dataIdentity: dataIdentity, width: size.width, height: size.height,
            windowStart: curve.windowStart, windowEnd: curve.windowEnd,
            bucketCount: plotBuckets.count, pointCount: curve.points.count,
            segmentCount: curve.segments.count
        )
        // 011q-20：固定网格的基线、采样路径和点只按数据身份/画布建一次；游标/高亮仍每次按选点绘制。
        let staticDrawing = staticDrawingCache.value(for: staticKey) {
            let scale = PhoneMetricChartPlot.scale(curve: curve, buckets: plotBuckets)
            let lower = scale.lower
            let span = scale.span
            let windowSeconds = max(1, curve.windowEnd.timeIntervalSince(curve.windowStart))
            func point(_ p: PhoneCurvePoint) -> CGPoint {
                let t = p.sampledAt.timeIntervalSince(curve.windowStart) / windowSeconds
                let v = (p.value - lower) / span
                return CGPoint(x: left + width * CGFloat(t), y: top + chartHeight * CGFloat(1 - v))
            }
            var baselines: [PhoneMetricChartStaticBaseline] = []
            for lookback in scoringLookbacks {
                for segment in PhoneMetricChartPlot.baselineSegments(
                    curve: curve, buckets: plotBuckets, lookback: lookback, scale: scale, size: size
                ) {
                    guard let first = segment.first else { continue }
                    var path = Path()
                    path.move(to: first)
                    for center in segment.dropFirst() { path.addLine(to: center) }
                    baselines.append(PhoneMetricChartStaticBaseline(lookback: lookback, path: path))
                }
            }
            var samples: [PhoneMetricChartStaticSamples] = []
            for segment in curve.segments where !segment.isEmpty {
                // 011q-20：只抽稀绘制代表点；原曲线数组、精确选点和断线分段语义不变。
                let rendered = PhoneMetricChartPlot.pixelBucketPoints(
                    segment, windowStart: curve.windowStart, windowEnd: curve.windowEnd,
                    plotWidth: width
                )
                var path = Path()
                path.move(to: point(rendered[0]))
                for p in rendered.dropFirst() { path.addLine(to: point(p)) }
                samples.append(PhoneMetricChartStaticSamples(path: path, dotCenters: rendered.map(point)))
            }
            return PhoneMetricChartStaticDrawing(scale: scale, baselines: baselines, sampleSegments: samples)
        }
        let scale = staticDrawing.scale
        let lower = scale.lower
        let span = scale.span
        let windowSeconds = max(1, curve.windowEnd.timeIntervalSince(curve.windowStart))
        func screenPoint(at time: Date, value: Double) -> CGPoint {
            let t = time.timeIntervalSince(curve.windowStart) / windowSeconds
            let v = (value - lower) / span
            return CGPoint(x: left + width * CGFloat(t), y: top + chartHeight * CGFloat(1 - v))
        }
        func point(_ p: PhoneCurvePoint) -> CGPoint {
            screenPoint(at: p.sampledAt, value: p.value)
        }
        if let selectedAt {
            let clamped = min(max(selectedAt, curve.windowStart), curve.windowEnd)
            let windowFrom = max(curve.windowStart, clamped.addingTimeInterval(-DeviationPolicy.candidateV1.acuteFreshnessSeconds))
            let windowTo = min(curve.windowEnd, clamped)
            if windowTo > windowFrom {
                let x = left + width * CGFloat(windowFrom.timeIntervalSince(curve.windowStart) / windowSeconds)
                let windowWidth = width * CGFloat(windowTo.timeIntervalSince(windowFrom) / windowSeconds)
                let rect = CGRect(x: x, y: top, width: max(1, windowWidth), height: chartHeight)
                context.fill(Path(rect), with: .color(.blue.opacity(0.13)))
            }
        }
        if let band = curve.personalBand {
            let yLow = top + chartHeight * CGFloat(1 - (band.range.lower - lower) / span)
            let yHigh = top + chartHeight * CGFloat(1 - (band.range.upper - lower) / span)
            for interval in band.intervals {
                let clippedStart = max(interval.start, curve.windowStart)
                let clippedEnd = min(interval.end, curve.windowEnd)
                guard clippedEnd > clippedStart else { continue }
                let x = left + width * CGFloat(clippedStart.timeIntervalSince(curve.windowStart) / windowSeconds)
                let bandWidth = width * CGFloat(clippedEnd.timeIntervalSince(clippedStart) / windowSeconds)
                let rect = CGRect(x: x, y: min(yLow, yHigh), width: max(1, bandWidth), height: abs(yHigh - yLow))
                context.fill(Path(rect), with: .color(.indigo.opacity(0.05)))
                var boundary = Path()
                boundary.move(to: CGPoint(x: x, y: yLow))
                boundary.addLine(to: CGPoint(x: x + bandWidth, y: yLow))
                boundary.move(to: CGPoint(x: x, y: yHigh))
                boundary.addLine(to: CGPoint(x: x + bandWidth, y: yHigh))
                context.stroke(boundary, with: .color(.indigo.opacity(0.85)), style: StrokeStyle(lineWidth: 1.25, dash: [4, 3]))
            }
        }
        // 三条动态基线按 lookback 分别连成折线；可用点之间连线，任一点无可用中位即断开，不跨缺口、不补零。
        // 同值时三条折线及其图例标签全部保留，不做数值错开。
        for line in staticDrawing.baselines {
            let style = PhoneStatusScorePresentation.baselineLineStyle(for: line.lookback)
            context.stroke(line.path, with: .color(style.color), style: StrokeStyle(lineWidth: 1.25, dash: style.dash))
        }
        for segment in staticDrawing.sampleSegments {
            context.stroke(segment.path, with: .color(.orange), lineWidth: 2)
            for center in segment.dotCenters {
                context.fill(Path(ellipseIn: CGRect(x: center.x - 2, y: center.y - 2, width: 4, height: 4)), with: .color(.orange))
            }
        }
        if let highlightedSampleAt {
            for p in curve.points where abs(p.sampledAt.timeIntervalSince(highlightedSampleAt)) < 0.5 {
                let center = point(p)
                let dot = CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)
                context.fill(Path(ellipseIn: dot), with: .color(.orange))
                context.stroke(Path(ellipseIn: dot), with: .color(.white), lineWidth: 1.5)
            }
        }
        if let selectedAt {
            let clamped = min(max(selectedAt, curve.windowStart), curve.windowEnd)
            let x = left + width * CGFloat(clamped.timeIntervalSince(curve.windowStart) / windowSeconds)
            var cursor = Path()
            cursor.move(to: CGPoint(x: x, y: top))
            cursor.addLine(to: CGPoint(x: x, y: top + chartHeight))
            context.stroke(cursor, with: .color(.orange), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            context.fill(Path(ellipseIn: CGRect(x: x - 3, y: top - 3, width: 6, height: 6)), with: .color(.orange))
        }
    }
}

private struct PhoneHistoryStatusCard: View {
    let data: PhoneStatusScreenData
    let points: [PhoneStatusTimelinePoint]
    let evaluationHistory: [PhoneStatusEvaluationJournalEntry]
    let dataIdentity: UUID
    let window: DateInterval
    let dayContext: PhoneHistoryDayContext
    @Binding var selectedAt: Date

    private var journalOverview: PhoneStatusHistoryJournalOverview {
        // 与上方历史图同范围、同规则版本；不能用全时段全版本计数解释当前所选范围。
        let visible = PhoneHistorySelectionLogic.visibleJournalEntries(
            evaluationHistory, policyVersion: data.assessment.policyVersion, window: window
        )
        return PhoneStatusHistoryJournalOverview.make(entries: visible)
    }

    var body: some View {
        // 011q-20：每次 body 只计算一次日志概览，供空态、图表空文案和摘要共同复用；
        // 拖动游标、展开或滚动引发 body 重算时不再重复过滤/分组整段实时评估日志。
        let journalOverview = journalOverview
        let zoomWindow = PhoneHistorySelectionLogic.zoomWindow(centeredAt: selectedAt)
        let zoomPoints = PhoneHistorySelectionLogic.points(in: zoomWindow, from: points)
        phoneStatusModule("历史状态与时间线", id: "status.module.history") {
            Text("固定查看所选日期的全天 00:00–24:00，今天只可看到当前时刻；未来与所选自然日以外的部分留白。下方只有一个滑块：拖动会同步两图的游标、所选详情和下方两小时放大图的中心。上卡的指标范围、读数与顶部当前状态不随这里选点改变。")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.history.dayExplanation")
            if points.isEmpty {
                Text(journalOverview.recent.isEmpty ? "所选日期没有已记录的状态。" : PhoneStatusHistoryJournalText.chartEmptyText(overview: journalOverview))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("status.history.empty")
            }
            Text("全天总览 · 00:00–24:00")
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("status.history.overviewRange")
            PhoneHistoryStatusChart(
                role: .overview, points: points, window: window, dayWindow: window,
                selectableEnd: dayContext.selectableEnd, selectedAt: selectedAt,
                calendar: data.calendar, dataIdentity: dataIdentity
            )
            PhoneHistorySelectionControl(
                calendar: data.calendar, window: window, selectableEnd: dayContext.selectableEnd,
                selectedAt: $selectedAt
            )
            Text("局部放大 · \(PhoneStatusFormat.time(zoomWindow.start, calendar: data.calendar))–\(PhoneStatusFormat.time(zoomWindow.end, calendar: data.calendar))（所选时点前后各 1 小时）")
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("status.history.zoomRange")
            PhoneHistoryStatusChart(
                role: .zoom, points: zoomPoints, window: zoomWindow, dayWindow: window,
                selectableEnd: dayContext.selectableEnd, selectedAt: selectedAt,
                calendar: data.calendar, dataIdentity: dataIdentity
            )
            PhoneHistoryStatusLegend()
            if let record = PhoneHistorySelectionLogic.matchingPoint(at: selectedAt, in: points) {
                Text(PhoneStatusHistoryJournalText.selectedPointDetail(record, calendar: data.calendar))
                    .font(.caption.weight(.medium))
                    .accessibilityIdentifier("status.history.selected")
            } else {
                Text("该时点无记录：所选时点没有已记录判定，不沿用邻近记录、不吸附、不插值，也不由指标反推补写。")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("status.history.selected")
            }
            Divider()
            journalSection(journalOverview)
        }
    }

    /// 011q-10：实时评估的可追溯来源摘要保留；011q-16 起不再单列最近评估记录。
    private func journalSection(_ overview: PhoneStatusHistoryJournalOverview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("实时评估历史（可追溯）")
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("status.history.journal")
            Text(overview.summaryText)
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.history.journalSummary")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 011q-19：两图共用这唯一的全天选点滑块；空日也可选并居中，所选范围只到今天的当前时刻。
private struct PhoneHistorySelectionControl: View {
    let calendar: Calendar
    let window: DateInterval
    let selectableEnd: Date
    @Binding var selectedAt: Date

    private var span: TimeInterval { max(0, selectableEnd.timeIntervalSince(window.start)) }
    private var sliderUpper: TimeInterval { max(span, 1) }
    private var clampedSelection: Date { min(max(selectedAt, window.start), selectableEnd) }
    private var selectionText: String {
        PhoneHistorySelectionLogic.daySelectionText(for: clampedSelection, in: window, calendar: calendar)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("历史状态选点").font(.caption.weight(.semibold))
                Spacer(minLength: 8)
                Text("所选时间：\(selectionText)")
                    .font(.caption.weight(.medium))
                    .accessibilityIdentifier("status.history.selectedTime")
            }
            Slider(
                value: Binding(
                    get: { min(max(clampedSelection.timeIntervalSince(window.start), 0), span) },
                    set: { newOffset in
                        selectedAt = window.start.addingTimeInterval(min(max(newOffset, 0), span))
                    }
                ),
                in: 0...sliderUpper
            )
                .accessibilityIdentifier("status.history.slider")
                .accessibilityLabel("历史状态选点")
                .accessibilityValue(selectionText)
        }
    }
}

private struct PhoneHistoryStatusLegend: View {
    private let lanes: [DeviationStatus] = [.similar, .mildDeviation, .obviousDeviation]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                ForEach(lanes, id: \.rawValue) { status in
                    HStack(spacing: 3) {
                        Circle().fill(phoneHistoryColor(status)).frame(width: 7, height: 7)
                        Text(status.displayName).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Text("两图共用同一批已保存判定与这份颜色图例：实时优先，实时不足时展示只读历史补算；按终点状态着色，证据不足与缺测不画灰点、不连线、不插值。主动自评不画入趋势图，仍在自评与反馈记录和导出中独立保留；自评不改变这里的判定、范围或采样。")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.history.legend")
        }
    }
}

private func phoneHistoryColor(_ status: DeviationStatus) -> Color {
    switch status {
    case .abstained: return .gray
    case .similar: return .green
    case .mildDeviation: return .orange
    case .obviousDeviation: return .red
    }
}

private struct PhoneHistoryStatusChart: View {
    enum Role {
        case overview
        case zoom
    }
    let role: Role
    let points: [PhoneStatusTimelinePoint]
    /// 全日本图就是 00:00–24:00；放大图则始终是选中时点 ±1 小时的完整两小时横轴。
    let window: DateInterval
    let dayWindow: DateInterval
    let selectableEnd: Date
    let selectedAt: Date
    let calendar: Calendar
    let dataIdentity: UUID
    @State private var staticCache = PhoneHistoryChartStaticCache()
    private let lanes: [DeviationStatus] = [.obviousDeviation, .mildDeviation, .similar]

    private var identifier: String {
        switch role {
        case .overview: return "status.history.chart"
        case .zoom: return "status.history.zoomChart"
        }
    }

    var body: some View {
        // 011q-19：未来与所选自然日以外留白，先裁出实际可见的已记录点；不把界限外的点挤进图。
        let visibleEnd = min(window.end, selectableEnd)
        let visiblePoints = points.filter { $0.asOf >= window.start && $0.asOf <= visibleEnd }
        // 011q-20：读数摘要按数据身份/窗口缓存；选点或滚动造成的重复 body 不再扫描整列点。
        let summary = staticCache.summary(for: PhoneHistoryChartSummaryKey(
            dataIdentity: dataIdentity, windowStart: window.start,
            windowEnd: window.end, pointCount: visiblePoints.count
        )) {
            let valid = PhoneStatusHistoryTrend.validPoints(in: visiblePoints)
            return PhoneHistoryChartSummary(
                validCount: valid.count,
                abstainedCount: visiblePoints.filter { $0.status == .abstained }.count,
                latestStatus: valid.last?.status, latestAsOf: valid.last?.asOf
            )
        }
        Canvas { context, size in
            // 011q-16：仅三条有效状态轨道；缺口与证据不足不占灰色轨道，不画灰点灰线。
            let left: CGFloat = 56, right: CGFloat = 6, top: CGFloat = 8, bottom: CGFloat = 24
            let width = max(1, size.width - left - right)
            let height = max(1, size.height - top - bottom)
            let laneHeight = height / CGFloat(lanes.count)
            let windowSeconds = max(1, window.end.timeIntervalSince(window.start))
            func xPosition(_ date: Date) -> CGFloat {
                left + width * CGFloat(date.timeIntervalSince(window.start) / windowSeconds)
            }
            func laneY(_ status: DeviationStatus) -> CGFloat? {
                guard let index = lanes.firstIndex(of: status) else { return nil }
                return top + laneHeight * (CGFloat(index) + 0.5)
            }
            let plotStart = max(window.start, dayWindow.start)
            let plotEnd = min(visibleEnd, dayWindow.end)
            let hasPlot = plotEnd > plotStart
            for (index, lane) in lanes.enumerated() {
                let y = top + laneHeight * (CGFloat(index) + 0.5)
                if hasPlot {
                    var guide = Path()
                    guide.move(to: CGPoint(x: xPosition(plotStart), y: y))
                    guide.addLine(to: CGPoint(x: xPosition(plotEnd), y: y))
                    context.stroke(guide, with: .color(.secondary.opacity(0.22)), lineWidth: 0.5)
                }
                context.draw(Text(lane.displayName).font(.caption2), at: CGPoint(x: 4, y: y), anchor: .leading)
            }
            // 011q-20：状态点与相邻连线只随数据/窗口/画布改变；选点拖动只重画游标和高亮环。
            let staticKey = PhoneHistoryChartStaticKey(
                dataIdentity: dataIdentity, width: size.width, height: size.height,
                windowStart: window.start, windowEnd: window.end, pointCount: visiblePoints.count
            )
            let staticDrawing = staticCache.value(for: staticKey) {
                let validPoints = PhoneStatusHistoryTrend.validPoints(in: visiblePoints)
                var links: [PhoneHistoryChartStaticLink] = []
                for segment in PhoneStatusHistoryTrend.segments(in: visiblePoints) {
                    guard let fromY = laneY(segment.from.status), let toY = laneY(segment.to.status) else { continue }
                    links.append(PhoneHistoryChartStaticLink(
                        from: CGPoint(x: xPosition(segment.from.asOf), y: fromY),
                        to: CGPoint(x: xPosition(segment.to.asOf), y: toY),
                        status: segment.status
                    ))
                }
                var dots: [PhoneHistoryChartStaticDot] = []
                for point in validPoints {
                    guard let y = laneY(point.status) else { continue }
                    dots.append(PhoneHistoryChartStaticDot(
                        asOf: point.asOf, x: xPosition(point.asOf), y: y, status: point.status
                    ))
                }
                return PhoneHistoryChartStaticDrawing(
                    dots: dots, links: links, validCount: validPoints.count,
                    abstainedCount: visiblePoints.filter { $0.status == .abstained }.count,
                    latestStatus: validPoints.last?.status, latestAsOf: validPoints.last?.asOf
                )
            }
            for link in staticDrawing.links {
                var line = Path()
                line.move(to: link.from)
                line.addLine(to: link.to)
                context.stroke(line, with: .color(phoneHistoryColor(link.status)), lineWidth: 1.6)
            }
            for dot in staticDrawing.dots {
                let rect = CGRect(x: dot.x - 4, y: dot.y - 4, width: 8, height: 8)
                context.fill(Path(ellipseIn: rect), with: .color(phoneHistoryColor(dot.status)))
                if abs(dot.asOf.timeIntervalSince(selectedAt)) < 1 {
                    context.stroke(Path(ellipseIn: rect.insetBy(dx: -2, dy: -2)), with: .color(.orange), lineWidth: 1.5)
                }
            }
            let clampedSelection = min(max(selectedAt, window.start), visibleEnd)
            if clampedSelection >= window.start, clampedSelection <= window.end {
                let cursorX = xPosition(clampedSelection)
                var cursor = Path()
                cursor.move(to: CGPoint(x: cursorX, y: top))
                cursor.addLine(to: CGPoint(x: cursorX, y: top + height))
                context.stroke(cursor, with: .color(.orange), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                context.fill(Path(ellipseIn: CGRect(x: cursorX - 3, y: top - 3, width: 6, height: 6)), with: .color(.orange))
            }

            // 011q-19：起止与中点仍只画三个刻度；全天总览的右端明确写作 24:00。
            let axisY = size.height - 18
            var axis = Path()
            axis.move(to: CGPoint(x: left, y: top + height + 3))
            axis.addLine(to: CGPoint(x: left + width, y: top + height + 3))
            context.stroke(axis, with: .color(.secondary.opacity(0.35)), lineWidth: 0.6)
            let midpoint = window.start.addingTimeInterval(windowSeconds / 2)
            context.draw(Text(axisLabel(window.start)).font(.system(size: 8)), at: CGPoint(x: left, y: axisY), anchor: .center)
            context.draw(Text(axisLabel(midpoint)).font(.system(size: 8)), at: CGPoint(x: left + width / 2, y: axisY), anchor: .center)
            context.draw(Text(axisLabel(window.end)).font(.system(size: 8)), at: CGPoint(x: left + width, y: axisY), anchor: .center)
        }
        .frame(height: 150)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(historyLabel(summary))
        .accessibilityIdentifier(identifier)
    }

    private func axisLabel(_ date: Date) -> String {
        switch role {
        case .overview:
            // end 是所选日的次日 00:00，按日界惯例显示为当日 24:00。
            if abs(date.timeIntervalSince(window.end)) < 0.5 { return "24:00" }
            return PhoneStatusFormat.time(date, calendar: calendar)
        case .zoom:
            return PhoneStatusFormat.time(date, calendar: calendar)
        }
    }

    private func historyLabel(_ summary: PhoneHistoryChartSummary) -> String {
        var text: String
        switch role {
        case .overview:
            text = "历史状态全天总览，本地日 00:00–24:00，所选日期的自然日；今天止于当前时刻，未来及日期外留白。"
        case .zoom:
            let start = PhoneStatusFormat.time(window.start, calendar: calendar)
            let end = PhoneStatusFormat.time(window.end, calendar: calendar)
            text = "历史状态两小时放大图，横轴固定为 \(start)–\(end)，中心是所选时点；所选日期外与今天未来时段留白。"
        }
        text += "共有 \(summary.validCount) 个有效状态点，实时与只读补算合并，按终点状态着色；相邻有效点连线，证据不足与缺测断线，不画灰点灰线、不插值。"
        if summary.abstainedCount > 0 { text += "另有 \(summary.abstainedCount) 个证据不足时点，仅断线不显示。" }
        if let latestStatus = summary.latestStatus, let latestAsOf = summary.latestAsOf {
            text += "本图最新 \(latestStatus.displayName) \(historyLabelTime(latestAsOf))。"
        }
        let clamped = min(max(selectedAt, window.start), window.end)
        text += "游标 \(historyLabelTime(clamped))。"
        switch role {
        case .overview: text += "与下方两小时放大图共用同一批合并历史、图例和断线规则。"
        case .zoom: text += "与上方全天总览共用同一批合并历史、图例和断线规则。"
        }
        return text
    }

    private func historyLabelTime(_ date: Date) -> String {
        switch role {
        case .overview:
            if abs(date.timeIntervalSince(window.end)) < 0.5 { return "24:00" }
        case .zoom:
            break
        }
        if calendar.isDate(date, inSameDayAs: window.start) {
            return PhoneStatusFormat.time(date, calendar: calendar)
        }
        return PhoneStatusFormat.dateTime(date, calendar: calendar)
    }
}

private struct PhonePeriodStatisticsCard: View {
    let data: PhoneStatusScreenData
    @State private var period: PhoneStatusPeriod = .today

    var body: some View {
        phoneStatusModule("今日概览", id: "status.module.today") {
            Picker("统计周期", selection: $period) {
                ForEach(PhoneStatusPeriod.allCases) { p in Text(p.displayName).tag(p) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("status.periodPicker")
            let stats = data.statistics(for: period)
            Text("\(period.displayName) · \(PhoneStatusFormat.dateTime(stats.windowStart, calendar: data.calendar))–\(PhoneStatusFormat.time(stats.windowEnd, calendar: data.calendar))")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.period.window")
            statLine("偏离次数", "\(stats.deviationEpisodeCount) 次")
            statLine("事件跨度", PhoneStatusFormat.duration(stats.deviationDurationSeconds))
            statLine("有效偏离时长", PhoneStatusFormat.duration(stats.deviationEffectiveDurationSeconds))
            statLine("证据中断时长", PhoneStatusFormat.duration(stats.deviationInterruptionDurationSeconds))
            Text("事件跨度包含证据中断；有效偏离时长为明显偏离档有效监测秒数；证据中断单列，不计入有效偏离或正常时长。")
                .font(.caption2).foregroundStyle(.secondary)
            statLine("有效监测", "\(PhoneStatusFormat.duration(stats.validMonitoredSeconds)) · 覆盖率 \(PhoneStatusFormat.percent(stats.coverageFraction))")
            statLine("缺测", "\(PhoneStatusFormat.duration(stats.missingSeconds))（单列，不参与三档比例）")
            statLine("基线不足 / 证据不足", PhoneStatusFormat.duration(stats.abstainedSeconds))
            VStack(alignment: .leading, spacing: 3) {
                Text("三档占有效监测时间").font(.caption).foregroundStyle(.secondary)
                ForEach(PhoneStatusStatisticsBuilder.monitoringStatuses, id: \.self) { status in
                    Text("\(status.displayName)：\(PhoneStatusFormat.shareFraction(stats.fraction(for: status))) · \(PhoneStatusFormat.duration(stats.seconds(for: status)))")
                        .font(.caption)
                }
                Text("分母是有效监测秒数；缺测和证据不足不计入分母。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Divider()
            statLine("可评分自评", "\(stats.ratingCount) 次 · 完成率 \(PhoneStatusFormat.fraction(stats.completionFraction))（\(stats.completedPromptCount)/\(stats.promptCount)）")
            Text("可评分完成率的分母已排除睡眠回答。")
                .font(.caption2).foregroundStyle(.secondary)
            Text("睡眠回答 \(stats.sleepAnswerCount) 次｜单列，不生成压力评分")
                .font(.caption)
                .accessibilityIdentifier("status.statistics.sleepAnswers")
            Text("心理压力：\(distributionText(stats.ratingCounts, type: SubjectiveRatingLevel.self, label: { $0.displayName }))").font(.caption)
            Text("身体疲劳：\(distributionText(stats.physicalFatigueCounts, type: SubjectiveRatingLevel.self, label: { $0.displayName }))").font(.caption)
            Text("精神疲劳：\(distributionText(stats.mentalFatigueCounts, type: SubjectiveRatingLevel.self, label: { $0.displayName }))").font(.caption)
            Text("确认因素：\(factorText(stats.confirmedFactorCounts))").font(.caption)
            statLine("基线变化", "\(stats.baselineChangeCount) 次")
        }
    }

    private func statLine(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption.weight(.medium)).multilineTextAlignment(.trailing)
        }
    }

    private func distributionText<T: Hashable & RawRepresentable>(_ counts: [T: Int], type: T.Type, label: (T) -> String) -> String {
        let parts = counts.filter { $0.value > 0 }.map { "\(label($0.key)) \($0.value)" }
        return parts.isEmpty ? "暂无" : parts.joined(separator: " · ")
    }

    private func factorText(_ counts: [SubjectiveFactorKind: Int]) -> String {
        let sorted = counts.filter { $0.value > 0 }.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.rawValue < $1.key.rawValue
        }.prefix(8)
        return sorted.isEmpty ? "暂无已确认因素" : sorted.map { "\($0.key.displayName) \($0.value)" }.joined(separator: " · ")
    }
}

private struct PhoneBodyBackgroundCard: View {
    let data: PhoneStatusScreenData
    let displayState: PhoneStatusDisplayState
    private let metrics: [BaselineMetric] = [.restingHeartRate, .sleepWristTemperature, .oxygenSaturation, .sleepDuration, .sleepContinuity]

    var body: some View {
        phoneStatusModule("身体背景", id: "status.module.background") {
             Text("日级背景只标日期，不参与 4 小时急性判定；异常或缺失独立展示，不用来填急性缺口。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(metrics, id: \.self) { metric in
                let latest = displayState.latestObservation(for: metric)
                let version = data.primaryVersion(for: metric)
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(metric.displayName).font(.callout.weight(.medium))
                        Text(latest.map { PhoneStatusFormat.dateTime($0.sampledAt, calendar: data.calendar) } ?? "暂无数据")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(latest.map { "\(PhoneStatusFormat.number($0.value)) \(PhoneStatusFormat.unit(metric.canonicalUnit))" } ?? "—")
                            .font(.callout)
                        Text(version.map { "\($0.effectiveMaturityPhase.displayName) · \(PhoneStatusFormat.number($0.distribution.p10))–\(PhoneStatusFormat.number($0.distribution.p90))" } ?? "没有成熟基线")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct PhoneLongTermTrendCard: View {
    let data: PhoneStatusScreenData

    var body: some View {
        phoneStatusModule("长期趋势", id: "status.module.trend") {
            if let report = data.assessment.scoreReport {
                if report.policy.usesShortTermChangeScoring {
                    Text("现行双基线覆盖心率与 SDNN 的 7 天（60%）和 30 天（40%）同时段基线，只取截至昨日（D）的完整本地自然日，不含今日；仅一个周期有效时按 100% 计。短期变化不是基线：心率看此前 30 分钟内至少 3 个有效 5 分钟格，SDNN 看此前 4 小时内至少 1 条独立样本。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(DeviationScoreMetric.judgmentMetrics, id: \.self) { metric in
                        if let result = report.metricResult(for: metric) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(metric.displayName).font(.callout.weight(.medium))
                                Text(report.policy.effectiveScoringLookbacks.compactMap { lookback -> String? in
                                    guard let period = result.period(lookback) else { return nil }
                                    let value = period.score.map { "\(PhoneStatusFormat.scoreNumber($0)) 分" } ?? "数据不足"
                                    let band = period.score == nil ? "" : " · \(PhoneStatusFormat.scoreBandText(period.band, direction: period.direction))"
                                    return "\(PhoneStatusFormat.scoreLookbackName(lookback))：\(value)\(band)"
                                }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text("短期变化：\(PhoneStatusScorePresentation.shortTermResultText(metricResult: result)) · 最终分 \(PhoneStatusFormat.scoreNumber(result.effectiveScore)) 分")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    Text("六条动态基线覆盖心率与 SDNN 的 7/30/90 天周期，只取截至昨日（D）的完整本地自然日，不含今日；可用周期按实际权重归一合成综合评分。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(DeviationScoreMetric.judgmentMetrics, id: \.self) { metric in
                        if let result = report.metricResult(for: metric) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(metric.displayName).font(.callout.weight(.medium))
                                Text(BaselineLookback.allCases.compactMap { lookback -> String? in
                                    guard let period = result.period(lookback) else { return nil }
                                    let value = period.score.map { "\(PhoneStatusFormat.scoreNumber($0)) 分" } ?? "数据不足"
                                    let band = period.score == nil ? "" : " · \(PhoneStatusFormat.scoreBandText(period.band, direction: period.direction))"
                                    return "\(PhoneStatusFormat.scoreLookbackName(lookback))：\(value)\(band)"
                                }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                Text("三项独立基线均按截至昨日完整本地自然日取数（不含今日）：7 天全天、30 天同时段、90 天长期各自计算，不融合、不设权重。")
                    .font(.caption).foregroundStyle(.secondary)
                if data.evaluation.versions.isEmpty {
                    Text("历史还不足以形成基线；继续积累，尚不给出成熟对比。").font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(BaselineMetric.allCases.filter(\.isAcute), id: \.self) { metric in
                        let views = data.assessment.metricResult(for: metric)?.lookbackViews ?? []
                        VStack(alignment: .leading, spacing: 3) {
                            Text(metric.displayName).font(.callout.weight(.medium))
                            Text(views.map { "\($0.lookback.displayName)：\($0.band?.displayName ?? "证据不足")" }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !data.baselineChanges.isEmpty {
                Divider()
                Text("基线变化").font(.caption.weight(.semibold))
                ForEach(Array(data.baselineChanges.enumerated()), id: \.offset) { _, change in
                    Text("\(PhoneStatusFormat.time(change.at, calendar: data.calendar)) · \(change.metric.displayName) · \(change.summary)")
                        .font(.caption)
                }
            }
        }
    }
}

private struct PhoneBaselineQualityCard: View {
    let data: PhoneStatusScreenData

    var body: some View {
        phoneStatusModule("基线与质量", id: "status.module.baseline") {
            let e = data.evaluation
            Text("输入 \(e.exclusions.totalInputCount) 条 · 接受 \(e.exclusions.acceptedCount) · 未来不可见 \(e.exclusions.futureNotAvailableCount) · 质量拒绝 \(e.exclusions.qualityRejectedCount) · 非法值 \(e.exclusions.invalidValueCount) · 单位不符 \(e.exclusions.unitMismatchCount) · 时间倒置 \(e.exclusions.invalidTimeRangeCount)")
                .font(.caption2).foregroundStyle(.secondary)
            if data.assessment.scoreReport == nil {
                Text("版本 \(e.versions.count) 个 · 医疗/压力评分：未生成").font(.caption2).foregroundStyle(.secondary)
                ForEach(e.versions.filter { $0.isSevenDayAllDay || $0.isPrimarySameTime || ($0.lookback == .longTerm && $0.context.time != .allDay) }.sorted { $0.metric.rawValue < $1.metric.rawValue }, id: \.id) { version in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(version.metric.displayName) · \(version.context.displayName)").font(.caption.weight(.medium))
                        Text("\(phoneMaturity(version.effectiveMaturityPhase, source: version.maturitySource)) · 样本 \(version.sampleCount) · 窗口 \(PhoneStatusFormat.dateTime(version.windowStart, calendar: data.calendar))–\(PhoneStatusFormat.dateTime(version.windowEnd, calendar: data.calendar))").font(.caption2).foregroundStyle(.secondary)
                        Text("版本 \(version.id.prefix(24))… · 指纹 \(version.evidenceFingerprint.prefix(16))…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let report = data.assessment.scoreReport {
                Text(report.policy.usesShortTermChangeScoring
                    ? "基线规则：\(DeviationScorePolicy.sixWindowBaselinePolicyVersion) · 判定规则：\(report.policyVersion)。双基线（心率与 SDNN × 7/30 天）只取截至昨日（D）的完整本地自然日，不含今日；每格取本地 5 分钟中位数。基础权重 7 天 60%、30 天 40%，仅一个周期有效时占 100%，均无有效则不出该指标分。短期变化：心率看此前 30 分钟至少 3 个有效 5 分钟格，SDNN 看此前 4 小时至少 1 条独立样本，均跨午夜连续、不含当前样本，按同组 30 天优先、整对回退 7 天的 B/MAD 计短期分，实际加分最多 10 分且已含在单指标最终分。t = 评估时刻 − HRV 实际采样时刻，u = min(1, max(0, (t−2小时)/4小时))，HRV 权重 = 70% − 40% × u² × (3−2u)，心率权重 = 1 − HRV 权重（≤2小时 70%/30%，4小时 50%/50%，≥6小时 30%/70%）。HRV 超过 4 小时仍按实际采样龄参与，心率须 ≤4 小时新鲜；双项均有有效基础分才合成综合分，不用单项兜底。综合分 ≥80 明显偏离，60–<80 轻微偏离，<60 与平时相近。"
                    : report.policy.usesSmoothHRVWeight
                    ? "基线规则：\(DeviationScorePolicy.sixWindowBaselinePolicyVersion) · 判定规则：\(report.policyVersion)。六条动态基线（心率与 SDNN × 7/30/90 天）只取截至昨日（D）的完整本地自然日，不含今日；每格取本地 5 分钟中位数。周期权重 50%/30%/20%，缺的周期按可用权重归一。心率与 SDNN 的周期分都可用才可合成；t = 评估时刻 − HRV 实际采样时刻，u = min(1, max(0, (t−2小时)/4小时))，HRV 权重 = 70% − 40% × u² × (3−2u)，心率权重 = 1 − HRV 权重（≤2小时 70%/30%，4小时 50%/50%，≥6小时 30%/70%）。HRV 超过 4 小时仍按实际采样龄参与，心率须 ≤4 小时新鲜；任一缺失、基线不足或心率过期则数据不足，不用单项兜底。综合分 ≥80 明显偏离，60–<80 轻微偏离，<60 与平时相近。"
                    : "基线规则：\(DeviationScorePolicy.sixWindowBaselinePolicyVersion) · 判定规则：\(report.policyVersion)。六条动态基线（心率与 SDNN × 7/30/90 天）只取截至昨日（D）的完整本地自然日，不含今日；每格取本地 5 分钟中位数。周期权重 50%/30%/20%，缺的周期按可用权重归一；心率 40% / HRV 60% 再按 2^(−t/2) 衰减（0 ≤ t ≤ 4 小时，含边界）。综合分 ≥80 明显偏离，60–<80 轻微偏离，<60 与平时相近。")
                    .font(.caption2).foregroundStyle(.secondary)
                Text(report.policy.usesShortTermChangeScoring
                    ? "跨启动持久化快照与基线账本保存在本机；输入变化会在后台按需重算。质量规则沿用上游标记；当前活动状态不参与在线判定，也不改变阈值或评分。已确认运动区间从现行双基线与短期参照中全部排除；已确认睡眠与生病按各自既有范围排除。阈值用于个人追踪，不是医学标准。"
                    : "跨启动持久化快照与基线账本保存在本机；输入变化会在后台按需重算。质量规则沿用上游标记；当前活动状态不参与在线判定，也不改变阈值或评分。已确认运动区间从六条日常基线（7/30/90 天 × 心率与 HRV）全部排除；已确认睡眠与生病按原有范围排除。阈值用于个人追踪，不是医学标准。")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("判定规则：\(e.policy.policyVersion) · \(DeviationPolicy.candidateV1.policyVersion)。心率、SDNN、RMSSD 统一 4 小时（含边界）有效期，各指标单条合格样本即可；按采样时间计龄，到达时间只限制当时可见，不延长提醒，也不改变基线。阈值用于个人追踪，不是医学标准。")
                    .font(.caption2).foregroundStyle(.secondary)
                Text("跨启动持久化快照与基线账本保存在本机；输入变化会在后台按需重算。质量规则沿用上游标记；当前活动状态不参与在线判定，也不改变阈值或置信度。已确认运动区间从六条日常基线（7/30/90 天 × 心率与 HRV）全部排除；已确认睡眠与生病按原有范围排除。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

enum PhoneStatusFormat {
    static func number(_ value: Double) -> String {
        if !value.isFinite { return "—" }
        if value.rounded() == value { return String(Int(value)) }
        return String(format: "%.1f", value)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(total) 秒" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours) 小时" : "\(hours) 小时 \(remainder) 分钟"
    }

    static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "—" }
        let value = max(0, min(1, fraction)) * 100
        if value == 0 { return "0%" }
        if value < 0.01 { return "<0.01%" }
        if value < 1 { return String(format: "%.2f%%", value) }
        return "\(Int(value.rounded()))%"
    }

    static func fraction(_ value: Double?) -> String {
        guard let value else { return "—" }
        return percent(value)
    }

    /// 三档占比：分母（有效监测秒数）为 0 时不判定，不排印成 0%。
    static func shareFraction(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "无法计算（不判定）" }
        return percent(value)
    }

    static func time(_ date: Date, calendar: Calendar) -> String { time(date, calendarCal: calendar) }

    static func time(_ date: Date, calendarCal: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendarCal
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = calendarCal.timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    static func dateTime(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    /// 动态基线图例/读屏显示实际所选时刻，含秒，避免把分钟起点结果标成任意秒数。
    static func dateTimeWithSeconds(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "M月d日 HH:mm:ss"
        return formatter.string(from: date)
    }

    static func unit(_ unit: String) -> String {
        switch unit {
        case "count/min": return "次/分"
        case "ms": return "毫秒"
        case "degC": return "°C"
        case "%": return "%"
        case "min": return "分钟"
        case "fraction": return "比例"
        default: return unit
        }
    }

    /// 011r-1：动态窗口的短名只用于新评分；旧快照保留 BaselineLookback.displayName 原样。
    static func scoreLookbackName(_ lookback: BaselineLookback) -> String {
        switch lookback {
        case .recent: return "7 天"
        case .primary: return "30 天"
        case .longTerm: return "90 天"
        }
    }

    static func scoreNumber(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f", value)
    }

    static func scoreBandText(_ band: DeviationScoreBand?, direction: DeviationScoreDirection?) -> String {
        guard let band else { return "数据不足" }
        switch direction {
        case .higher?: return "\(band.displayName)（偏高）"
        case .lower?: return "\(band.displayName)（偏低）"
        case .mixed?: return "\(band.displayName)（方向不一致）"
        default: return band.displayName
        }
    }
}
