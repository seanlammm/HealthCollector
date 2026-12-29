import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct ExportView: View {
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(ExportOperationRegistry.self) private var exportOperations
    @Environment(\.scenePhase) private var scenePhase
    @Query private var states: [TypeStateEntity]
    @State private var kind: ExportKind = .full
    @State private var scopeMode: ExportScopeMode = .enabledTypes
    @State private var isExporting = false
    @State private var exportTask: Task<Void, Never>?
    @State private var result: ExportResult?
    @State private var errorMessage: String?
    @State private var showReceiptImporter = false
    @State private var receiptMessage: String?
    @State private var sampleCount: Int?
    @State private var sampleCountError: String?
    @State private var recentHistory: [ExportHistorySummary] = []
    @State private var historyError: String?
    @State private var refreshToken = 0

    @ViewBuilder private var sampleCountValue: some View {
        let presentation = ExportSampleCountPresentation(count: sampleCount, error: sampleCountError)
        switch presentation {
        case .loading:
            Text(presentation.text).foregroundStyle(.secondary)
        case .value:
            Text(presentation.text)
        case .failure:
            Text(presentation.text).foregroundStyle(.red)
        }
    }


    private var summaryKey: String {
        "\(app.mode.rawValue)|\(coordinator.isRunning)|\(refreshToken)"
    }

    private var enabledStates: [TypeStateEntity] { states.filter(\.enabled) }
    private var completedStates: [TypeStateEntity] {
        enabledStates.filter { $0.checkpointStatus == "complete" && $0.lastSuccessAt != nil }
    }
    private var canExport: Bool {
        !app.isDemo
            && !isExporting
            && !exportOperations.isActive
            && (scopeMode == .allLocalData || !enabledStates.isEmpty)
    }

    var body: some View {
        List {
            if let staleSince = WatchAckChannelHealth.staleSince() {
                Section {
                    Text(WatchAckChannelHealth.noticeText(since: staleSince))
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("export.watchAckStaleNotice")
                } header: {
                    Label("手表回执通道提示", systemImage: "exclamationmark.triangle")
                }
            }
            Section("导出范围") {
                Picker("包类型", selection: $kind) {
                    Text("完整快照").tag(ExportKind.full)
                    Text("增量快照").tag(ExportKind.incremental)
                }
                .pickerStyle(.segmented)
                Picker("导出范围", selection: $scopeMode) {
                    ForEach(ExportScopeMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Text(scopeMode.detail)
                    .font(.caption)
                    .foregroundStyle(scopeMode == .allLocalData ? .orange : .secondary)
                if scopeMode == .allLocalData {
                    Text("显式选择：会导出本机已采集但当前已停用类型的数据；这不等于设备全历史，导出会标为 partial。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text(kind == .full
                     ? "完整快照包含当前选择范围内的记录、关系、删除墓碑、标注与载荷。"
                     : "增量快照只包含上次成功边界之后的新增/变化、删除与标注，并要求已有父包。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("本地样本") {
                    sampleCountValue
                }
                .accessibilityIdentifier("export.localSampleCount")
                if let sampleCountError {
                    Text(sampleCountError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("export.sampleCountError")
                }
                LabeledContent("已启用类型", value: "\(enabledStates.count)")
                LabeledContent("检查点完成", value: "\(completedStates.count)")
                LabeledContent("历史范围", value: coordinator.selectedScope.label)
                if enabledStates.count != completedStates.count {
                    Text("有 \(enabledStates.count - completedStates.count) 个已启用类型尚未完成检查点；本次会如实标为 partial，不会声称全量完成。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                Button {
                    export()
                } label: {
                    if isExporting {
                        HStack { ProgressView(); Text("后台生成包与校验清单…") }
                    } else {
                        Label(kind == .full ? "生成完整导出包" : "生成增量导出包", systemImage: "shippingbox")
                    }
                }
                .disabled(!canExport)
                .accessibilityIdentifier("export.generate")
                if isExporting {
                    Button("取消本次导出", role: .destructive) {
                        exportTask?.cancel()
                    }
                } else if exportOperations.isActive {
                    Text("另一个导出任务仍在运行（可能已在 ZIP/finalize/cleanup 阶段）；在它真正退出并清理结束前不能开始新导出。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button("取消正在进行的导出", role: .destructive) {
                        ExportService.cancelActiveExport()
                    }
                    .accessibilityIdentifier("export.cancelGlobal")
                }
                if app.isDemo {
                    Text("演示模式禁止真实导出；请切换到真实采集模式。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("export.demoNotice")
                }
                if let errorMessage {
                    Text(errorMessage).font(.caption).foregroundStyle(.red)
                }
            }

            if let result {
                Section("最近生成的包") {
                    LabeledContent("状态", value: result.manifest.status.rawValue)
                        .accessibilityIdentifier("export.resultStatus")
                    LabeledContent("导出 ID", value: result.exportID)
                        .accessibilityIdentifier("export.resultExportID")
                    LabeledContent("样本", value: "\(result.manifest.counts.samples)")
                    LabeledContent("文件", value: "\(result.manifest.counts.files)")
                    LabeledContent("字节", value: DisplayFormat.bytes(result.manifest.counts.bytes))
                    LabeledContent("manifest SHA-256", value: String(result.manifestSHA256.prefix(20)) + "…")
                        .accessibilityIdentifier("export.resultManifestSHA")
                    ShareLink(item: result.zipURL) {
                        Label("系统分享 ZIP", systemImage: "square.and.arrow.up")
                    }
                    ShareLink(item: result.packageURL) {
                        Label("分享未压缩目录", systemImage: "folder")
                    }
                    if !result.manifest.statusReasons.isEmpty {
                        ForEach(result.manifest.statusReasons, id: \.self) { reason in
                            Text(reason).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Text("分享完成只代表系统面板返回；Mac 端必须运行 validate_export.py 与 import_export.py，并把回执导回本 App，才算 Mac 已校验。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("导出历史") {
                if let historyError {
                    Text(historyError).font(.caption).foregroundStyle(.red)
                }
                if recentHistory.isEmpty {
                    Text("还没有导出记录。").foregroundStyle(.secondary)
                } else {
                    ForEach(recentHistory) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("#\(item.sequence) \(item.kind == "full" ? "完整" : "增量")")
                                    .font(.callout.weight(.medium))
                                Spacer()
                                StatusBadge(text: item.status, color: StatusStyle.color(for: item.status))
                                if item.macVerifiedAt != nil {
                                    StatusBadge(text: "Mac 已校验", color: .green)
                                }
                            }
                            Text(DisplayFormat.dateTime.string(from: item.createdAt))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("样本 \(item.sampleCount) · 文件 \(item.fileCount) · \(DisplayFormat.bytes(item.totalBytes))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if let parent = item.parentExportID {
                                Text("父包 \(parent)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                            if let error = item.errorMessage {
                                Text(error).font(.caption2).foregroundStyle(.red)
                            }
                        }
                    }
                    Text("仅显示最近 30 条导出记录；历史表不再用无界 @Query 全量驻留。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("接收端回执") {
                Button("导入 Mac 回执 JSON") { showReceiptImporter = true }
                if let receiptMessage {
                    Text(receiptMessage).font(.caption).foregroundStyle(.teal)
                }
                Text("Mac 工具会生成 receipt.json；导入后本 App 才把对应导出标为 Mac 已校验。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("包内结构") {
                Text("""
                manifest.json       版本、datasetID、边界、状态、逐文件 SHA-256/字节/记录数
                type_catalog.json   225 项类型矩阵与运行时/导出状态
                samples/*.jsonl     按类型分块原始记录（权威）
                characteristics.json
                relationships.jsonl
                deletions.jsonl
                annotations.jsonl
                sleep_nights.jsonl  按规则派生的睡眠夜表，不替代原始样本
                self_ratings.jsonl  用户五档自评、因素、修改史与主动关联
                status_judgments.jsonl 当时已记录判断的只读历史
                payloads/           ECG、心搏、路线、FHIR、CDA、凭证、附件
                derived_csv/        仅类型计数，非权威
                diagnostics.json    不含健康明细
                README.txt
                """)
                .font(.caption2.monospaced())
            }
        }
        .navigationTitle("导出中心")
        .task(id: summaryKey) {
            await reloadSummary()
        }
        .onChange(of: scenePhase) { _, phase in
            // 与 Overview/Catalog 一致：回前台重新读取计数/历史，
            // 避免后台采集或另一窗口导出后仍显示旧摘要。
            if phase == .active { refreshToken += 1 }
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
                        refreshToken += 1
                    } catch {
                        receiptMessage = "回执导入失败：\(error.localizedDescription)"
                    }
                }
            case .failure(let error):
                receiptMessage = "选择回执失败：\(error.localizedDescription)"
            }
        }
    }

    private func reloadSummary() async {
        guard let container = app.container else {
            sampleCount = nil
            sampleCountError = "数据库不可用，无法读取本地样本计数。"
            recentHistory = []
            historyError = nil
            return
        }
        let isDemo = app.isDemo
        do {
            let count = try await Task.detached(priority: .userInitiated) {
                try DataSummary.sampleCount(container: container, isDemo: isDemo)
            }.value
            guard !Task.isCancelled else { return }
            sampleCount = count
            sampleCountError = nil
        } catch is CancellationError {
            return
        } catch {
            sampleCount = nil
            sampleCountError = "读取本地样本计数失败：\(error.localizedDescription)"
        }
        do {
            let history = try await Task.detached(priority: .userInitiated) {
                try DataSummary.recentHistory(container: container, isDemo: isDemo, limit: 30)
            }.value
            guard !Task.isCancelled else { return }
            recentHistory = history
            historyError = nil
        } catch is CancellationError {
            return
        } catch {
            historyError = "读取导出历史失败：\(error.localizedDescription)"
        }
    }

    private func export() {
        guard canExport else { return }
        isExporting = true
        errorMessage = nil
        result = nil
        let service = ExportService(app: app, coordinator: coordinator)
        exportTask = Task { @MainActor in
            do {
                let output = try await service.export(kind: kind, boundary: Date(), scopeMode: scopeMode)
                result = output
                kind = .incremental
            } catch is CancellationError {
                errorMessage = "导出已取消；staging 已清理，历史记录保留。"
            } catch ExportError.cancelled {
                errorMessage = "导出已取消；staging 已清理，历史记录保留。"
            } catch ExportError.busy(let reason) {
                errorMessage = reason
            } catch {
                errorMessage = "导出失败：\(error.localizedDescription)"
            }
            refreshToken += 1
            isExporting = false
            exportTask = nil
        }
    }
}
