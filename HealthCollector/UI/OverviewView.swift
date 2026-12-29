import SwiftData
import SwiftUI

struct OverviewView: View {
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(BackgroundDeliveryManager.self) private var background
    @Environment(\.scenePhase) private var scenePhase
    @Query private var states: [TypeStateEntity]
    @Query(sort: \CollectionEnvironmentEntity.effectiveFrom, order: .reverse) private var environments: [CollectionEnvironmentEntity]
    @State private var showEnvironmentEditor = false
    @State private var summary: DashboardSummary?
    @State private var summaryError: String?
    @State private var refreshToken = 0
    @State private var showEnableAllConfirmation = false
    /// 011q-9：界面发起的手动同步请求计数（可多次点击跟随同一轮）与最近一次请求的结果。
    @State private var manualSyncRequestsInFlight = 0
    @State private var manualSyncRequestID = 0
    @State private var manualSyncResult: ManualSyncResult?

    private var enabledStates: [TypeStateEntity] { states.filter(\.enabled) }
    private var completedStates: [TypeStateEntity] { enabledStates.filter { $0.checkpointStatus == "complete" } }
    private var failedStates: [TypeStateEntity] { enabledStates.filter { $0.checkpointStatus == "failed" } }
    private var environment: CollectionEnvironmentEntity? { environments.first }

    private var summaryKey: String {
        "\(app.mode.rawValue)|\(coordinator.isRunning)|\(refreshToken)"
    }

