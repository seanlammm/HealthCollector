import Foundation
import HealthSyncCore
import SwiftData

/// 011p：持久化状态快照的元数据 + 反序列化后的展示数据。
struct PhoneStatusStoredSnapshot: Sendable {
    let data: PhoneStatusScreenData
    let asOf: Date
    let generatedAt: Date
    let dayKey: String
    let ruleFingerprint: String
    let inputStamp: String
    /// 011r-4：计算完成时刻。缺省/旧快照回退 generatedAt，不能以起算 asOf 承担 60 秒宽限。
    var completedAt: Date? = nil
}

enum PhoneStatusSnapshotStaleness: String, Equatable, Sendable {
    case fresh
    case missing
    case newDay
    case inputChanged
    case ruleChanged
    /// 011q-9：判定时仍新鲜的指标，其最新采样时间已超过 4 小时策略窗口。
    case sampleExpired
    /// 011r-4：HRV 采样虽超过 4 小时，仍按实际采样龄参与；需要无新样本更新平滑权重。
    case weightAging

    var needsRecompute: Bool { self != .fresh }

    /// 仅重算采样龄导致的平滑权重变化不推翻当前结论：它仍然参与当前综合。
    /// 日切、输入/规则变化、真正到期和无有效采样仍按旧快照历史回看处理。
    var isHistorical: Bool {
        switch self {
        case .fresh, .weightAging: return false
        case .missing, .newDay, .inputChanged, .ruleChanged, .sampleExpired: return true
        }
    }
}

/// 011q：历史状态图使用的已记录判定点（不是从指标预测/补写的点）。
struct PhoneStatusHistoryPoint: Equatable, Sendable {
    let asOf: Date
    let recordedAt: Date
    let status: DeviationStatus
    let policyVersion: String
    // 011q-10：可追溯字段。旧调用与旧数据使用默认值；不改变 asOf/recordedAt/status 的既有含义。
    var recordKey: String = ""
    var ruleFingerprint: String = ""
    var source: PhoneStatusHistorySource = .legacySnapshot
    var outcome: PhoneStatusEvaluationOutcome = .legacy
    var evaluatedAt: Date? = nil
    var completedAt: Date? = nil
    var evidenceCutoff: Date? = nil
    var evidenceCount: Int? = nil
    var episodeEventID: String? = nil
    var basisFingerprint: String? = nil
    var usedSnapshot: Bool? = nil
    var notification: PhoneStatusNotificationObservation? = nil
    var errorSummary: String? = nil
}

/// 011p 状态快照仓储。跨启动持久化在 SwiftData 里；它是「最近一次已算好的结果」，
/// 不含凭据或健康明文明文以外的信息（payload 与数据库同受文件保护）。
enum PhoneStatusSnapshotStore {
    static let payloadSchemaVersion = 1
    /// 只保留最近已记录的判定点；不生成补点，仅裁掉最旧记录以限制存储增长。
    static let historyLimit = 1_000

    static func snapshotKey(isDemo: Bool) -> String { isDemo ? "phone-status.demo" : "phone-status.real" }

    static func historyKey(isDemo: Bool, asOf: Date, policyVersion: String) -> String {
        "\(isDemo ? "demo" : "real")|\(HealthSyncDate.milliseconds(from: asOf))|\(policyVersion)"
    }

