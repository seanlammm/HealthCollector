import Foundation
import HealthSyncCore

/// 旧手表自评记录与字段的读取辅助；011f-4 起没有可达的自评界面。
/// 保留这些纯函数用于旧记录解码与迁移测试，不包含写入入口或 SwiftUI 页面。
enum WatchRatingDisplay {
    static let defaultFactorKinds: [SubjectiveFactorKind] = [
        .work, .sleepDeprivation, .interpersonal, .anxiety, .caffeine, .exerciseAndRecovery
    ]

    static func timeText(_ date: Date?) -> String {
        guard let date else { return "时间未知" }
        return date.formatted(.dateTime.month().day().hour().minute())
    }

    static func factorTimeText(_ factor: SubjectiveFactor) -> String {
        guard let occurredAt = factor.occurredAt else { return "时间未知" }
        return timeText(occurredAt)
    }

    static func collapsedFactorKinds(
        selectedKinds: [SubjectiveFactorKind],
        history: [SubjectiveRatingRecord],
        excluding recordID: UUID
    ) -> [SubjectiveFactorKind] {
        var result = SubjectiveFactorKind.allCases.filter { selectedKinds.contains($0) }
        let relevant = history.filter { $0.id != recordID }
        let frequent = SubjectiveRatingRecord.frequentFactorKinds(from: relevant, limit: 6)
        let candidates = frequent.isEmpty ? defaultFactorKinds : frequent
        for kind in candidates where result.count < 6 && !result.contains(kind) {
            result.append(kind)
        }
        for kind in defaultFactorKinds where result.count < 6 && !result.contains(kind) {
            result.append(kind)
        }
        for kind in SubjectiveFactorKind.allCases where result.count < 6 && !result.contains(kind) {
            result.append(kind)
        }
        return result
    }
}