import Foundation
import SwiftData

// MARK: - 011q-10 存量历史只读核查

/// 核查结论分类（互斥）。旧版快照行不能证明每次实时评估都已留点，也不能直接判无影响或受影响。
enum PhoneStatusHistoryAuditCategory: String, Codable, Sendable {
    /// 有正面证据表明一次实时评估完成但没有留下实时历史行（只来自调用方提供的 confirmedGaps，不从旧快照推断）。
    case confirmedAffected = "confirmed_affected"
    /// 疑似受缺口影响：例如旧版只有快照时刻的行，不能证明当时每次实时评估已记录。
    case suspected
    /// 被检查的该行本身可追溯且未见异常（只限该行，不代表未记录的其他评估不存在）。
    case noAnomalySeen = "no_anomaly_seen"
    /// 无法判定（缺证据/字段缺失/事后快照复算不作为实时证据）。
    case unableToDetermine = "unable_to_determine"
}

enum PhoneStatusHistoryAuditVerdict: String, Codable, Sendable {
    case gapConfirmed = "gap_confirmed"
    case suspicionOrUnknown = "suspicion_or_unknown"
    case noAnomalyWithinInspectedRecords = "no_anomaly_within_inspected_records"
    case insufficientEvidence = "insufficient_evidence"
}

/// 传入核查的一行结构化元数据。只含时间、来源、版本与布尔观察，不含健康数值/样本 ID/自评文本。
struct PhoneStatusHistoryAuditRow: Equatable, Sendable {
    var source: PhoneStatusHistorySource
    var outcome: PhoneStatusEvaluationOutcome
    var hasStatus: Bool
    var asOf: Date? = nil
    var recordedAt: Date? = nil
    var evaluatedAt: Date? = nil
    var completedAt: Date? = nil
    var evidenceCutoff: Date? = nil
    var policyVersion: String? = nil
    var ruleFingerprint: String? = nil
    var hasNotificationObservation: Bool = false
    var usedSnapshot: Bool? = nil

    init(
        source: PhoneStatusHistorySource,
        outcome: PhoneStatusEvaluationOutcome,
        hasStatus: Bool,
        asOf: Date? = nil,
        recordedAt: Date? = nil,
        evaluatedAt: Date? = nil,
        completedAt: Date? = nil,
        evidenceCutoff: Date? = nil,
        policyVersion: String? = nil,
        ruleFingerprint: String? = nil,
        hasNotificationObservation: Bool = false,
        usedSnapshot: Bool? = nil
    ) {
        self.source = source
        self.outcome = outcome
        self.hasStatus = hasStatus
        self.asOf = asOf
        self.recordedAt = recordedAt
        self.evaluatedAt = evaluatedAt
        self.completedAt = completedAt
        self.evidenceCutoff = evidenceCutoff
        self.policyVersion = policyVersion
        self.ruleFingerprint = ruleFingerprint
        self.hasNotificationObservation = hasNotificationObservation
        self.usedSnapshot = usedSnapshot
    }

    /// 只读由 SwiftData 历史实体投影；不修改实体。
    init(entity: PhoneStatusHistoryEntity) {
        let entry = PhoneStatusEvaluationJournal.entry(from: entity)
        self.init(
            source: entry.source,
            outcome: entry.outcome,
            hasStatus: entry.status != nil,
            asOf: entry.asOf,
            recordedAt: entry.recordedAt,
            evaluatedAt: entry.evaluatedAt,
            completedAt: entry.completedAt,
            evidenceCutoff: entry.evidenceCutoff,
            policyVersion: entry.policyVersion.isEmpty ? nil : entry.policyVersion,
            ruleFingerprint: entry.ruleFingerprint.isEmpty ? nil : entry.ruleFingerprint,
            hasNotificationObservation: entry.notification?.hasObservation ?? false,
            usedSnapshot: entry.usedSnapshot
        )
    }
}

/// 调用方可选提供的正面缺口证据：从诊断/日志等只读来源确认某次实时评估确实完成，但历史表无对应实时行。
/// 旧快照与旧通知样本本身不足以构造它，不得据此判漏报。
struct PhoneStatusConfirmedGap: Equatable, Sendable {
    var evaluatedAt: Date
    var policyVersion: String
    var note: String? = nil
}

struct PhoneStatusHistoryAuditInput: Equatable, Sendable {
    var rows: [PhoneStatusHistoryAuditRow] = []
    var confirmedGaps: [PhoneStatusConfirmedGap] = []
    var appVersion: String? = nil
    var build: String? = nil
    var inspectedAt: Date? = nil
}

struct PhoneStatusHistoryAuditFinding: Codable, Equatable, Sendable {
    let category: PhoneStatusHistoryAuditCategory
    let reasons: [String]
}

