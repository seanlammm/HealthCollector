import Foundation

/// 后台刷新窗口里等待 WatchConnectivity 投递排队文件的短轮询。
///
/// 2026-12-08 真机：BGAppRefresh 拉起进程后，processPendingInbox() 立刻跑完
/// （此时收件箱为空），约 5 ms 后系统才把两批文件投递进来；bgRefreshFinished
/// 只比 fileReceived 晚约 230 ms。文件已落盘，但 onBatchReceived 触发的
/// 异步导入来不及执行，进程就被挂起，收件箱一直挂到下次刷新或用户打开 App。
///
/// 这里在预算内轮询收件箱：有新文件就补跑导入，连续多轮没有进展就提前退出，
/// 避免在导入失败（如导出占用、存储错误）时空转。
@MainActor
enum BackgroundInboxSettler {
    struct Configuration {
        /// 最多等待多久（秒），应小于 BGAppRefreshTask 的预算。
        var settle: TimeInterval
        /// 轮询间隔（秒）。
        var pollInterval: TimeInterval
        /// 连续多少轮「有文件但导入后数量不下降」就判定卡住并提前退出。
        var maxStalledPolls: Int

        init(settle: TimeInterval = 6, pollInterval: TimeInterval = 0.3, maxStalledPolls: Int = 2) {
            self.settle = settle
            self.pollInterval = pollInterval
            self.maxStalledPolls = maxStalledPolls
        }
    }

    /// 返回退出时仍留在收件箱的批次数（0 表示已清空）。
    @discardableResult
    static func run(
        configuration: Configuration = Configuration(),
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        pendingCount: @escaping () async -> Int,
        drain: @escaping () async -> Void
    ) async -> Int {
        let deadline = now().addingTimeInterval(configuration.settle)
        let pollNanoseconds = UInt64(max(configuration.pollInterval, 0) * 1_000_000_000)
        var lastPending = -1
        var stalledPolls = 0
        while now() < deadline {
            if Task.isCancelled { break }
            if pollNanoseconds > 0 {
                await sleep(pollNanoseconds)
            }
            let pending = await pendingCount()
            if pending == 0 {
                lastPending = 0
                stalledPolls = 0
                continue
            }
            await drain()
            let remaining = await pendingCount()
            if remaining == lastPending {
                stalledPolls += 1
            } else {
                stalledPolls = 0
            }
            lastPending = remaining
            if remaining == 0 {
                // 清空后再多等一轮，防止第二批文件紧接着到达。
                continue
            }
            if stalledPolls >= configuration.maxStalledPolls {
                break
            }
        }
        return await pendingCount()
    }
}
