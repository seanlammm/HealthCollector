import HealthSyncCore
import SwiftData
import SwiftUI

/// 011u：自评可关联候选只来自当前规则版本、可解码且时间接近的状态历史。
/// 旧策略版本或损坏行不进入列表；状态无法解码时绝不回退成 `.abstained`。
enum SubjectiveRatingJudgmentCandidateSelection {
    static func candidates(
        from entities: [PhoneStatusHistoryEntity],
        isDemo: Bool,
        occurredAt: Date?,
        policyVersion: String = DeviationScorePolicy.current.policyVersion
    ) -> [PhoneStatusHistoryEntity] {
        guard let occurredAt else { return [] }
        let window = DeviationScorePolicy.current.freshnessSeconds
        return entities.filter { entity in
            entity.isDemo == isDemo
                && entity.policyVersion == policyVersion
                && DeviationStatus(rawValue: entity.statusRaw) != nil
                && abs(entity.asOf.timeIntervalSince(occurredAt)) <= window
        }.sorted { lhs, rhs in
            let lm = abs(lhs.asOf.timeIntervalSince(occurredAt))
            let rm = abs(rhs.asOf.timeIntervalSince(occurredAt))
            if lm != rm { return lm < rm }
            if lhs.asOf != rhs.asOf { return lhs.asOf < rhs.asOf }
            return lhs.recordKey < rhs.recordKey
        }
    }

    static func link(from entity: PhoneStatusHistoryEntity) -> SubjectiveRatingJudgmentLink? {
        guard let status = DeviationStatus(rawValue: entity.statusRaw) else { return nil }
        return SubjectiveRatingJudgmentLink(
            recordKey: entity.recordKey,
            asOf: entity.asOf,
            recordedAt: entity.recordedAt,
            status: status,
            policyVersion: entity.policyVersion,
            ruleFingerprint: entity.ruleFingerprint
        )
    }
}

/// 选填疲劳维度：未填写保持 nil；再点已选档可以退回未填写。
struct OptionalRatingLevelPicker: View {
    let title: String
    let selection: SubjectiveRatingLevel?
    let idPrefix: String
    let onChange: (SubjectiveRatingLevel?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.callout.weight(.medium))
                Spacer()
                Text(selection?.displayName ?? "未填写")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            RatingLevelGrid(selected: selection, idPrefix: idPrefix) { level in
                onChange(selection == level ? nil : level)
            }
            if selection != nil {
                Button("清除（保持未填写）") { onChange(nil) }
                    .font(.caption)
                    .accessibilityIdentifier("\(idPrefix).clear")
            }
        }
        .padding(.vertical, 3)
    }
}

struct SubjectiveRatingDetailView: View {
    let recordID: UUID

    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var modelContext
    @State private var record: SubjectiveRatingRecord?
    @State private var notice: String?

    var body: some View {
        Group {
            if let record {
                SelfRatingEditorView(
                    existingRecord: record,
                    idPrefix: "rating.detail",
                    levelIDPrefix: "rating.detail.stress",
                    navigationTitleText: "自评详情",
                    allowsCancel: false
                )
            } else if let notice {
                ContentUnavailableView(
                    "打不开这条自评",
                    systemImage: "exclamationmark.triangle",
                    description: Text(notice)
                )
            } else {
                ProgressView("正在载入自评…")
            }
        }
        .task { load() }
    }

    private func load() {
        do {
            record = try SubjectiveRatingRepository(context: modelContext, isDemo: app.isDemo)
                .record(id: recordID)
            if record == nil { notice = "这条自评可能已被移除。" }
        } catch {
            notice = "读取失败：\(error.localizedDescription)"
        }
    }
}

struct SubjectiveRatingHistoryView: View {
    let record: SubjectiveRatingRecord