/// 可 JSON 编码的脱敏汇总：只有计数、时间、版本/规则指纹（哈希字符串）、原因码与建议；无健康明细。
struct PhoneStatusHistoryAuditReport: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let appVersion: String?
    let build: String?
    let inspectedAt: Date?
    let coverageStart: Date?
    let coverageEnd: Date?
    let policyVersions: [String]
    let ruleFingerprints: [String]
    let sourceCounts: [String: Int]
    let outcomeCounts: [String: Int]
    let totalChecked: Int
    let confirmedAffected: Int
    let suspected: Int
    let noAnomalySeen: Int
    let unableToDetermine: Int
    /// 原因码 → 行数（含已确认缺口行）。
    let reasonCounts: [String: Int]
    /// 与输入行同序的分类（外加末尾的 confirmedGaps 项）；不含记录键或健康数据。
    let findings: [PhoneStatusHistoryAuditFinding]
    let confirmedGapTimes: [Date]
    let verdict: PhoneStatusHistoryAuditVerdict
    /// 仅当分母非 0 且没有确认/疑似/无法判定项时为 true。空分母或缺证一律 false。
    let canClaimNoImpact: Bool
    let downstreamImpacts: [String]
    let recoverability: [String]
    let notes: [String]
}

/// 纯数据只读核查：输入不可变值类型，不写数据库、不修复原记录、不自动回填。
enum PhoneStatusEvaluationJournalAudit {
    static let schemaVersion = 1

    static func run(_ input: PhoneStatusHistoryAuditInput) -> PhoneStatusHistoryAuditReport {
        var findings: [PhoneStatusHistoryAuditFinding] = []
        findings.reserveCapacity(input.rows.count + input.confirmedGaps.count)
        var sourceCounts: [String: Int] = [:]
        var outcomeCounts: [String: Int] = [:]
        var reasonCounts: [String: Int] = [:]
        var versions = Set<String>()
        var fingerprints = Set<String>()
        var dates: [Date] = []

        for row in input.rows {
            let (category, reasons) = classify(row)
            findings.append(PhoneStatusHistoryAuditFinding(category: category, reasons: reasons))
            sourceCounts[row.source.rawValue, default: 0] += 1
            outcomeCounts[row.outcome.rawValue, default: 0] += 1
            if let v = normalized(row.policyVersion) { versions.insert(v) }
            if let f = normalized(row.ruleFingerprint) { fingerprints.insert(f) }
            for date in [row.asOf, row.recordedAt, row.evaluatedAt, row.completedAt, row.evidenceCutoff].compactMap({ $0 }) {
                dates.append(date)
            }
            for reason in reasons { reasonCounts[reason, default: 0] += 1 }
        }
        for gap in input.confirmedGaps {
            findings.append(PhoneStatusHistoryAuditFinding(category: .confirmedAffected, reasons: ["caller_supplied_evaluation_without_history_row"]))
            reasonCounts["caller_supplied_evaluation_without_history_row", default: 0] += 1
            dates.append(gap.evaluatedAt)
            if let v = normalized(gap.policyVersion) { versions.insert(v) }
        }

        let totalChecked = input.rows.count + input.confirmedGaps.count
        let confirmed = findings.filter { $0.category == .confirmedAffected }.count
        let suspected = findings.filter { $0.category == .suspected }.count
        let noAnomaly = findings.filter { $0.category == .noAnomalySeen }.count
        let unable = findings.filter { $0.category == .unableToDetermine }.count

        let verdict: PhoneStatusHistoryAuditVerdict
        if totalChecked == 0 {
            verdict = .insufficientEvidence
        } else if confirmed > 0 {
            verdict = .gapConfirmed
        } else if suspected > 0 || unable > 0 {
            verdict = .suspicionOrUnknown
        } else {
            verdict = .noAnomalyWithinInspectedRecords
        }
        let canClaimNoImpact = totalChecked > 0 && confirmed == 0 && suspected == 0 && unable == 0

        let legacyRows = input.rows.filter { $0.source == .legacySnapshot }.count
        let snapshotRows = input.rows.filter { $0.source == .snapshotRecompute }.count
        let withoutNotification = input.rows.filter { !$0.hasNotificationObservation }.count

        var downstreamImpacts: [String] = []
        if totalChecked == 0 {
            downstreamImpacts.append("检查分母为 0：未提供可核查记录，无法评估下游影响，也不能判无影响。")
        }
        if legacyRows > 0 {
            downstreamImpacts.append("旧版快照行只有快照时刻：首页历史与导出无法把它当作实时判定时间线，也不能证明当时每次实时评估已记录。")
        }
        if snapshotRows > 0 {
            downstreamImpacts.append("事后快照复算行不进入实时判定历史，不得冒充实时评估或用来补点。")
        }
        if confirmed > 0 {
            downstreamImpacts.append("存在已确认未留实时历史行的评估：按实时来源读取的时间线与导出会缺该时点。")
        }
        if legacyRows + snapshotRows > 0 || withoutNotification > 0 {
            downstreamImpacts.append("被检查历史行缺可观察的通知链摘要（旧行/快照行或未附通知观察）：不能用它单独完成提醒提交/失败/抑制对账。")
        }
        downstreamImpacts.append("系统执行与送达默认未观测（unknown），不能由历史行推断已唤醒、已提交或已送达。")

        var recoverability: [String] = [
            "本次核查为只读：不修改任何原记录，不自动修复或回填。",
            "旧行缺失的评估时刻、完成时刻、证据截止与通知观察无法从现有历史行恢复，只能保持未知；确需修复存量应另提可回退方案并经确认。",
            "带完整元数据的实时来源行可原样读取；失败/取消/超时行保留为可观察记录，不作为图表判定点。",
            "已确认缺口的时点如需补记，只能依据有证据的真实时刻另行处理，禁止插值、补造或冒充实时。"
        ]
        if snapshotRows > 0 {
            recoverability.append("事后快照复算可重新计算用于对账，但不得写回为实时判定历史。")
        }

        var notes: [String] = []
        if totalChecked == 0 {
            notes.append("分母为 0：未检查到任何记录，结论为证据不足，不能判无影响。")
        }
        notes.append("仅旧快照/旧通知样本或其它事后样本不足以认定漏报；未见异常只限被检查的行，不代表未记录的其他评估不存在。")
        notes.append("确认受影响只来自调用方提供的正面缺口证据（confirmedGaps），不从旧快照推断；疑似/无法判定不等于已确认受影响。")
        notes.append("报告只含计数、时间、版本/规则指纹与原因码，不含健康数值、样本 ID 或自评文本。")
        notes.append("coverage 范围由被检查行的可读时间计算；空输入时无覆盖时段。")

        return PhoneStatusHistoryAuditReport(
            schemaVersion: schemaVersion,
            appVersion: input.appVersion,
            build: input.build,
            inspectedAt: input.inspectedAt,
            coverageStart: dates.min(),
            coverageEnd: dates.max(),
            policyVersions: versions.sorted(),
            ruleFingerprints: fingerprints.sorted(),
            sourceCounts: sourceCounts,
            outcomeCounts: outcomeCounts,
            totalChecked: totalChecked,
            confirmedAffected: confirmed,
            suspected: suspected,
            noAnomalySeen: noAnomaly,
            unableToDetermine: unable,
            reasonCounts: reasonCounts,
            findings: findings,
            confirmedGapTimes: input.confirmedGaps.map(\.evaluatedAt).sorted(),
            verdict: verdict,
            canClaimNoImpact: canClaimNoImpact,
            downstreamImpacts: downstreamImpacts,
            recoverability: recoverability,
            notes: notes
        )
    }

