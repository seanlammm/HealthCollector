import HealthSyncCore
import SwiftData
import SwiftUI

/// 011b 手机自评首页：五档单击立即落库，选填项进入同一条记录继续补。
enum SubjectiveRatingDisplay {
    /// 没有历史时只显示一小把常用候选；有历史时优先突出用户自己选择过的因素。
    static let defaultFactorKinds: [SubjectiveFactorKind] = [
        .work, .sleepDeprivation, .interpersonal, .anxiety, .caffeine, .exerciseAndRecovery
    ]

    static func timeText(_ date: Date?) -> String {
        guard let date else { return "时间未知" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: date)
    }

    static func changeTimeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm:ss"
        return formatter.string(from: date)
    }

    static func suggestedKinds(
        history: [SubjectiveRatingRecord],
        excluding recordID: UUID?,
        limit: Int = 6
    ) -> [SubjectiveFactorKind] {
        let otherRecords = history.filter { $0.id != recordID }
        var result = SubjectiveRatingRecord.frequentFactorKinds(from: otherRecords, limit: limit)
        if result.isEmpty { return Array(defaultFactorKinds.prefix(limit)) }
        for kind in defaultFactorKinds where result.count < limit && !result.contains(kind) {
            result.append(kind)
        }
        return result
    }

    static func snapshotSummary(_ snapshot: SubjectiveRatingSnapshot?) -> String {
        guard let snapshot else { return "新建" }
        var parts = [snapshot.psychologicalStress.displayName]
        if let fatigue = snapshot.physicalFatigue { parts.append("身体疲劳：\(fatigue.displayName)") }
        if let fatigue = snapshot.mentalFatigue { parts.append("精神疲劳：\(fatigue.displayName)") }
        if !snapshot.factors.isEmpty {
            parts.append("因素：" + snapshot.factors.map(\.displayName).joined(separator: "、"))
        }
        if !snapshot.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("有备注")
        }
        if snapshot.state == .withdrawn { parts.append("已撤回") }
        return parts.joined(separator: " · ")
    }

    static func factorDetailSummary(_ factor: SubjectiveFactor) -> String {
        var parts = [factor.occurredAt.map { "时间 " + timeText($0) } ?? "时间未知"]
        if let minutes = factor.durationMinutes { parts.append("持续 \(minutes) 分钟") }
        if let quantity = factor.quantity {
            let amount = quantity.formatted(.number.precision(.fractionLength(0...2)))
            let unit = factor.quantityUnit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            parts.append("数量 \(amount)\(unit.isEmpty ? "" : " " + unit)")
        }
        if let note = factor.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            parts.append("备注：\(note)")
        }
        return parts.joined(separator: " · ")
    }
}

