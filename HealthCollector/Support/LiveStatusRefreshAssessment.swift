import Foundation
import HealthSyncCore
import SwiftData

/// 011p：011j 实时判定不再在主线程读 90 天。
/// 011r-1：综合评分要按 7/30/90 天的六条动态基线重算，不能再只读最近 4 小时样本；
/// 当日、同输入指纹、同规则指纹且排除区间未变的快照存在时，沿用快照里已读入的
/// 观测（不含新的数据库读取），在后台按当前时刻重跑完整的 011r-1 综合评分。
/// 判定必须继续随「现在」过期，不能用旧 asOf 的判定冒充当前状态。
/// 快照缺失/过期/规则变化时，不另起独立全量：与首页 computeAndStore 走同一个
/// PhoneStatusSnapshotService 在途合并与持久化，再按当前时刻从观测重跑评分。
struct LiveStatusRefreshAssessment: Sendable {
    let assessment: DeviationAssessment
    let usedSnapshot: Bool
}

enum LiveStatusRefreshAssessmentLoader {
    /// 返回 nil 表示没有可复用的当日快照，调用方应走完整计算。
    static func lightAssessment(
        context: ModelContext,
        now: Date,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) throws -> LiveStatusRefreshAssessment? {
        guard let stored = try PhoneStatusSnapshotStore.load(context: context, isDemo: false) else { return nil }
        let stamp = try PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: false)
        let staleness = PhoneStatusSnapshotStore.staleness(
            stored: stored, now: now, currentInputStamp: stamp,
            calendar: stored.data.calendar, confirmedExclusions: confirmedExclusions
        )
        guard staleness == .fresh else { return nil }
        let data = stored.data
        let assessment = DeviationDetector.assess(
            observations: data.observations,
            asOf: now,
            calendar: data.calendar,
            confirmedExclusions: confirmedExclusions
        )
        return LiveStatusRefreshAssessment(assessment: assessment, usedSnapshot: true)
    }

    /// 在后台上下文里取判定：优先复用当日快照观测；否则经共享快照服务加载/重算并落库。
    /// 返回的 assessment 始终按调用方 now 从 observations 重跑（011j 按当前时刻重判语义）。
    static func load(
        container: ModelContainer,
        now: Date,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        episodes: [DeviationEpisode]? = nil,
        pendingPrompt: PhonePendingPrompt? = nil
    ) async throws -> LiveStatusRefreshAssessment {
        let context = ModelContext(container)
        if let light = try lightAssessment(context: context, now: now, confirmedExclusions: confirmedExclusions) {
            // 011q-14：实时判定返回前触发历史补算（不阻塞当前判定）；只读已有快照观测。
            if let stored = try? PhoneStatusSnapshotStore.load(context: context, isDemo: false) {
                PhoneStatusHistoryBackfillScheduler.enqueue(
                    container: container, isDemo: false, observations: stored.data.observations,
                    exclusions: confirmedExclusions, calendar: stored.data.calendar, now: now
                )
            }
            return light
        }
        // 011q-9：非 fresh 不能绕过 coalescer 再起一次 90 天全量。复用与首页相同的快照服务：
        // 同一容器/模式/输入指纹/排除区间共享在途计算，结果持久化供首页/下次启动复用。
        let stored = try await PhoneStatusSnapshotService.loadOrRecompute(
            container: container, isDemo: false, now: now,
            confirmedExclusions: confirmedExclusions,
            episodes: episodes, pendingPrompt: pendingPrompt
        )
        let data = stored.data
        let assessment = DeviationDetector.assess(
            observations: data.observations,
            asOf: now,
            calendar: data.calendar,
            confirmedExclusions: confirmedExclusions
        )
        // 011q-14：复用本次已加载观测，在后台同步补算历史，不阻塞实时判定返回。
        PhoneStatusHistoryBackfillScheduler.enqueue(
            container: container, isDemo: false, observations: data.observations,
            exclusions: confirmedExclusions, calendar: data.calendar, now: now
        )
        return LiveStatusRefreshAssessment(assessment: assessment, usedSnapshot: false)
    }
}