    /// 一行结构化元数据 → 分类 + 原因码。纯函数，不读写任何存储。
    static func classify(_ row: PhoneStatusHistoryAuditRow) -> (PhoneStatusHistoryAuditCategory, [String]) {
        switch row.source {
        case .realtimeAssessment:
            switch row.outcome {
            case .completed:
                if !row.hasStatus { return (.suspected, ["completed_without_status"]) }
                var missing: [String] = []
                if row.evaluatedAt == nil { missing.append("missing_evaluated_at") }
                if row.completedAt == nil { missing.append("missing_completed_at") }
                if row.evidenceCutoff == nil { missing.append("missing_evidence_cutoff") }
                if normalized(row.policyVersion) == nil { missing.append("missing_policy_version") }
                if normalized(row.ruleFingerprint) == nil { missing.append("missing_rule_fingerprint") }
                return missing.isEmpty ? (.noAnomalySeen, []) : (.unableToDetermine, missing)
            case .failed, .cancelled, .timedOut:
                if row.evaluatedAt == nil { return (.unableToDetermine, ["missing_evaluated_at"]) }
                return (.noAnomalySeen, ["recorded_non_completed_outcome"])
            case .legacy:
                return (.unableToDetermine, ["realtime_without_outcome"])
            }
        case .snapshotRecompute:
            return (.unableToDetermine, ["post_hoc_snapshot_not_realtime"])
        case .legacySnapshot:
            if row.asOf == nil || row.recordedAt == nil { return (.unableToDetermine, ["missing_snapshot_time"]) }
            return (.suspected, ["legacy_snapshot_time_only"])
        }
    }

    /// 脱敏 JSON 汇总（排序键，日期 ISO8601）。可直接作为只读核查结论提交。
    static func summaryJSON(_ report: PhoneStatusHistoryAuditReport) throws -> Data {
        try CanonicalJSON.prettyEncoder.encode(report)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

extension PhoneStatusHistoryAuditInput {
    /// 从 SwiftData 历史表只读构造输入：仅 fetch + 投影，不写入、不修复、不补字段。
    static func readOnly(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String? = nil,
        appVersion: String? = nil,
        build: String? = nil,
        inspectedAt: Date? = nil
    ) throws -> PhoneStatusHistoryAuditInput {
        let demo = isDemo
        let entities = try context.fetch(
            FetchDescriptor<PhoneStatusHistoryEntity>(predicate: #Predicate { $0.isDemo == demo })
        )
        let filtered = policyVersion.map { version in entities.filter { $0.policyVersion == version } } ?? entities
        return PhoneStatusHistoryAuditInput(
            rows: filtered.map { PhoneStatusHistoryAuditRow(entity: $0) },
            appVersion: appVersion,
            build: build,
            inspectedAt: inspectedAt
        )
    }
}
