import Foundation

/// DEF-011-001：跨设备同轮评分冲突的只读展示文案。双端使用同一构造，
/// 保留每份原始提交的设备、评分与实际提交时间；冲突标记不改变原始账本。
public struct DeviceRatingConflictPresentation: Equatable, Sendable {
    public let roundID: String
    public let isPending: Bool
    public let title: String
    public let detail: String
    public let submissionLines: [String]
    public let effectiveLine: String?

    public init(
        roundID: String, isPending: Bool, title: String, detail: String,
        submissionLines: [String], effectiveLine: String?
    ) {
        self.roundID = roundID
        self.isPending = isPending
        self.title = title
        self.detail = detail
        self.submissionLines = submissionLines
        self.effectiveLine = effectiveLine
    }
}

public extension NotificationDevice {
    var displayName: String {
        switch self {
        case .phone: return "iPhone"
        case .watch: return "Apple Watch"
        }
    }
}

public extension DeviceRoundResolution {
    /// 无冲突返回 nil；正常单端评分不显示冲突标记。
    func conflictPresentation(calendar: Calendar = .current) -> DeviceRatingConflictPresentation? {
        guard conflict else { return nil }
        let ordered = submissions.sorted { lhs, rhs in
            if lhs.submittedAt != rhs.submittedAt { return lhs.submittedAt < rhs.submittedAt }
            if lhs.device.rawValue != rhs.device.rawValue { return lhs.device.rawValue < rhs.device.rawValue }
            return lhs.ratingID.uuidString < rhs.ratingID.uuidString
        }
        let lines = ordered.map { submission in
            "\(submission.device.displayName) · \(submission.ratingLevel.displayName) · 提交 \(Self.conflictTimestamp(submission.submittedAt, calendar: calendar))"
        }
        if outcome == .pendingProductDecision {
            return DeviceRatingConflictPresentation(
                roundID: roundID,
                isPending: true,
                title: "跨设备评分冲突 · 待确认，本轮暂不计入统计",
                detail: "同一提交时间的评分不同；两份原始记录保留，待产品确认，不按设备优先。",
                submissionLines: lines,
                effectiveLine: nil
            )
        }
        let winner = ordered.first { $0.ratingID == effectiveRatingID }
        let effective = winner.map {
            "有效值：\($0.ratingLevel.displayName)（\($0.device.displayName)，提交于 \(Self.conflictTimestamp($0.submittedAt, calendar: calendar))）"
        }
        return DeviceRatingConflictPresentation(
            roundID: roundID,
            isPending: false,
            title: "跨设备评分冲突 · 已按实际提交时间取最后一次",
            detail: "本轮只计一次；另一份原始评分仍保留，不计入统计。",
            submissionLines: lines,
            effectiveLine: effective
        )
    }

    private static func conflictTimestamp(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d",
                      parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}

public extension DeviceNotificationRoundLedger {
    /// 传入当前可见（如窗口内 active）的原始记录，只为本轮实际有原始记录的冲突生成标记。
    func conflictPresentations(
        from ratings: [SubjectiveRatingRecord], calendar: Calendar = .current
    ) -> [DeviceRatingConflictPresentation] {
        ratingSelection(from: ratings).conflictResolutions.compactMap {
            $0.conflictPresentation(calendar: calendar)
        }
    }
}
