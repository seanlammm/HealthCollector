import SwiftUI

@MainActor
struct RootView: View {
    let app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var coordinator: CollectionCoordinator
    @State private var background: BackgroundDeliveryManager
    @State private var integration: LiveStatusIntegrationCoordinator = .shared

    init(app: AppState) {
        self.app = app
        let coordinator = CollectionCoordinator(app: app)
        _coordinator = State(initialValue: coordinator)
        _background = State(initialValue: BackgroundDeliveryManager(
            service: coordinator.service,
            coordinator: coordinator
        ))
    }

    var body: some View {
        Group {
            if app.isLoadingStorage {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在打开本地数据库…")
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("startup.storageLoading")
            } else if let container = app.container {
                RootTabs()
                    .modelContainer(container)
                    .environment(app)
                    .environment(coordinator)
                    .environment(background)
                    .environment(ExportOperationRegistry.shared)
                    .id(app.mode)
                    // DEF-011-005：通知 sheet 与 011j-2 UI 烟测待评夹具由极小的宿主 View 观察、呈现；
                    // RootView 自己的 body 不再读取共享协调器的 presentedNotificationEventID / 待评属性。
                    .modifier(LiveIntegrationNotificationSheetModifier(
                        app: app,
                        coordinator: coordinator,
                        background: background,
                        container: container
                    ))
            } else {
                ContentUnavailableView {
                    Label("数据库不可用", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text(app.startupError ?? "无法初始化本地数据库。")
                }
            }
        }
        .task {
            PerformanceProbe011p.noteSceneActive()
            var phaseMark = PerformanceProbe011p.stamp()
            // DEF-011-005：把首次建库/演示种子移出 App 初始化与首帧主线程；先显示占位，再进入原有启动流程。
            await app.loadStorageIfNeeded()
            PerformanceProbe011p.event("phase.end", ["name": "startup.storageLoad", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
            // 导入器与导出快照互斥：导出期间到达的批次排队，等快照结束后再合并。
            WatchSyncRuntime.shared.bindExportBusyProvider { [coordinator] in
                coordinator.isExportingSnapshot
            }
            coordinator.ensureTypeStates()
            // 默认集合只在版本提升时迁移一次；之后尊重用户逐项启停。
            coordinator.applyDefaultTypeSelectionIfNeeded()
            PerformanceProbe011p.event("phase.end", ["name": "startup.syncSetup", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
            // 启动恢复：真实模式按持久偏好重建 observer（重启后 queries 为空），
            // 演示模式只确保没有真实运行态，不改用户开关偏好。
            await background.prepareAfterLaunch()
            PerformanceProbe011p.event("phase.end", ["name": "startup.prepareAfterLaunch", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
            if !app.isDemo {
                await coordinator.retryPendingPayloads()
                PerformanceProbe011p.event("phase.end", ["name": "startup.retryPendingPayloads", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
                // 补回历史 partial 数量样本缺失的数值/单位（preferredUnits 冷启动失败遗留）。
                // 先修最新 200 条，再批量修完历史积压（已完成时只多一次 count 查询）。
                await coordinator.repairPartialSamplePayloads()
                PerformanceProbe011p.event("phase.end", ["name": "startup.repairPartialSamplePayloads", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
                await coordinator.repairAllPartialSamplePayloads()
                PerformanceProbe011p.event("phase.end", ["name": "startup.repairAllPartialSamplePayloads", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
            }
            if !app.isDemo, let container = app.container {
                await integration.refreshOrQueue(context: container.mainContext, isDemo: false, trigger: .startup)
                PerformanceProbe011p.event("phase.end", ["name": "startup.integrationRefresh", "ms": (PerformanceProbe011p.stamp() - phaseMark) * 1000]); phaseMark = PerformanceProbe011p.stamp()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { PerformanceProbe011p.noteSceneInactive() }
            if phase == .background {
                // 锁屏后台收不到文件，解锁后的系统后台窗口是唯一的自动收货时机，
                // 退后台时排一次 BGAppRefresh 申请。
                WatchSyncBackgroundRefresh.schedule()
                PhoneStatusDailyRefresh.schedule()
                LiveStatusBackgroundRefresh.schedule()
                return
            }
            guard phase == .active else { return }
            PerformanceProbe011p.noteSceneActive()
            // 真机回执通道失效时，回前台重激活是最小代价的自愈动作。
            WatchSyncRuntime.shared.reensureSession()
            Task {
                let started = PerformanceProbe011p.phaseStart("active.background")
                await background.applicationDidBecomeActive()
                PerformanceProbe011p.phaseEnd("active.background", since: started)
            }
            Task {
                let started = PerformanceProbe011p.phaseStart("active.capabilityProbe")
                await CapabilityProbeCenter.shared.handleAppBecameActive()
                PerformanceProbe011p.phaseEnd("active.capabilityProbe", since: started)
            }
            if !app.isDemo, let container = app.container {
                Task {
                    let started = PerformanceProbe011p.phaseStart("active.integrationRefresh")
                    await integration.refreshOrQueue(context: container.mainContext, isDemo: false, trigger: .foregroundActive)
                    PerformanceProbe011p.phaseEnd("active.integrationRefresh", since: started)
                }
            }
        }
        .onChange(of: app.mode) { _, newMode in
            coordinator.cancel()
            ExportService.cancelActiveExport()
            coordinator.ensureTypeStates()
            coordinator.applyDefaultTypeSelectionIfNeeded()
            Task {
                if newMode == .demo {
                    // 演示模式：无条件 stop observer/重试并取消采集，但保留
                    // 用户长期 isEnabled 偏好，切回真实模式只按原设置恢复。
                    await background.suspendForModeChange()
                } else {
                    await background.resumeAfterModeChange()
                }
                if newMode == .real {
                    await coordinator.retryPendingPayloads()
                    await coordinator.repairPartialSamplePayloads()
                    await coordinator.repairAllPartialSamplePayloads()
                    if let container = app.container {
                        await integration.refreshOrQueue(context: container.mainContext, isDemo: false, trigger: .modeSwitch)
                    }
                }
            }
        }
    }
}

/// 011q-6：手机端暂时只保留三个压力监测入口。「sleep」旧选择值必须归一为状态，
/// 不能传给没有对应 tag 的 TabView（否则出现空白页）；睡眠数据、采集和授权保持不变。
enum RootTab: String, CaseIterable, Hashable {
    case status
    case rating
    case settings

    static func resolvedSelection(_ rawValue: String) -> RootTab {
        RootTab(rawValue: rawValue) ?? .status
    }
}

struct RootTabs: View {
    @Environment(AppState.self) private var app
    @Environment(CollectionCoordinator.self) private var coordinator
    @State private var selectedTab: RootTab

    init() {
        // 011q-6 的可恢复界面回归钩子：只注入旧「睡眠」选择值，不读写数据、不触发授权。
        let legacySleepSelection = ProcessInfo.processInfo.arguments.contains("-UITestLegacySleepTab")
        _selectedTab = State(initialValue: RootTab.resolvedSelection(legacySleepSelection ? "sleep" : RootTab.status.rawValue))
    }

    var body: some View {
        // 横幅必须是 TabView 的兄弟节点，而不是 TabView 上的 safeAreaInset：
        // 后者会把横幅塞进每个子 NavigationStack 的安全区，导致导航标题/返回/筛选
        // 按钮被横幅覆盖。放在外层 VStack 顶端后，TabView（含导航栏）从横幅下方
        // 获得完整独立空间，且仍由系统安全区域负责状态栏/底部 Home 指示条。
        VStack(spacing: 0) {
            ModeBanner()
            TabView(selection: $selectedTab) {
                StatusRootView(isSelected: selectedTab == .status)
                    .tabItem { Label("状态", systemImage: "heart.text.square") }
                    .tag(RootTab.status)
                SubjectiveRatingView()
                    .tabItem { Label("自评", systemImage: "face.smiling") }
                    .tag(RootTab.rating)
                SettingsView()
                    .tabItem { Label("设置", systemImage: "gearshape") }
                    .tag(RootTab.settings)
            }
            .tint(app.isDemo ? .orange : .teal)
            .onChange(of: selectedTab) { oldValue, newValue in
                PerformanceProbe011p.noteTabSwitch(from: oldValue.rawValue, to: newValue.rawValue)
            }
        }
        .task {
            guard let container = app.container else { return }
            await PerformanceProbe011pAuto.runIfNeeded(container: container, isDemo: app.isDemo) { tab in
                selectedTab = RootTab.resolvedSelection(tab)
            }
        }
    }
}

struct StatusRootView: View {
    // 011h-2：取消「生理状态 / 每日回顾」分段及独立每日回顾页，保留四栏导航。
    let isSelected: Bool

    init(isSelected: Bool = true) {
        self.isSelected = isSelected
    }

    var body: some View {
        let isFixture = ProcessInfo.processInfo.arguments.contains("-UITestStatusFixture")
        NavigationStack {
            PhoneStatusHomeView(
                isFixture: isFixture,
                isActive: isSelected,
                navigationTitleText: "状态"
            )
        }
    }
}

struct ModeBanner: View {
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: app.isDemo ? "exclamationmark.triangle.fill" : "lock.shield.fill")
            Text(app.isDemo ? "演示模式：合成数据，不访问健康库，不生成真实导出" : "真实采集模式：只读本机健康库，数据留在本机")
                .font(.caption.weight(.medium))
                .accessibilityIdentifier("mode.bannerText")
            Spacer(minLength: 0)
        }
        .foregroundStyle(app.isDemo ? Color.orange : Color.teal)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((app.isDemo ? Color.orange : Color.teal).opacity(0.10))
    }
}
