import SwiftUI

struct SleepView: View {
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var dashboard: SleepDashboard?
    @State private var loadError: String?
    @State private var refreshToken = 0
    @State private var isLoading = false
    @State private var trendRange: SleepTrendRange = .seven
    /// 011x DEF-011-005：首次进入已加载过的 Tab 时，先提交睡眠概览；
    /// 趋势、单夜列表等较重子视图在首个显示帧之后加入，避免一次主线程更新超过 200ms。
    @State private var deferredSectionsVisible = false

    private var loadKey: String {
        "\(app.mode.rawValue)|\(refreshToken)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if app.isDemo {
                        InfoCard(title: "演示数据", systemImage: "exclamationmark.triangle") {
                            Text("当前是演示模式。这里的睡眠段是合成样本，用于验证单夜规则与界面，不代表你的真实睡眠。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if isLoading && dashboard == nil {
                        HStack {
                            Spacer()
                            ProgressView("读取睡眠样本…")
                            Spacer()
                        }
                        .padding(.vertical, 30)
                    }

                    if let loadError {
                        InfoCard(title: "读取失败", systemImage: "exclamationmark.octagon") {
                            Text(loadError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }

                    if let dashboard {
                        overviewCard(dashboard)
                        if deferredSectionsVisible {
                            SleepTrendCard(dashboard: dashboard, range: $trendRange)
                            if let latest = dashboard.latestNight {
                                latestNightCard(latest, dashboard: dashboard)
                            }
                            nightsCard(dashboard)
                            manualCard(dashboard)
                            diagnosticsCard(dashboard)
                        } else {
                            Color.clear
                                .frame(height: 1)
                                .onAppear {
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .milliseconds(200))
                                        deferredSectionsVisible = true
                                    }
                                }
                        }
                    }

                    rulesCard
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("睡眠")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        refreshToken += 1
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                }
            }
            .task(id: loadKey) {
                await load()
            }
            .refreshable {
                await load()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refreshToken += 1 }
            }
        }
    }

    private func overviewCard(_ dashboard: SleepDashboard) -> some View {
        InfoCard(title: "睡眠概览", systemImage: "bed.double.fill") {
            HStack(spacing: 10) {
                MetricTile(
                    title: "有效夜",
                    value: "\(dashboard.validNightCount)",
                    detail: "窗口 \(dashboard.windowDays) 夜",
                    tint: .green
                )
                MetricTile(
                    title: "有记录",
                    value: "\(dashboard.completeNightCount)/\(dashboard.nights.count)",
                    detail: "缺测也保留分母",
                    tint: .teal
                )
            }
            Text("只读展示 Apple Watch 睡眠；其他来源仅对照。有效夜不设时长下限。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func latestNightCard(_ night: SleepNight, dashboard: SleepDashboard) -> some View {
        InfoCard(title: "最近夜晚", systemImage: "moon.stars.fill") {
            HStack {
                SleepStatusBadge(state: night.state)
                Spacer()
                Text(SleepDisplay.dateLabel(night.wakeDateKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let episode = night.mainEpisode {
                HStack(spacing: 10) {
                    MetricTile(
                        title: "夜间总睡眠",
                        value: SleepDisplay.duration(night.mainSleepSeconds),
                        tint: .teal
                    )
                    MetricTile(
                        title: "入睡–醒来",
                        value: "\(SleepDisplay.clock(episode.startDate, timeZoneIdentifier: night.timeZoneIdentifier))–\(SleepDisplay.clock(episode.endDate, timeZoneIdentifier: night.timeZoneIdentifier))",
                        tint: .indigo
                    )
                }
            } else {
                Text("没有可判定的主睡眠；可在详情页查看其他来源与原因。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            NavigationLink("查看详情") {
                SleepNightView(
                    night: night,
                    allNights: dashboard.nights,
                    manualSegments: dashboard.manualSegments(for: night.wakeDateKey)
                ) {
                    refreshToken += 1
                }
            }
            .font(.callout)
            .accessibilityIdentifier("sleep.latest.detail")
        }
    }

    private func nightsCard(_ dashboard: SleepDashboard) -> some View {
        InfoCard(title: "最近 \(dashboard.windowDays) 夜", systemImage: "calendar") {
            if dashboard.nights.isEmpty {
                Text("窗口内没有可展示的夜晚。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(dashboard.nights) { night in
                    NavigationLink {
                        SleepNightView(
                            night: night,
                            allNights: dashboard.nights,
                            manualSegments: dashboard.manualSegments(for: night.wakeDateKey)
                        ) {
                            refreshToken += 1
                        }
                    } label: {
                        SleepNightRow(night: night)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sleep.night.row.\(night.wakeDateKey)")
                    if night.nightID != dashboard.nights.last?.nightID {
                        Divider()
                    }
                }
            }
            Text("列表按醒来日倒序；缺测夜仍保留，不补造数据。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func manualCard(_ dashboard: SleepDashboard) -> some View {
        InfoCard(title: "手动补记", systemImage: "square.and.pencil") {
            if dashboard.manualSegments.isEmpty {
                Text("还没有手动补记。可在任一夜晚详情页添加；补记是独立层，不参与主睡眠、有效夜、趋势或总睡眠。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(dashboard.manualSegments) { segment in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("\(segment.wakeDateKey) · \(SleepDisplay.clock(segment.startDate, timeZoneIdentifier: segment.timeZoneIdentifier))–\(SleepDisplay.clock(segment.endDate, timeZoneIdentifier: segment.timeZoneIdentifier))")
                                .font(.caption.monospacedDigit())
                            Spacer()
                            Text(SleepDisplay.duration(segment.durationSeconds))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if !segment.note.isEmpty {
                            Text(segment.note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("sleep.manual.row")
                    Divider()
                }
            }
            Text("查看某夜的补记：进入该夜晚详情。手动补记不会修改 HealthKit 原始样本。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func diagnosticsCard(_ dashboard: SleepDashboard) -> some View {
        InfoCard(title: "来源诊断", systemImage: "stethoscope") {
            if dashboard.sourceDiagnostics.isEmpty {
                Text("窗口内没有睡眠样本。可能尚未佩戴手表睡眠，或本机还没有同步到睡眠数据。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(dashboard.sourceDiagnostics) { diagnostic in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(diagnostic.category.label)
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text("\(diagnostic.sampleCount) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Text(diagnostic.sourceNames.joined(separator: "、"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if !diagnostic.deviceModels.isEmpty {
                            Text(diagnostic.deviceModels.joined(separator: "、"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if diagnostic.conflictCount > 0 {
                            Text("来源标记冲突 \(diagnostic.conflictCount) 条，按未知来源处理。")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            Text("只有 Apple Watch 参与主睡眠；AutoSleep、iPhone 与其他来源只对照、不补位。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("本地样本无法证明 HealthKit 读取授权是否开启；如果刚安装或重装，请到 设置 → 健康 → 数据访问 → 本 App 检查授权。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var rulesCard: some View {
        InfoCard(title: "规则与边界", systemImage: "doc.text") {
            Text("规则 v\(SleepRules.version)：主来源 Apple Watch；合并间隔 \(SleepRules.mergeGapMinutes) 分钟；分期边界容差 \(Int(SleepRules.touchToleranceSeconds)) 秒；碎片阈值 \(SleepRules.fragmentThresholdMinutes) 分钟；未来容差 \(SleepRules.futureToleranceMinutes) 分钟。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("提供 7/30 天趋势、单夜确认/改选与手动补记；不做睡眠分数、等级、医学建议或自动预测。平均线门槛 7 天 \(SleepRules.baseline7MinNights) 个有效夜、30 天 \(SleepRules.baseline30MinNights) 个。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func load() async {
        guard let container = app.container else {
            dashboard = nil
            loadError = "数据库不可用，无法读取睡眠数据。"
            return
        }
        isLoading = true
        defer { isLoading = false }
        let isDemo = app.isDemo
        let probeStart = ProcessInfo.processInfo.systemUptime
        PerformanceProbe011p.event("def005.sleep.load.begin")
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try SleepQueryService.load(
                    container: container,
                    isDemo: isDemo,
                    windowDays: 30
                )
            }.value
            PerformanceProbe011p.event("def005.sleep.load.loaded", [
                "ms": (ProcessInfo.processInfo.systemUptime - probeStart) * 1000
            ])
            guard !Task.isCancelled else { return }
            PerformanceProbe011p.event("def005.sleep.load.assign.begin")
            dashboard = loaded
            loadError = nil
            PerformanceProbe011p.event("def005.sleep.load.assign.end", [
                "ms": (ProcessInfo.processInfo.systemUptime - probeStart) * 1000
            ])
        } catch is CancellationError {
            return
        } catch {
            dashboard = nil
            loadError = "读取睡眠数据失败：\(error.localizedDescription)"
        }
    }
}

private struct SleepNightRow: View {
    let night: SleepNight

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SleepDisplay.dateLabel(night.wakeDateKey))
                    .font(.subheadline.weight(.medium))
                if let episode = night.mainEpisode {
                    Text("\(SleepDisplay.clock(episode.startDate, timeZoneIdentifier: night.timeZoneIdentifier))–\(SleepDisplay.clock(episode.endDate, timeZoneIdentifier: night.timeZoneIdentifier)) · \(night.primarySourceName ?? "主来源")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("无 Watch 主睡眠")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 5) {
                SleepStatusBadge(state: night.state)
                if night.mainEpisode != nil {
                    Text(SleepDisplay.duration(night.mainSleepSeconds))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }
}
