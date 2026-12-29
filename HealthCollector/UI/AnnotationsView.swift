import SwiftData
import SwiftUI

struct AnnotationsView: View {
    @Environment(\.modelContext) private var context
    @Environment(CollectionCoordinator.self) private var coordinator
    @Query(sort: \AnnotationEntity.occurredAt, order: .reverse) private var annotations: [AnnotationEntity]
    @State private var showEditor = false
    @State private var writeMessage: String?

    /// 睡眠改选与手动补记由睡眠页管理，不在通用标注列表重复展示。
    private var visibleAnnotations: [AnnotationEntity] {
        annotations.filter {
            $0.kind != SleepAnnotationStore.overrideKind && $0.kind != SleepAnnotationStore.manualKind
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("标注用于给后续离线分析提供标签，不是自动评分。压力/睡感/困倦等自评由你主动记录；本版本不会从健康数据生成压力分数或睡眠总分。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if visibleAnnotations.isEmpty {
                    Section {
                        EmptyState(title: "还没有标注", message: "记录一次事件或自评，作为未来分析的标签。", systemImage: "tag")
                    }
                } else {
                    Section("标注（\(visibleAnnotations.count)）") {
                        ForEach(visibleAnnotations, id: \.annotationID) { annotation in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(annotation.title).font(.callout.weight(.medium))
                                    Spacer()
                                    if let rating = annotation.rating {
                                        Text("\(rating)/5").font(.caption.monospacedDigit()).foregroundStyle(.teal)
                                    }
                                }
                                Text("\(annotation.kind) · \(DisplayFormat.dateTime.string(from: annotation.occurredAt))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                if !annotation.note.isEmpty {
                                    Text(annotation.note).font(.caption)
                                }
                            }
                        }
                        .onDelete { offsets in
                            if let blocked = SnapshotWritePolicy.annotationDeleteBlockedReason(
                                isExportingSnapshot: coordinator.isExportingSnapshot
                            ) {
                                writeMessage = blocked
                                return
                            }
                            for index in offsets { context.delete(visibleAnnotations[index]) }
                            try? context.save()
                        }
                    }
                }
            }
            .navigationTitle("标注")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showEditor = true
                    } label: {
                        Label("新增标注", systemImage: "plus")
                    }
                    .disabled(coordinator.isExportingSnapshot)
                }
            }
            .sheet(isPresented: $showEditor) {
                AnnotationEditorView()
            }
            .safeAreaInset(edge: .bottom) {
                if let writeMessage {
                    Text(writeMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(8)
                }
            }
        }
    }
}

struct AnnotationEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @State private var kind = "stress"
    @State private var title = "压力自评"
    @State private var note = ""
    @State private var rating = 3
    @State private var occurredAt = Date()
    @State private var errorMessage: String?

    private let kinds = [
        ("stress", "压力自评"),
        ("sleepiness", "困倦自评"),
        ("sleepQuality", "睡感自评"),
        ("event", "事件"),
        ("other", "其他"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Picker("类型", selection: $kind) {
                    ForEach(kinds, id: \.0) { item in
                        Text(item.1).tag(item.0)
                    }
                }
                .onChange(of: kind) { _, newValue in
                    title = kinds.first { $0.0 == newValue }?.1 ?? "标注"
                }
                TextField("标题", text: $title)
                DatePicker("发生时间", selection: $occurredAt)
                if kind != "event" && kind != "other" {
                    HStack {
                        Text("自评")
                        Slider(value: Binding(get: { Double(rating) }, set: { rating = Int($0.rounded()) }), in: 1...5, step: 1)
                        Text("\(rating)/5").monospacedDigit()
                    }
                }
                TextField("备注（可选）", text: $note, axis: .vertical)
                Section {
                    Text("标注保存在本机，随完整/增量导出进入 annotations.jsonl；不会写回健康库。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("新增标注")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let blocked = SnapshotWritePolicy.annotationSaveBlockedReason(
                            isExportingSnapshot: coordinator.isExportingSnapshot
                        ) {
                            errorMessage = blocked
                            return
                        }
                        let annotation = AnnotationEntity(
                            occurredAt: occurredAt,
                            kind: kind,
                            title: title.isEmpty ? "标注" : title,
                            note: note,
                            rating: (kind == "event" || kind == "other") ? nil : rating,
                            isDemo: app.isDemo
                        )
                        context.insert(annotation)
                        try? context.save()
                        dismiss()
                    }
                }
            }
        }
    }

}
