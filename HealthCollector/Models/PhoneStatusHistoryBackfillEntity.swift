import Foundation
import SwiftData
import HealthSyncCore

/// 011q-14：历史状态补算结果（只读回看）。与实时 `PhoneStatusHistoryEntity`、
/// `PhoneStatusSnapshotEntity` 完全隔离：写入本表不会改变顶部当前状态、实时成功率、
/// 提醒或待评；实时记录也永远不会被改写或删除。
///
/// 同一目标时点（整 5 分钟）与规则指纹只保留一行；输入指纹变化时原地更新该行。
/// 所有新增字段都带默认值或为可选，旧库可轻量迁移。
@Model
final class PhoneStatusHistoryBackfillEntity {
    @Attribute(.unique) var recordKey: String = ""
    var isDemo: Bool = false
    /// 判定目标时点（整 5 分钟，钟面时间对齐）。
    var targetAt: Date = Date(timeIntervalSince1970: 0)
    /// 实际计算完成的时刻，用于追溯，不伪装成目标时刻。
    var computedAt: Date = Date(timeIntervalSince1970: 0)
    var statusRaw: String = DeviationStatus.abstained.rawValue
    var policyVersion: String = ""
    var ruleFingerprint: String = ""
    var inputFingerprint: String = ""
    /// 来源固定为 history_backfill；与实时来源 realtime 区分。
    var sourceRaw: String = "history_backfill"
    /// `PhoneStatusBackfillPoint` 的 JSON（分数、档位、证据数、最新证据时间等可追溯细节）。
    var payload: Data? = nil

    init(
        recordKey: String,
        isDemo: Bool,
        targetAt: Date,
        computedAt: Date,
        statusRaw: String,
        policyVersion: String,
        ruleFingerprint: String,
        inputFingerprint: String,
        sourceRaw: String = "history_backfill",
        payload: Data? = nil
    ) {
        self.recordKey = recordKey
        self.isDemo = isDemo
        self.targetAt = targetAt
        self.computedAt = computedAt
        self.statusRaw = statusRaw
        self.policyVersion = policyVersion
        self.ruleFingerprint = ruleFingerprint
        self.inputFingerprint = inputFingerprint
        self.sourceRaw = sourceRaw
        self.payload = payload
    }
}
