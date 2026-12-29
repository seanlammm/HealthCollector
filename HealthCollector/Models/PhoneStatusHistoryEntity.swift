import Foundation
import SwiftData

/// 011q：已记录的历史状态行。只在状态页完成一次真实/演示快照计算并保存时追加；
/// 它不来自指标反推、不插值、不补缺。同一判定时点与规则版本重复计算会更新同一行。
/// 011q-10：行可来自旧版快照、事后快照复算或实时判定；来源与可追溯元数据见 sourceRaw / journalPayload。
@Model
final class PhoneStatusHistoryEntity {
    @Attribute(.unique) var recordKey: String
    var isDemo: Bool
    var asOf: Date
    var recordedAt: Date
    var statusRaw: String
    var policyVersion: String
    var ruleFingerprint: String
    /// 011q-10：PhoneStatusHistorySource 的 rawValue。旧库行轻量迁移后按默认视为 legacy_snapshot。
    var sourceRaw: String = "legacy_snapshot"
    /// 011q-10：PhoneStatusEvaluationJournalPayload 的 JSON（评估/完成时刻、证据截止、通知观察等）；旧行为 nil。
    var journalPayload: Data? = nil

    init(
        recordKey: String,
        isDemo: Bool,
        asOf: Date,
        recordedAt: Date,
        statusRaw: String,
        policyVersion: String,
        ruleFingerprint: String,
        sourceRaw: String = "legacy_snapshot",
        journalPayload: Data? = nil
    ) {
        self.recordKey = recordKey
        self.isDemo = isDemo
        self.asOf = asOf
        self.recordedAt = recordedAt
        self.statusRaw = statusRaw
        self.policyVersion = policyVersion
        self.ruleFingerprint = ruleFingerprint
        self.sourceRaw = sourceRaw
        self.journalPayload = journalPayload
    }
}
