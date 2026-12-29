import Foundation
import HealthSyncCore
import SwiftData

/// 011q-14 补算结果仓储。只读写独立的 `PhoneStatusHistoryBackfillEntity`；
/// 不触碰实时 `PhoneStatusHistoryEntity`、`PhoneStatusSnapshotEntity`、提醒或待评。
enum PhoneStatusHistoryBackfillStore {
    /// 补算窗口：最近 7 天（手机状态页可选范围最多 24 小时，保留更大历史供后续范围切换）。
    static let windowSeconds: TimeInterval = 7 * 24 * 60 * 60
    /// 多保留 1 天供跨日迟到/时钟边界，旧的补算行随后裁剪。
    static let retentionSeconds: TimeInterval = 8 * 24 * 60 * 60
    /// 每批最多新算的目标数；批与批之间会重新检查是否有更新的合并请求。
    static let batchLimit = 48
    static let sourceRaw = "history_backfill"

    /// 补算规则指纹：沿用快照的规则版本（基线/偏离/综合分/结构），再加补算引擎版本与步长。
    static func ruleFingerprint() -> String {
        "\(PhoneStatusSnapshotStore.ruleFingerprint())|\(PhoneStatusBackfillEngine.engineVersion)|stride=\(Int(PhoneStatusBackfillEngine.strideSeconds))"
    }

    static func recordKey(isDemo: Bool, targetAt: Date, ruleFingerprint: String) -> String {
        "\(isDemo ? "demo" : "real")|\(HealthSyncDate.milliseconds(from: targetAt))|\(ruleFingerprint)"
    }

    static func fetchWindow(
        context: ModelContext, isDemo: Bool, ruleFingerprint: String, windowStart: Date, windowEnd: Date
    ) throws -> [PhoneStatusHistoryBackfillEntity] {
        let demo = isDemo
        let rule = ruleFingerprint
        let start = windowStart
        let end = windowEnd
        let descriptor = FetchDescriptor<PhoneStatusHistoryBackfillEntity>(
            predicate: #Predicate {
                $0.isDemo == demo && $0.ruleFingerprint == rule && $0.targetAt >= start && $0.targetAt <= end
            },
            sortBy: [SortDescriptor(\.targetAt)]
        )
        return try context.fetch(descriptor)
    }

    /// 只把已存在的补算行投影为缓存指纹；不把缺失/未完成当做已算。
    static func cachedPoints(
        context: ModelContext, isDemo: Bool, ruleFingerprint: String, windowStart: Date, windowEnd: Date
    ) throws -> [PhoneStatusBackfillCachedPoint] {
        try fetchWindow(
            context: context, isDemo: isDemo, ruleFingerprint: ruleFingerprint,
            windowStart: windowStart, windowEnd: windowEnd
        ).map {
            PhoneStatusBackfillCachedPoint(
                targetAt: $0.targetAt, inputFingerprint: $0.inputFingerprint, ruleFingerprint: $0.ruleFingerprint
            )
        }
    }

    /// 把已存补算行解码为只读点；payload 损坏时仍可用列内摘要，不凭空补分数或证据。
    static func point(from entity: PhoneStatusHistoryBackfillEntity) -> PhoneStatusBackfillPoint {
        if let payload = entity.payload,
           let decoded = try? HealthSyncJSON.decode(PhoneStatusBackfillPoint.self, from: payload),
           HealthSyncDate.milliseconds(from: decoded.targetAt) == HealthSyncDate.milliseconds(from: entity.targetAt) {
            return decoded
        }
        return PhoneStatusBackfillPoint(
            targetAt: entity.targetAt, computedAt: entity.computedAt, statusRaw: entity.statusRaw,
            abstentionReasonRaw: nil, score: nil, bandRaw: nil, policyVersion: entity.policyVersion,
            ruleFingerprint: entity.ruleFingerprint, inputFingerprint: entity.inputFingerprint,
            evidenceCount: 0, latestEvidenceAt: nil
        )
    }

    static func points(
        context: ModelContext, isDemo: Bool, ruleFingerprint: String, windowStart: Date, windowEnd: Date
    ) throws -> [PhoneStatusBackfillPoint] {
        try fetchWindow(
            context: context, isDemo: isDemo, ruleFingerprint: ruleFingerprint,
            windowStart: windowStart, windowEnd: windowEnd
        ).map { point(from: $0) }
    }

    /// 批量 upsert 本批新算的点；不删除任何行（取消/中断后已保存的点可继续复用）。
    static func upsert(
        context: ModelContext, points: [PhoneStatusBackfillPoint], isDemo: Bool, ruleFingerprint: String,
        save: Bool = true
    ) throws {
        guard !points.isEmpty else { return }
        let targets = points.map(\.targetAt)
        guard let minTarget = targets.min(), let maxTarget = targets.max() else { return }
        let existing = try fetchWindow(
            context: context, isDemo: isDemo, ruleFingerprint: ruleFingerprint,
            windowStart: minTarget, windowEnd: maxTarget
        )
        var byKey: [String: PhoneStatusHistoryBackfillEntity] = [:]
        for row in existing { byKey[row.recordKey] = row }
        for point in points {
            let key = recordKey(isDemo: isDemo, targetAt: point.targetAt, ruleFingerprint: ruleFingerprint)
            let payload = try HealthSyncJSON.encode(point)
            if let row = byKey[key] {
                row.computedAt = point.computedAt
                row.statusRaw = point.statusRaw
                row.policyVersion = point.policyVersion
                row.inputFingerprint = point.inputFingerprint
                row.payload = payload
                row.targetAt = point.targetAt
                row.ruleFingerprint = ruleFingerprint
                row.sourceRaw = sourceRaw
            } else {
                let row = PhoneStatusHistoryBackfillEntity(
                    recordKey: key, isDemo: isDemo, targetAt: point.targetAt,
                    computedAt: point.computedAt, statusRaw: point.statusRaw,
                    policyVersion: point.policyVersion, ruleFingerprint: ruleFingerprint,
                    inputFingerprint: point.inputFingerprint, sourceRaw: sourceRaw, payload: payload
                )
                context.insert(row)
                byKey[key] = row
            }
        }
        if save { try context.save() }
    }

    /// 裁剪过期与旧规则版本的补算行；只动补算表。调用方在完整一轮补算结束后才裁剪。
    static func prune(context: ModelContext, isDemo: Bool, ruleFingerprint: String, now: Date) throws {
        let demo = isDemo
        let descriptor = FetchDescriptor<PhoneStatusHistoryBackfillEntity>(
            predicate: #Predicate { $0.isDemo == demo }
        )
        let rows = try context.fetch(descriptor)
        let cutoff = now.addingTimeInterval(-retentionSeconds)
        let expired = rows.filter { $0.ruleFingerprint != ruleFingerprint || $0.targetAt < cutoff }
        guard !expired.isEmpty else { return }
        for row in expired { context.delete(row) }
        try context.save()
    }

    static func deleteAll(context: ModelContext, isDemo: Bool) throws {
        let demo = isDemo
        let rows = try context.fetch(FetchDescriptor<PhoneStatusHistoryBackfillEntity>(predicate: #Predicate { $0.isDemo == demo }))
        for row in rows { context.delete(row) }
        if !rows.isEmpty { try context.save() }
    }
}
