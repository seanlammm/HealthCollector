import SwiftData
import SwiftUI
import UIKit

struct EnvironmentEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator

    let environment: CollectionEnvironmentEntity?

    @State private var iphoneModel: String
    @State private var iosVersion: String
    @State private var watchModel: String
    @State private var watchOSVersion: String
    @State private var region: String
    @State private var notes: String
    @State private var errorMessage: String?

    init(environment: CollectionEnvironmentEntity?) {
        self.environment = environment
        let device = UIDevice.current
        _iphoneModel = State(initialValue: environment?.iphoneModel ?? "\(device.model) \(device.name)")
        _iosVersion = State(initialValue: environment?.iosVersion ?? ProcessInfo.processInfo.operatingSystemVersionString)
        _watchModel = State(initialValue: environment?.watchModel ?? "")
        _watchOSVersion = State(initialValue: environment?.watchOSVersion ?? "")
        _region = State(initialValue: environment?.region ?? Locale.current.region?.identifier ?? "")
        _notes = State(initialValue: environment?.notes ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("iPhone") {
                    TextField("型号（可编辑）", text: $iphoneModel)
                    TextField("iOS 版本", text: $iosVersion)
                }
                Section("配对 Watch（用户登记）") {
                    TextField("型号，例如 Apple Watch Series 10", text: $watchModel)
                    TextField("watchOS 版本，例如 11.2", text: $watchOSVersion)
                    Text("iPhone 没有普通公开 API 可精确读取配对 Watch 型号与完整 watchOS；这里由你填写，仅作为环境说明，不会套用到所有历史样本。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("地区与备注") {
                    TextField("地区/区域", text: $region)
                    TextField("备注（可选）", text: $notes, axis: .vertical)
                }
                Section {
                    Text("登记只描述采集环境，不代表硬件一定生成某类数据。保存后会生成一条新的环境快照，旧快照保留。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(environment == nil ? "登记采集环境" : "更新采集环境")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(
                            iphoneModel.trimmingCharacters(in: .whitespaces).isEmpty
                                || coordinator.isExportingSnapshot
                        )
                }
            }
        }
    }

    private func save() {
        // 已打开的 sheet 也要在真正落库前守卫；不能只靠按钮 disabled。
        if let blocked = SnapshotWritePolicy.environmentSaveBlockedReason(
            isExportingSnapshot: coordinator.isExportingSnapshot
        ) {
            errorMessage = blocked
            return
        }
        let entity = CollectionEnvironmentEntity(
            iphoneModel: iphoneModel.trimmingCharacters(in: .whitespacesAndNewlines),
            iosVersion: iosVersion.trimmingCharacters(in: .whitespacesAndNewlines),
            watchModel: watchModel.isEmpty ? nil : watchModel,
            watchOSVersion: watchOSVersion.isEmpty ? nil : watchOSVersion,
            region: region.isEmpty ? nil : region,
            notes: notes.isEmpty ? nil : notes,
            isUserEntered: true,
            isDemo: app.isDemo
        )
        context.insert(entity)
        do {
            try context.save()
            dismiss()
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}
