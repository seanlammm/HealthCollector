import Foundation
import HealthSyncCore
import SwiftData
import UserNotifications

// MARK: - 011q-10 实时判定历史的来源 / 结果 / 观察载荷

/// 一条历史行的来源。旧版本写下的行只有快照时间，没有评估时刻与通知观察，不能当作实时评估证据。
enum PhoneStatusHistorySource: String, Codable, CaseIterable, Sendable {
    case legacySnapshot = "legacy_snapshot"
    case snapshotRecompute = "snapshot_recompute"
    case realtimeAssessment = "realtime_assessment"

    var displayName: String {
        switch self {
        case .legacySnapshot: return "旧版快照（来源未记）"
        case .snapshotRecompute: return "事后快照复算"
        case .realtimeAssessment: return "实时判定"
        }
    }

    /// 只有实时判定来源能进入「实时判定历史」读数。
    var isRealtime: Bool { self == .realtimeAssessment }
}

/// 评估本身的结束方式（不是通知是否提交成功；通知提交失败时 outcome 仍可为 completed，失败计数记在 notification 中）。
enum PhoneStatusEvaluationOutcome: String, Codable, Sendable {
    case completed
    case failed
    case cancelled
    case timedOut = "timed_out"
    /// 旧版本记录没有结束方式可读。
    case legacy

    var displayName: String {
        switch self {
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        case .timedOut: return "超时"
        case .legacy: return "旧记录（未观测）"
        }
    }
}

/// 一次评估完成时可观察到的通知链摘要。所有计数为 nil 表示未观测，不表示 0；
/// systemExecutionState / deliveryState 只有观测到真证据时才可填其他值，默认一律 unknown（未观测）。
struct PhoneStatusNotificationObservation: Codable, Equatable, Sendable {
    static let unknownState = "unknown"

    var authorization: String?
    var suppressionReasons: [String]
    var suppressionCount: Int?
    var submittedCount: Int?
    var failedCount: Int?
    var pendingRetryCount: Int?
    var errorSummary: String?
    var systemExecutionState: String
    var deliveryState: String

    init(
        authorization: String? = nil,
        suppressionReasons: [String] = [],
        suppressionCount: Int? = nil,
        submittedCount: Int? = nil,
        failedCount: Int? = nil,
        pendingRetryCount: Int? = nil,
        errorSummary: String? = nil,
        systemExecutionState: String = PhoneStatusNotificationObservation.unknownState,
        deliveryState: String = PhoneStatusNotificationObservation.unknownState
    ) {
        self.authorization = authorization
        self.suppressionReasons = suppressionReasons
        self.suppressionCount = suppressionCount
        self.submittedCount = submittedCount
        self.failedCount = failedCount
        self.pendingRetryCount = pendingRetryCount
        self.errorSummary = errorSummary
        self.systemExecutionState = systemExecutionState
        self.deliveryState = deliveryState
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authorization = try container.decodeIfPresent(String.self, forKey: .authorization)
        suppressionReasons = try container.decodeIfPresent([String].self, forKey: .suppressionReasons) ?? []
        suppressionCount = try container.decodeIfPresent(Int.self, forKey: .suppressionCount)
        submittedCount = try container.decodeIfPresent(Int.self, forKey: .submittedCount)
        failedCount = try container.decodeIfPresent(Int.self, forKey: .failedCount)
        pendingRetryCount = try container.decodeIfPresent(Int.self, forKey: .pendingRetryCount)
        errorSummary = try container.decodeIfPresent(String.self, forKey: .errorSummary)
        systemExecutionState = try container.decodeIfPresent(String.self, forKey: .systemExecutionState) ?? Self.unknownState
        deliveryState = try container.decodeIfPresent(String.self, forKey: .deliveryState) ?? Self.unknownState
    }

    enum CodingKeys: String, CodingKey {
        case authorization, suppressionReasons, suppressionCount, submittedCount, failedCount
        case pendingRetryCount, errorSummary, systemExecutionState, deliveryState
    }

    /// 是否带上了任何可观察的通知证据；false 时不据此判断提醒是否曾提交/送达。
    var hasObservation: Bool {
        authorization != nil || suppressionCount != nil || submittedCount != nil || failedCount != nil
            || pendingRetryCount != nil || !suppressionReasons.isEmpty || errorSummary != nil
    }

