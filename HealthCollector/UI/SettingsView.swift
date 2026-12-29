import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(BackgroundDeliveryManager.self) private var background
    @Environment(ExportOperationRegistry.self) private var exportOperations
    @State private var showClearConfirmation = false
    @State private var showReceiptImporter = false
    @State private var receiptMessage: String?
    @State private var showModeConfirmation = false
    @State private var pendingMode: AppMode?

    var body: some View {
        NavigationStack {
            List {
                Section("采集概览") {
                    OverviewView()
                }

                Section("运行模式") {
                    Picker("模式", selection: Binding(
                        get: { app.mode },
                        set: { newValue in
                            guard !exportOperations.isActive else {
                                receiptMessage = SnapshotWritePolicy.modeSwitchBlocked
                                return
                            }
                            if newValue == .real && app.mode == .demo {
                                pendingMode = newValue
                                showModeConfirmation = true
                            } else {
                                coordinator.cancel()
                                ExportService.cancelActiveExport()
                                app.switchMode(newValue)
                            }
                        }
                    )) {
                        ForEach(AppMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.modePicker")
                    Text(app.mode.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if app.isDemo {
                        Label("演示模式：不访问 HealthKit，不写健康库，不生成真实导出。", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("settings.demoNotice")
                    }
                }


                Section("权限与范围") {
                    Text("HealthKit 只读；请求时 toShare 为空。系统不向 App 暴露逐类型读取授权结果；撤销读取权限后查询只会返回 0 条，不会报错。因此台账把“已请求”和“有样本/无样本”分列，0 条不能判定为拒绝。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("采集控制、历史范围与权限操作见上方“采集概览”。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    NavigationLink {
                        CatalogView()
                    } label: {
                        Label("类型目录", systemImage: "list.bullet.rectangle")
                    }
                    .accessibilityIdentifier("settings.typeCatalog")
                }

                Section("后台交付（默认开启）") {
                    Toggle("启用 observer / background delivery", isOn: Binding(
                        get: { background.isEnabled },
                        set: { newValue in
                            Task { @MainActor in
                                let message = await background.setEnabled(newValue)
                                receiptMessage = message
                            }
                        }
                    ))
                    .accessibilityIdentifier("settings.backgroundToggle")
                    Text("默认开启；关闭后会保留你的选择，直到你再次打开。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if background.isEnabled && !background.isActive && !app.isDemo {
                        Text("后台开关偏好已保留；当前没有已注册 observer，下次回前台/启动会自动重试。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let status = background.lastStatusMessage {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings.backgroundStatus")
                    }
                    if let reconciled = background.lastReconciledAt {
                        LabeledContent("最近对齐 observer", value: reconciled.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let caughtUp = background.lastCatchUpAt {
                        LabeledContent("最近前台补拉", value: caughtUp.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let observerAt = background.lastObserverAt {
                        LabeledContent("最近 observer 回调", value: observerAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    if background.recentObserverEvents.isEmpty {
                        Text("后台回调记录：尚未记录到 App 在后台时的 observer 回调。打开 App 触发的回调不计入，避免把前台补拉误当成后台证据。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("settings.backgroundEventsEmpty")
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("后台回调记录（最近 \(min(background.recentObserverEvents.count, 5)) 条 / 共 \(background.recentObserverEvents.count) 条）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(background.recentObserverEvents.prefix(5)) { event in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(DisplayFormat.dateTimeSeconds.string(from: event.at)) · \(event.displayName)")
                                        .font(.caption2)
                                    Text("\(event.appState) · \(event.outcome)")
                                        .font(.caption2)
                                        .foregroundStyle(event.isError ? .red : .secondary)
                                }
                            }
                            Button("清空后台回调记录") {
                                background.clearObserverEvents()
                            }
                            .font(.caption)
                        }
                        .accessibilityIdentifier("settings.backgroundEvents")
                    }
                    Text("大退或重启后系统不会替 App 拉起 observer；下次打开 App 会重新注册，并用已保存锚点补拉一次。锁屏时健康数据库受保护，注册失败会标为可重试，解锁回前台再试。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("仅注册公开 API 支持的 HKSampleType observer；系统不保证进程常驻或一定唤醒。心率请求 immediate（尽快），其余类型 hourly；系统仍可能延迟，immediate 不是定时器。活动摘要、特征、附件、凭证、用药概念会逐项标为不支持。成功回调后执行单类型锚点补拉；下次启动/回前台会补拉漏掉的窗口。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !background.entitlementConfigured {
                        Text("当前构建未配置 HealthKit background-delivery entitlement；开关会被拒绝，不会假装已启用。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Section("导出与 Mac 校验") {
                    NavigationLink {
                        ExportView()
                    } label: {
                        Label("导出中心", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("settings.exportCenter")
                    Button("导入 Mac 校验回执") {
                        showReceiptImporter = true
                    }
                    if let receiptMessage {
                        Text(receiptMessage).font(.caption).foregroundStyle(.teal)
                    }
                    Text("分享成功不等于 Mac 已校验；只有导入 validate/import 工具生成的回执，才会标记 Mac 已验证。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("011-0 能力摸底") {
                    NavigationLink {
                        CapabilityProbeView()
                    } label: {
                        Label("011-0 能力摸底探针", systemImage: "waveform.path.ecg")
                    }
                    .accessibilityIdentifier("settings.capabilityProbe")
                    Text("011-0 的第一个真机短测入口：模拟通知、样本到达与电量。模拟通知不代表健康偏离。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("011i 诊断与回放") {
                    NavigationLink {
                        DiagnosticReplayView()
                    } label: {
                        Label("诊断、回放与脱敏摘要", systemImage: "stethoscope")
                    }
                    .accessibilityIdentifier("settings.diagnosticsReplay")
                    Text("只读聚合诊断、隔离历史回放和实验阈值。可导出不含逐条健康历史的脱敏摘要。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                 Section("011j 实时偏离提醒") {
                    NavigationLink {
                        LiveStatusIntegrationView()
                    } label: {
                        Label("实时偏离提醒与接入状态", systemImage: "bell.badge")
                    }
                    .accessibilityIdentifier("settings.liveStatus")
                    Text("默认关闭。启用后把真实模式已保存样本的当前判定接入事件、待评卡与系统通知 intent；仍需真机短测，不是 011 验收。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("存储与隐私") {
                    LabeledContent("数据库", value: "本机 Application Support（已排除备份）")
                    LabeledContent("载荷目录", value: "本机 Application Support/Payloads（已排除备份）")
                    LabeledContent("导出目录", value: "Documents/HealthExports（文件共享可见）")
                    LabeledContent("云同步", value: "未启用 CloudKit")
                    LabeledContent("网络上传", value: "无")
                    Text("文件保护：载荷与导出目录使用完成级文件保护；本地导出不自动删除，也不等于已传到 Mac。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if !app.isDemo {
                        Button("清空本 App 真实数据", role: .destructive) {
                            guard !coordinator.isRunning else {
                                receiptMessage = "采集任务正在运行，暂不能清空本地数据。"
                                return
                            }
                            if let blocked = SnapshotWritePolicy.clearDataBlockedReason(
                                exportOperationActive: exportOperations.isActive,
                                isExportingSnapshot: coordinator.isExportingSnapshot
                            ) {
                                receiptMessage = blocked
                                return
                            }
                            showClearConfirmation = true
                        }
                        .disabled(coordinator.isRunning || coordinator.isExportingSnapshot || exportOperations.isActive)
                        if exportOperations.isActive {
                            Text("导出任务仍在运行（可能已进入 ZIP/finalize/cleanup）；在它真正退出并清理结束前不能清空数据或切换模式。")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("settings.exportActiveNotice")
                        }
                    }
                }

                Section("类型注册表") {
                    LabeledContent("注册表版本", value: TypeRegistry.shared.registryVersion)
                    LabeledContent("生成 SDK", value: "iPhoneOS \(TypeRegistry.shared.sdkVersion)")
                    LabeledContent("具名类型", value: "\(TypeRegistry.shared.counts.namedTotal)")
                    LabeledContent("特殊对象", value: "\(TypeRegistry.shared.counts.special)")
                    LabeledContent("已弃用", value: "\(TypeRegistry.shared.counts.deprecated)")
                    LabeledContent("内容 SHA-256", value: String(TypeRegistry.shared.contentSHA256.prefix(16)) + "…")
                }

                Section("说明") {
                    Text("本 App 不生成压力分数、睡眠总分或预测；不使用服务器、模型 API 或第三方依赖。临床、可验证凭证与附件受特殊权限/API 限制，台账会逐项标出差距。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置与导出")
            .alert("切换到真实采集模式？", isPresented: $showModeConfirmation) {
                Button("切换", role: .destructive) {
                    guard !exportOperations.isActive else {
                        receiptMessage = SnapshotWritePolicy.modeSwitchBlocked
                        pendingMode = nil
                        return
                    }
                    coordinator.cancel()
                    ExportService.cancelActiveExport()
                    if let pendingMode { app.switchMode(pendingMode) }
                    pendingMode = nil
                }
                Button("取消", role: .cancel) { pendingMode = nil }
            } message: {
                Text("真实模式会读取本机健康库，数据只保存在本机。请先登记采集环境，再按组启用类型并请求系统读取授权。演示数据不会迁移。")
            }
            .alert("清空本 App 数据？", isPresented: $showClearConfirmation) {
                Button("清空", role: .destructive) {
                    guard !coordinator.isRunning else {
                        receiptMessage = "采集任务正在运行，暂不能清空本地数据。"
                        return
                    }
                    if let blocked = SnapshotWritePolicy.clearDataBlockedReason(
                        exportOperationActive: exportOperations.isActive,
                        isExportingSnapshot: coordinator.isExportingSnapshot
                    ) {
                        receiptMessage = blocked
                        return
                    }
                    do {
                        try DataMaintenance.clearRealData(
                            app: app,
                            isExportingSnapshot: coordinator.isExportingSnapshot
                        )
                        (ExportService(app: app)).resetDatasetID()
                        receiptMessage = "已清空本 App 的真实样本、标注、载荷、本机导出包与导出历史；系统健康库不受影响，已复制到 Mac 的副本不会被删除。"
                    } catch {
                        receiptMessage = "清空失败：\(error.localizedDescription)"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只删除本 App 的本地副本与载荷；不会修改系统健康库，也不会删除已复制到 Mac 的包。清空前建议先完成并校验导出。")
            }
            .fileImporter(
                isPresented: $showReceiptImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task { @MainActor in
                        let accessing = url.startAccessingSecurityScopedResource()
                        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                        do {
                            let data = try Data(contentsOf: url)
                            receiptMessage = try ExportService(app: app).importReceipt(data: data)
                        } catch {
                            receiptMessage = "回执导入失败：\(error.localizedDescription)"
                        }
                    }
                case .failure(let error):
                    receiptMessage = "选择回执失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
