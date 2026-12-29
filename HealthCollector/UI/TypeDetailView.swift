import Charts
import SwiftData
import SwiftUI

struct TypeDetailView: View {
    let entry: TypeRegistryEntry
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(BackgroundDeliveryManager.self) private var background
    @Environment(\.modelContext) private var context
    @Query private var states: [TypeStateEntity]

    @State private var range: DetailRange = .week
    @State private var sourceFilter: String = "all"
    @State private var chartMode: ChartMode = .points
    @State private var referenceNow = Date()
    @State private var reloadToken = 0

    @State private var loadedSamples: [SampleEntity] = []
    @State private var totalSamples = 0
    @State private var isLoadingSamples = false
    @State private var sampleError: String?
    @State private var didBackfillSources = false

    @State private var sourceOptions: [SampleSourceEntity] = []

    @State private var loadedRelations: [SampleRelationEntity] = []
    @State private var totalRelations = 0
    @State private var relationSamples: [String: SampleEntity] = [:]
    @State private var isLoadingRelations = false
    @State private var relationError: String?

    @State private var dailyBuckets: [DailyBucket] = []
    @State private var dailyScanned = 0
    @State private var dailyTotal = 0
    @State private var dailyCrossing = 0
    @State private var isLoadingDaily = false
    @State private var dailyError: String?

    @State private var perCategoryLimit = 120
    @State private var attachmentMessage: String?
    @State private var payloadsForType: [SpecialPayloadEntity] = []
    @State private var payloadTotal = 0
    @State private var characteristicSnapshots: [CharacteristicSnapshotEntity] = []

    private let samplePageSize = 200
    private let relationPageSize = 100
    private let dailyScanLimit = 20_000

    private var state: TypeStateEntity? {
        states.first { $0.identifier == entry.identifier && $0.isDemo == coordinator.isDemo }
    }

    private var window: DetailWindow {
        DetailWindow(range: range, reference: referenceNow)
    }

    private var activeSourceKey: String? {
        sourceFilter == "all" ? nil : sourceFilter
    }

    private var queryKey: String {
        "\(entry.identifier)|\(range.rawValue)|\(sourceFilter)|\(reloadToken)"
    }

    private var isCumulative: Bool {
        entry.family == "quantity" && entry.aggregation == "Cumulative"
    }

    private var numericSamples: [SampleEntity] {
        guard entry.family == "quantity" else { return [] }
        return loadedSamples.filter { $0.rawValue != nil }
    }

    private var categoryGroups: [CategoryGroup] {
        var groups: [String: (label: String, code: Int?, samples: [SampleEntity])] = [:]
        for sample in loadedSamples {
            let label = sample.rawStringValue ?? "分类 \(sample.rawCategoryCode ?? -1)"
            let key = "\(sample.rawCategoryCode ?? -1)|\(label)"
            var group = groups[key] ?? (label, sample.rawCategoryCode, [])
            group.samples.append(sample)
            groups[key] = group
        }
        return groups.map { key, value in
            CategoryGroup(id: key, label: value.label, code: value.code, samples: value.samples)
        }.sorted { $0.label < $1.label }
    }

    private var numericGroups: [NumericGroup] {
        var groups: [String: (unit: NormalizedUnit, samples: [SampleEntity], rawUnits: Set<String>)] = [:]
        for sample in numericSamples {
            let unit = UnitNormalizer.normalize(rawUnit: sample.rawUnit, typeIdentifier: sample.typeIdentifier)
            var group = groups[unit.family] ?? (unit, [], [])
            group.samples.append(sample)
            group.rawUnits.insert(sample.rawUnit ?? "单位未知")
            groups[unit.family] = group
        }
        return groups.map { family, value in
            NumericGroup(
                id: family,
                unit: value.unit,
                samples: value.samples,
                rawUnits: value.rawUnits.sorted()
            )
        }.sorted { $0.unit.label < $1.unit.label }
    }

    private var dailySeries: [DailySeries] {
        var groups: [String: [DailyBucket]] = [:]
        for bucket in dailyBuckets {
            let key = "\(bucket.sourceKey)|\(bucket.unitFamily)|\(bucket.unitLabel)"
            groups[key, default: []].append(bucket)
        }
        return groups.map { key, points in
            DailySeries(
                id: key,
                sourceDisplay: points.first?.sourceDisplay ?? "未知来源",
                unitLabel: points.first?.unitLabel ?? "单位未知",
                points: points.sorted { $0.day < $1.day }
            )
        }.sorted { lhs, rhs in
            if lhs.sourceDisplay != rhs.sourceDisplay { return lhs.sourceDisplay < rhs.sourceDisplay }
            return lhs.unitLabel < rhs.unitLabel
        }
    }

    private var relationGroups: [RelationGroup] {
        let grouped = Dictionary(grouping: loadedRelations, by: \.parentUUID)
        return grouped.map { parentUUID, relations in
            RelationGroup(
                parentUUID: parentUUID,
                parent: relationSamples[parentUUID],
                relations: relations.sorted { $0.role < $1.role }
            )
        }.sorted { lhs, rhs in
            let lhsDate = lhs.parent?.startDate
                ?? lhs.relations.compactMap { relationSamples[$0.childUUID]?.startDate }.max()
                ?? .distantPast
            let rhsDate = rhs.parent?.startDate
                ?? rhs.relations.compactMap { relationSamples[$0.childUUID]?.startDate }.max()
                ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.parentUUID < rhs.parentUUID
        }
    }

