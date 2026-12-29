import SwiftData
import SwiftUI

struct CatalogView: View {
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(BackgroundDeliveryManager.self) private var background
    @Environment(\.scenePhase) private var scenePhase
    @Query private var states: [TypeStateEntity]
    @State private var searchText = ""
    @State private var familyFilter: String = "all"
    @State private var statusFilter: String = "all"
    @State private var countsByType: [String: Int] = [:]
    @State private var countsError: String?
    @State private var refreshToken = 0
    @State private var showEnableAllConfirmation = false

    private var stateByIdentifier: [String: TypeStateEntity] {
        Dictionary(uniqueKeysWithValues: states.map { ($0.identifier, $0) })
    }

    private var countByType: [String: Int] { countsByType }

    private var summaryKey: String {
        "\(coordinator.isDemo)|\(coordinator.isRunning)|\(refreshToken)"
    }

    private func filteredEntries(statesByIdentifier: [String: TypeStateEntity]) -> [TypeRegistryEntry] {
        TypeRegistry.entries.filter { entry in
            if familyFilter != "all" && entry.family != familyFilter { return false }
            let state = statesByIdentifier[entry.identifier]
            switch statusFilter {
            case "enabled" where state?.enabled != true: return false
            case "data" where (countByType[entry.identifier] ?? 0) == 0: return false
            case "unsupported" where entry.isSupportedByCurrentOS: return false
            case "special" where entry.accessGroup == "standard": return false
            default: break
            }
            if searchText.isEmpty { return true }
            let query = searchText.localizedLowercase
            return entry.chineseName.localizedLowercase.contains(query)
                || entry.identifier.localizedLowercase.contains(query)
                || entry.group.localizedLowercase.contains(query)
                || entry.familyLabel.localizedLowercase.contains(query)
        }
    }

    private func grouped(entries: [TypeRegistryEntry]) -> [CatalogSection] {
        let order = ["quantity", "category", "characteristic", "correlation", "document", "scoredAssessment", "clinical", "special"]
        return order.compactMap { family in
            let entries = entries.filter { $0.family == family }
            guard !entries.isEmpty else { return nil }
            let label = entries.first?.familyLabel ?? family
            return CatalogSection(id: family, label: label, entries: entries.sorted { $0.chineseName < $1.chineseName })
        }
    }

    var body: some View {
        // 每次渲染只建一次 identifier → state 索引。此前在 filteredEntries 的逐项闭包
        // 与每行 NavigationLink 中反复读取计算属性，225 项目录在真机首次切页会阻塞主线程近 1 秒。
        let stateLookup = stateByIdentifier
        let visibleEntries = filteredEntries(statesByIdentifier: stateLookup)
        let sections = grouped(entries: visibleEntries)
        List {
            Section {
                Picker("家族", selection: $familyFilter) {
                    Text("全部").tag("all")
                    ForEach(Array(TypeRegistry.groups.enumerated()), id: \.offset) { item in
                        let group = item.element
                        Text("\(group.label) \(group.count)").tag(group.family)
                    }
                }
                Picker("状态", selection: $statusFilter) {
                    Text("全部").tag("all")
                    Text("已启用").tag("enabled")
                    Text("有样本").tag("data")
                    Text("系统不支持").tag("unsupported")
                    Text("特殊/临床").tag("special")
                }
                if let countsError {
                    Text(countsError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("catalog.countError")
                }
            }
            ForEach(sections) { section in
                Section("\(section.label)（\(section.entries.count)）") {
                    ForEach(section.entries) { entry in
                        NavigationLink {
                            TypeDetailView(entry: entry)
                        } label: {
                            CatalogRow(
                                entry: entry,
                                state: stateLookup[entry.identifier],
                                count: countByType[entry.identifier] ?? 0
                            )
                        }
                        .accessibilityIdentifier("catalog.row.\(entry.identifier)")
                    }
                }
            }
            if visibleEntries.isEmpty {
                Section {
                    EmptyState(title: "没有匹配类型", message: "清空搜索或切换筛选；目录始终列出无数据项。", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .navigationTitle("全量类型目录")
        // iOS 26/27 默认可能把搜索入口收进工具栏/折叠，导致进目录后看不到搜索框。
        // 显式常驻导航栏抽屉，iOS 17 同样可用；不改搜索数据范围。
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "搜索中文名、identifier、分组"
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showEnableAllConfirmation = true
                } label: {
                    Label("启用普通组", systemImage: "checklist")
                }
            }
        }
        .task(id: summaryKey) {
            await loadCounts()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshToken += 1 }
        }
        .confirmationDialog("启用全部普通类型组？", isPresented: $showEnableAllConfirmation, titleVisibility: .visible) {
            Button("启用全部普通类型", role: .destructive) {
                coordinator.enableAllStandardTypes()
                Task { await background.reconcileObservers() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会启用注册表中全部普通类型（\(TypeRegistry.entries.filter { $0.accessGroup == "standard" }.count) 项）。下一次“请求读取权限”会向系统申请这些类型的读取授权。第一版默认只采集 10 类；确需扩展时再逐项启用。")
        }
    }

    private func loadCounts() async {
        guard let container = (coordinator.isDemo ? app.demoContainer : app.realContainer) else {
            countsByType = [:]
            countsError = "数据库不可用，无法读取类型计数。"
            return
        }
        let isDemo = coordinator.isDemo
        let identifiers = TypeRegistry.entries.map(\.identifier)
        do {
            let counts = try await Task.detached(priority: .userInitiated) {
                try DataSummary.typeCounts(
                    container: container,
                    isDemo: isDemo,
                    identifiers: identifiers
                )
            }.value
            guard !Task.isCancelled else { return }
            countsByType = counts
            countsError = nil
        } catch is CancellationError {
            return
        } catch {
            countsByType = [:]
            countsError = "读取类型计数失败：\(error.localizedDescription)"
        }
    }
}

struct CatalogRow: View {
    let entry: TypeRegistryEntry
    let state: TypeStateEntity?
    let count: Int

    private var implementationLabel: String {
        switch entry.implementationStatus {
        case "implemented": return "已实现"
        case "implementedOnDemand": return "按需"
        case "implementedRequiresSpecialAccess": return "需特殊权限"
        case "implementedRequiresOS26": return "iOS 26+"
        default: return entry.implementationStatus
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(entry.chineseName)
                    .font(.callout.weight(.medium))
                if entry.deprecated {
                    StatusBadge(text: "已弃用", color: .gray)
                }
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.teal)
                }
            }
            Text(entry.identifier)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 5) {
                StatusBadge(text: entry.familyLabel, color: .blue)
                StatusBadge(text: entry.isSupportedByCurrentOS ? "iOS \(entry.iosMin ?? "?")+" : "系统不支持", color: entry.isSupportedByCurrentOS ? .green : .gray)
                StatusBadge(text: implementationLabel, color: entry.requiresSpecialAccess ? .purple : .teal)
                if state?.enabled == true {
                    StatusBadge(text: "已启用", color: .green)
                } else {
                    StatusBadge(text: "未启用", color: .orange)
                }
                if state?.checkpointStatus == "failed" {
                    StatusBadge(text: "失败", color: .red)
                }
            }
        }
        .padding(.vertical, 2)
    }
}


struct CatalogSection: Identifiable {
    let id: String
    let label: String
    let entries: [TypeRegistryEntry]
}
