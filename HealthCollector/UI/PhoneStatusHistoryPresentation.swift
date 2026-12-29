import Foundation
import HealthSyncCore

/// 011q-10：实时评估历史的可追溯展示，全部由已持久化的真实行投影。
/// 旧快照、事后快照复算、失败/取消/超时只计入来源摘要，绝不成为实时图表点。
struct PhoneStatusHistoryJournalOverview: Equatable, Sendable {
    let chartableRealtime: Int
    let realtimeCompleted: Int
    let realtimeFailed: Int
    let realtimeCancelled: Int
    let realtimeTimedOut: Int
    let legacySnapshot: Int
    let snapshotRecompute: Int
    /// 最近记录，新的在前。旧记录没有评估时刻，保持 nil，不拿记录时间伪造。
    let recent: [PhoneStatusEvaluationJournalEntry]

    static func make(entries: [PhoneStatusEvaluationJournalEntry], recentLimit: Int = 8) -> Self {
        let realtime = entries.filter { $0.source == .realtimeAssessment }
        return Self(
            chartableRealtime: realtime.filter { $0.isChartableRealtimePoint }.count,
            realtimeCompleted: realtime.filter { $0.outcome == .completed }.count,
            realtimeFailed: realtime.filter { $0.outcome == .failed }.count,
            realtimeCancelled: realtime.filter { $0.outcome == .cancelled }.count,
            realtimeTimedOut: realtime.filter { $0.outcome == .timedOut }.count,
            legacySnapshot: entries.filter { $0.source == .legacySnapshot }.count,
            snapshotRecompute: entries.filter { $0.source == .snapshotRecompute }.count,
            recent: Array(entries.sorted(by: PhoneStatusEvaluationJournal.ordered).suffix(max(0, recentLimit)).reversed())
        )
    }

    var summaryText: String {
        if recent.isEmpty {
            return "尚无评估历史记录。旧快照或当前画面不能证明曾实时评估；失败、取消或证据不足也会分别记录。"
        }
        return "实时评估：可画入图表 \(chartableRealtime) 条（完成 \(realtimeCompleted)）· 失败 \(realtimeFailed) · 已取消 \(realtimeCancelled) · 超时 \(realtimeTimedOut)；旧版快照 \(legacySnapshot) 条，事后快照复算 \(snapshotRecompute) 条。实时完成且带有效判定可作为上方图表点；只读补算另按历史目标时点进入图表，不当作实时；旧行不补造评估时刻。"
    }
}

enum PhoneStatusHistoryJournalText {
    private static func time(_ date: Date?, calendar: Calendar) -> String {
        guard let date else { return "未记录" }
        return PhoneStatusFormat.dateTime(date, calendar: calendar)
    }

    /// 011q-16：图下只保留一份点选详情。实时显示记录时刻，补算显示计算时刻并明确只读来源。
    static func selectedPointDetail(_ point: PhoneStatusTimelinePoint, calendar: Calendar) -> String {
        let state = point.status == .abstained ? "证据不足" : point.status.displayName
        let asOf = PhoneStatusFormat.dateTime(point.asOf, calendar: calendar)
        switch point.source {
        case .realtime:
            let recorded = point.recordedAt ?? point.asOf
            return "所选时点已记录：\(state) · 时间 \(asOf) · 来源 实时 · 记录时间 \(PhoneStatusFormat.dateTime(recorded, calendar: calendar))"
        case .backfill:
            let computed = point.backfill?.computedAt ?? point.recordedAt ?? point.asOf
            return "所选时点已记录：\(state) · 时间 \(asOf) · 来源 补算（只读） · 计算时间 \(PhoneStatusFormat.dateTime(computed, calendar: calendar))"
        }
    }

    static func headline(_ entry: PhoneStatusEvaluationJournalEntry) -> String {
        let judgment = entry.status?.displayName ?? (entry.hasJudgment ? entry.statusRaw : "无判定")
        return "\(entry.source.displayName) · \(entry.outcome.displayName) · \(judgment)"
    }

    /// 实时记录必须显示真实 evaluatedAt；旧记录与快照复算明确不冒充实时。
    static func timing(_ entry: PhoneStatusEvaluationJournalEntry, calendar: Calendar) -> String {
        let evaluated = time(entry.evaluatedAt, calendar: calendar)
        let completed = time(entry.completedAt, calendar: calendar)
        let cutoff = time(entry.evidenceCutoff, calendar: calendar)
        switch entry.source {
        case .realtimeAssessment:
            return "评估 \(evaluated) · 完成 \(completed) · 证据截止 \(cutoff)"
        case .snapshotRecompute:
            return "事后快照复算（非实时）· 复算 \(evaluated) · 完成 \(completed) · 证据截止 \(cutoff)"
        case .legacySnapshot:
            return "旧版快照：评估时刻未记录（不拿快照时间代替）· 来源时间 \(time(entry.asOf, calendar: calendar)) · 记录 \(time(entry.recordedAt, calendar: calendar))"
        }
    }

    static func evidence(_ entry: PhoneStatusEvaluationJournalEntry) -> String {
        let count = entry.evidenceCount.map(String.init) ?? "未观测"
        let snapshot: String
        switch entry.usedSnapshot {
        case .some(true): snapshot = "使用已存快照"
        case .some(false): snapshot = "重新读取并评估"
        case .none: snapshot = "未记录"
        }
        return "证据样本计数 \(count) · 输入 \(snapshot) · 规则 \(entry.policyVersion)"
    }

    /// 通知计数 nil 表示未观测，绝不排成 0；系统提交不等于送达。
    static func notification(_ entry: PhoneStatusEvaluationJournalEntry) -> String? {
        guard let observation = entry.notification else {
            return entry.source == .realtimeAssessment ? "通知链未记录（未观测）；系统执行与送达未知。" : nil
        }
        let reason = observation.suppressionReasonDisplay
        let suppressionCount = observation.suppressionCount.map(String.init) ?? "未观测"
        let submitted = observation.submittedCount.map(String.init) ?? "未观测"
        let failed = observation.failedCount.map(String.init) ?? "未观测"
        let pending = observation.pendingRetryCount.map(String.init) ?? "未观测"
        let reasons = reason.isEmpty ? "" : "（\(reason)）"
        let system = observation.systemExecutionDisplayName == "未观测" ? "系统执行未观测" : "系统执行 \(observation.systemExecutionState)"
        let delivery = observation.deliveryState == PhoneStatusNotificationObservation.unknownState ? "送达未知" : "送达记录 \(observation.deliveryState)"
        return "通知授权：\(observation.authorizationDisplayName) · 抑制 \(suppressionCount) 条\(reasons) · 提交成功 \(submitted) · 提交失败 \(failed) · 待重试 \(pending) · \(system) · \(delivery)。"
    }

    static func error(_ entry: PhoneStatusEvaluationJournalEntry) -> String? {
        guard let error = entry.errorSummary, !error.isEmpty else { return nil }
        return "失败/取消摘要：\(error)"
    }

    /// 不把旧快照及事后复算计数写成实时评估；无实时完成点但历史非空时给出可解释的空态。
    static func chartEmptyText(overview: PhoneStatusHistoryJournalOverview) -> String {
        if overview.recent.isEmpty {
            return "所选范围内没有已记录的状态。"
        }
        return "所选范围内没有已完成的实时判定点或可显示的只读补算状态；旧版快照与复算来源仍计入评估摘要，不补造趋势。"
    }
}