    var authorizationDisplayName: String {
        switch authorization {
        case "authorized": return "已授权"
        case "denied": return "已拒绝"
        case "not_determined": return "尚未决定"
        case "provisional": return "临时授权"
        case "ephemeral": return "临时授权（ephemeral）"
        case .some(let other): return other
        case .none: return "未观测"
        }
    }

    var suppressionReasonDisplay: String {
        suppressionReasons.map { NotificationSuppressionReason(rawValue: $0)?.displayName ?? $0 }.joined(separator: "、")
    }

    var systemExecutionDisplayName: String {
        systemExecutionState == Self.unknownState ? "未观测" : systemExecutionState
    }

    var deliveryDisplayName: String {
        deliveryState == Self.unknownState ? "未观测" : deliveryState
    }
}

extension PhoneStatusNotificationObservation {
    /// 把系统授权状态转成稳定的可存储字符串。
    static func authorizationLabel(for status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "not_determined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }

    /// 便捷构造：直接传 UNAuthorizationStatus；未传的计数保持 nil（未观测），不填 0。
    init(
        authorizationStatus: UNAuthorizationStatus,
        suppressionReasons: [String] = [],
        suppressionCount: Int? = nil,
        submittedCount: Int? = nil,
        failedCount: Int? = nil,
        pendingRetryCount: Int? = nil,
        errorSummary: String? = nil
    ) {
        self.init(
            authorization: Self.authorizationLabel(for: authorizationStatus),
            suppressionReasons: suppressionReasons,
            suppressionCount: suppressionCount,
            submittedCount: submittedCount,
            failedCount: failedCount,
            pendingRetryCount: pendingRetryCount,
            errorSummary: errorSummary
        )
    }
}

// MARK: - 载荷

/// `PhoneStatusHistoryEntity.journalPayload` 的 JSON。所有 011q-10 新增字段都可缺失，缺失即未知。
struct PhoneStatusEvaluationJournalPayload: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var outcome: PhoneStatusEvaluationOutcome
    /// 评估开始/调用方传入的评估时刻。
    var evaluatedAt: Date?
    var completedAt: Date?
    /// 本次评估所用证据的截止时刻（assessment.asOf）。
    var evidenceCutoff: Date?
    var evidenceCount: Int?
    var episodeEventID: String?
    /// 评估依据的稳定摘要（SHA-256），不存健康数值。
    var basisFingerprint: String?
    var usedSnapshot: Bool?
    var notification: PhoneStatusNotificationObservation?
    var errorSummary: String?
    /// 触发来源（如 startup/foreground/manual/watchImport）。旧行/未提供为未知。
    var trigger: String?
    /// 单次评估尝试 ID；失败/取消行与成功行可用它核对，不属于判定依据。
    var attemptID: String?

