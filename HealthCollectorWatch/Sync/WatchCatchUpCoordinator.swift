import Foundation

/// 后台 catch-up 的串行闸门：同一时刻只跑一次，运行中再次触发合并为一次补跑。
@MainActor
final class WatchCatchUpCoordinator {
    private(set) var isRunning = false
    private var rerunRequested = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// 请求一次 catch-up。已有任务在跑时挂起，待当前任务结束后合并补跑，
    /// 因此多个后台回调不会并发抢占 HealthKit 与队列。
    func requestCatchUp(_ operation: @escaping @MainActor () async -> Void) async {
        if isRunning {
            rerunRequested = true
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
            return
        }

        isRunning = true
        await operation()
        while rerunRequested {
            rerunRequested = false
            await operation()
        }
        isRunning = false

        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
