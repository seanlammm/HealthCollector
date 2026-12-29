import Foundation

/// DEF-011-003：每日回顾异步加载的代次守卫。
/// 每次开始换日或刷新都开启新代次；旧的异步结果必须用 `accepts` 检查后才能写回。
struct DailyReviewLoadGate: Equatable, Sendable {
    private(set) var generation = 0

    @discardableResult
    mutating func begin() -> Int {
        generation &+= 1
        return generation
    }

    func accepts(_ candidate: Int) -> Bool {
        candidate == generation
    }
}