    init(
        schemaVersion: Int = PhoneStatusEvaluationJournal.payloadSchemaVersion,
        outcome: PhoneStatusEvaluationOutcome,
        evaluatedAt: Date? = nil,
        completedAt: Date? = nil,
        evidenceCutoff: Date? = nil,
        evidenceCount: Int? = nil,
        episodeEventID: String? = nil,
        basisFingerprint: String? = nil,
        usedSnapshot: Bool? = nil,
        notification: PhoneStatusNotificationObservation? = nil,
        errorSummary: String? = nil,
        trigger: String? = nil,
        attemptID: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.outcome = outcome
        self.evaluatedAt = evaluatedAt
        self.completedAt = completedAt
        self.evidenceCutoff = evidenceCutoff
        self.evidenceCount = evidenceCount
        self.episodeEventID = episodeEventID
        self.basisFingerprint = basisFingerprint
        self.usedSnapshot = usedSnapshot
        self.notification = notification
        self.errorSummary = errorSummary
        self.trigger = trigger
        self.attemptID = attemptID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        outcome = try container.decodeIfPresent(PhoneStatusEvaluationOutcome.self, forKey: .outcome) ?? .legacy
        evaluatedAt = try container.decodeIfPresent(Date.self, forKey: .evaluatedAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        evidenceCutoff = try container.decodeIfPresent(Date.self, forKey: .evidenceCutoff)
        evidenceCount = try container.decodeIfPresent(Int.self, forKey: .evidenceCount)
        episodeEventID = try container.decodeIfPresent(String.self, forKey: .episodeEventID)
        basisFingerprint = try container.decodeIfPresent(String.self, forKey: .basisFingerprint)
        usedSnapshot = try container.decodeIfPresent(Bool.self, forKey: .usedSnapshot)
        notification = try container.decodeIfPresent(PhoneStatusNotificationObservation.self, forKey: .notification)
        errorSummary = try container.decodeIfPresent(String.self, forKey: .errorSummary)
        trigger = try container.decodeIfPresent(String.self, forKey: .trigger)
        attemptID = try container.decodeIfPresent(String.self, forKey: .attemptID)
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, outcome, evaluatedAt, completedAt, evidenceCutoff, evidenceCount
        case episodeEventID, basisFingerprint, usedSnapshot, notification, errorSummary, trigger, attemptID
    }
}

// MARK: - 写入入参

/// 一次实时评估处理的可追溯入参。调用方在评估完成（或失败/取消/超时）后填写可观察到的部分，未知的保持 nil。
struct PhoneStatusRealtimeEvaluationRecord: Equatable, Sendable {
    var isDemo: Bool = false
    /// 本次评估被调用的时刻；同一 evaluatedAt 的重复保存视为同一次处理（幂等）。
    var evaluatedAt: Date
    var completedAt: Date? = nil
    /// 成功评估的结果。失败/取消/超时可传 nil。
    var assessment: DeviationAssessment? = nil
    var outcome: PhoneStatusEvaluationOutcome = .completed
    var policyVersion: String? = nil
    var ruleFingerprint: String? = nil
    var evidenceCutoff: Date? = nil
    var evidenceCount: Int? = nil
    var episodeEventID: String? = nil
    /// 可选：调用方显式提供的依据标识。提供时并入幂等键。
    var basisFingerprint: String? = nil
    /// 可选：调用方提供的稳定幂等 ID（如一次处理的 UUID）。优先于 evaluatedAt 键。
    var idempotencyKey: String? = nil
    var usedSnapshot: Bool? = nil
    var notification: PhoneStatusNotificationObservation? = nil
    var errorSummary: String? = nil
    var trigger: String? = nil
    var attemptID: String? = nil
}

// MARK: - 读取结果

/// 一条历史行的完整可追溯读数（含旧版/快照复算/实时，含失败或取消）。
struct PhoneStatusEvaluationJournalEntry: Equatable, Sendable {
    let recordKey: String
    let isDemo: Bool
    let source: PhoneStatusHistorySource
    /// 历史行原有横轴时间：评估时即证据截止；旧行是快照证据时刻，不当作评估时刻。
    let asOf: Date
    let recordedAt: Date
    /// 仅当 statusRaw 是已知四态时有值；失败/取消行没有判定结论。
    let status: DeviationStatus?
    let statusRaw: String
    let policyVersion: String
    let ruleFingerprint: String
    let outcome: PhoneStatusEvaluationOutcome
    /// 旧行没有评估时刻，保持 nil（不拿 recordedAt/asOf 冒充）。
    let evaluatedAt: Date?
    let completedAt: Date?
    let evidenceCutoff: Date?
    let evidenceCount: Int?
    let episodeEventID: String?
    let basisFingerprint: String?
    let usedSnapshot: Bool?
    let notification: PhoneStatusNotificationObservation?
    let errorSummary: String?
    let trigger: String?
    let attemptID: String?

    var isRealtime: Bool { source.isRealtime }
    var isLegacy: Bool { source == .legacySnapshot && outcome == .legacy }
    /// 有真实判定结论的行（失败/取消不可作为图表判定点）。
    var hasJudgment: Bool { status != nil }
    /// 可用于首页图表的历史判定点：实时来源且评估已完成并带有效判定状态。
    var isChartableRealtimePoint: Bool { source == .realtimeAssessment && outcome == .completed && status != nil }
}

// MARK: - Journal

/// 011q-10：实时评估历史的持久化与读取。
/// 只追加真实发生的评估；不从样本反推、不插值、不补点；同一处理重试更新同一行。
enum PhoneStatusEvaluationJournal {
    static let payloadSchemaVersion = 1
    static let realtimeHistoryLimit = 1_000
    /// 失败/取消等无判定结论行的 statusRaw；不是 DeviationStatus 的可解码值，旧图表/自评候选会自动跳过。
    static let unavailableStatusRaw = "unavailable"
    static let realtimeKeyPrefix = "realtime|"

    // MARK: 输入辅助

    /// 取消单独记录；其他错误记失败。调用方在 catch 中调用。
    static func outcome(for error: Error) -> PhoneStatusEvaluationOutcome {
        if error is CancellationError { return .cancelled }
        return .failed
    }

