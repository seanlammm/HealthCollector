import SwiftData
import SwiftUI

struct SleepNightView: View {
    let night: SleepNight
    let allNights: [SleepNight]
    let manualSegments: [SleepManualSegment]
    var onChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @State private var showManualEditor = false
    @State private var showQualityEditor = false
    @State private var actionMessage: String?
    @State private var localManualSegments: [SleepManualSegment]
    @State private var localQualityRating: Int?
    @State private var localQualityNote: String

    init(
        night: SleepNight,
        allNights: [SleepNight] = [],
        manualSegments: [SleepManualSegment] = [],
        onChange: @escaping () -> Void = {}
    ) {
        self.night = night
        self.allNights = allNights.isEmpty ? [night] : allNights
        self.manualSegments = manualSegments
        self.onChange = onChange
        _localManualSegments = State(initialValue: manualSegments)
        _localQualityRating = State(initialValue: night.sleepQualityRating)
        _localQualityNote = State(initialValue: night.sleepQualityNote ?? "")
    }

    private var timeZoneIdentifier: String {
        let identifier = night.timeZoneIdentifier
        return identifier.isEmpty ? TimeZone.current.identifier : identifier
    }

    private var thresholdSeconds: TimeInterval {
        Double(SleepRules.fragmentThresholdMinutes) * 60
    }

