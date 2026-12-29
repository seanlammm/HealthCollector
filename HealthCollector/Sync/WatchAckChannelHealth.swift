import Foundation

/// 记录 iPhone→手表的回执通道是否处于「系统安装态缓存失效」状态。
///
/// 2026-12-09 结论（033 §8 第 10 条）：`WCSession.isWatchAppInstalled` 会在后台激活窗口
/// 被系统写成 false 并缓存，此时文件仍照常从手表到达、样本照常入库，只有回执被
/// `updateApplicationContext` 拒绝（`Watch app is not installed.`）。这是系统 bug，
/// 没有公开 API 可刷新，只有重装手表 App 才可靠恢复。
/// 这里只做可见提示：不影响采集，也不把该标志当作真实安装状态。
enum WatchAckChannelHealth {
    static let staleSinceKey = "HealthCollector.watchAckStaleSince"

    /// 观察到安装态缓存失效时调用；保留首次发现时间，避免反复刷新。
    static func noteStale(at date: Date = Date(), defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: staleSinceKey) == nil else { return }
        defaults.set(date.timeIntervalSince1970, forKey: staleSinceKey)
    }

    /// 安装态恢复正常（例如重装手表 App 后 `installed=true`）时清除提示。
    static func noteHealthy(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: staleSinceKey)
    }

    static func staleSince(defaults: UserDefaults = .standard) -> Date? {
        guard defaults.object(forKey: staleSinceKey) != nil else { return nil }
        let seconds = defaults.double(forKey: staleSinceKey)
        return Date(timeIntervalSince1970: seconds)
    }

    static func noticeText(since: Date) -> String {
        "系统报告手表 App 未安装，但数据仍在到达——这是 iOS/watchOS 的安装态缓存错误，不影响采集与入库，只影响回执速度；重装手表 App 可恢复即时回执。首次发现：" +
        DisplayFormat.dateTimeSeconds.string(from: since)
    }
}
