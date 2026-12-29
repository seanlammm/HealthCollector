import Foundation
import SwiftData

/// 011p：手机状态页快照的持久化行。payload 是 PhoneStatusScreenData 的完整 Codable JSON，
/// 只存一份「当前有效的已算结果」；同一模式（真实/演示）覆盖写，不累积历史。
/// 元数据列用于跨启动判断新鲜度：本地日历日、规则指纹与输入指纹（见 PhoneStatusSnapshotStore）。
@Model
final class PhoneStatusSnapshotEntity {
    @Attribute(.unique) var snapshotKey: String
    var payload: Data
    var asOf: Date
    var generatedAt: Date
    var dayKey: String
    var ruleFingerprint: String
    var inputStamp: String
    var payloadSchemaVersion: Int
    /// 011r-4：实际完成快照计算的时刻（旧行没有此列，读取时回退 generatedAt）。
    /// `asOf` 和 `generatedAt` 是起算时点；慢计算不能让刚保存的结果因超过 60 秒宽限再次失效。
    var completedAt: Date? = nil

    init(
        snapshotKey: String,
        payload: Data,
        asOf: Date,
        generatedAt: Date,
        dayKey: String,
        ruleFingerprint: String,
        inputStamp: String,
        payloadSchemaVersion: Int,
        completedAt: Date? = nil
    ) {
        self.snapshotKey = snapshotKey
        self.payload = payload
        self.asOf = asOf
        self.generatedAt = generatedAt
        self.dayKey = dayKey
        self.ruleFingerprint = ruleFingerprint
        self.inputStamp = inputStamp
        self.payloadSchemaVersion = payloadSchemaVersion
        self.completedAt = completedAt
    }
}
