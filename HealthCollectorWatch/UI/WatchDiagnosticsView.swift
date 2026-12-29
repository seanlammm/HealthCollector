import HealthSyncCore
import SwiftUI

/// 011f-4 Debug 页：保留采集、发送、授权说明与链路诊断；不展示健康指标或自评。
struct WatchDiagnosticsView: View {
    let runtime: WatchAppRuntime

    var body: some View {
        List {
            Section("采集与同步") {
                Button {
                    Task { await runtime.manualCollectAndSync() }
                } label: {
                    Label("立即采集并同步", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(runtime.isCollecting)

                Button {
                    Task { await runtime.manualFlush() }
                } label: {
                    Label("发送待发批次", systemImage: "paperplane")
                }

                NavigationLink {
                    WatchAuthorizationView(runtime: runtime)
                } label: {
                    Label("权限与授权说明", systemImage: "checkmark.shield")
                }
            }

            Section("链路") {
                LabeledContent("会话", value: runtime.sessionStateText)
                LabeledContent("后台观察者", value: "\(runtime.backgroundRegisteredCount) 项")
                LabeledContent("授权", value: runtime.authorizationSummary)
            }

            Section("待发队列") {
                LabeledContent("批次", value: "\(runtime.queueStats.batchCount)")
                LabeledContent("样本", value: "\(runtime.queueStats.sampleCount)")
                LabeledContent("删除", value: "\(runtime.queueStats.deletionCount)")
                LabeledContent("大小", value: "\(runtime.queueStats.byteCount / 1024) KB")
                LabeledContent("缺口", value: "\(runtime.queueStats.gapCount)")
            }

            if let run = runtime.lastRun {
                Section("本次采集（\(run.results.count) 个类型）") {
                    ForEach(run.results, id: \.typeIdentifier) { result in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(result.displayName)
                                    .font(.caption2)
                                Spacer(minLength: 4)
                                Text(statusText(result.status))
                                    .font(.caption2)
                                    .foregroundStyle(statusColor(result.status))
                            }
                            Text("样本 \(result.sampleCount) · 删除 \(result.deletionCount) · 页 \(result.pageCount) · \(result.durationMilliseconds) ms")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if let error = result.errorDescription {
                                Text(error)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }

            if let error = runtime.lastError {
                Section("最近错误") {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                }
            }
            if let syncError = runtime.syncErrorText {
                Section("同步错误") {
                    Text(syncError).font(.footnote).foregroundStyle(.orange)
                }
            }

            Section {
                Button {
                    Task { await runtime.refreshDiagnostics() }
                } label: {
                    Label("刷新状态", systemImage: "arrow.clockwise")
                }
            }
        }
        .navigationTitle(WatchPage.diagnostics.displayName)
    }

    private func statusText(_ status: WatchTypeCollectionStatus) -> String {
        switch status {
        case .collected: return "完成"
        case .pageLimitReached: return "页预算用尽"
        case .timeLimitReached: return "时间预算用尽"
        case .failed: return "失败"
        case .skippedUnsupported: return "不支持"
        case .skippedNotAuthorized: return "未授权"
        case .cancelled: return "已取消"
        }
    }

    private func statusColor(_ status: WatchTypeCollectionStatus) -> Color {
        switch status {
        case .collected: return .green
        case .pageLimitReached, .timeLimitReached: return .orange
        case .failed: return .red
        case .skippedUnsupported, .skippedNotAuthorized, .cancelled: return .secondary
        }
    }
}
