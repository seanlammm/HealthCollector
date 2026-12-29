import HealthSyncCore
import SwiftUI

/// 011f-4：手表 App 收敛为两个固定页。默认只读显示手机权威状态；
/// 采集、发送、重试和授权诊断全部留在 Debug 页。
struct ContentView: View {
    @State private var runtime = WatchAppRuntime.shared
    @State private var dashboard = WatchDashboardStore.shared
    @State private var notifications = WatchDeviceNotificationService.shared
    @State private var navigation = WatchNavigationState(initialSelection: ContentView.initialTab)
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $navigation.selection) {
            WatchStatusOverviewView(dashboard: dashboard)
            .tag(WatchPage.statusOverview.rawValue)
            .tabItem {
                Label(WatchPage.statusOverview.displayName, systemImage: WatchPage.statusOverview.systemImage)
            }

            NavigationStack {
                WatchDiagnosticsView(runtime: runtime)
            }
            .tag(WatchPage.diagnostics.rawValue)
            .tabItem {
                Label(WatchPage.diagnostics.displayName, systemImage: WatchPage.diagnostics.systemImage)
            }
        }
        .task {
            await runtime.start()
        }
        .onAppear {
            notifications.setApplicationActive(scenePhase == .active)
            navigation.handleStatusOpenRequest(notifications.statusOpenRequest)
        }
        .onChange(of: scenePhase) { _, newValue in
            let active = newValue == .active
            notifications.setApplicationActive(active)
            navigation.scenePhaseChanged(to: newValue)
            guard active else { return }
            Task { await runtime.handleActivation() }
        }
        .onChange(of: notifications.statusOpenRequest) { _, newValue in
            navigation.handleStatusOpenRequest(newValue)
        }
    }

    static var initialTab: Int {
        resolvedInitialTab(arguments: ProcessInfo.processInfo.arguments)
    }

    /// DEBUG 启动参数仅用于诊断取证；旧指标/今日/自评参数也收敛回状态页。
    static func resolvedInitialTab(arguments: [String]) -> Int {
        #if DEBUG
        if arguments.contains("-watchTabAuth") || arguments.contains("-watchTabDiagnostics") {
            return WatchPage.diagnostics.rawValue
        }
        #endif
        return WatchPage.statusOverview.rawValue
    }
}

/// 将 App 表面入口与「一次请求只消费一次」分开记账。
/// watchOS 回到前台实际走 background → inactive → active；active 时的 oldValue
/// 已经是 inactive，因此必须在进入 background 时记住这件事，不能比较 oldValue。
struct WatchNavigationState: Equatable {
    var selection: Int
    private(set) var handledStatusOpenRequest: Int
    private var needsForegroundReset: Bool

    init(
        initialSelection: Int = WatchPage.statusOverview.rawValue,
        handledStatusOpenRequest: Int = 0,
        needsForegroundReset: Bool = false
    ) {
        selection = initialSelection
        self.handledStatusOpenRequest = handledStatusOpenRequest
        self.needsForegroundReset = needsForegroundReset
    }

    /// 任意提醒入口只把页面拉回只读状态一次；之后用户仍可主动切到 Debug，
    /// 不会被同一条已经消费的请求再次拉走（例如关闭系统授权面板时）。
    mutating func handleStatusOpenRequest(_ request: Int) {
        guard request != handledStatusOpenRequest else { return }
        handledStatusOpenRequest = request
        selection = WatchPage.statusOverview.rawValue
    }

    /// 从后台回到前台时先落状态页，包括表盘/App 图标点按拉回的后台实例。
    /// 仅系统权限面板造成的 inactive→active 不打断用户正在看的 Debug。
    mutating func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .background:
            needsForegroundReset = true
        case .active:
            if needsForegroundReset {
                selection = WatchPage.statusOverview.rawValue
                needsForegroundReset = false
            }
        default:
            break
        }
    }
}
