import HealthSyncCore
import SwiftUI

struct WatchAuthorizationView: View {
    let runtime: WatchAppRuntime

    private var service: WatchAuthorizationService { runtime.authorization }

    var body: some View {
        List {
            if let plan = service.plan {
                Section {
                    ForEach(plan.statuses, id: \.identifier) { status in
                        row(for: status)
                    }
                } header: {
                    Text("读取权限")
                } footer: {
                    Text("只读；不请求写入。系统不公开读取权限是否授予，以实际采集结果为准。")
                }

                if !plan.requestIdentifiers.isEmpty {
                    Section {
                        Button {
                            Task {
                                await service.requestAuthorization()
                                await runtime.refreshAuthorization()
                            }
                        } label: {
                            if service.isRequesting {
                                HStackSpinner(title: "请求中…")
                            } else {
                                Label("请求读取权限", systemImage: "heart.text.square")
                            }
                        }
                        .disabled(service.isRequesting)
                    }
                }

                if let error = service.lastError {
                    Section("最近错误") {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            } else {
                ProgressView("读取授权状态…")
            }
        }
        .navigationTitle("健康采集")
    }

    @ViewBuilder
    private func row(for status: WatchTypeStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(status.displayName)
                    .font(.body)
                Spacer(minLength: 6)
                Text(label(for: status.status))
                    .font(.caption2)
                    .foregroundStyle(color(for: status.status))
            }
            if let detail = status.detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func label(for status: WatchAuthorizationStatus) -> String {
        switch status {
        case .granted: return "已授权"
        case .denied: return "失败"
        case .notDetermined: return "未请求"
        case .requested: return "已请求"
        case .unsupported: return "不支持"
        }
    }

    private func color(for status: WatchAuthorizationStatus) -> Color {
        switch status {
        case .granted, .requested: return .green
        case .denied: return .red
        case .notDetermined: return .orange
        case .unsupported: return .secondary
        }
    }
}

private struct HStackSpinner: View {
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(title)
        }
    }
}