    /// 脱敏错误摘要：只保留错误类型与本地化描述，并截断长度。
    static func errorSummary(for error: Error, limit: Int = 240) -> String {
        trimmed(String(describing: type(of: error)) + ": " + error.localizedDescription, limit: limit) ?? String(describing: type(of: error))
    }

    /// 评估依据的稳定摘要：对完整评估做规范 JSON 后 SHA-256，不展示/存储健康数值。
    static func basisFingerprint(for assessment: DeviationAssessment) -> String {
        if let data = try? CanonicalJSON.encoder.encode(assessment) {
            return Hashing.sha256Hex(data)
        }
        let fallback = [
            assessment.policyVersion,
            String(HealthSyncDate.milliseconds(from: assessment.asOf)),
            assessment.status.rawValue,
            assessment.decisionSampleIDs.sorted().joined(separator: ","),
            assessment.decisionBaselineVersionIDs.sorted().joined(separator: ",")
        ].joined(separator: "|")
        return Hashing.sha256Hex(Data(fallback.utf8))
    }

    /// 参与本次判定的新鲜样本数之和（各指标 freshSampleCount）；无评估时为 nil。
    static func evidenceCount(for assessment: DeviationAssessment?) -> Int? {
        guard let assessment else { return nil }
        return assessment.acuteMetricResults.reduce(0) { $0 + max(0, $1.freshSampleCount) }
    }

    // MARK: 幂等键

    /// 实时行键：优先调用方稳定 id；否则 evaluatedAt 毫秒 + 规则版本（+ 调用方显式 basis）。
    /// 不以结果/状态/错误文案入键，因此同一次处理失败后重试成功会更新同一行；不同 evaluatedAt 各自一行。
    static func realtimeRecordKey(
        isDemo: Bool,
        evaluatedAt: Date,
        policyVersion: String,
        idempotencyKey: String? = nil,
        basisFingerprint: String? = nil
    ) -> String {
        let mode = isDemo ? "demo" : "real"
        if let explicit = trimmed(idempotencyKey) {
            return realtimeKeyPrefix + mode + "|id|" + explicit
        }
        let base = realtimeKeyPrefix + mode + "|" + String(HealthSyncDate.milliseconds(from: evaluatedAt)) + "|" + policyVersion
        if let basis = trimmed(basisFingerprint) { return base + "|basis|" + basis }
        return base
    }

    // MARK: 写入

