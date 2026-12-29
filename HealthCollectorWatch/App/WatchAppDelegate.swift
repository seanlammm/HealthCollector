import Foundation
import HealthSyncCore
import WatchKit

/// watchOS 的后台拉起（HealthKit observer 回调、WatchConnectivity 回执送达）
/// 不会执行 SwiftUI 的 `.task`，因此必须在 App 生命周期回调里启动运行时；
/// 否则 WCSession delegate 从未设置，回执被系统直接丢弃，后台观察者也不会重新注册。
@MainActor
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        WatchDeviceNotificationService.shared.install()
        SyncDiagnostics.append(
            SyncDiagnosticEvent(
                side: "watch",
                kind: "appLaunch",
                detail: "delegate=didFinishLaunching pid=\(ProcessInfo.processInfo.processIdentifier)"
            ),
            toDirectory: WCSessionWatchTransport.defaultDiagnosticsDirectory()
        )
        Task { @MainActor in
            await WatchAppRuntime.shared.start()
        }
    }
}
