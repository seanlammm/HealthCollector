import BackgroundTasks
import Foundation
import HealthSyncCore
import SwiftData

/// DEF-011-002：把 011j 的实时偏离判定与定时自评从“仅回前台”接入系统后台刷新。
/// BGAppRefreshTask 只代表申请；系统决定何时（以及是否）在可用窗口拉起。
@MainActor
enum LiveStatusBackgroundRefresh {
    static let taskIdentifier = "com.example.HealthCollector.live.refresh"
    /// 仅限制最早申请时间；到期通知仍由 UNUserNotificationCenter 的系统调度负责。
    static let earliestInterval: TimeInterval = 15 * 60

    /// 后台任务的完成判定与可观察说明；不让 skippedBusy/禁用/取消被误记为成功。
    struct Result: Equatable {
        let succeeded: Bool
        let detail: String
    }

    static func result(
        outcome: LiveStatusRefreshOutcome,
        lastError: String?,
        lastRefreshSummary: String,
        lastSkippedReason: String?
    ) -> Result {
        let detail: String
        switch outcome {
        case .evaluated:
            detail = lastError.map { "失败：\($0)" } ?? lastRefreshSummary
        case .skippedDisabled:
            detail = "未评估：\(lastSkippedReason ?? "disabled")"
        case .skippedBusy:
            detail = "未评估：正忙（未排入本轮）"
        case .failed:
            detail = lastError.map { "失败：\($0)" }
                ?? lastSkippedReason.map { "未完成：\($0)" }
                ?? lastRefreshSummary
        }
        return Result(succeeded: outcome == .evaluated, detail: detail)
    }

    static func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in await handle(refreshTask) }
        }
        log("liveRefreshRegister", detail: "registered=\(registered)")
    }

    /// 启动 / 退后台 / 每次 handle 结束时申请下一次窗口，保持后台刷新链条。
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliestInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
            log("liveRefreshScheduled", detail: nil)
        } catch {
            log("liveRefreshScheduleFailed", detail: error.localizedDescription)
        }
    }

    /// 后台窗口结束后系统会结束进程；expirationHandler 只取消本任务。
    private static func handle(_ task: BGAppRefreshTask) async {
        schedule()
        let work = Task { @MainActor in await runNow() }
        task.expirationHandler = { work.cancel() }
        let succeeded = await work.value
        task.setTaskCompleted(success: succeeded)
    }

    /// 复用前台同一个协调器入口：实时偏离评估与到期通知、以及每日定时自评的重算
    /// 和 UNUserNotificationCenter 排程都在 refresh 内完成，不新增第二份判定状态。
    @discardableResult
    static func runNow(container: ModelContainer? = nil) async -> Bool {
        guard !Task.isCancelled else {
            log("liveRefreshFinished", detail: "已被系统取消")
            return false
        }
        await PersistenceController.shared.loadIfNeeded()
        guard let container = container ?? PersistenceController.shared.realContainer else {
            log("liveRefreshFinished", detail: "真实数据库不可用")
            return false
        }
        let integration = LiveStatusIntegrationCoordinator.shared
        let outcome = await integration.refreshOrQueue(
            context: container.mainContext, isDemo: false, trigger: .backgroundRefresh
        )
        let result = result(
            outcome: outcome,
            lastError: integration.lastError,
            lastRefreshSummary: integration.lastRefreshSummary,
            lastSkippedReason: integration.lastSkippedReason
        )
        log("liveRefreshFinished", detail: result.detail)
        return result.succeeded
    }

    private static func log(_ kind: String, detail: String?) {
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "iphone", kind: kind, detail: detail),
            toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
        )
    }
}