    var body: some View {
        VStack(spacing: 14) {
                    if app.isDemo {
                        InfoCard(title: "演示数据边界", systemImage: "exclamationmark.triangle") {
                            Text("当前展示的是内存中的合成样本、合成载荷与合成标注。它们不会写入系统健康库，也不能用于真实导出。切换到真实采集模式后，所有读取都通过 HealthKit 只读授权进行。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    environmentCard

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        MetricTile(title: "已启用类型", value: "\(enabledStates.count)", detail: "注册表共 \(TypeRegistry.shared.counts.total) 项", tint: .teal)
                        MetricTile(title: "检查点完成", value: "\(completedStates.count)", detail: "失败 \(failedStates.count) 项 · \(runReadDetail)", tint: failedStates.isEmpty && coordinator.lastRunSummary?.readNothing != true ? .green : .orange)
                        MetricTile(title: "本地样本", value: sampleCountText, detail: latestSampleDetail)
                        MetricTile(title: "特殊载荷", value: payloadBytesText, detail: payloadCountDetail, tint: .indigo)
                    }
                    if let summaryError {
                        Text(summaryError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if coordinator.lastRunSummary?.readNothing == true {
                        InfoCard(title: "本轮未读取到样本", systemImage: "exclamationmark.triangle") {
                            Text("采集已结束，但没有读取到任何健康样本。HealthKit 不会把读取权限被撤销或拒绝作为错误返回；生日、血型等静态特征仍可能读到，不能证明样本权限可用。“检查点完成”不等于采集成功。")
                                .font(.callout)
                            Text("请到 设置 → 健康 → 数据访问 → 本 App，打开读取开关；回到本页点“请求读取权限”，再点“开始/继续采集”。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("overview.zeroReadCard")
                    }

                    collectionCard(coordinator: coordinator)

                    if !failedStates.isEmpty {
                        InfoCard(title: "最近失败", systemImage: "exclamationmark.octagon") {
                            ForEach(Array(failedStates.prefix(6)), id: \.key) { state in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(state.identifier)
                                        .font(.caption.monospaced())
                                    Text(state.lastError ?? "未知错误")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text("逐类型隔离：一个类型失败不会阻止其他类型继续；重试会从已保存的检查点继续。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    InfoCard(title: "状态口径", systemImage: "info.circle") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("支持、启用、授权请求、读取结果分列记录。系统不会告诉 App 每个读取类型是否被拒绝；空结果只表示没有可读样本。")
                            Text("HealthKit 数值没有统一的“原始显示单位”字段时，使用公开 preferred/compatible unit 换算，并在记录中写明 unitSource=preferredUnit。")
                            Text("本版本不生成压力分数、睡眠总分、预测或跨缺口插值。")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
        }
        .padding(.vertical, 4)
            .sheet(isPresented: $showEnvironmentEditor) {
                EnvironmentEditorView(environment: environment)
            }
            .task(id: summaryKey) {
                await loadSummary()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refreshToken += 1 }
            }
            .onAppear {
                if !app.isDemo && environment == nil {
                    showEnvironmentEditor = true
                }
            }
            .confirmationDialog("启用全部普通类型组？", isPresented: $showEnableAllConfirmation, titleVisibility: .visible) {
                Button("启用全部普通类型", role: .destructive) {
                    coordinator.enableAllStandardTypes()
                    Task { await background.reconcileObservers() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会启用注册表中全部普通类型（\(TypeRegistry.entries.filter { $0.accessGroup == "standard" }.count) 项）。下一次“请求读取权限”会向系统申请这些类型的读取授权。第一版默认只采集 10 类；确需扩展时再逐项启用。")
            }
    }

    private var runReadDetail: String {
        guard let summary = coordinator.lastRunSummary else { return "本轮未运行" }
        if summary.deleted > 0 {
            return "本轮样本 \(summary.sampleFetched) 条 · 删除 \(summary.deleted) 条"
        }
        if summary.fetched > summary.sampleFetched {
            return "本轮样本 \(summary.sampleFetched) 条 · 特征 \(summary.fetched - summary.sampleFetched) 条"
        }
        return "本轮样本 \(summary.sampleFetched) 条"
    }

    private var sampleCountText: String {
        if let summary { return "\(summary.sampleCount)" }
        return summaryError == nil ? "…" : "—"
    }

    private var latestSampleDetail: String {
        if let latest = summary?.latestSample {
            return "最近 \(DisplayFormat.relative(latest.observedAt))"
        }
        if summary != nil { return "最近 无" }
        return "读取中…"
    }

    private var payloadBytesText: String {
        if let summary { return DisplayFormat.bytes(summary.payloadBytes) }
        return summaryError == nil ? "…" : "—"
    }

    private var payloadCountDetail: String {
        if let summary { return "\(summary.payloadCount) 个文件/引用" }
        return summaryError == nil ? "读取中…" : "读取失败"
    }

    private func loadSummary() async {
        guard let container = app.container else {
            summaryError = "数据库不可用，无法读取总览摘要。"
            summary = nil
            return
        }
        let isDemo = app.isDemo
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try await DataSummary.dashboard(container: container, isDemo: isDemo)
            }.value
            guard !Task.isCancelled else { return }
            summary = loaded
            summaryError = nil
        } catch is CancellationError {
            return
        } catch {
            summary = nil
            summaryError = "读取总览摘要失败：\(error.localizedDescription)"
        }
    }

    private var environmentCard: some View {
        InfoCard(title: "采集环境", systemImage: "iphone.gen3") {
            if let environment {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(environment.iphoneModel) · iOS \(environment.iosVersion)")
                        .font(.callout.weight(.medium))
                    if let watch = environment.watchModel, !watch.isEmpty {
                        Text("用户登记手表：\(watch) · watchOS \(environment.watchOSVersion ?? "未填写")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("生效时间：\(DisplayFormat.dateTime.string(from: environment.effectiveFrom)) · \(environment.isUserEntered ? "用户登记" : "自动")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let notes = environment.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Button("更新登记") { showEnvironmentEditor = true }
                    .font(.caption)
            } else {
                Text(app.isDemo ? "演示环境尚未登记。" : "尚未登记采集环境。iPhone 型号/iOS 可自动读取；配对 Watch 型号与 watchOS 需你手工填写，不能从普通公开 API 自动推断。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("登记采集环境") { showEnvironmentEditor = true }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func collectionCard(coordinator: CollectionCoordinator) -> some View {
        InfoCard(title: "采集控制", systemImage: "arrow.triangle.2.circlepath") {
            if app.isDemo {
                Text("演示模式已冻结为内存数据，不提供 HealthKit 采集或真实导出。可在“设置与导出”切换模式。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                // 011q-1 审查回归：旧设置页在演示模式也提供权限入口；合并总览后不能丢掉该入口。
                permissionControls(coordinator: coordinator)
            } else {
                Picker("历史范围", selection: Binding(
                    get: { coordinator.selectedScope },
                    set: { coordinator.selectedScope = $0 }
                )) {
                    ForEach(HistoryScope.allCases) { scope in
                        Text(scope.label).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                Text(coordinator.selectedScope.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                permissionControls(coordinator: coordinator)

                if coordinator.isManualCollectionRunning {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(
                            value: coordinator.progressTotal == 0 ? 0.0 : Double(coordinator.progressDone),
                            total: Double(max(coordinator.progressTotal, 1))
                        )
                        Text("正在处理：\(coordinator.currentTypeName ?? "准备中") · \(coordinator.progressDone)/\(coordinator.progressTotal)")
                            .font(.caption)
                        HStack {
                            Button(coordinator.isPaused ? "继续" : "暂停") {
                                if coordinator.isPaused {
                                    coordinator.resume()
                                } else {
                                    coordinator.pause()
                                }
                            }
                            .buttonStyle(.bordered)
                            Button("取消") { coordinator.cancel() }
                                .buttonStyle(.bordered)
                                .tint(.red)
                        }
                    }
                } else {
                    if coordinator.isBackgroundCollectionRunning {
                        HStack(alignment: .top, spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(coordinator.isManualStartQueued ? "后台整理中，手动采集已排队" : "后台整理中")
                                    .font(.caption.weight(.semibold))
                                Text("observer/补拉正在读取少量类型；完成前不会把控制区切成“暂停/取消”，也不代表手动采集已开始。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("overview.backgroundActivity")
                    }
                    Button {
                        beginManualSync(coordinator: coordinator)
                    } label: {
                        Label(coordinator.isManualStartQueued ? "等待后台整理完成" : "开始/继续采集", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(coordinator.isManualStartQueued)
                    if coordinator.isManualStartQueued {
                        Text("已排队：后台整理结束并释放槽位后自动开始手动采集。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("overview.manualStartQueued")
                        Button("取消排队") { coordinator.cancelManualStartQueue() }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("overview.cancelManualStartQueue")
                    }
                }

                if let message = coordinator.lastMessage {
                    HStack(alignment: .top, spacing: 6) {
                        if coordinator.lastRunSummary?.readNothing == true {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(coordinator.lastRunSummary?.readNothing == true ? .orange : .secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("overview.collectionMessage")
                }
                if let error = coordinator.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if manualSyncRequestsInFlight > 0 {
                    manualSyncInProgressView(coordinator: coordinator)
                } else if let result = manualSyncResult ?? coordinator.lastRunSummary.map({ ManualSyncResult(summary: $0) }) {
                    manualSyncOutcomeView(result)
                }
                Text("仅请求读取权限，toShare 为空；不请求写入。临床、凭证、附件等特殊组请在类型目录中单独启用。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func permissionControls(coordinator: CollectionCoordinator) -> some View {
        HStack {
            Button {
                showEnableAllConfirmation = true
            } label: {
                Label("启用普通组", systemImage: "checklist")
            }
            .buttonStyle(.bordered)

            Button {
                Task { await coordinator.requestAuthorization() }
            } label: {
                Label("请求读取权限", systemImage: "hand.raised")
            }
            .buttonStyle(.bordered)
            .disabled(coordinator.isRunning)
        }
    }
}

// MARK: - 011q-9 手动同步反馈

extension OverviewView {
    /// 点“开始/继续采集”改为等待 `syncNow()` 的结构化结果，而不是只发后不理。
    /// 每次点击都发一个独立请求并带自己的编号：排队被取消后立刻再点，旧请求取消结果不会覆盖新请求的“进行中/最终结果”。
    private func beginManualSync(coordinator: CollectionCoordinator) {
        manualSyncRequestID += 1
        let requestID = manualSyncRequestID
        manualSyncRequestsInFlight += 1
        manualSyncResult = nil
        Task { @MainActor in
            let result = await coordinator.syncNow()
            manualSyncRequestsInFlight = max(0, manualSyncRequestsInFlight - 1)
            // 只有最新一次请求可以改写结果；更早请求（例如被取消排队的等待者）不能把新一轮误标为成功/失败。
            guard requestID == manualSyncRequestID else { return }
            manualSyncResult = result
        }
    }

    private func manualSyncInProgressView(coordinator: CollectionCoordinator) -> some View {
        let detail: String
        if coordinator.isManualCollectionRunning {
            detail = "正在同步：本次采集进行中，完成后在这里显示结果。"
        } else if coordinator.isManualStartQueued {
            detail = "正在同步：已排队，等待当前后台任务结束后自动开始，完成后显示结果。"
        } else {
            detail = "正在同步：完成后在这里显示本次结果。"
        }
        return HStack(alignment: .top, spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(detail)
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("overview.manualSyncInProgress")
        .accessibilityValue("inProgress")
    }

    private func manualSyncOutcomeView(_ result: ManualSyncResult) -> some View {
        let style = manualSyncOutcomeStyle(for: result)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: style.systemImage)
                    .foregroundStyle(style.tint)
                Text(style.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if result.status == .notExecutable || result.status == .demo || result.summary == nil {
                Text(result.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let hint = style.hint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("overview.manualSyncResult")
        .accessibilityValue(result.status.rawValue)
    }

    private struct ManualSyncOutcomeStyle {
        let title: String
        let systemImage: String
        let tint: Color
        let hint: String?
    }

    private func manualSyncOutcomeStyle(for result: ManualSyncResult) -> ManualSyncOutcomeStyle {
        switch result.status {
        case .succeeded:
            let counts = "已处理 \(result.processed)/\(result.total) 个类型，新增或更新 \(result.stored) 条"
            return ManualSyncOutcomeStyle(
                title: result.stored == 0 ? "本次同步成功 · 无新增（\(counts)）" : "本次同步成功 · \(counts)",
                systemImage: "checkmark.circle.fill",
                tint: .green,
                hint: nil
            )
        case .noReadableSamples:
            return ManualSyncOutcomeStyle(
                title: "本次同步未读取到健康样本",
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                hint: result.canRetry ? "0 条不能判定为拒绝授权。可重试：点“开始/继续采集”再次同步。" : nil
            )
        case .partialFailure:
            return ManualSyncOutcomeStyle(
                title: "本次同步部分失败 · \(result.failed) 个类型失败",
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                hint: result.canRetry ? "失败原因见下方“最近失败”。可重试：点“开始/继续采集”再次同步。" : nil
            )
        case .failed:
            return ManualSyncOutcomeStyle(
                title: (result.summary?.total ?? 0) > 0 ? "本次同步失败 · \(result.failed) 个类型失败" : "本次同步失败",
                systemImage: "exclamationmark.octagon.fill",
                tint: .red,
                hint: result.canRetry ? "失败原因见下方“最近失败”。可重试：点“开始/继续采集”再次同步。" : nil
            )
        case .cancelled:
            return ManualSyncOutcomeStyle(
                title: "本次同步已取消",
                systemImage: "stop.circle.fill",
                tint: .orange,
                hint: result.canRetry ? "已完成批次保留。可重试：点“开始/继续采集”再次同步。" : nil
            )
        case .notExecutable:
            return ManualSyncOutcomeStyle(
                title: "本次同步未执行",
                systemImage: "minus.circle.fill",
                tint: .orange,
                hint: result.canRetry ? "条件恢复后可重试：点“开始/继续采集”。" : nil
            )
        case .demo:
            return ManualSyncOutcomeStyle(
                title: "本次同步未执行 · 演示模式不调用 HealthKit",
                systemImage: "info.circle.fill",
                tint: .gray,
                hint: nil
            )
        }
    }
}