    @discardableResult
    static func saveRealtimeCompletion(
        _ record: PhoneStatusRealtimeEvaluationRecord,
        context: ModelContext
    ) throws -> PhoneStatusEvaluationJournalEntry {
        let policy = trimmed(record.policyVersion)
            ?? trimmed(record.assessment?.policyVersion)
            ?? DeviationScorePolicy.current.policyVersion
        let rule = trimmed(record.ruleFingerprint) ?? PhoneStatusSnapshotStore.ruleFingerprint()
        let cutoff = record.evidenceCutoff ?? record.assessment?.asOf
        let statusRaw = record.assessment?.status.rawValue ?? unavailableStatusRaw
        let basis = trimmed(record.basisFingerprint) ?? record.assessment.map { basisFingerprint(for: $0) }
        let completedAt = record.completedAt ?? Date()
        let resolvedEvidenceCount = record.evidenceCount ?? evidenceCount(for: record.assessment)
        let payload = PhoneStatusEvaluationJournalPayload(
            outcome: record.outcome,
            evaluatedAt: record.evaluatedAt,
            completedAt: completedAt,
            evidenceCutoff: cutoff,
            evidenceCount: resolvedEvidenceCount,
            episodeEventID: trimmed(record.episodeEventID),
            basisFingerprint: basis,
            usedSnapshot: record.usedSnapshot,
            notification: record.notification,
            errorSummary: trimmed(record.errorSummary, limit: 400),
            trigger: trimmed(record.trigger),
            attemptID: trimmed(record.attemptID)
        )
        let payloadData = try HealthSyncJSON.encode(payload)
        let key = realtimeRecordKey(
            isDemo: record.isDemo,
            evaluatedAt: record.evaluatedAt,
            policyVersion: policy,
            idempotencyKey: record.idempotencyKey,
            basisFingerprint: record.basisFingerprint
        )
        let asOf = cutoff ?? record.evaluatedAt
        let sourceRaw = PhoneStatusHistorySource.realtimeAssessment.rawValue
        let demo = record.isDemo
        var descriptor = FetchDescriptor<PhoneStatusHistoryEntity>(predicate: #Predicate { $0.recordKey == key })
        descriptor.fetchLimit = 1
        let entity: PhoneStatusHistoryEntity
        if let existing = try context.fetch(descriptor).first {
            existing.isDemo = demo
            existing.asOf = asOf
            existing.recordedAt = completedAt
            existing.statusRaw = statusRaw
            existing.policyVersion = policy
            existing.ruleFingerprint = rule
            existing.sourceRaw = sourceRaw
            existing.journalPayload = payloadData
            entity = existing
        } else {
            let new = PhoneStatusHistoryEntity(
                recordKey: key, isDemo: demo, asOf: asOf, recordedAt: completedAt,
                statusRaw: statusRaw, policyVersion: policy, ruleFingerprint: rule,
                sourceRaw: sourceRaw, journalPayload: payloadData
            )
            context.insert(new)
            entity = new
        }
        trimRealtimeHistory(context: context, isDemo: demo)
        try context.save()
        return entry(from: entity)
    }

    /// 参数展开版：便于协调器直接接线。参数语义同 `PhoneStatusRealtimeEvaluationRecord`。
    @discardableResult
    static func saveRealtimeCompletion(
        context: ModelContext,
        isDemo: Bool = false,
        evaluatedAt: Date,
        completedAt: Date? = nil,
        assessment: DeviationAssessment? = nil,
        outcome: PhoneStatusEvaluationOutcome = .completed,
        policyVersion: String? = nil,
        ruleFingerprint: String? = nil,
        evidenceCutoff: Date? = nil,
        evidenceCount: Int? = nil,
        episodeEventID: String? = nil,
        basisFingerprint: String? = nil,
        idempotencyKey: String? = nil,
        usedSnapshot: Bool? = nil,
        notification: PhoneStatusNotificationObservation? = nil,
        errorSummary: String? = nil,
        trigger: String? = nil,
        attemptID: String? = nil
    ) throws -> PhoneStatusEvaluationJournalEntry {
        try saveRealtimeCompletion(PhoneStatusRealtimeEvaluationRecord(
            isDemo: isDemo, evaluatedAt: evaluatedAt, completedAt: completedAt,
            assessment: assessment, outcome: outcome, policyVersion: policyVersion,
            ruleFingerprint: ruleFingerprint, evidenceCutoff: evidenceCutoff,
            evidenceCount: evidenceCount, episodeEventID: episodeEventID,
            basisFingerprint: basisFingerprint, idempotencyKey: idempotencyKey,
            usedSnapshot: usedSnapshot, notification: notification, errorSummary: errorSummary,
            trigger: trigger, attemptID: attemptID
        ), context: context)
    }

    /// 后台上下文版本：在脱离调用方 actor 的独立 ModelContext 上落盘，不阻塞主线程。
    /// 幂等键与前台调用完全相同，重复调用会更新同一行。
    @discardableResult
    static func saveRealtimeCompletionInBackground(
        _ record: PhoneStatusRealtimeEvaluationRecord,
        container: ModelContainer,
        priority: TaskPriority = .utility
    ) async throws -> PhoneStatusEvaluationJournalEntry {
        try await Task.detached(priority: priority) {
            let context = ModelContext(container)
            return try saveRealtimeCompletion(record, context: context)
        }.value
    }

    /// 只裁最旧的实时行；不触碰旧式/快照复算行。
    private static func trimRealtimeHistory(context: ModelContext, isDemo: Bool) {
        let demo = isDemo
        let realtimeRaw = PhoneStatusHistorySource.realtimeAssessment.rawValue
        let descriptor = FetchDescriptor<PhoneStatusHistoryEntity>(predicate: #Predicate { $0.isDemo == demo })
        guard let rows = try? context.fetch(descriptor) else { return }
        let realtime = rows.filter { $0.sourceRaw == realtimeRaw }
            .sorted { ordered(entry(from: $0), entry(from: $1)) }
        guard realtime.count > realtimeHistoryLimit else { return }
        for row in realtime.prefix(realtime.count - realtimeHistoryLimit) { context.delete(row) }
    }

    // MARK: 读取

    /// 实体 → 完整读数。不修改实体。旧行 payload=nil 时保持 evaluatedAt/notification 等为 nil。
    static func entry(from entity: PhoneStatusHistoryEntity) -> PhoneStatusEvaluationJournalEntry {
        let source = PhoneStatusHistorySource(rawValue: entity.sourceRaw) ?? .legacySnapshot
        let payload: PhoneStatusEvaluationJournalPayload? = entity.journalPayload.flatMap {
            try? HealthSyncJSON.decode(PhoneStatusEvaluationJournalPayload.self, from: $0)
        }
        let outcome = payload?.outcome ?? .legacy
        return PhoneStatusEvaluationJournalEntry(
            recordKey: entity.recordKey,
            isDemo: entity.isDemo,
            source: source,
            asOf: entity.asOf,
            recordedAt: entity.recordedAt,
            status: DeviationStatus(rawValue: entity.statusRaw),
            statusRaw: entity.statusRaw,
            policyVersion: entity.policyVersion,
            ruleFingerprint: entity.ruleFingerprint,
            outcome: outcome,
            evaluatedAt: payload?.evaluatedAt,
            completedAt: payload?.completedAt,
            evidenceCutoff: payload?.evidenceCutoff,
            evidenceCount: payload?.evidenceCount,
            episodeEventID: payload?.episodeEventID,
            basisFingerprint: payload?.basisFingerprint,
                usedSnapshot: payload?.usedSnapshot,
                notification: payload?.notification,
                errorSummary: payload?.errorSummary,
                trigger: payload?.trigger,
                attemptID: payload?.attemptID
        )
    }

    /// 完整读数 → 旧图表点；无判定结论（失败/取消）时返回 nil。
    static func point(from entry: PhoneStatusEvaluationJournalEntry) -> PhoneStatusHistoryPoint? {
        guard let status = entry.status else { return nil }
        return PhoneStatusHistoryPoint(
            asOf: entry.asOf,
            recordedAt: entry.recordedAt,
            status: status,
            policyVersion: entry.policyVersion,
            recordKey: entry.recordKey,
            ruleFingerprint: entry.ruleFingerprint,
            source: entry.source,
            outcome: entry.outcome,
            evaluatedAt: entry.evaluatedAt,
            completedAt: entry.completedAt,
            evidenceCutoff: entry.evidenceCutoff,
            evidenceCount: entry.evidenceCount,
            episodeEventID: entry.episodeEventID,
            basisFingerprint: entry.basisFingerprint,
            usedSnapshot: entry.usedSnapshot,
            notification: entry.notification,
            errorSummary: entry.errorSummary
        )
    }

    static func point(from entity: PhoneStatusHistoryEntity) -> PhoneStatusHistoryPoint? {
        point(from: entry(from: entity))
    }

    static func ordered(_ lhs: PhoneStatusEvaluationJournalEntry, _ rhs: PhoneStatusEvaluationJournalEntry) -> Bool {
        let lt = lhs.evaluatedAt ?? lhs.evidenceCutoff ?? lhs.asOf
        let rt = rhs.evaluatedAt ?? rhs.evidenceCutoff ?? rhs.asOf
        if lt != rt { return lt < rt }
        if lhs.recordedAt != rhs.recordedAt { return lhs.recordedAt < rhs.recordedAt }
        return lhs.recordKey < rhs.recordKey
    }

    /// 指定模式与规则版本的全部历史条目（旧版快照、快照复算、实时均含），按时间线升序。
    static func entries(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String? = nil
    ) throws -> [PhoneStatusEvaluationJournalEntry] {
        let demo = isDemo
        let all = try context.fetch(
            FetchDescriptor<PhoneStatusHistoryEntity>(predicate: #Predicate { $0.isDemo == demo })
        ).map(entry(from:))
        let filtered = policyVersion.map { version in all.filter { $0.policyVersion == version } } ?? all
        return filtered.sorted(by: ordered)
    }

    /// 只读实时判定条目（含失败/取消/超时可观察），不含旧式/事后快照复算行。
    static func realtimeEntries(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String? = nil
    ) throws -> [PhoneStatusEvaluationJournalEntry] {
        let version = policyVersion ?? DeviationScorePolicy.current.policyVersion
        return try entries(context: context, isDemo: isDemo, policyVersion: version)
            .filter { $0.source == .realtimeAssessment }
    }

    /// 只读首页图表点：实时来源 + 评估已完成 + 有效判定状态；按评估时刻升序。
    static func realtimeChartPoints(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String? = nil
    ) throws -> [PhoneStatusHistoryPoint] {
        try realtimeEntries(context: context, isDemo: isDemo, policyVersion: policyVersion)
            .filter { $0.isChartableRealtimePoint }
            .compactMap(point(from:))
    }

    // MARK: 内部辅助

    static func trimmed(_ value: String?, limit: Int? = nil) -> String? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard let limit, text.count > limit else { return text }
        return String(text.prefix(limit))
    }
}
