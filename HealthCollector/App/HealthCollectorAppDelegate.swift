import UIKit

/// 仅用于在 App 启动/被后台投递拉起时尽早激活 WCSession，并注册后台刷新任务。
@MainActor
final class HealthCollectorAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 011-0：UNUserNotificationCenter.delegate 必须在 didFinishLaunching 返回前安装。
        PerformanceProbe011p.startIfNeeded()
        CapabilityProbeCenter.shared.installNotificationDelegate()
        Task { @MainActor in
            await CapabilityProbeCenter.shared.handleAppLaunch()
        }
        Task { @MainActor in
            await PersistenceController.shared.loadIfNeeded()
            WatchSyncRuntime.shared.activate(container: PersistenceController.shared.realContainer)
        }
        // 必须在 didFinishLaunching 返回前注册；被后台刷新/投递冷启动时同样会走到这里。
        WatchSyncBackgroundRefresh.register()
        WatchSyncBackgroundRefresh.schedule()
        // 011p：基线/状态快照每日后台计划（BGAppRefresh，不保证准点；按日去重）。
        PhoneStatusDailyRefresh.register()
        PhoneStatusDailyRefresh.schedule()
        // DEF-011-002：011j 实时偏离 refresh 与每日定时自评系统调度。
        LiveStatusBackgroundRefresh.register()
        LiveStatusBackgroundRefresh.schedule()
        return true
    }

    /// 011p 真机性能探针：只有带 `-UITest011pProbe` 启动参数时才记录。
    func applicationDidBecomeActive(_ application: UIApplication) {
        PerformanceProbe011p.noteSceneActive()
    }

    func applicationWillResignActive(_ application: UIApplication) {
        PerformanceProbe011p.noteSceneInactive()
    }
}