    var body: some View {
        List(Array(record.changes.enumerated()), id: \.offset) { index, change in
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(change.kind.displayName).font(.callout.weight(.semibold))
                    Spacer()
                    Text(SubjectiveRatingDisplay.changeTimeText(change.at))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let before = change.before {
                    Text("修改前：" + SubjectiveRatingDisplay.snapshotSummary(before))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("记录为：" + SubjectiveRatingDisplay.snapshotSummary(change.after))
                    .font(.caption)
            }
            .accessibilityIdentifier("rating.change.\(index)")
        }
        .navigationTitle("变更历史")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 单个因素的详细时间、时长、数量与备注。所有选填项默认未知，可关闭保持未知。
struct SubjectiveFactorEditorView: View {
    let factor: SubjectiveFactor
    let onSave: (SubjectiveFactor) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hasOccurredAt: Bool
    @State private var occurredAt: Date
    @State private var hasDuration: Bool
    @State private var durationMinutes: Int
    @State private var hasQuantity: Bool
    @State private var quantityText: String
    @State private var quantityUnit: String
    @State private var note: String
    @State private var customLabel: String
    @State private var message: String?

    init(factor: SubjectiveFactor, onSave: @escaping (SubjectiveFactor) -> Void) {
        self.factor = factor
        self.onSave = onSave
        _hasOccurredAt = State(initialValue: factor.occurredAt != nil)
        _occurredAt = State(initialValue: factor.occurredAt ?? Date())
        _hasDuration = State(initialValue: factor.durationMinutes != nil)
        _durationMinutes = State(initialValue: factor.durationMinutes ?? 30)
        _hasQuantity = State(initialValue: factor.quantity != nil)
        _quantityText = State(initialValue: factor.quantity.map(Self.numberText) ?? "")
        _quantityUnit = State(initialValue: factor.quantityUnit ?? "")
        _note = State(initialValue: factor.note ?? "")
        _customLabel = State(initialValue: factor.customLabel ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("因素") {
                    Text(factor.displayName).font(.callout.weight(.medium))
                    if factor.kind == .other {
                        TextField("其他因素名称（可留空）", text: $customLabel)
                            .accessibilityIdentifier("rating.factor.customLabel")
                    }
                }

                Section("发生时间（选填）") {
                    Toggle("知道何时发生", isOn: $hasOccurredAt)
                        .accessibilityIdentifier("rating.factor.timeKnown")
                    if hasOccurredAt {
                        DatePicker(
                            "发生时间",
                            selection: $occurredAt,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                    } else {
                        Text("时间未知（保持未知，不会用当前时间补齐）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("持续时长（选填）") {
                    Toggle("知道持续了多久", isOn: $hasDuration)
                        .accessibilityIdentifier("rating.factor.durationKnown")
                    if hasDuration {
                        Stepper("持续 \(durationMinutes) 分钟", value: $durationMinutes, in: 1...720, step: 5)
                            .accessibilityIdentifier("rating.factor.duration")
                    } else {
                        Text("未填写")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("数量（选填）") {
                    Toggle("记录数量", isOn: $hasQuantity)
                        .accessibilityIdentifier("rating.factor.quantityKnown")
                    if hasQuantity {
                        TextField("数量，例如 1 或 250", text: $quantityText)
                            .keyboardType(.decimalPad)
                            .accessibilityIdentifier("rating.factor.quantity")
                        TextField("单位（选填），例如 杯、支、分钟", text: $quantityUnit)
                            .accessibilityIdentifier("rating.factor.quantityUnit")
                    } else {
                        Text("未填写")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("备注（选填）") {
                    TextField("只写你愿意记下的内容", text: $note, axis: .vertical)
                        .lineLimit(1...4)
                        .accessibilityIdentifier("rating.factor.note")
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("rating.factor.message")
                    }
                }

                Section {
                    Text("时间、持续时长、数量和备注都是选填。关闭开关会清除这一项并保持未知。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("因素详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .accessibilityIdentifier("rating.factor.save")
                }
            }
        }
    }

    private func save() {
        var updated = factor
        var quantityValue: Double?
        if hasQuantity {
            let text = quantityText.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ",", with: ".")
            guard let parsed = Double(text), parsed.isFinite, parsed >= 0 else {
                message = "数量需要是大于等于 0 的数字；不需要填写就关闭“记录数量”。"
                return
            }
            quantityValue = parsed
        }
        let unit = quantityUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCustom = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.occurredAt = hasOccurredAt ? occurredAt : nil
        updated.durationMinutes = hasDuration ? durationMinutes : nil
        updated.quantity = quantityValue
        updated.quantityUnit = hasQuantity && !unit.isEmpty ? unit : nil
        updated.note = trimmedNote.isEmpty ? nil : trimmedNote
        updated.customLabel = factor.kind == .other && !trimmedCustom.isEmpty ? trimmedCustom : nil
        onSave(updated)
        dismiss()
    }

    private static func numberText(_ value: Double) -> String {
        if value == value.rounded() { return String(format: "%.0f", value) }
        return String(value)
    }
}