    var body: some View {
        List {
            headerSection
            statusSection
            if !characteristicSnapshots.isEmpty {
                characteristicSection
            }
            if totalSamples == 0 && !isLoadingSamples {
                Section {
                    EmptyState(title: "暂无数据", message: emptyMessage, systemImage: "tray")
                }
            } else {
                if entry.family == "category" && !loadedSamples.isEmpty {
                    categoryChartSection
                } else if entry.family == "quantity" && !numericSamples.isEmpty {
                    numericChartSection
                }
                summarySection
                rawSamplesSection
            }
            if !payloadsForType.isEmpty {
                payloadSection
            }
            if entry.key == "special.attachment" {
                attachmentSection
            }
            if totalRelations > 0 || !loadedRelations.isEmpty {
                relationSection
            }
            auditSection
        }
        .navigationTitle(entry.chineseName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("时间范围", selection: $range) {
                        ForEach(DetailRange.allCases) { range in
                            Text(range.label).tag(range)
                        }
                    }
                    Picker("来源", selection: $sourceFilter) {
                        Text("全部来源").tag("all")
                        ForEach(sourceOptions, id: \.sourceKey) { source in
                            Text("\(source.displayName) — \(source.detail)").tag(source.sourceKey)
                        }
                    }
                    Button("刷新时间窗口") {
                        referenceNow = Date()
                        reloadToken += 1
                    }
                } label: {
                    Label("筛选", systemImage: "line.3.horizontal.decrease.circle")
                }
                .accessibilityIdentifier("detail.filter")
            }
        }
        .task(id: queryKey) {
            await reloadAll()
        }
        .onChange(of: chartMode) { _, newMode in
            guard newMode == .daily, isCumulative else { return }
            Task { await loadDaily() }
        }
    }

    private var emptyMessage: String {
        if state?.enabled != true {
            return "该类型尚未启用。授权请求成功也不等于每个类型都有样本；请在目录中启用后在总览请求读取权限并采集。"
        }
        if state?.checkpointStatus == "notStarted" || state?.lastSuccessAt == nil {
            return "该类型已启用但尚未完成一次读取。请回到总览开始采集；未读取不是“无数据”，也不是拒绝授权。"
        }
        if state?.checkpointStatus == "unsupportedOS" || !entry.isSupportedByCurrentOS {
            return "当前 iOS 版本低于该类型的公开门槛（iOS \(entry.iosMin ?? "?")）；没有调用不可用 API，也不代表硬件或授权失败。"
        }
        if state?.checkpointStatus == "failed" {
            return "最近一次读取失败：\(state?.lastError ?? "未知错误")。可重试；空结果不能判定用户拒绝授权。"
        }
        return "已启用的类型在当前授权与来源范围内没有返回样本。空结果不是拒绝授权的证据，也不是硬件不支持的结论。"
    }

    private var headerSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(entry.identifier)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Spacer()
                    if entry.deprecated {
                        StatusBadge(text: "已弃用", color: .gray)
                    }
                }
                HStack(spacing: 5) {
                    StatusBadge(text: entry.familyLabel, color: .blue)
                    StatusBadge(text: entry.group, color: .indigo)
                    if entry.requiresSpecialAccess {
                        StatusBadge(text: "需特殊权限", color: .purple)
                    }
                    if isCumulative {
                        StatusBadge(text: "累计量", color: .orange)
                    }
                }
                Text(entry.note ?? "读取器：\(entry.readRoute)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private var statusSection: some View {
        Section("台账状态") {
            LabeledContent("当前 iOS 支持", value: entry.isSupportedByCurrentOS ? "是（iOS \(entry.iosMin ?? "?")+）" : "否（需要 iOS \(entry.iosMin ?? "?")）")
            LabeledContent("watchOS 门槛", value: entry.watchosProhibited ? "禁止" : (entry.watchosMin ?? "—"))
            LabeledContent("实现状态", value: entry.implementationStatus)
            Toggle("启用此类型", isOn: Binding(
                get: { state?.enabled == true },
                set: { newValue in
                    coordinator.setEnabled(entry, enabled: newValue)
                    // 停用后立即移除旧 observer；启用时只在后台偏好已开启时补注册。
                    Task { await background.reconcileObservers() }
                }
            ))
            .disabled(!entry.isSupportedByCurrentOS)
            .accessibilityIdentifier("detail.enableToggle")
            HStack {
                Text("浏览范围")
                Spacer()
                Menu {
                    ForEach(DetailRange.allCases) { candidate in
                        Button {
                            range = candidate
                            referenceNow = Date()
                        } label: {
                            Text(candidate.label)
                        }
                        .accessibilityIdentifier("detail.range.\(candidate.rawValue)")
                        .accessibilityLabel("切换到\(candidate.label)")
                    }
                } label: {
                    Text(range.label)
                        .foregroundStyle(.tint)
                }
                .accessibilityIdentifier("detail.range.menu")
            }
            Text(range.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if entry.requiresSpecialAccess {
                Text("该类型需要额外 Health Records entitlement 或按对象授权；启用与请求不等于获批。")
                    .font(.caption2)
                    .foregroundStyle(.purple)
            }
            LabeledContent("授权请求", value: state?.authorizationRequested == true ? "已请求（系统不暴露读取授权状态；0 条不能判定拒绝）" : "未请求")
            if let start = state?.queryStart, let end = state?.queryEnd {
                LabeledContent("查询范围", value: "\(DisplayFormat.dateTimeSeconds.string(from: start)) → \(DisplayFormat.dateTimeSeconds.string(from: end))")
            } else if let end = state?.queryEnd {
                LabeledContent("查询范围", value: "全部可访问历史 → \(DisplayFormat.dateTimeSeconds.string(from: end))")
            }
            LabeledContent("检查点", value: state?.checkpointStatus ?? "notStarted")
            LabeledContent("台账已存样本", value: "\(state?.storedCount ?? 0)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("台账已存样本 \(state?.storedCount ?? 0)")
                .accessibilityIdentifier("detail.ledgerStored")
            LabeledContent("当前筛选", value: "\(totalSamples) 条（按开始时间）")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("当前筛选 \(totalSamples)")
                .accessibilityIdentifier("detail.filteredCount")
            LabeledContent("最近成功", value: state?.lastSuccessAt.map { DisplayFormat.dateTimeSeconds.string(from: $0) } ?? "—")
            if let error = state?.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let unit = entry.unit, entry.family == "quantity" {
                LabeledContent("注册表单位提示", value: "\(unit)（原始值按 preferredUnit 写入；详情按兼容单位换算或分单位展示）")
            }
            Text("证据：\(entry.evidence)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private var characteristicSection: some View {
        Section("资料快照（不是时间序列）") {
            ForEach(characteristicSnapshots, id: \.snapshotKey) { snapshot in
                VStack(alignment: .leading, spacing: 3) {
                    Text(snapshot.displayValue).font(.callout.weight(.medium))
                    Text(DisplayFormat.dateTimeFractional.string(from: snapshot.observedAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(snapshot.valueJSON)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - Charts

    private var numericChartSection: some View {
        Section {
            if isCumulative {
                Picker("图表", selection: $chartMode) {
                    Text("原始散点").tag(ChartMode.points)
                    Text("按日合计").tag(ChartMode.daily)
                }
                .pickerStyle(.segmented)
            }

            if chartMode == .daily && isCumulative {
                dailyChartContent
            } else {
                ForEach(numericGroups) { group in
                    numericGroupChart(group)
                }
                Text("散点只绘制已加载记录；每组最多 2000 点（按开始时间倒序），不声称覆盖全范围。切换时间范围可查看更早数据。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("时间分布")
                .accessibilityIdentifier("detail.chartHeader")
        }
    }

    private func numericGroupChart(_ group: NumericGroup) -> some View {
        let points = Array(group.samples.prefix(2_000))
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("单位：\(group.unit.label)")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text("\(points.count)/\(group.samples.count) 点")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Chart(points, id: \.uuid) { sample in
                PointMark(
                    x: .value("时间", sample.startDate),
                    y: .value("值", group.unit.convert(sample.rawValue ?? 0))
                )
                .foregroundStyle(by: .value("来源", sourceDisplay(sample)))
                .opacity(0.78)
            }
            .frame(height: 210)
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
            .chartLegend(position: .bottom, alignment: .leading)
            if group.rawUnits.count > 1 || group.rawUnits.first != group.unit.label {
                Text("已把 \(group.rawUnits.joined(separator: "、")) 换算为 \(group.unit.label)；未知单位不会与其他单位相加。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var dailyChartContent: some View {
        if isLoadingDaily && dailyBuckets.isEmpty {
            ProgressView("按日汇总中…")
        } else if let dailyError {
            Text(dailyError).font(.caption).foregroundStyle(.red)
        } else if dailySeries.isEmpty {
            Text("当前范围没有可汇总的累计量记录，或记录缺少数值/单位。")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(dailySeries) { series in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(series.sourceDisplay) · \(series.unitLabel)")
                        .font(.caption.weight(.semibold))
                    Chart(series.points) { point in
                        BarMark(
                            x: .value("日期", point.day, unit: .day),
                            y: .value("合计", point.value)
                        )
                        .foregroundStyle(.teal)
                    }
                    .frame(height: 180)
                    .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
                }
                .padding(.vertical, 4)
            }
            Text(dailyRuleText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var dailyRuleText: String {
        var text = "按样本 startDate 归属日；跨午夜样本不拆分（已扫描中 \(dailyCrossing) 条跨日），因此是“样本归属日合计”，不是测量级日总计。每张图只含一个稳定来源，手机与手表不相加。"
        text += " 当前扫描 \(dailyScanned) / \(dailyTotal) 条"
        if dailyScanned < dailyTotal {
            text += "（最多 \(dailyScanLimit) 条；未扫描部分不包含在下图，日合计可能不完整）"
        } else {
            text += "（当前范围已扫描完）"
        }
        return text
    }

    private var categoryChartSection: some View {
        let groups = categoryGroups
        return Section {
            if groups.isEmpty {
                Text("已加载记录中没有可识别的分类编码。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        ForEach(Array(group.samples.prefix(perCategoryLimit)), id: \.uuid) { sample in
                            if sample.endDate > sample.startDate {
                                RectangleMark(
                                    xStart: .value("开始", sample.startDate),
                                    xEnd: .value("结束", sample.endDate),
                                    yStart: .value("分类", Double(index) - 0.32),
                                    yEnd: .value("分类", Double(index) + 0.32)
                                )
                                .foregroundStyle(by: .value("分类", group.axisLabel))
                            } else {
                                PointMark(
                                    x: .value("时间", sample.startDate),
                                    y: .value("分类", Double(index))
                                )
                                .foregroundStyle(by: .value("分类", group.axisLabel))
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(values: groups.indices.map { Double($0) }) { value in
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                let index = Int(number)
                                if groups.indices.contains(index) {
                                    Text(groups[index].axisLabel).font(.caption2)
                                }
                            }
                        }
                    }
                }
                .frame(height: max(180, CGFloat(groups.count) * 34))

                ForEach(groups) { group in
                    Text("\(group.axisLabel)：已加载 \(group.samples.count) 条，图中 \(min(group.samples.count, perCategoryLimit)) 条")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if groups.contains(where: { $0.samples.count > perCategoryLimit }) {
                    Button("每类再显示 120 条（当前每类 \(perCategoryLimit) 条）") {
                        perCategoryLimit += 120
                    }
                    .font(.caption)
                }
                Text("分类/区间按原始编码与起止区间展示；零长度事件画点，不伪造最小条宽。图表只含已加载记录，可在原始明细继续加载更多。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("区间与事件分布（已加载 \(loadedSamples.count) / \(totalSamples) 条）")
        }
    }

    // MARK: - Summary

    private var summarySection: some View {
        Section("摘要（基于已加载记录）") {
            LabeledContent("已加载记录", value: "\(loadedSamples.count) / \(totalSamples)")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已加载记录 \(loadedSamples.count)/\(totalSamples)")
                .accessibilityIdentifier("detail.loadedRecords")
            if let first = loadedSamples.map(\.startDate).min(),
               let last = loadedSamples.map(\.endDate).max() {
                LabeledContent("已加载时间范围", value: "\(DisplayFormat.dateTimeSeconds.string(from: first)) → \(DisplayFormat.dateTimeSeconds.string(from: last))")
            }
            ForEach(numericGroups) { group in
                let values = group.samples.compactMap(\.rawValue).map { group.unit.convert($0) }
                LabeledContent("\(group.unit.label) · \(group.samples.count) 条") {
                    Text("min \(DisplayFormat.number(values.min() ?? 0, digits: 2)) / max \(DisplayFormat.number(values.max() ?? 0, digits: 2))")
                        .font(.caption.monospacedDigit())
                        .accessibilityIdentifier("detail.minMax")
                }
                if group.rawUnits.count > 1 {
                    Text("兼容单位：\(group.rawUnits.joined(separator: "、")) → \(group.unit.label)（只对可换算单位换算）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if isCumulative {
                Text("累计量的 min/max 只描述单条样本；不在此处把异源或异单位样本相加。按日合计在图表中按来源分开。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("来源数（已加载）", value: "\(Set(loadedSamples.map(\.sourceKey)).count)")
        }
    }

    // MARK: - Raw list

    private var rawSamplesSection: some View {
        Section {
            if isLoadingSamples && loadedSamples.isEmpty {
                ProgressView("读取第一页…")
            }
            ForEach(loadedSamples, id: \.uuid) { sample in
                sampleRow(sample)
            }
            if let sampleError {
                Text(sampleError).font(.caption).foregroundStyle(.red)
            }
            if loadedSamples.count < totalSamples {
                Button {
                    Task { await loadMoreSamples() }
                } label: {
                    Label("加载更多（已显示 \(loadedSamples.count) / \(totalSamples)）", systemImage: "arrow.down.circle")
                }
                .accessibilityIdentifier("detail.loadMore")
                .disabled(isLoadingSamples)
            } else if totalSamples > 0 {
                Text("已显示当前筛选范围的全部 \(totalSamples) 条记录。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let attachmentMessage {
                Text(attachmentMessage).font(.caption).foregroundStyle(.teal)
            }
        } header: {
            Text("原始明细（已显示 \(loadedSamples.count) / 共 \(totalSamples)）")
                .accessibilityIdentifier("detail.rawHeader")
        }
    }

    private func sampleRow(_ sample: SampleEntity) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(DisplayFormat.dateTimeFractional.string(from: sample.startDate))
                        .font(.caption.monospacedDigit())
                    if sample.endDate > sample.startDate {
                        Text("结束 \(DisplayFormat.dateTimeFractional.string(from: sample.endDate)) · 时长 \(durationText(sample.endDate.timeIntervalSince(sample.startDate)))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(sampleValue(sample))
                    .font(.callout.weight(.semibold))
                    .multilineTextAlignment(.trailing)
                if sample.payloadStatus != PayloadStatus.complete.rawValue {
                    StatusBadge(text: sample.payloadStatus, color: StatusStyle.color(for: sample.payloadStatus))
                }
            }
            HStack(spacing: 6) {
                Text(sourceDisplay(sample))
                if !sourceDetail(sample).isEmpty { Text(sourceDetail(sample)) }
                if let tz = sample.sourceTimeZoneIdentifier { Text("源时区 \(tz)") }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if let code = sample.rawCategoryCode {
                Text("原始编码 \(code)\(sample.rawStringValue.map { " · \($0)" } ?? "")")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            structuredValue(for: sample)

            if entry.key == "special.attachment" || entry.readRoute == "attachmentOnDemand" {
                Button("按需读取该记录附件") {
                    Task { attachmentMessage = await coordinator.loadAttachments(for: sample, context: context) }
                }
                .font(.caption2)
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 3)
    }

    private func sampleValue(_ sample: SampleEntity) -> String {
        if let value = sample.rawValue {
            return "\(DisplayFormat.number(value, digits: 3)) \(sample.rawUnit ?? "")"
        }
        if sample.valueKind == "correlation" { return "组合记录" }
        if let label = sample.rawStringValue { return label }
        if let code = sample.rawCategoryCode { return "编码 \(code)" }
        return sample.valueKind
    }

    private func sourceDisplay(_ sample: SampleEntity) -> String {
        SampleSourceIdentity.displayName(
            sourceName: sample.sourceName,
            bundleIdentifier: sample.sourceBundleIdentifier
        )
    }

    private func sourceDetail(_ sample: SampleEntity) -> String {
        SampleSourceIdentity.detail(
            bundleIdentifier: sample.sourceBundleIdentifier,
            productType: sample.sourceRevisionProductType,
            deviceModel: sample.deviceModel,
            deviceName: sample.deviceName
        )
    }

    // MARK: - Structured values

    @ViewBuilder
    private func structuredValue(for sample: SampleEntity) -> some View {
        if let object = jsonObject(sample.valueJSON) {
            switch sample.valueKind {
            case "assessment":
                assessmentValue(object)
            case "workout":
                workoutValue(object)
            case "correlation":
                correlationValue(object)
            case "clinical":
                clinicalValue(object)
            case "ecg":
                ecgValue(object)
            case "stateOfMind":
                stateOfMindValue(object)
            default:
                keyValueView(object, skipKeys: [])
            }
            DisclosureGroup("完整结构化 JSON") {
                Text(prettyJSON(sample.valueJSON) ?? sample.valueJSON ?? "")
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption2)
        } else if let raw = sample.valueJSON, !raw.isEmpty, raw != "{}" {
            Text(raw)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func assessmentValue(_ object: [String: Any]) -> some View {
        if let answers = object["answers"] as? [Any], !answers.isEmpty {
            Text("原始回答（\(answers.count) 项）：\(answers.map { scalarText($0) }.joined(separator: "、"))")
                .font(.caption)
                .textSelection(.enabled)
        }
        HStack(spacing: 10) {
            if let score = optionalScalarText(object["score"] ?? object["totalScore"]) {
                Text("总分 \(score)")
            }
            if let risk = optionalScalarText(object["risk"]) {
                Text("风险 \(risk)")
            }
            if let instrument = optionalScalarText(object["instrument"]) {
                Text(instrument)
            }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func workoutValue(_ object: [String: Any]) -> some View {
        HStack(spacing: 10) {
            if let activity = optionalScalarText(object["activityType"]) { Text("类型 \(activity)") }
            if let duration = object["durationSeconds"] as? Double { Text("总时长 \(durationText(duration))") }
            if let raw = object["activityTypeRawValue"] { Text("原始类型 \(scalarText(raw))") }
        }
        .font(.caption)
        if let statistics = object["statistics"] as? [String: Any], !statistics.isEmpty {
            ForEach(statistics.keys.sorted(), id: \.self) { key in
                if let detail = statistics[key] as? [String: Any] {
                    Text("\(typeName(key))：\(scalarText(detail["sum"])) \(scalarText(detail["unit"]))")
                        .font(.caption2)
                }
            }
        }
        if let activities = object["activities"] as? [[String: Any]], !activities.isEmpty {
            Text("训练片段（\(activities.count)）").font(.caption2.weight(.semibold))
            ForEach(Array(activities.prefix(12).enumerated()), id: \.offset) { _, activity in
                let start = scalarText(activity["startDate"])
                let duration = (activity["durationSeconds"] as? Double).map(durationText) ?? "?"
                let type = scalarText(activity["activityType"])
                Text("· \(start) · \(type) · \(duration)")
                    .font(.caption2.monospacedDigit())
                    .textSelection(.enabled)
            }
            if activities.count > 12 {
                Text("其余 \(activities.count - 12) 段见完整 JSON。").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func correlationValue(_ object: [String: Any]) -> some View {
        Text("组合记录：子项成对见下方“组合/父子关系”。本行不把父子值重复相加。")
            .font(.caption)
            .foregroundStyle(.secondary)
        if let count = optionalScalarText(object["objectCount"]) {
            Text("对象数 \(count)").font(.caption2)
        }
    }

    @ViewBuilder
    private func clinicalValue(_ object: [String: Any]) -> some View {
        HStack(spacing: 10) {
            if let display = optionalScalarText(object["displayName"]) { Text(display) }
            if let type = optionalScalarText(object["clinicalType"]) { Text(type).font(.caption2.monospaced()) }
        }
        .font(.caption)
        if let fhir = object["fhir"] as? [String: Any] {
            Text("FHIR \(scalarText(fhir["resourceType"])) · \(scalarText(fhir["byteCount"])) 字节 · 见载荷详情")
                .font(.caption2)
        }
    }

    @ViewBuilder
    private func ecgValue(_ object: [String: Any]) -> some View {
        HStack(spacing: 10) {
            if let classification = optionalScalarText(object["classification"]) { Text("分类 \(classification)") }
            if let count = optionalScalarText(object["numberOfVoltageMeasurements"]) { Text("电压点 \(count)") }
            if let bpm = optionalScalarText(object["averageHeartRateBPM"]) { Text("平均 \(bpm) 次/分") }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func stateOfMindValue(_ object: [String: Any]) -> some View {
        HStack(spacing: 10) {
            if let kind = optionalScalarText(object["kind"]) { Text(kind) }
            if let valence = optionalScalarText(object["valence"]) { Text("valence \(valence)") }
            if let labels = object["labels"] as? [Any], !labels.isEmpty {
                Text("标签 \(labels.map { scalarText($0) }.joined(separator: "、"))")
            }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func keyValueView(_ object: [String: Any], skipKeys: Set<String>) -> some View {
        let keys = object.keys.sorted().filter { !skipKeys.contains($0) }.prefix(8)
        ForEach(Array(keys), id: \.self) { key in
            if let text = compactValue(object[key]) {
                HStack(alignment: .top, spacing: 4) {
                    Text(key).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    Text(text).font(.caption2).textSelection(.enabled)
                }
            }
        }
    }

    private func compactValue(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let array = value as? [Any] {
            return "\(array.count) 项"
        }
        if let dictionary = value as? [String: Any] {
            return "\(dictionary.count) 个字段（展开完整 JSON 查看）"
        }
        return scalarText(value)
    }

    private func optionalScalarText(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return scalarText(value)
    }

    private func scalarText(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "—" }
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return DisplayFormat.number(value.doubleValue, digits: 3) }
        if let value = value as? [Any] { return value.map(scalarText).joined(separator: "、") }
        return String(describing: value)
    }

    private func jsonObject(_ json: String?) -> [String: Any]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func prettyJSON(_ json: String?) -> String? {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        else { return nil }
        return String(data: pretty, encoding: .utf8)
    }

    private func typeName(_ identifier: String) -> String {
        TypeRegistry.entry(forIdentifier: identifier)?.chineseName ?? identifier
    }

    private func durationText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "未知" }
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return "\(total / 3600) 小时 \((total % 3600) / 60) 分"
        }
        if total >= 60 {
            return "\(total / 60) 分 \(total % 60) 秒"
        }
        return "\(total) 秒"
    }

    // MARK: - Relations

    private var relationSection: some View {
        Section {
            if isLoadingRelations && loadedRelations.isEmpty {
                ProgressView("读取关系第一页…")
            }
            ForEach(relationGroups) { group in
                VStack(alignment: .leading, spacing: 4) {
                    if let parent = group.parent {
                        Text("父记录：\(typeName(parent.typeIdentifier)) · \(DisplayFormat.dateTimeFractional.string(from: parent.startDate))")
                            .font(.caption.weight(.semibold))
                    } else {
                        Text("父记录：\(group.parentUUID)（本地样本缺失）")
                            .font(.caption.weight(.semibold))
                    }
                    ForEach(group.relations, id: \.relationKey) { relation in
                        if let child = relationSamples[relation.childUUID] {
                            Text("· \(roleLabel(relation.role))：\(typeName(child.typeIdentifier)) \(sampleValue(child)) · \(DisplayFormat.dateTimeFractional.string(from: child.startDate)) · \(sourceDisplay(child))")
                                .font(.caption2)
                                .textSelection(.enabled)
                        } else {
                            Text("· \(roleLabel(relation.role))：子样本 \(relation.childUUID) 未在本地库中找到")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            if let relationError {
                Text(relationError).font(.caption).foregroundStyle(.red)
            }
            if loadedRelations.count < totalRelations {
                Button {
                    Task { await loadMoreRelations() }
                } label: {
                    Label("加载更多关系（已显示 \(loadedRelations.count) / \(totalRelations)）", systemImage: "arrow.down.circle")
                }
                .disabled(isLoadingRelations)
            } else if totalRelations > 0 {
                Text("已显示全部 \(totalRelations) 条关系。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("组合/父子关系（已显示 \(loadedRelations.count) / 共 \(totalRelations)）")
        }
    }

    private func roleLabel(_ role: String) -> String {
        switch role {
        case "systolic": return "收缩压"
        case "diastolic": return "舒张压"
        case "child": return "子项"
        default: return role
        }
    }

    // MARK: - Payloads & attachments

    private var payloadSection: some View {
        Section("特殊载荷（已显示 \(payloadsForType.count) / 共 \(payloadTotal)）") {
            ForEach(payloadsForType, id: \.payloadID) { payload in
                NavigationLink {
                    PayloadDetailView(payload: payload)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(payload.kind).font(.callout.weight(.medium))
                            Spacer()
                            StatusBadge(text: payload.status, color: StatusStyle.color(for: payload.status))
                        }
                        Text("\(payload.recordCount) 条 · \(DisplayFormat.bytes(payload.byteCount)) · \(payload.sha256.prefix(12))…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let error = payload.errorMessage {
                            Text(error).font(.caption2).foregroundStyle(.red)
                        }
                    }
                }
                .accessibilityIdentifier("detail.payloadLink")
            }
            if payloadTotal > payloadsForType.count {
                Text("仅显示最近 \(payloadsForType.count) 个载荷引用；完整列表不再用无界 @Query 驻留。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var attachmentSection: some View {
        Section("附件（按需）") {
            Text("HealthKit 没有“枚举全部附件”的公开 API；附件只能按所属健康对象查询。这里对已有记录按需读取，失败会记录为载荷状态，不伪造完成。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let sample = loadedSamples.first {
                Button("读取第一页首条记录附件") {
                    Task { attachmentMessage = await coordinator.loadAttachments(for: sample, context: context) }
                }
            } else {
                Text("当前范围没有可读取附件的记录；可扩大时间范围。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let attachmentMessage {
                Text(attachmentMessage).font(.caption).foregroundStyle(.teal)
            }
        }
    }

    private var auditSection: some View {
        Section("实现核对") {
            Text("注册表与版本矩阵由 scripts/generate_type_registry.py 从本机公开 SDK 生成。此页是运行时状态，不等于真机读取证据。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("生成器版本 \(TypeRegistry.shared.generatorVersion) · SDK \(TypeRegistry.shared.sdkVersion) · 注册表 \(TypeRegistry.shared.registryVersion)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Loading

    private func reloadAll() async {
        sampleError = nil
        relationError = nil
        dailyError = nil
        isLoadingSamples = true
        isLoadingRelations = true
        loadBoundedDetailSummaries()

        do {
            if !didBackfillSources && !coordinator.isExportingSnapshot {
                didBackfillSources = true
                _ = try SampleSourceCatalog.backfillIfNeeded(
                    context: context,
                    typeIdentifier: entry.identifier,
                    isDemo: coordinator.isDemo
                )
            }
            sourceOptions = try SampleSourceCatalog.sources(
                context: context,
                typeIdentifier: entry.identifier,
                isDemo: coordinator.isDemo
            )
            if sourceFilter != "all", !sourceOptions.contains(where: { $0.sourceKey == sourceFilter }) {
                sourceFilter = "all"
            }
            totalSamples = try SamplePager.count(
                context: context,
                typeIdentifier: entry.identifier,
                isDemo: coordinator.isDemo,
                window: window,
                sourceKey: activeSourceKey
            )
            let page = try SamplePager.page(
                context: context,
                typeIdentifier: entry.identifier,
                isDemo: coordinator.isDemo,
                window: window,
                sourceKey: activeSourceKey,
                offset: 0,
                limit: samplePageSize
            )
            loadedSamples = page
        } catch {
            loadedSamples = []
            totalSamples = 0
            sampleError = "读取样本失败：\(error.localizedDescription)"
        }
        isLoadingSamples = false

        await loadRelations(reset: true)

        if chartMode == .daily && isCumulative {
            await loadDaily()
        } else {
            dailyBuckets = []
            dailyScanned = 0
            dailyTotal = 0
            dailyCrossing = 0
        }
    }

    private func loadBoundedDetailSummaries() {
        let isDemo = coordinator.isDemo
        let typeIdentifier = entry.identifier
        let ownerKey = entry.identifier
        do {
            var payloadDescriptor = FetchDescriptor<SpecialPayloadEntity>(
                predicate: #Predicate { payload in
                    payload.isDemo == isDemo && payload.ownerKey == ownerKey
                },
                sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
            )
            payloadDescriptor.fetchLimit = 50
            payloadsForType = try context.fetch(payloadDescriptor)
            payloadTotal = try context.fetchCount(FetchDescriptor<SpecialPayloadEntity>(
                predicate: #Predicate { payload in
                    payload.isDemo == isDemo && payload.ownerKey == ownerKey
                }
            ))

            var characteristicDescriptor = FetchDescriptor<CharacteristicSnapshotEntity>(
                predicate: #Predicate { snapshot in
                    snapshot.isDemo == isDemo && snapshot.typeIdentifier == typeIdentifier
                },
                sortBy: [SortDescriptor(\.observedAt, order: .reverse)]
            )
            characteristicDescriptor.fetchLimit = 20
            characteristicSnapshots = try context.fetch(characteristicDescriptor)
        } catch {
            payloadsForType = []
            payloadTotal = 0
            characteristicSnapshots = []
        }
    }

    private func loadMoreSamples() async {
        guard !isLoadingSamples, loadedSamples.count < totalSamples else { return }
        isLoadingSamples = true
        defer { isLoadingSamples = false }
        do {
            let page = try SamplePager.page(
                context: context,
                typeIdentifier: entry.identifier,
                isDemo: coordinator.isDemo,
                window: window,
                sourceKey: activeSourceKey,
                offset: loadedSamples.count,
                limit: samplePageSize
            )
            let existing = Set(loadedSamples.map(\.uuid))
            loadedSamples.append(contentsOf: page.filter { !existing.contains($0.uuid) })
            totalSamples = try SamplePager.count(
                context: context,
                typeIdentifier: entry.identifier,
                isDemo: coordinator.isDemo,
                window: window,
                sourceKey: activeSourceKey
            )
            sampleError = nil
        } catch {
            sampleError = "加载更多失败：\(error.localizedDescription)"
        }
    }

    private func loadRelations(reset: Bool) async {
        if reset {
            loadedRelations = []
            relationSamples = [:]
            totalRelations = 0
        }
        isLoadingRelations = true
        defer { isLoadingRelations = false }
        do {
            let typeIdentifier = entry.identifier
            let descriptor = FetchDescriptor<SampleRelationEntity>(
                predicate: #Predicate { $0.typeIdentifier == typeIdentifier },
                sortBy: [SortDescriptor(\.relationKey, order: .forward)]
            )
            if reset {
                totalRelations = try context.fetchCount(descriptor)
            }
            var paged = descriptor
            paged.fetchOffset = reset ? 0 : loadedRelations.count
            paged.fetchLimit = relationPageSize
            let page = try context.fetch(paged)
            let existing = Set(loadedRelations.map(\.relationKey))
            let fresh = page.filter { !existing.contains($0.relationKey) }
            loadedRelations.append(contentsOf: fresh)
            await loadRelationSamples(for: fresh)
            relationError = nil
        } catch {
            relationError = "读取关系失败：\(error.localizedDescription)"
        }
    }

    private func loadMoreRelations() async {
        guard !isLoadingRelations, loadedRelations.count < totalRelations else { return }
        await loadRelations(reset: false)
    }

    private func loadRelationSamples(for relations: [SampleRelationEntity]) async {
        guard !relations.isEmpty else { return }
        var ids = Set<String>()
        for relation in relations {
            ids.insert(relation.parentUUID)
            ids.insert(relation.childUUID)
        }
        let all = Array(ids)
        for start in stride(from: 0, to: all.count, by: 400) {
            let chunk = Array(all[start..<min(start + 400, all.count)])
            guard let page = try? context.fetch(
                FetchDescriptor<SampleEntity>(predicate: #Predicate { chunk.contains($0.uuid) })
            ) else { continue }
            for sample in page { relationSamples[sample.uuid] = sample }
        }
    }

    private func loadDaily() async {
        guard isCumulative else { return }
        isLoadingDaily = true
        dailyError = nil
        defer { isLoadingDaily = false }
        do {
            dailyTotal = try SamplePager.count(
                context: context,
                typeIdentifier: entry.identifier,
                isDemo: coordinator.isDemo,
                window: window,
                sourceKey: activeSourceKey
            )
            var merged: [String: DailyBucket] = [:]
            var scanned = 0
            var crossing = 0
            while scanned < dailyTotal && scanned < dailyScanLimit {
                let page = try SamplePager.page(
                    context: context,
                    typeIdentifier: entry.identifier,
                    isDemo: coordinator.isDemo,
                    window: window,
                    sourceKey: activeSourceKey,
                    offset: scanned,
                    limit: 500
                )
                if page.isEmpty { break }
                let aggregation = DailyAggregator.aggregate(samples: page)
                crossing += aggregation.crossingMidnight
                for bucket in aggregation.buckets {
                    if let current = merged[bucket.id] {
                        merged[bucket.id] = DailyBucket(
                            day: current.day,
                            sourceKey: current.sourceKey,
                            sourceDisplay: current.sourceDisplay,
                            unitFamily: current.unitFamily,
                            unitLabel: current.unitLabel,
                            value: current.value + bucket.value,
                            sampleCount: current.sampleCount + bucket.sampleCount,
                            crossingMidnightCount: current.crossingMidnightCount + bucket.crossingMidnightCount
                        )
                    } else {
                        merged[bucket.id] = bucket
                    }
                }
                scanned += page.count
                await Task.yield()
            }
            dailyBuckets = merged.values.sorted {
                if $0.day != $1.day { return $0.day < $1.day }
                if $0.sourceDisplay != $1.sourceDisplay { return $0.sourceDisplay < $1.sourceDisplay }
                return $0.unitLabel < $1.unitLabel
            }
            dailyScanned = scanned
            dailyCrossing = crossing
        } catch {
            dailyError = "按日汇总失败：\(error.localizedDescription)"
        }
    }
}

enum ChartMode: String, CaseIterable, Identifiable, Hashable {
    case points
    case daily
    var id: String { rawValue }
}

private struct CategoryGroup: Identifiable {
    let id: String
    let label: String
    let code: Int?
    let samples: [SampleEntity]

    var axisLabel: String {
        if let code {
            return "\(label)（编码 \(code)）"
        }
        return label
    }
}

private struct NumericGroup: Identifiable {
    let id: String
    let unit: NormalizedUnit
    let samples: [SampleEntity]
    let rawUnits: [String]
}

private struct DailySeries: Identifiable {
    let id: String
    let sourceDisplay: String
    let unitLabel: String
    let points: [DailyBucket]
}

private struct RelationGroup: Identifiable {
    let parentUUID: String
    let parent: SampleEntity?
    let relations: [SampleRelationEntity]
    var id: String { parentUUID }
}

struct PayloadDetailView: View {
    let payload: SpecialPayloadEntity
    @State private var pageIndex = 0
    @State private var pageText = ""
    @State private var pageBytes = 0
    @State private var totalBytes = 0
    @State private var fileExists = false
    @State private var fileError: String?
    @State private var hashMessage: String?

    private let pageSize = 32_768

    private var baseDirectory: URL {
        payload.isDemo ? StoragePaths.demoPayloadsDirectory : StoragePaths.payloadsDirectory
    }

    private var pageCount: Int {
        guard totalBytes > 0 else { return 1 }
        return max(1, Int(ceil(Double(totalBytes) / Double(pageSize))))
    }

    private var shownStart: Int { pageIndex * pageSize }
    private var shownEnd: Int { min(totalBytes, shownStart + pageBytes) }

    var body: some View {
        List {
            Section("载荷元信息") {
                LabeledContent("类型", value: payload.kind)
                LabeledContent("状态", value: payload.status)
                LabeledContent("记录数", value: "\(payload.recordCount)")
                LabeledContent("字节", value: "\(payload.byteCount)")
                LabeledContent("SHA-256", value: payload.sha256)
                LabeledContent("相对路径", value: payload.relativePath)
                if let error = payload.errorMessage {
                    Text(error).foregroundStyle(.red)
                }
            }
            Section("按需分页预览") {
                if let fileError {
                    Text(fileError).foregroundStyle(.red)
                } else if !fileExists {
                    Text("载荷文件不存在或不可读；状态仍如实显示，不伪造内容。")
                        .foregroundStyle(.secondary)
                } else if pageText.isEmpty {
                    Text("二进制载荷或当前页无法按 UTF-8 展示。")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal) {
                        Text(pageText)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if fileExists {
                    HStack {
                        Button("上一页") { loadPage(pageIndex - 1) }
                            .disabled(pageIndex <= 0)
                        Spacer()
                        Text("第 \(pageIndex + 1) / \(pageCount) 页 · 字节 \(shownStart + 1)–\(shownEnd) / \(totalBytes)")
                            .font(.caption2.monospacedDigit())
                        Spacer()
                        Button("下一页") { loadPage(pageIndex + 1) }
                            .disabled(pageIndex >= pageCount - 1)
                    }
                    .buttonStyle(.borderless)
                    Button("校验完整文件 SHA-256") { verifyHash() }
                        .font(.caption)
                    if let hashMessage {
                        Text(hashMessage).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Text("预览每次只读 32 KiB，不把高频载荷整体放入内存。完整文件仍在本地载荷目录；导出包保留完整文件。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("载荷详情")
        .task { loadInitial() }
    }

    private func loadInitial() {
        guard let url = try? SafePath.url(base: baseDirectory, relativePath: payload.relativePath) else {
            fileError = "相对路径不安全，已拒绝读取。"
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            fileExists = false
            fileError = nil
            return
        }
        fileExists = true
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        totalBytes = (attributes?[.size] as? Int) ?? payload.byteCount
        pageIndex = 0
        loadPage(0)
    }

    private func loadPage(_ index: Int) {
        guard fileExists else { return }
        let clamped = min(max(0, index), pageCount - 1)
        guard let url = try? SafePath.url(base: baseDirectory, relativePath: payload.relativePath),
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            fileError = "无法打开载荷文件。"
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(clamped * pageSize))
            let data = try handle.read(upToCount: pageSize) ?? Data()
            pageIndex = clamped
            pageBytes = data.count
            pageText = String(decoding: data, as: UTF8.self)
        } catch {
            fileError = "读取载荷页失败：\(error.localizedDescription)"
        }
    }

    private func verifyHash() {
        guard let url = try? SafePath.url(base: baseDirectory, relativePath: payload.relativePath) else {
            hashMessage = "相对路径不安全，已拒绝读取。"
            return
        }
        do {
            let actual = try Hashing.sha256Hex(fileAt: url)
            if payload.sha256.isEmpty {
                hashMessage = "记录没有 SHA-256；实际 \(actual.prefix(16))…"
            } else if actual == payload.sha256 {
                hashMessage = "SHA-256 一致：\(actual.prefix(16))…"
            } else {
                hashMessage = "SHA-256 不一致：记录 \(payload.sha256.prefix(16))…，实际 \(actual.prefix(16))…"
            }
        } catch {
            hashMessage = "校验失败：\(error.localizedDescription)"
        }
    }
}