    private var isShortNight: Bool {
        SleepTrendCalculator.isShortNight(night, allNights: allNights)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                statusCard
                candidateCard
                if let episode = night.mainEpisode {
                    summaryCard(episode)
                    stageCard(episode)
                } else {
                    noMainSleepCard
                }
                otherSleepCard
                comparisonCard
                issueCard
                qualityCard
                manualCard
                disclaimerCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(SleepDisplay.dateLabel(night.wakeDateKey))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showManualEditor) {
            SleepManualEntrySheet(night: night, onSaved: { segment in
                localManualSegments.append(segment)
                onChange()
            })
        }
        .sheet(isPresented: $showQualityEditor) {
            SleepQualityEntrySheet(
                night: night,
                rating: localQualityRating,
                note: localQualityNote,
                onSaved: { rating, note in
                    localQualityRating = rating
                    localQualityNote = note
                    onChange()
                }
            )
        }
    }

    private var statusCard: some View {
        InfoCard(title: "夜晚状态", systemImage: "moon.zzz.fill") {
            HStack {
                SleepStatusBadge(state: night.state)
                Spacer()
                Text("规则 v\(night.ruleVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("醒来日 \(SleepDisplay.dateLabel(night.wakeDateKey)) · \(SleepDisplay.timeZoneLabel(timeZoneIdentifier))")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let source = night.primarySourceName {
                Text("主来源：\(source)")
                    .font(.caption)
                Text("主睡眠：\(night.mainSleepSource.label)\(night.confirmedAt.map { " · 确认于 \(SleepDisplay.dateTime($0, timeZoneIdentifier: timeZoneIdentifier))" } ?? "")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("sleep.night.mainSource")
                if let device = night.primaryDeviceName, !device.isEmpty {
                    Text("设备：\(device)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("本夜没有可归类的主来源睡眠。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let threshold = SleepTrendCalculator.shortNightThreshold(for: night, allNights: allNights) {
                HStack(spacing: 6) {
                    StatusBadge(text: isShortNight ? "个人较短夜" : "个人基线内", color: isShortNight ? .orange : .secondary)
                    Text("近 \(SleepRules.shortNightLookbackDays) 个既往有效夜 p\(SleepRules.shortNightPercentile) ≈ \(SleepDisplay.duration(threshold))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("sleep.night.shortNight")
            }
            if !night.validityReasons.isEmpty {
                Text(night.validityReasons.joined(separator: "；"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let actionMessage {
                Text(actionMessage)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var candidateCard: some View {
        InfoCard(title: "主睡眠候选", systemImage: "checkmark.circle") {
            Text("确认只记录选择，不改变候选起止。候选按主设备 asleep 时长排序；改选后本页与趋势按新候选重算。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if night.allCandidates.isEmpty {
                Text("本夜没有可确认的 Watch 候选。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(night.allCandidates.enumerated()), id: \.element.episodeID) { index, candidate in
                    let selected = candidate.episodeID == night.mainEpisode?.episodeID
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(SleepDisplay.clock(candidate.startDate, timeZoneIdentifier: timeZoneIdentifier))–\(SleepDisplay.clock(candidate.endDate, timeZoneIdentifier: timeZoneIdentifier))")
                                    .font(.caption.monospacedDigit())
                                Text("\(SleepDisplay.duration(candidate.asleepSeconds)) asleep")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if candidate.hasStageOverlap {
                                StatusBadge(text: "分期冲突", color: .red)
                            }
                            if selected {
                                Text("当前")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !selected {
                            Button("改选此候选") {
                                applyOverride(candidate)
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("sleep.night.candidate.\(index)")
                        }
                    }
                    .padding(.vertical, 2)
                    if candidate.episodeID != night.allCandidates.last?.episodeID {
                        Divider()
                    }
                }
                if let main = night.mainEpisode {
                    Button(night.mainSleepSource == .userOverride ? "重新确认当前候选" : "确认当前主睡眠") {
                        applyOverride(main)
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.caption)
                    .disabled(coordinator.isExportingSnapshot)
                    .accessibilityIdentifier("sleep.night.confirm")
                }
            }
            if night.isOverrideStale {
                Text("上次改选候选已失效，系统已回退自动判定；请重新确认。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Text("覆盖记录按 nightID 保存；时区或醒来日变化后不跨夜复用。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func summaryCard(_ episode: SleepEpisode) -> some View {
        InfoCard(title: "夜间汇总", systemImage: "chart.bar.fill") {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                MetricTile(
                    title: "入睡",
                    value: SleepDisplay.clock(episode.startDate, timeZoneIdentifier: timeZoneIdentifier),
                    tint: .indigo
                )
                .accessibilityIdentifier("sleep.night.start")
                MetricTile(
                    title: "醒来",
                    value: SleepDisplay.clock(episode.endDate, timeZoneIdentifier: timeZoneIdentifier),
                    tint: .indigo
                )
                .accessibilityIdentifier("sleep.night.end")
                MetricTile(
                    title: "夜间总睡眠",
                    value: SleepDisplay.duration(night.mainSleepSeconds),
                    detail: "主睡眠 asleep 并集",
                    tint: .teal
                )
                .accessibilityIdentifier("sleep.night.total")
                MetricTile(
                    title: "卧床",
                    value: episode.inBedSeconds.map(SleepDisplay.duration) ?? "未记录",
                    detail: episode.inBedSeconds == nil ? "来源没有 inBed" : "不与睡眠相加",
                    tint: .gray
                )
                .accessibilityIdentifier("sleep.night.bed")
                MetricTile(
                    title: "清醒",
                    value: SleepDisplay.duration(episode.awakeSeconds),
                    detail: "\(episode.awakeSegmentCount) 段",
                    tint: .orange
                )
                .accessibilityIdentifier("sleep.night.awake")
                if let midpoint = night.mainMidpoint {
                    MetricTile(
                        title: "睡眠中点",
                        value: SleepDisplay.clock(midpoint, timeZoneIdentifier: timeZoneIdentifier),
                        detail: "入睡与醒来之间",
                        tint: .secondary
                    )
                    .accessibilityIdentifier("sleep.night.midpoint")
                }
            }
            Text("夜间总睡眠只统计主睡眠的 asleep 并集，不含卧床与其他睡眠段；其他睡眠段单列。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func stageCard(_ episode: SleepEpisode) -> some View {
        let asleepSlices = SleepStage.allCases
            .filter { $0.isAsleep && (episode.stageSeconds[$0] ?? 0) > 0 }
            .sorted { $0.displayOrder < $1.displayOrder }
            .map { SleepStageSlice(stage: $0, seconds: episode.stageSeconds[$0] ?? 0) }
        let awakeSlice = episode.awakeSeconds > 0
            ? [SleepStageSlice(stage: .awake, seconds: episode.awakeSeconds)]
            : []
        let barSlices = asleepSlices + awakeSlice
        return InfoCard(title: "睡眠分期", systemImage: "waveform.path.ecg") {
            if asleepSlices.isEmpty {
                Text("主睡眠没有可用的分期数据；这不会让本夜自动失效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                SleepStageBar(slices: barSlices)
                SleepStageLegend(episode: episode, includeAwake: true)
                Divider()
                if let inBed = episode.inBedSeconds, inBed > 0 {
                    Text("卧床轨道")
                        .font(.caption.weight(.medium))
                    SleepStageBar(
                        slices: [SleepStageSlice(stage: .inBed, seconds: inBed)],
                        identifier: "sleep.night.bedBar"
                    )
                    Text("\(SleepDisplay.duration(inBed)) · 不与睡眠相加")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("卧床：来源未记录 inBed，不补造。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var noMainSleepCard: some View {
        InfoCard(title: "夜间汇总", systemImage: "chart.bar.fill") {
            EmptyState(
                title: "没有可判定的主睡眠",
                message: "需要 Apple Watch 的有效 asleep 样本才能形成主睡眠；其他来源只作对照，不补位。",
                systemImage: "bed.double"
            )
        }
    }

    private var otherSleepCard: some View {
        InfoCard(title: "午睡与其他", systemImage: "sun.max.fill") {
            if night.otherSleep.isEmpty {
                Text("本夜没有主睡眠之外的其他睡眠段。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(night.otherSleep) { episode in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(SleepDisplay.clock(episode.startDate, timeZoneIdentifier: timeZoneIdentifier))–\(SleepDisplay.clock(episode.endDate, timeZoneIdentifier: timeZoneIdentifier))")
                                .font(.caption.monospacedDigit())
                            Text(SleepDisplay.duration(episode.asleepSeconds))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if episode.hasStageOverlap {
                            StatusBadge(text: "分期冲突", color: .red)
                        }
                        StatusBadge(
                            text: episode.asleepSeconds < thresholdSeconds ? "碎片" : "午睡",
                            color: episode.asleepSeconds < thresholdSeconds ? .secondary : .orange
                        )
                    }
                    if episode.episodeID != night.otherSleep.last?.episodeID {
                        Divider()
                    }
                }
                Text("不设最短时长；少于 \(SleepRules.fragmentThresholdMinutes) 分钟的段折叠为碎片，全部保留可查。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var comparisonCard: some View {
        InfoCard(title: "来源对照", systemImage: "arrow.left.arrow.right") {
            DisclosureGroup("查看其他来源（\(night.comparison.count)）") {
                if night.comparison.isEmpty {
                    Text("本夜没有其他来源的睡眠样本。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(night.comparison) { comparison in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(comparison.sourceName)
                                        .font(.caption)
                                    Text(comparison.sourceCategory.label)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(SleepDisplay.duration(comparison.asleepSeconds))
                                        .font(.caption.monospacedDigit())
                                }
                                Text("\(SleepDisplay.clock(comparison.startDate, timeZoneIdentifier: timeZoneIdentifier))–\(SleepDisplay.clock(comparison.endDate, timeZoneIdentifier: timeZoneIdentifier)) · \(comparison.note)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("sleep.night.comparison")
            Text("其他来源仅对照，不补位；跨来源差异不视为冲突。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var issueCard: some View {
        InfoCard(title: "冲突与有效夜", systemImage: "exclamationmark.triangle.fill") {
            if night.issues.isEmpty {
                Text("未发现冲突。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(night.issues) { issue in
                    SleepIssueRow(issue: issue)
                }
            }
            if night.isValid {
                Text("本夜计入有效夜：有 Watch asleep、可定主睡眠、主睡眠无阻塞性异常且完整。")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else {
                Text("本夜不计入有效夜。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var qualityCard: some View {
        InfoCard(title: "睡感", systemImage: "heart.text.square.fill") {
            if let rating = localQualityRating {
                Text(String(repeating: "★", count: max(0, min(5, rating))) + String(repeating: "☆", count: max(0, 5 - rating)))
                    .font(.body)
                    .foregroundStyle(.pink)
                    .accessibilityIdentifier("sleep.night.quality")
                if !localQualityNote.isEmpty {
                    Text(localQualityNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("尚未记录睡感。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("添加/修改睡感备注") {
                showQualityEditor = true
            }
            .buttonStyle(.bordered)
            .font(.caption)
            .disabled(coordinator.isExportingSnapshot)
            .accessibilityIdentifier("sleep.night.qualityEdit")
            Text("睡感是用户主观标注，不是自动评分，也不会改变睡眠分期。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var manualCard: some View {
        InfoCard(title: "手动补记", systemImage: "square.and.pencil") {
            if localManualSegments.isEmpty {
                Text("还没有手动补记。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(localManualSegments) { segment in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("\(SleepDisplay.clock(segment.startDate, timeZoneIdentifier: segment.timeZoneIdentifier))–\(SleepDisplay.clock(segment.endDate, timeZoneIdentifier: segment.timeZoneIdentifier))")
                                .font(.caption.monospacedDigit())
                            Spacer()
                            Text(SleepDisplay.duration(segment.durationSeconds))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if segment.overlaps(start: night.mainEpisode?.startDate ?? .distantPast, end: night.mainEpisode?.endDate ?? .distantPast) {
                            StatusBadge(text: "与主睡眠重叠", color: .orange)
                        }
                        if !segment.note.isEmpty {
                            Text(segment.note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("sleep.night.manualSegment")
                    Divider()
                }
            }
            Text("手动补记是独立层：不参与主睡眠、有效夜、趋势或总睡眠，也不修改原始样本。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Button("添加手动补记") {
                showManualEditor = true
            }
            .buttonStyle(.bordered)
            .disabled(coordinator.isExportingSnapshot)
            .accessibilityIdentifier("sleep.night.manual")
        }
    }

    private var disclaimerCard: some View {
        InfoCard(title: "口径", systemImage: "info.circle") {
            Text("主来源为 Apple Watch；合并间隔 \(SleepRules.mergeGapMinutes) 分钟，碎片阈值 \(SleepRules.fragmentThresholdMinutes) 分钟。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text("睡眠分期与时长受佩戴、系统调度和传感器影响；本页只呈现记录与规则结果，不提供医学诊断。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func applyOverride(_ candidate: SleepEpisode) {
        if let blocked = SnapshotWritePolicy.annotationSaveBlockedReason(
            isExportingSnapshot: coordinator.isExportingSnapshot
        ) {
            actionMessage = blocked
            return
        }
        do {
            try SleepAnnotationStore.saveOverride(
                context: context,
                night: night,
                candidateID: candidate.episodeID,
                isDemo: app.isDemo
            )
            onChange()
            dismiss()
        } catch {
            actionMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}

private struct SleepManualEntrySheet: View {
    let night: SleepNight
    var onSaved: (SleepManualSegment) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(AppState.self) private var app
    @State private var startDate: Date
    @State private var endDate: Date
    @State private var note = ""
    @State private var errorMessage: String?

    init(night: SleepNight, onSaved: @escaping (SleepManualSegment) -> Void) {
        self.night = night
        self.onSaved = onSaved
        let end = night.mainEpisode?.endDate ?? Date()
        _startDate = State(initialValue: end.addingTimeInterval(-8 * 3600))
        _endDate = State(initialValue: end)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("时间") {
                    DatePicker("开始", selection: $startDate)
                        .accessibilityIdentifier("sleep.manual.start")
                    DatePicker("结束", selection: $endDate)
                        .accessibilityIdentifier("sleep.manual.end")
                }
                Section("备注") {
                    TextField("例如：补记午睡、夜间醒来", text: $note, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityIdentifier("sleep.manual.note")
                }
                Section {
                    Text("手动补记不参与主睡眠、有效夜、趋势或总睡眠，也不会修改 HealthKit 原始样本。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("手动补记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .accessibilityIdentifier("sleep.manual.save")
                }
            }
        }
    }

    private func save() {
        guard endDate > startDate else {
            errorMessage = "结束时间必须晚于开始时间。"
            return
        }
        guard endDate.timeIntervalSince(startDate) <= Double(SleepRules.maxSleepDurationMinutes * 60) else {
            errorMessage = "手动补记不能超过 24 小时。"
            return
        }
        if let blocked = SnapshotWritePolicy.annotationSaveBlockedReason(isExportingSnapshot: false) {
            errorMessage = blocked
            return
        }
        do {
            let zone = night.timeZoneIdentifier.isEmpty ? TimeZone.current.identifier : night.timeZoneIdentifier
            let annotation = try SleepAnnotationStore.saveManual(
                context: context,
                startDate: startDate,
                endDate: endDate,
                timeZoneIdentifier: zone,
                note: note,
                isDemo: app.isDemo
            )
            let segment = SleepManualSegment(
                annotationID: annotation.annotationID,
                startDate: startDate,
                endDate: endDate,
                timeZoneIdentifier: zone,
                note: note
            )
            onSaved(segment)
            dismiss()
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}

private struct SleepQualityEntrySheet: View {
    let night: SleepNight
    let rating: Int?
    let note: String
    var onSaved: (Int?, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(AppState.self) private var app
    @State private var value: Int
    @State private var text: String
    @State private var errorMessage: String?

    init(night: SleepNight, rating: Int?, note: String, onSaved: @escaping (Int?, String) -> Void) {
        self.night = night
        self.rating = rating
        self.note = note
        self.onSaved = onSaved
        _value = State(initialValue: rating ?? 3)
        _text = State(initialValue: note)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("睡感") {
                    Picker("评分", selection: $value) {
                        ForEach(1...5, id: \.self) { score in
                            Text("\(score)").tag(score)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sleep.quality.rating")
                }
                Section("备注") {
                    TextField("可选", text: $text, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityIdentifier("sleep.quality.note")
                }
                Section {
                    Text("睡感是主观标注，不是自动评分。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("睡感备注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .accessibilityIdentifier("sleep.quality.save")
                }
            }
        }
    }

    private func save() {
        do {
            _ = try SleepAnnotationStore.saveQuality(
                context: context,
                night: night,
                rating: value,
                note: text,
                isDemo: app.isDemo
            )
            onSaved(value, text)
            dismiss()
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}
