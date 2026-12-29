import SwiftUI
import SwiftData
import HealthSyncCore

/// 011j-3：所有手机端自评共用的一页。五档心理压力与选填详情都在同一页：
/// 首次选档保存整份草稿；此后每次改动只更新同一条记录。底部「确认退出」固定可见，
/// 写入失败/被导出阻塞时保留草稿并提示重试，不会误报成功。
@MainActor
struct SelfRatingEditorView: View {
    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var modelContext
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SubjectiveRatingEntity.updatedAt, order: .reverse)
    private var storedRatings: [SubjectiveRatingEntity]
    @Query(sort: \PhoneStatusHistoryEntity.asOf, order: .reverse)
    private var storedJudgments: [PhoneStatusHistoryEntity]

    let prompt: PhonePendingPrompt?
    let existingRecord: SubjectiveRatingRecord?
    let baseContext: SubjectiveRatingContext
    let initialOccurredAt: Date?
    let idPrefix: String
    let levelIDPrefix: String
    let navigationTitleText: String
    let allowsTimeEditing: Bool
    let allowsCancel: Bool
    let externalBusy: Bool
    let externalNotice: String?
    let isPromptCurrent: (() -> Bool)?
    let onSleep: (() -> Void)?
    let onSkip: (() -> Void)?
    let onClose: (() -> Void)?
    let onCancel: (() -> Void)?
    /// 011r-1：偏离待评的「我正在运动」与「手动结束这次偏离」入口。
    let onMotion: (() -> Void)?
    let onManualEnd: (() -> Void)?

    @State private var model: SelfRatingEditorModel?
    @State private var mustShowAllFactors = false
    @State private var editingFactor: SubjectiveFactor?
    @State private var showWithdrawConfirmation = false
    @State private var showUndoDiscardConfirmation = false
    @State private var showDiscardUnsavedConfirmation = false

    init(
        prompt: PhonePendingPrompt? = nil,
        existingRecord: SubjectiveRatingRecord? = nil,
        context: SubjectiveRatingContext = .spontaneous,
        initialOccurredAt: Date? = nil,
        idPrefix: String,
        levelIDPrefix: String? = nil,
        navigationTitleText: String = "自评",
        allowsTimeEditing: Bool? = nil,
        allowsCancel: Bool = true,
        externalBusy: Bool = false,
        externalNotice: String? = nil,
        isPromptCurrent: (() -> Bool)? = nil,
        onSleep: (() -> Void)? = nil,
        onSkip: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil,
        onCancel: (() -> Void)? = nil,
        onMotion: (() -> Void)? = nil,
        onManualEnd: (() -> Void)? = nil
    ) {
        self.prompt = prompt
        self.existingRecord = existingRecord
        self.baseContext = existingRecord?.context ?? prompt?.ratingContext ?? context
        self.initialOccurredAt = initialOccurredAt
        self.idPrefix = idPrefix
        self.levelIDPrefix = levelIDPrefix ?? "\(idPrefix).level"
        self.navigationTitleText = navigationTitleText
        self.allowsTimeEditing = allowsTimeEditing ?? (prompt == nil)
        self.allowsCancel = allowsCancel
        self.externalBusy = externalBusy
        self.externalNotice = externalNotice
        self.isPromptCurrent = isPromptCurrent
        self.onSleep = onSleep
        self.onSkip = onSkip
        self.onClose = onClose
        self.onCancel = onCancel
        self.onMotion = onMotion
        self.onManualEnd = onManualEnd
    }

    private var taskKey: String {
        if let existingRecord { return "record-\(existingRecord.id.uuidString)" }
        if let prompt { return "prompt-\(prompt.id)" }
        return "new-\(baseContext.rawValue)-\(initialOccurredAt?.timeIntervalSince1970 ?? 0)"
    }

    private var history: [SubjectiveRatingRecord] {
        storedRatings.filter { $0.isDemo == app.isDemo }.compactMap { try? $0.decodeRecord() }
    }

    private var shownNotice: String? { model?.notice ?? externalNotice }
    private var shownNoticeIsError: Bool { model?.notice != nil ? (model?.noticeIsError ?? false) : externalNotice != nil }

    private var noticeID: String {
        switch idPrefix {
        case "rating.detail": return "rating.detail.saveStatus"
        case "status.pending": return "status.notice"
        case "rating.backfill": return "rating.backfill.message"
        default: return "\(idPrefix).notice"
        }
    }

    private var pendingLabelID: String {
        idPrefix == "status.pending" ? "status.module.pending" : "\(idPrefix).pending"
    }

    var body: some View {
        Group {
            if let model {
                content(model)
            } else {
                ProgressView("正在准备自评…")
                    .accessibilityIdentifier("\(idPrefix).preparing")
            }
        }
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            if allowsCancel {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { cancel() }
                        .accessibilityIdentifier("\(idPrefix).cancel")
                }
            }
        }
        .task(id: taskKey) { prepareModelIfNeeded() }
        .sheet(item: $editingFactor) { factor in
            SubjectiveFactorEditorView(factor: factor) { updated in
                model?.setFactor(updated)
                editingFactor = nil
            }
        }
        .confirmationDialog(
            "撤回这条自评？",
            isPresented: $showWithdrawConfirmation,
            titleVisibility: .visible
        ) {
            Button("撤回", role: .destructive) {
                let discardUnsaved = model?.retryPending == true && model?.hasUnsavedChanges == true
                _ = model?.withdraw(discardingUnsavedChanges: discardUnsaved)
            }
            Button("取消", role: .cancel) {}
        } message: {
            if model?.retryPending == true, model?.hasUnsavedChanges == true {
                Text("还有未保存的修改：撤回会放弃这些输入，不会先重试保存。记录仍会保留在历史里，之后可恢复。")
            } else {
                Text("记录仍会保留在历史里，之后可恢复；不会改变任何传感器事实。")
            }
        }
        .confirmationDialog(
            "还有未保存的修改",
            isPresented: $showUndoDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("放弃未保存修改并撤销", role: .destructive) {
                _ = model?.undoLastEdit(discardingUnsavedChanges: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("「撤销上次修改」会用上次保存的内容覆盖当前输入。若要保留输入，请先点「重试保存」。")
        }
        .confirmationDialog(
            "放弃未保存的输入并退出？",
            isPresented: $showDiscardUnsavedConfirmation,
            titleVisibility: .visible
        ) {
            Button("放弃并退出", role: .destructive) {
                if model?.discardUnsavedInputAndExit() == true { close() }
            }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("本次评分还没有保存。退出不会写入评分，也不会保留这些输入。")
        }
        .interactiveDismissDisabled(true)
    }

    private func prepareModelIfNeeded() {
        guard model == nil else { return }
        let isDemo = app.isDemo
        let repository = SubjectiveRatingRepository(context: modelContext, isDemo: isDemo)
        let integration = LiveStatusIntegrationCoordinator.shared
        let coordinator = coordinator
        let modelContext = modelContext
        let capturedPrompt = prompt
        let capturedRecord = existingRecord
        let resolvedContext = capturedRecord?.context ?? capturedPrompt?.ratingContext ?? baseContext
        let scheduledPromptEventID = capturedPrompt?.ratingContext == .scheduledPrompt ? capturedPrompt?.id : nil
        let promptEventID = capturedPrompt?.id
        let promptIntentID = capturedPrompt?.intentID
        let originalReminderAt = capturedPrompt?.dueAt
        let defaultPromptCurrent: () -> Bool = {
            guard let capturedPrompt else { return true }
            return integration.pendingPromptForPresentedNotification()?.id == capturedPrompt.id
        }
        let currentCheck = isPromptCurrent ?? defaultPromptCurrent

        model = SelfRatingEditorModel(
            prompt: capturedPrompt,
            context: resolvedContext,
            initialRecord: capturedRecord,
            initialOccurredAt: initialOccurredAt ?? Date(),
            isDemo: isDemo,
            isPromptCurrent: currentCheck,
            blockReason: {
                SnapshotWritePolicy.subjectiveRatingSaveBlockedReason(isExportingSnapshot: coordinator.isExportingSnapshot)
            },
            createRecord: { snapshot, at in
                try repository.create(
                    at: at, snapshot: snapshot, context: resolvedContext,
                    scheduledPromptEventID: scheduledPromptEventID,
                    promptEventID: promptEventID,
                    promptIntentID: promptIntentID,
                    originalReminderAt: originalReminderAt
                )
            },
            updateRecord: { id, at, snapshot in
                try repository.applyEdit(id: id, at: at) { current in current = snapshot }
            },
            linkRecord: { eventID, ratingID, level, at in
                integration.recordRating(
                    eventID: eventID, ratingID: ratingID, at: at,
                    ratingLevel: level, roundID: promptIntentID
                )
            },
            rollback: { modelContext.rollback() },
            undoRecord: { id, at in try repository.undoLastEdit(id: id, at: at) },
            withdrawRecord: { id, at in try repository.withdraw(id: id, at: at) },
            restoreRecord: { id, at in try repository.restore(id: id, at: at) }
        )
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private func cancel() {
        if let onCancel { onCancel() }
        else if let onClose { onClose() }
        else { dismiss() }
    }

    @ViewBuilder
    private func content(_ model: SelfRatingEditorModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let prompt {
                    promptHeader(prompt, model: model)
                } else if existingRecord == nil {
                    newContextHeader
                } else {
                    Text("这是已经保存的自评。改档、补填或清空会更新同一条记录；已撤回时请先恢复。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let saved = model.savedRecord, existingRecord != nil {
                    recordHeader(saved)
                }
                levelSection(model)
                if let shownNotice {
                    Text(shownNotice)
                        .font(.footnote.weight(shownNoticeIsError ? .medium : .semibold))
                        .foregroundStyle(shownNoticeIsError ? Color.orange : Color.teal)
                        .accessibilityIdentifier(noticeID)
                }
                if let prompt, !model.hasChosenLevel {
                    reminderAlternatives(prompt, model: model)
                }
                detailsSection(model)
                if let saved = model.savedRecord {
                    recordActions(saved, model: model)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 22)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { confirmBar(model) }
    }

    private func promptHeader(_ prompt: PhonePendingPrompt, model: SelfRatingEditorModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("待记录", systemImage: "bell.badge")
                    .font(.title3.weight(.semibold))
                    .accessibilityIdentifier(pendingLabelID)
                Spacer()
                Text("先评后看")
                    .font(.caption.weight(.semibold)).foregroundStyle(.teal)
            }
            Text(prompt.message).font(.title2.weight(.semibold))
            if let dueAt = prompt.dueAt {
                Text("原提醒 \(PhoneStatusFormat.dateTime(dueAt, calendar: .current))")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("\(idPrefix).reminderAt")
            } else {
                Text("原提醒时间未知")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("\(idPrefix).reminderAt")
            }
            if let createdAt = model.savedRecord?.createdAt {
                Text("首次作答 \(PhoneStatusFormat.dateTime(createdAt, calendar: .current))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(idPrefix).firstAnsweredAt")
            }
            Text("点一档会立即保存心理压力。身体疲劳、精神疲劳、影响因素和备注都可以选填；未填保持未填。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var newContextHeader: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(baseContext.displayName)
                .font(.title2.weight(.semibold))
            Text(SubjectiveRatingLevel.question)
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("五档只表示你的感受，不换算成十分制。这是主观自评，不会由健康数据替你选择。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func recordHeader(_ record: SubjectiveRatingRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(record.psychologicalStress.face).font(.largeTitle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.psychologicalStress.displayName).font(.headline)
                    Text("\(record.context.displayName) · \(record.source.displayName) · \(SubjectiveRatingDisplay.timeText(record.occurredAt))")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("记录版本 \(record.revision) · \(record.changes.count) 条变更历史")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if record.isWithdrawn {
                Label("已撤回：记录和变更历史仍保留；可点底部恢复。", systemImage: "trash.slash")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    private func levelSection(_ model: SelfRatingEditorModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("心理压力（必填）").font(.headline)
            RatingLevelGrid(selected: model.draft.level, idPrefix: levelIDPrefix) { level in
                model.chooseLevel(level)
            }
            Text("五档只表示你的感受，不换算成十分制。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .disabled(model.isWorking || model.isWithdrawn || externalBusy)
        .opacity(model.isWorking ? 0.6 : 1)
    }

    @ViewBuilder
    private func reminderAlternatives(_ prompt: PhonePendingPrompt, model: SelfRatingEditorModel) -> some View {
        Button { onSleep?() } label: {
            Label("我正在睡觉", systemImage: "bed.double")
        }
        .buttonStyle(.bordered)
        .disabled(model.isWorking || externalBusy)
        .accessibilityIdentifier("\(idPrefix).sleep")
        Text("只记下这条提醒时你正在睡觉：不生成压力评分，也不代表整段睡眠。")
            .font(.caption).foregroundStyle(.secondary)
        if prompt.ratingContext == .deviationPrompt, let onMotion {
            Button { onMotion() } label: {
                Label("我正在运动", systemImage: "figure.run")
            }
            .buttonStyle(.bordered)
            .disabled(model.isWorking || externalBusy)
            .accessibilityIdentifier("\(idPrefix).motion")
            Text("把这次偏离记为运动：保留原判定与事件，不填压力等级；确认后停止该事件的后续提醒，并从日常基线排除此次运动区间。")
                .font(.caption).foregroundStyle(.secondary)
            if let onManualEnd {
                Button { onManualEnd() } label: {
                    Label("手动结束这次偏离", systemImage: "stop.circle")
                }
                .buttonStyle(.bordered)
                .disabled(model.isWorking || externalBusy)
                .accessibilityIdentifier("\(idPrefix).manualEnd")
                Text("手动结束只结束当前偏离事件并停止其后续提醒；不会删除已采集的数据或已保存的评分。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Button(idPrefix == "status.pending" ? "跳过，看详情" : "跳过这条提醒") { onSkip?() }
            .buttonStyle(.bordered)
            .disabled(model.isWorking || externalBusy)
            .accessibilityIdentifier("\(idPrefix).skip")
        Text("这里只处理你点开的这条提醒；其他提醒保持原状。")
            .font(.caption2).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func detailsSection(_ model: SelfRatingEditorModel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("详细自评（选填）")
                .font(.headline)
                .accessibilityIdentifier("\(idPrefix).detailsTitle")
            Text("可以全留空；未填保持未填写，不会写成零。改档、补填或清空都只更新同一条自评。")
                .font(.caption).foregroundStyle(.secondary)
            OptionalRatingLevelPicker(
                title: "身体疲劳",
                selection: model.draft.physicalFatigue,
                idPrefix: "\(idPrefix).physical"
            ) { model.setPhysicalFatigue($0) }
            OptionalRatingLevelPicker(
                title: "精神疲劳",
                selection: model.draft.mentalFatigue,
                idPrefix: "\(idPrefix).mental"
            ) { model.setMentalFatigue($0) }
            if allowsTimeEditing { timeSection(model) }
            factorSections(model)
            judgmentLinkSection(model)
            noteSection(model)
            Text("未填的字段保持未填写；每次改动只更新同一条自评。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .disabled(model.isWorking || model.isWithdrawn || externalBusy)
        .opacity(model.isWorking ? 0.6 : 1)
    }

    private func timeSection(_ model: SelfRatingEditorModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("发生时间").font(.callout.weight(.semibold))
            Toggle("知道何时发生", isOn: Binding(
                get: { model.draft.occurredAt != nil },
                set: { known in model.setOccurredAt(known ? Date() : nil) }
            ))
            .accessibilityIdentifier("\(idPrefix).timeKnown")
            if let at = model.draft.occurredAt {
                DatePicker(
                    "发生时间",
                    selection: Binding(
                        get: { model.draft.occurredAt ?? at },
                        set: { model.setOccurredAt($0) }
                    ),
                    displayedComponents: [.date, .hourAndMinute]
                )
            } else {
                Text("时间未知（保持未知，不会用当前时间补齐）")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("主动选出五档时记为当前时间；补记或可改为其它时间，也可保持未知。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func noteSection(_ model: SelfRatingEditorModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("备注（可选）").font(.callout.weight(.medium))
            TextField(
                "只写你愿意记下的内容",
                text: Binding(
                    get: { model.draft.note },
                    set: { model.setNote($0) }
                ),
                axis: .vertical
            )
            .lineLimit(1...4)
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("\(idPrefix).note")
        }
    }

    @ViewBuilder
    private func factorSections(_ model: SelfRatingEditorModel) -> some View {
        Text("已选因素（\(model.draft.factors.count)）")
            .font(.callout.weight(.semibold))
        if model.draft.factors.isEmpty {
            Text("还没有选择。因素全部由你点选，App 不会推断原因。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(model.draft.factors) { factor in
            Button { editingFactor = factor } label: {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(factor.displayName).font(.callout.weight(.medium))
                        Text(SubjectiveRatingDisplay.factorDetailSummary(factor))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(idPrefix).factor.edit.\(factor.kind.rawValue)")
        }
        if let other = model.draft.factors.first(where: { $0.kind == .other }) {
            TextField(
                "其他因素名称（可留空）",
                text: Binding(
                    get: { other.customLabel ?? "" },
                    set: { model.setOtherLabel($0) }
                )
            )
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("\(idPrefix).otherLabel")
        }
        Text("点已选因素可补发生时间、持续分钟数、数量和备注，也可清除已知时间。默认发生时间未知。")
            .font(.caption2).foregroundStyle(.secondary)
        Divider()
        Text(mustShowAllFactors ? "全部候选因素（多选）" : "常用与最近选择（最多 6 项，多选）")
            .font(.callout.weight(.semibold))
        if mustShowAllFactors {
            ForEach(SubjectiveFactorGroup.allCases, id: \.rawValue) { group in
                let kinds = SubjectiveFactorKind.allCases.filter { $0.group == group }
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.displayName).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
                        ForEach(kinds) { kind in factorChip(kind, model: model) }
                    }
                }
                .padding(.vertical, 3)
            }
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
                ForEach(suggestedKinds(model), id: \.rawValue) { kind in factorChip(kind, model: model) }
            }
        }
        Button(mustShowAllFactors ? "收起全部因素" : "展开全部 30 个因素") {
            mustShowAllFactors.toggle()
        }
        .accessibilityIdentifier("\(idPrefix).factor.expand")
        Text("“无明显因素”和“不清楚”与具体因素互斥；“其他”可以和具体项并存。选择只代表你确认的候选，不代表 App 推断。")
            .font(.caption2).foregroundStyle(.secondary)
    }

    private func suggestedKinds(_ model: SelfRatingEditorModel) -> [SubjectiveFactorKind] {
        let recordID = model.savedRecord?.id ?? UUID()
        var kinds = SubjectiveRatingDisplay.suggestedKinds(history: history, excluding: recordID, limit: 6)
        for factor in model.draft.factors where !kinds.contains(factor.kind) {
            if kinds.count < 6 { kinds.append(factor.kind) }
        }
        return kinds
    }

    private func factorChip(_ kind: SubjectiveFactorKind, model: SelfRatingEditorModel) -> some View {
        let selected = model.draft.factors.contains { $0.kind == kind }
        return Button { model.toggleFactor(kind) } label: {
            Text(kind.displayName)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.teal : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .padding(.horizontal, 7)
                .background(
                    selected ? Color.teal.opacity(0.15) : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(selected ? Color.teal : Color.clear, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("\(idPrefix).factor.\(kind.rawValue)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func judgmentCandidates(_ model: SelfRatingEditorModel) -> [PhoneStatusHistoryEntity] {
        SubjectiveRatingJudgmentCandidateSelection.candidates(
            from: storedJudgments, isDemo: app.isDemo, occurredAt: model.draft.occurredAt
        )
    }

    private func judgmentStatusText(_ entity: PhoneStatusHistoryEntity) -> String {
        DeviationStatus(rawValue: entity.statusRaw)?.displayName ?? entity.statusRaw
    }

    @ViewBuilder
    private func judgmentLinkSection(_ model: SelfRatingEditorModel) -> some View {
        Text("关联当时的状态判断（可选）").font(.callout.weight(.semibold))
        if let link = model.draft.judgmentLink {
            VStack(alignment: .leading, spacing: 4) {
                Text("已由你关联：\(link.status.displayName)")
                    .font(.callout.weight(.medium))
                Text("判定 \(SubjectiveRatingDisplay.timeText(link.asOf)) · 记录 \(SubjectiveRatingDisplay.timeText(link.recordedAt))")
                    .font(.caption).foregroundStyle(.secondary)
                Text("规则 \(link.policyVersion)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("\(idPrefix).judgment.linked")
            Button("解除关联") { model.setJudgmentLink(nil) }
                .accessibilityIdentifier("\(idPrefix).judgment.unlink")
            if model.draft.occurredAt == nil {
                Text("发生时间未知；已保留你选择的关联，不会自动补时间。")
                    .font(.caption2).foregroundStyle(.secondary)
            } else if abs(link.asOf.timeIntervalSince(model.draft.occurredAt ?? link.asOf))
                > DeviationScorePolicy.current.freshnessSeconds {
                Text("当前发生时间与关联判断相隔超过 4 小时；关联不会自动解除。")
                    .font(.caption2).foregroundStyle(.orange)
            }
        } else if model.draft.occurredAt == nil {
            Text("发生时间未知。先确认发生时间，再从带时间的已记录状态判断中自行选择；App 不会猜时间或自动关联。")
                .font(.footnote).foregroundStyle(.secondary)
        } else if judgmentCandidates(model).isEmpty {
            Text("发生时间前后 4 小时内没有已记录的状态判断。这里不补写、不由指标反推，也不自动归因。")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Text("下面只是前后 4 小时内已记录的状态判断，按时间接近程度排列。点一条才会建立关联；没有自动推荐或原因推断。")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(Array(judgmentCandidates(model).enumerated()), id: \.element.recordKey) { index, entity in
                Button {
                    if let link = SubjectiveRatingJudgmentCandidateSelection.link(from: entity) {
                        model.setJudgmentLink(link)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("关联：\(judgmentStatusText(entity)) · 判定 \(SubjectiveRatingDisplay.timeText(entity.asOf))")
                            .font(.callout.weight(.medium))
                        Text("记录于 \(SubjectiveRatingDisplay.timeText(entity.recordedAt)) · \(entity.policyVersion)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("\(idPrefix).judgment.candidate.\(index)")
            }
        }
        Text("这是你的主动选择，不是因果结论：不改写原始传感器事实、当时的状态判断或五档自评；可以修改、撤销和解除。")
            .font(.caption2).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func recordActions(_ record: SubjectiveRatingRecord, model: SelfRatingEditorModel) -> some View {
        Divider()
        Text("编辑与撤回").font(.headline)
        Button {
            if model.retryPending && model.hasUnsavedChanges {
                showUndoDiscardConfirmation = true
            } else {
                _ = model.undoLastEdit()
            }
        } label: {
            Label("撤销上次修改", systemImage: "arrow.uturn.backward")
        }
        .disabled(!record.canUndoLastEdit || record.isWithdrawn || model.isWorking)
        .accessibilityIdentifier("\(idPrefix).undo")
        if record.isWithdrawn {
            Button {
                _ = model.restore()
            } label: {
                Label("恢复这条自评", systemImage: "arrow.uturn.forward")
            }
            .accessibilityIdentifier("\(idPrefix).restore")
        } else {
            Button(role: .destructive) {
                showWithdrawConfirmation = true
            } label: {
                Label("撤回这条自评", systemImage: "trash")
            }
            .accessibilityIdentifier("\(idPrefix).withdraw")
        }
        Text("每次修改保留前值与后值。撤销只回滚紧邻一次修改，不删除历史；撤回后可恢复。")
            .font(.caption2).foregroundStyle(.secondary)
        NavigationLink("查看变更历史（\(record.changes.count)）") {
            SubjectiveRatingHistoryView(record: record)
        }
        .accessibilityIdentifier("\(idPrefix).history")
        .disabled(model.isWorking)
    }

    private func confirmBar(_ model: SelfRatingEditorModel) -> some View {
        VStack(spacing: 10) {
            if model.retryPending {
                Text("上次保存未成功，输入已保留。")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("\(idPrefix).retryHint")
                Button("重试保存") { model.retry() }
                    .buttonStyle(.bordered)
                    .disabled(model.isWorking)
                    .accessibilityIdentifier("\(idPrefix).retry")
            } else if model.noticeIsError {
                Text("请先处理上方提示；确认退出不会丢弃输入。")
                    .font(.caption).foregroundStyle(.orange)
            }
            if model.canAbandonUnsavedInput {
                Button("放弃未保存的输入并退出", role: .destructive) {
                    showDiscardUnsavedConfirmation = true
                }
                .buttonStyle(.bordered)
                .disabled(model.isWorking)
                .accessibilityIdentifier("\(idPrefix).discardExit")
            }
            Button("确认退出") {
                if model.confirmExit() { close() }
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            .disabled(!model.hasSavedLevel || model.isWorking || externalBusy)
            .accessibilityIdentifier("\(idPrefix).confirmExit")
            Text("选档即保存。未选前不可确认退出；退出前会保存尚未写入的编辑。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }
}