/// 五档宫格：表情与文字来自共享契约；点击即回调，没有确认弹窗或十分制换算。
struct RatingLevelGrid: View {
    let selected: SubjectiveRatingLevel?
    let idPrefix: String
    let onSelect: (SubjectiveRatingLevel) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 5)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(SubjectiveRatingLevel.allCases) { level in
                let isSelected = selected == level
                Button { onSelect(level) } label: {
                    VStack(spacing: 3) {
                        Text(level.face)
                            .font(.system(size: 27))
                            .accessibilityHidden(true)
                        Text(level.displayName)
                            .font(.caption2.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        isSelected ? Color.teal.opacity(0.16) : Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(isSelected ? Color.teal : Color.clear, lineWidth: 1.5)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(idPrefix).\(level.rawValue)")
                .accessibilityLabel(level.displayName)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

struct SubjectiveRatingView: View {
    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(CollectionCoordinator.self) private var coordinator
    @Query(sort: \SubjectiveRatingEntity.updatedAt, order: .reverse) private var storedRatings: [SubjectiveRatingEntity]
    @Query(sort: \SubjectiveSleepAnswerEntity.answeredAt, order: .reverse) private var storedSleepAnswers: [SubjectiveSleepAnswerEntity]
    @State private var path: [UUID] = []
    @State private var showingActiveRating = false
    /// 011q-20：同一次数据版本只解码/排序一次，列表滚动和 sheet 状态变化不再重复全量解码。
    @State private var listMemo = SubjectiveRatingListMemo()
    /// 011q-20：大库分页；只为当前页解码，总数与旧排序仍来自全部行。
    @State private var ratingPageLimit = SubjectiveRatingListPageBuilder.pageSize
    @State private var sleepPageLimit = SubjectiveRatingListPageBuilder.pageSize
    /// DEF-011-017：点「补记」的当下生成一份请求（含 -1h 发生时间与独立身份），不复用旧值。
    @State private var backfillRequest: SelfRatingBackfillRequest?
    @State private var message: String?
    private let ratingContext: SubjectiveRatingContext

    init(ratingContext: SubjectiveRatingContext = .spontaneous) {
        self.ratingContext = ratingContext
    }

    var body: some View {
        let listKey = SubjectiveRatingListMemoKey(
            ratings: storedRatings, sleepAnswers: storedSleepAnswers, isDemo: app.isDemo,
            ratingLimit: ratingPageLimit, sleepLimit: sleepPageLimit
        )
        let wasHit = listMemo.wouldHit(listKey)
        let snapshot = listMemo.snapshot(for: listKey) {
            // 011j-1：睡眠回答单列，不进入 records，因此不影响五档分布或可评分完成率。
            SubjectiveRatingListPageBuilder.snapshot(
                ratings: storedRatings, sleepAnswers: storedSleepAnswers, isDemo: app.isDemo,
                ratingLimit: ratingPageLimit, sleepLimit: sleepPageLimit
            )
        }
        let records = snapshot.records
        let sleepAnswers = snapshot.sleepAnswers
        let _ = PerformanceCounter011p.noteSubjectiveListMemo(build: !wasHit)
        NavigationStack(path: $path) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(SubjectiveRatingLevel.question)
                            .font(.title2.weight(.semibold))
                        Text("在新的一页选择心理压力并补填。首次选档保存整份草稿，之后改动会自动保存；完成请点「确认退出」。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("这是主观自评，不是传感器评分，也不会由健康数据替你选择。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            showingActiveRating = true
                        } label: {
                            Label("主动自评", systemImage: "square.and.pencil")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("rating.active.open")
                    }
                    .padding(.vertical, 4)
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("rating.message")
                    }
                }

                Section {
                    if records.isEmpty {
                        Text("还没有自评。点上面的「主动自评」，或补记过去的一次。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(records) { record in
                            NavigationLink(value: record.id) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text("\(record.psychologicalStress.face) \(record.psychologicalStress.displayName)")
                                            .font(.callout.weight(.medium))
                                        Spacer()
                                        if record.isWithdrawn {
                                            Text("已撤回")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text("\(SubjectiveRatingDisplay.timeText(record.occurredAt)) · \(record.context.displayName)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if let fatigue = record.physicalFatigue {
                                        Text("身体疲劳：\(fatigue.displayName)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let fatigue = record.mentalFatigue {
                                        Text("精神疲劳：\(fatigue.displayName)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if !record.factors.isEmpty {
                                        Text("因素：" + record.factors.map(\.displayName).joined(separator: "、"))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .accessibilityIdentifier("rating.history.row")
                            }
                        }
                        if records.count < snapshot.ratingTotal {
                            Button("显示更早的自评（还有 \(snapshot.ratingTotal - records.count) 条）") {
                                ratingPageLimit += SubjectiveRatingListPageBuilder.pageSize
                            }
                            .accessibilityIdentifier("rating.history.loadMore")
                        }
                    }
                } header: {
                    Text("最近自评（\(snapshot.ratingTotal)）")
                } footer: {
                    Text("所有变更都留在本机。撤回不会删除历史，也不会改动任何传感器事实。")
                }

                if !sleepAnswers.isEmpty {
                    Section {
                        ForEach(sleepAnswers) { answer in
                            VStack(alignment: .leading, spacing: 3) {
                                Text("正在睡觉")
                                    .font(.callout.weight(.medium))
                                Text("\(answer.originalReminderAt.map { "原提醒 \(SubjectiveRatingDisplay.timeText($0))" } ?? "原提醒时间未知") · 回答 \(SubjectiveRatingDisplay.timeText(answer.answeredAt))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text("\(answer.context.displayName) · 只记录当时正在睡觉，不生成压力评分。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityIdentifier("rating.sleepAnswer.row")
                        }
                        if sleepAnswers.count < snapshot.sleepTotal {
                            Button("显示更早的睡眠回答（还有 \(snapshot.sleepTotal - sleepAnswers.count) 条）") {
                                sleepPageLimit += SubjectiveRatingListPageBuilder.pageSize
                            }
                            .accessibilityIdentifier("rating.sleepAnswer.loadMore")
                        }
                    } header: {
                        Text("睡眠回答（\(snapshot.sleepTotal)）")
                    } footer: {
                        Text("单列保留；不计入五档分布，也不计入可评分完成率的分母。")
                    }
                }
            }
            .navigationTitle("自评")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        backfillRequest = SelfRatingBackfillRequest(now: Date())
                    } label: {
                        Label("补记", systemImage: "clock.arrow.circlepath")
                    }
                    .accessibilityIdentifier("rating.backfill.open")
                    .disabled(coordinator.isExportingSnapshot)
                }
            }
            .navigationDestination(for: UUID.self) { id in
                SubjectiveRatingDetailView(recordID: id)
            }
            .sheet(item: $backfillRequest) { request in
                NavigationStack {
                    SelfRatingEditorView(
                        context: .backfill,
                        initialOccurredAt: request.occurredAt,
                        idPrefix: "rating.backfill",
                        navigationTitleText: "补记自评",
                        onClose: {
                            backfillRequest = nil
                            message = "补记已保存；可在最近自评里打开补充因素。"
                        },
                        onCancel: { backfillRequest = nil }
                    )
                }
                .environment(app)
                .environment(coordinator)
                .id(request.id)
            }
            .sheet(isPresented: $showingActiveRating) {
                NavigationStack {
                    SelfRatingEditorView(
                        context: ratingContext,
                        idPrefix: "rating.active",
                        navigationTitleText: "主动自评",
                        onClose: { showingActiveRating = false },
                        onCancel: { showingActiveRating = false }
                    )
                }
                .environment(app)
                .environment(coordinator)
            }
        }
    }
}
