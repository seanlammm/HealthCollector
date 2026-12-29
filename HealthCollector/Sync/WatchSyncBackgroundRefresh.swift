import BackgroundTasks
import Foundation
import HealthSyncCore
import UIKit

/// iPhone 端后台刷新：让系统定期把 App 拉起一次，激活 WCSession、
/// 处理已到达的收件箱批次并补发回执。
///
/// 2026-12-08 真机：iPhone 锁屏 8 小时期间 WatchConnectivity 文件投递一直排队
/// （台账零入库、诊断零新增），解锁后才集中投递——锁屏时的数据保护使文件不可读。
/// BGAppRefreshTask 无法绕过锁屏，但能保证「解锁后的后台窗口」里及时把
/// 会话接起来、把文件入库、把回执补发出去，缩短手表队列积压时间。
@MainActor
enum WatchSyncBackgroundRefresh {
    static let taskIdentifier = "com.example.HealthCollector.watchsync.refresh"

    /// 申请下一次后台刷新的最早时间；系统实际调度可能更晚。
    static let earliestInterval: TimeInterval = 15 * 60

    /// 必须在 didFinishLaunching 返回前调用；重复调用无副作用。
    static func register() {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier,
            using: nil
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await handle(refreshTask)
            }
        }
        log("bgRefreshRegister", detail: "registered=\(registered)")
    }

    /// 进入后台/启动/每次刷新结束时调用，保持后台刷新链条不断。
    /// 重复 submit 同一标识是幂等的（系统只保留一个请求）。
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliestInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
            log("bgRefreshScheduled", detail: nil)
        } catch {
            log("bgRefreshScheduleFailed", detail: error.localizedDescription)
        }
    }

    // MARK: - 内部

    private static func handle(_ task: BGAppRefreshTask) async {
        // 先把下一次刷新排上，避免本次处理被系统掐断后链条断掉。
        schedule()
        let work = Task { @MainActor in
            await PersistenceController.shared.loadIfNeeded()
            WatchSyncRuntime.shared.activate(container: PersistenceController.shared.realContainer)
            WatchSyncRuntime.shared.reensureSession()
            return await WatchSyncRuntime.shared.drainForBackgroundRefreshDetailed()
        }
        task.expirationHandler = {
            work.cancel()
        }
        let result = await work.value
        let cancelled = work.isCancelled
        let succeeded = !cancelled && result.succeeded
        log(
            "bgRefreshFinished",
            detail: "sessionReady=\(result.sessionReady) effectiveImports=\(result.effectiveImports) evaluated=\(result.successfulEvaluations) evaluation=\(result.lastEvaluation?.rawValue ?? "notRequested") cancelled=\(cancelled) taskSuccess=\(succeeded)"
        )
        task.setTaskCompleted(success: succeeded)
    }

    private static func log(_ kind: String, detail: String?) {
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "iphone", kind: kind, detail: detail),
            toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
        )
    }
}