    /// 规则指纹：基线/偏离政策版本 + 快照结构版本。任一变化都会让旧快照失效重算。
    static func ruleFingerprint() -> String {
        // 011r-1：新的综合分数规则（六条动态基线、两层权重与衰减）也是快照失效依据。
        "\(BaselinePolicy.candidateV1.policyVersion)|\(DeviationPolicy.candidateV1.policyVersion)|\(DeviationScorePolicy.current.policyVersion)|phone-status-v\(payloadSchemaVersion)"
    }

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// 输入指纹：样本总数 + 最近 modifiedAt + 自评总数 + 最近 updatedAt + 睡眠回答总数 + 最近回答时间。
    /// 补录新样本会改变总数，修改已有样本会改变 modifiedAt，删除会改变总数，自评同理；
    /// 因此无需在每个写路径上挂钩子也能发现「数据变过」。读取只是索引级 count / limit 1 排序。
    static func inputStamp(context: ModelContext, isDemo: Bool) throws -> String {
        let demo = isDemo
        let sampleCount = try context.fetchCount(FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.isDemo == demo }))
        var modified = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.modifiedAt, order: .reverse)]
        )
        modified.fetchLimit = 1
        let latestModified = try context.fetch(modified).first?.modifiedAt
        let ratingCount = try context.fetchCount(FetchDescriptor<SubjectiveRatingEntity>(predicate: #Predicate { $0.isDemo == demo }))
        var rating = FetchDescriptor<SubjectiveRatingEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        rating.fetchLimit = 1
        let latestRating = try context.fetch(rating).first?.updatedAt
        let sleepCount = try context.fetchCount(FetchDescriptor<SubjectiveSleepAnswerEntity>(predicate: #Predicate { $0.isDemo == demo }))
        var sleep = FetchDescriptor<SubjectiveSleepAnswerEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.answeredAt, order: .reverse)]
        )
        sleep.fetchLimit = 1
        let latestSleep = try context.fetch(sleep).first?.answeredAt
        return [
            String(sampleCount),
            String(latestModified.map { HealthSyncDate.milliseconds(from: $0) } ?? -1),
            String(ratingCount),
            String(latestRating.map { HealthSyncDate.milliseconds(from: $0) } ?? -1),
            String(sleepCount),
            String(latestSleep.map { HealthSyncDate.milliseconds(from: $0) } ?? -1)
        ].joined(separator: "|")
    }

    static func staleness(
        stored: PhoneStatusStoredSnapshot,
        now: Date,
        currentInputStamp: String,
        calendar: Calendar = .current,
        confirmedExclusions: [BaselineExcludedInterval] = []
    ) -> PhoneStatusSnapshotStaleness {
        if stored.ruleFingerprint != ruleFingerprint() { return .ruleChanged }
        if stored.inputStamp != currentInputStamp { return .inputChanged }
        // 011r-1：确认运动/手动结束改变基线排除区间，即使没有新样本也要重算。
        if stored.data.confirmedExclusions != confirmedExclusions { return .inputChanged }
        if stored.dayKey != dayKey(for: now, calendar: calendar) { return .newDay }
        // 011q-9：不能只看日历日和输入是否变化；无新样本跨越各指标采样时间 + 4h 的边界也必须重判。
        // 以快照内实际评分结果为准（isFresh 是计算当时对 policy 的判断），不在展示层重写评分规则。
        if let report = stored.data.assessment.scoreReport {
            // 011r-4：已超过 4 小时但仍实际参与综合的 HRV 不按旧口径判成失效。
            if report.metricResults.contains(where: { result in
                guard result.isFresh, let sampledAt = result.latestSampledAt else { return false }
                if report.policy.usesSmoothHRVWeight, result.metric == .hrvSDNN,
                   result.periodScore != nil, result.effectiveWeight != nil { return false }
                return now.timeIntervalSince(sampledAt) > report.policy.freshnessSeconds
            }) { return .sampleExpired }
            if PhoneStatusCurrentFreshness.needsAgeReevaluation(
                report: report, now: now, completedAt: stored.completedAt
            ) {
                return .weightAging
            }
        }
        // 存入时已经非新鲜的指标不会永久让新算出的快照失效；其它仍新鲜的指标到期仍会触发。
        return .fresh
    }

    static func load(context: ModelContext, isDemo: Bool) throws -> PhoneStatusStoredSnapshot? {
        let key = snapshotKey(isDemo: isDemo)
        var descriptor = FetchDescriptor<PhoneStatusSnapshotEntity>(predicate: #Predicate { $0.snapshotKey == key })
        descriptor.fetchLimit = 1
        guard let entity = try context.fetch(descriptor).first else { return nil }
        guard entity.payloadSchemaVersion == payloadSchemaVersion else { return nil }
        let data = try HealthSyncJSON.decode(PhoneStatusScreenData.self, from: entity.payload)
        return PhoneStatusStoredSnapshot(
            data: data, asOf: entity.asOf, generatedAt: entity.generatedAt, dayKey: entity.dayKey,
            ruleFingerprint: entity.ruleFingerprint, inputStamp: entity.inputStamp,
            completedAt: entity.completedAt ?? entity.generatedAt
        )
    }

    @discardableResult
    static func save(
        _ data: PhoneStatusScreenData,
        context: ModelContext,
        isDemo: Bool,
        generatedAt: Date = .now,
        completedAt: Date? = nil,
        inputStamp: String? = nil
    ) throws -> PhoneStatusStoredSnapshot {
        let payload = try HealthSyncJSON.encode(data)
        let key = snapshotKey(isDemo: isDemo)
        let stamp = try inputStamp ?? PhoneStatusSnapshotStore.inputStamp(context: context, isDemo: isDemo)
        let day = dayKey(for: generatedAt, calendar: data.calendar)
        let rule = ruleFingerprint()
        let reevaluationCompletedAt = completedAt ?? generatedAt
        var descriptor = FetchDescriptor<PhoneStatusSnapshotEntity>(predicate: #Predicate { $0.snapshotKey == key })
        descriptor.fetchLimit = 1
        if let existing = try context.fetch(descriptor).first {
            existing.payload = payload
            existing.asOf = data.asOf
            existing.generatedAt = generatedAt
            existing.dayKey = day
            existing.ruleFingerprint = rule
            existing.inputStamp = stamp
            existing.payloadSchemaVersion = payloadSchemaVersion
            existing.completedAt = reevaluationCompletedAt
        } else {
            context.insert(PhoneStatusSnapshotEntity(
                snapshotKey: key, payload: payload, asOf: data.asOf, generatedAt: generatedAt,
                dayKey: day, ruleFingerprint: rule, inputStamp: stamp,
                payloadSchemaVersion: payloadSchemaVersion, completedAt: reevaluationCompletedAt
            ))
        }
        recordHistory(data, context: context, isDemo: isDemo, generatedAt: generatedAt)
        try context.save()
        let stored = PhoneStatusStoredSnapshot(
            data: data, asOf: data.asOf, generatedAt: generatedAt, dayKey: day,
            ruleFingerprint: rule, inputStamp: stamp, completedAt: reevaluationCompletedAt
        )
        // 011f-1：每个真实快照保存都生成下一 revision 并尝试同步到手表；演示/单测不发送。
        if !isDemo, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            Task { @MainActor in
                WatchSyncRuntime.shared.phoneStatusDidSave(stored)
            }
        }
        return stored
    }

    /// 011q：把这一次已实际算出的状态登记为历史；不是从指标/空白时段反推的点。
    private static func recordHistory(
        _ data: PhoneStatusScreenData,
        context: ModelContext,
        isDemo: Bool,
        generatedAt: Date
    ) {
        let policyVersion = data.assessment.policyVersion
        let key = historyKey(isDemo: isDemo, asOf: data.asOf, policyVersion: policyVersion)
        let status = data.assessment.status.rawValue
        let rule = ruleFingerprint()
        let source = PhoneStatusHistorySource.snapshotRecompute
        // 011q-10：快照保存明确记为事后快照复算，带元数据但绝不冒充实时的评估时刻；实时历史只读 realtime 来源。
        let payload = PhoneStatusEvaluationJournalPayload(
            outcome: .completed,
            evaluatedAt: generatedAt,
            completedAt: generatedAt,
            evidenceCutoff: data.asOf,
            evidenceCount: PhoneStatusEvaluationJournal.evidenceCount(for: data.assessment),
            basisFingerprint: PhoneStatusEvaluationJournal.basisFingerprint(for: data.assessment)
        )
        let payloadData = try? HealthSyncJSON.encode(payload)
        var descriptor = FetchDescriptor<PhoneStatusHistoryEntity>(predicate: #Predicate { $0.recordKey == key })
        descriptor.fetchLimit = 1
        if let existing = try? context.fetch(descriptor).first {
            existing.recordedAt = generatedAt
            existing.statusRaw = status
            existing.policyVersion = policyVersion
            existing.ruleFingerprint = rule
            existing.sourceRaw = source.rawValue
            existing.journalPayload = payloadData
        } else {
            context.insert(PhoneStatusHistoryEntity(
                recordKey: key, isDemo: isDemo, asOf: data.asOf, recordedAt: generatedAt,
                statusRaw: status, policyVersion: policyVersion, ruleFingerprint: rule,
                sourceRaw: source.rawValue, journalPayload: payloadData
            ))
        }
        let demo = isDemo
        let realtimeRaw = PhoneStatusHistorySource.realtimeAssessment.rawValue
        let all = FetchDescriptor<PhoneStatusHistoryEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.asOf, order: .forward)]
        )
        // 011q-10：快照行裁剪只针对非实时行；实时判定行另有自己的上限，不能被快照保存裁掉。
        if let rows = try? context.fetch(all) {
            let snapshotRows = rows.filter { $0.sourceRaw != realtimeRaw }
            if snapshotRows.count > historyLimit {
                for row in snapshotRows.prefix(snapshotRows.count - historyLimit) { context.delete(row) }
            }
        }
    }

    /// 011q：只读取相同规则版本的真实/演示模式已记录历史，按判定时点升序；不补齐缺口。
    static func history(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String = DeviationScorePolicy.current.policyVersion
    ) throws -> [PhoneStatusHistoryPoint] {
        let demo = isDemo
        let version = policyVersion
        let descriptor = FetchDescriptor<PhoneStatusHistoryEntity>(
            predicate: #Predicate { $0.isDemo == demo && $0.policyVersion == version },
            sortBy: [SortDescriptor(\.asOf, order: .forward), SortDescriptor(\.recordedAt, order: .forward)]
        )
        return try context.fetch(descriptor).compactMap { entity in
            PhoneStatusEvaluationJournal.point(from: entity)
        }
    }

    /// 011q-10：首页实时判定历史。只返回来源为实时评估且已完成的判定点（失败/取消不伪装成判定），
    /// 不含旧版快照与事后快照复算行。旧 `history(...)` 语义保持不变以兼容既有图表与测试。
    static func realtimeHistory(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String = DeviationScorePolicy.current.policyVersion
    ) throws -> [PhoneStatusHistoryPoint] {
        try PhoneStatusEvaluationJournal.realtimeChartPoints(
            context: context, isDemo: isDemo, policyVersion: policyVersion
        )
    }

    /// 011q-10：指定模式与规则版本的完整可追溯历史条目（含来源/评估完成时刻/证据截止/通知观察/失败取消），
    /// 供详情与排查读取；只读，不补点。
    static func evaluationHistory(
        context: ModelContext,
        isDemo: Bool,
        policyVersion: String = DeviationScorePolicy.current.policyVersion
    ) throws -> [PhoneStatusEvaluationJournalEntry] {
        try PhoneStatusEvaluationJournal.entries(context: context, isDemo: isDemo, policyVersion: policyVersion)
    }

    static func delete(context: ModelContext, isDemo: Bool) throws {
        let key = snapshotKey(isDemo: isDemo)
        var descriptor = FetchDescriptor<PhoneStatusSnapshotEntity>(predicate: #Predicate { $0.snapshotKey == key })
        descriptor.fetchLimit = 1
        var changed = false
        if let entity = try context.fetch(descriptor).first {
            context.delete(entity)
            changed = true
        }
        let demo = isDemo
        let history = try context.fetch(FetchDescriptor<PhoneStatusHistoryEntity>(predicate: #Predicate { $0.isDemo == demo }))
        for record in history {
            context.delete(record)
            changed = true
        }
        if changed { try context.save() }
    }
}
