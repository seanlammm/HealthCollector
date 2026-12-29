import Foundation

/// 与 SwiftData/HealthKit 解耦的纯策略，便于合成测试。
enum BackgroundCollectionAdmission: Equatable {
    case allowed
    case demo
    case disabled
    case unsupported
    case busy
}

enum CollectionJobSource: String {
    case manual
    case background
    case catchUp
    case payloadRetry
    case payloadRepair
    case attachment
    case exportSnapshot
}

/// 快照准备期间对同步/异步写入的统一拒绝文案。
/// 视图不得只靠 disabled：已经打开的 sheet、系统返回的 action 都要在实际落库前再问一次。
enum SnapshotWritePolicy {
    static let annotationSaveBlocked = "导出快照准备中，暂不保存标注；请等待快照完成或取消后再保存。"
    static let annotationDeleteBlocked = "导出快照准备中，暂不删除标注；请等待快照完成或取消后再试。"
    static let subjectiveRatingSaveBlocked = "导出快照准备中，暂不保存自评；请等待快照完成或取消后再保存。"
    static let environmentSaveBlocked = "导出快照准备中，暂不保存采集环境；请等待快照完成或取消后再保存。"
    static let clearDataBlocked = "导出仍在进行；请先取消并等待清理结束，再清空本地数据。"
    static let clearDataSnapshotBlocked = "导出快照准备中，暂不能清空本地数据；请等待完成或取消到清理结束。"
    static let modeSwitchBlocked = "导出仍在进行；请先取消并等待清理结束，再切换模式。"

    static func annotationSaveBlockedReason(isExportingSnapshot: Bool) -> String? {
        isExportingSnapshot ? annotationSaveBlocked : nil
    }

    static func annotationDeleteBlockedReason(isExportingSnapshot: Bool) -> String? {
        isExportingSnapshot ? annotationDeleteBlocked : nil
    }

    static func subjectiveRatingSaveBlockedReason(isExportingSnapshot: Bool) -> String? {
        isExportingSnapshot ? subjectiveRatingSaveBlocked : nil
    }

    static func environmentSaveBlockedReason(isExportingSnapshot: Bool) -> String? {
        isExportingSnapshot ? environmentSaveBlocked : nil
    }

    /// 清空数据必须等到整个导出操作（含 ZIP/finalize/cleanup）完全退出。
    /// 取消只是请求，不得把“尚未退出”当成可清空。
    static func clearDataBlockedReason(
        exportOperationActive: Bool,
        isExportingSnapshot: Bool
    ) -> String? {
        if exportOperationActive { return clearDataBlocked }
        if isExportingSnapshot { return clearDataSnapshotBlocked }
        return nil
    }
}

/// 单一采集槽位。手动、observer、补拉、载荷重试都通过它，
/// 避免两个 callback 在 await 期间并发改同一 SwiftData context/checkpoint。
@MainActor
final class CollectionJobGate {
    private(set) var active: CollectionJobSource?

    var isBusy: Bool { active != nil }

    func acquire(_ source: CollectionJobSource) -> Bool {
        guard active == nil else { return false }
        active = source
        return true
    }

    @discardableResult
    func release(_ source: CollectionJobSource) -> Bool {
        guard active == source else { return false }
        active = nil
        return true
    }
}

enum CollectionStrategy {
    /// 后台/手动共用准入判定：演示、停用、不支持、已有任务都必须拒绝。
    /// 顺序保证停用类型即使 observer 已触发也不会读取。
    static func backgroundAdmission(
        isDemo: Bool,
        stateEnabled: Bool?,
        typeSupported: Bool,
        busy: Bool
    ) -> BackgroundCollectionAdmission {
        if isDemo { return .demo }
        guard stateEnabled == true else { return .disabled }
        guard typeSupported else { return .unsupported }
        if busy { return .busy }
        return .allowed
    }

    /// 30 天窗口起点固定于首次建立检查点的时间；之后不随 lastSampleEnd 或本次 boundary 移动。
    static func windowStart(scope: HistoryScope, boundary: Date, existing: Date?) -> Date? {
        guard scope == .thirtyDays else { return nil }
        return existing ?? scope.startDate(now: boundary)
    }

    /// 谓词指纹进入持久检查点；scope/起点变化时不得复用旧 anchor。
    static func fingerprint(scope: HistoryScope, start: Date?, end: Date?) -> String {
        "scope=\(scope.rawValue)|start=\(start?.timeIntervalSince1970 ?? -1)|end=\(end?.timeIntervalSince1970 ?? -1)"
    }

    /// 删除密集页也必须继续分页；不能只看 samples.count。
    static func shouldContinuePage(sampleCount: Int, deletedCount: Int, limit: Int) -> Bool {
        sampleCount >= limit || deletedCount >= limit
    }

    /// 检查点只有在 save 成功后才算前进；save 失败先 rollback 原状态。
    static func commitCheckpoint(
        mutate: () -> Void,
        save: () throws -> Void,
        rollback: () -> Void
    ) throws {
        mutate()
        do {
            try save()
        } catch {
            rollback()
            throw error
        }
    }
}

/// 失败退避上限：attempt 1...3，最多三次，延迟 30/60/120 秒；不会无限重试。
enum BackgroundRetryPolicy {
    static let limit = 3

    static func shouldRetry(attempt: Int) -> Bool {
        attempt >= 1 && attempt <= limit
    }

    static func delay(attempt: Int) -> TimeInterval {
        guard attempt >= 1 else { return 0 }
        return min(pow(2.0, Double(attempt - 1)) * 30, 300)
    }
}
