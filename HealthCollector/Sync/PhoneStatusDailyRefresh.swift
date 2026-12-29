import BackgroundTasks
import Foundation
import HealthSyncCore
import SwiftData

/// 011p：基线/状态快照的每日后台计划。BGAppRefreshTask 只是「申请」，不保证准点；
/// 系统在可用窗口里拉起后，若本机今天已有一份快照则按日去重直接跳过。
@MainActor
enum PhoneStatusDailyRefresh {
    static let taskIdentifier = "com.example.HealthCollector.status.daily"
    /// 申请的最早时间。系统可以更晚（甚至不调度），前台打开页面时会兜底按需补算。
    static let earliestInterval: TimeInterval = 6 * 60 * 60

    enum Outcome: Equatable, Sendable {
        case skippedAlreadyRanToday
        case computed(elapsedMilliseconds: Double)
        case failed(String)

        var succeeded: Bool {
            switch self {
            case .skippedAlreadyRanToday, .computed: return true
            case .failed: return false
            }
        }
    }

    static func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in await handle(refreshTask) }
        }
        log("statusDailyRegister", detail: "registered=\(registered)")
    }

    /// 启动 / 退后台 / 每次 handle 结束时调用，保持后台计划链条不断。
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliestInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
            log("statusDailyScheduled", detail: nil)
        } catch {
            log("statusDailyScheduleFailed", detail: error.localizedDescription)
        }
    }

    private static func handle(_ task: BGAppRefreshTask) async {
        schedule()
        let work = Task { @MainActor in await runIfNeeded() }
        task.expirationHandler = { work.cancel() }
        let outcome = await work.value
        log("statusDailyFinished", detail: describe(outcome))
        task.setTaskCompleted(success: outcome.succeeded)
    }

    /// 每日本地日历日去重：今天已有快照（无论其数据指纹）就不再由后台计划重算；
    /// 数据变过的情况由前台按需补算。没有快照或快照属于昨天 → 算一份。
    @discardableResult
    static func runIfNeeded(now: Date = .now, container: ModelContainer? = nil) async -> Outcome {
        await PersistenceController.shared.loadIfNeeded()
        guard let container = container ?? PersistenceController.shared.realContainer else {
            return .failed("真实数据库不可用")
        }
        let tracker = LiveStatusIntegrationCoordinator.shared.state.tracker
        let episodes = tracker.episodes
        let pendingPrompt = LiveStatusIntegrationCoordinator.shared.currentPendingPrompt()
        let exclusions = tracker.motionExclusions(asOf: now)
        let today = PhoneStatusSnapshotStore.dayKey(for: now, calendar: .current)
        return await Task.detached(priority: .utility) { () -> Outcome in
            if Task.isCancelled { return .failed("已被系统取消") }
            do {
                let context = ModelContext(container)
                if let stored = try PhoneStatusSnapshotStore.load(context: context, isDemo: false),
                   stored.dayKey == today,
                   stored.data.confirmedExclusions == exclusions {
                    return .skippedAlreadyRanToday
                }
                let started = Date()
                try await PhoneStatusSnapshotService.computeAndStore(
                    container: container, isDemo: false, now: now,
                    episodes: episodes, pendingPrompt: pendingPrompt,
                    confirmedExclusions: exclusions
                )
                let elapsed = Date().timeIntervalSince(started) * 1000
                return .computed(elapsedMilliseconds: elapsed)
            } catch {
                return .failed(error.localizedDescription)
            }
        }.value
    }

    private static func describe(_ outcome: Outcome) -> String {
        switch outcome {
        case .skippedAlreadyRanToday: return "按日去重，今天已有快照"
        case let .computed(ms): return "已计算 \(Int(ms))ms"
        case let .failed(message): return "失败：\(message)"
        }
    }

    private static func log(_ kind: String, detail: String?) {
        SyncDiagnostics.append(
            SyncDiagnosticEvent(side: "iphone", kind: kind, detail: detail),
            toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
        )
    }
}
