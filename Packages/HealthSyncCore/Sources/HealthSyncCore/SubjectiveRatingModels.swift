import Foundation

/// 011b 的共享评分契约。两端使用同一组五档文字与表情，等级就是 1…5；
/// 不提供任何十分制换算或自动压力推断。
public enum SubjectiveRatingLevel: Int, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case none = 1
    case mild = 2
    case moderate = 3
    case high = 4
    case extreme = 5

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "没有压力"
        case .mild: return "轻微压力"
        case .moderate: return "中等压力"
        case .high: return "压力较大"
        case .extreme: return "压力极大"
        }
    }

    public var face: String {
        switch self {
        case .none: return "😌"
        case .mild: return "🙂"
        case .moderate: return "😐"
        case .high: return "😟"
        case .extreme: return "😣"
        }
    }

    /// 定时、偏离与主动自评共用的中性提示。
    public static let question = "现在感觉怎么样？"
}

public enum SubjectiveRatingDimension: String, Codable, CaseIterable, Identifiable, Sendable {
    case psychologicalStress
    case physicalFatigue
    case mentalFatigue

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .psychologicalStress: return "心理压力"
        case .physicalFatigue: return "身体疲劳"
        case .mentalFatigue: return "精神疲劳"
        }
    }
    public var isRequired: Bool { self == .psychologicalStress }
}

public enum SubjectiveRatingSource: String, Codable, Sendable, Hashable {
    case phone
    case watch

    public var displayName: String {
        switch self {
        case .phone: return "iPhone"
        case .watch: return "Apple Watch"
        }
    }
}

public enum SubjectiveRatingContext: String, Codable, CaseIterable, Sendable, Hashable {
    case spontaneous
    case backfill
    case scheduledPrompt
    case deviationPrompt
    case dailyReview
    case bedtime

    public var displayName: String {
        switch self {
        case .spontaneous: return "主动自评"
        case .backfill: return "补记"
        case .scheduledPrompt: return "定时自评"
        case .deviationPrompt: return "偏离自评"
        case .dailyReview: return "每日回顾"
        case .bedtime: return "睡前自评"
        }
    }
}

public enum SubjectiveRatingState: String, Codable, Sendable {
    case active
    case withdrawn
}

public enum SubjectiveFactorGroup: String, Codable, CaseIterable, Sendable {
    case workStudy
    case relationships
    case emotions
    case bodyRecovery
    case substances
    case environment
    case other

    public var displayName: String {
        switch self {
        case .workStudy: return "工作与学习"
        case .relationships: return "关系"
        case .emotions: return "情绪"
        case .bodyRecovery: return "身体与恢复"
        case .substances: return "摄入"
        case .environment: return "环境与社交"
        case .other: return "其他"
        }
    }
}

/// 候选因素清单覆盖 011 需求第 3 节。它们只是可由用户确认的候选，
/// 不表示 App 判断了原因，也不允许被预选为已确认。
public enum SubjectiveFactorKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case work
    case study
    case interpersonal
    case family
    case finance
    case anxiety
    case anger
    case tension
    case excitement
    case physicalFatigue
    case mentalFatigue
    case sleepDeprivation
    case discomfort
    case sickness
    case hunger
    case exerciseAndRecovery
    case caffeine
    case alcohol
    case food
    case medication
    case nicotine
    case meeting
    case mentalWork
    case social
    case commute
    case temperature
    case noise
    case noObviousFactor
    case unknown
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .work: return "工作"
        case .study: return "学习"
        case .interpersonal: return "人际"
        case .family: return "家庭"
        case .finance: return "财务"
        case .anxiety: return "焦虑"
        case .anger: return "愤怒"
        case .tension: return "紧张"
        case .excitement: return "兴奋"
        case .physicalFatigue: return "身体疲劳"
        case .mentalFatigue: return "精神疲劳"
        case .sleepDeprivation: return "睡眠不足"
        case .discomfort: return "不适"
        case .sickness: return "生病"
        case .hunger: return "饥饿"
        case .exerciseAndRecovery: return "运动及恢复"
        case .caffeine: return "咖啡因"
        case .alcohol: return "酒精"
        case .food: return "进食"
        case .medication: return "药物"
        case .nicotine: return "尼古丁"
        case .meeting: return "会议"
        case .mentalWork: return "脑力工作"
        case .social: return "社交"
        case .commute: return "通勤"
        case .temperature: return "冷热"
        case .noise: return "噪声"
        case .noObviousFactor: return "无明显因素"
        case .unknown: return "不清楚"
        case .other: return "其他（自定义）"
        }
    }

    public var group: SubjectiveFactorGroup {
        switch self {
        case .work, .study, .finance, .meeting, .mentalWork, .commute: return .workStudy
        case .interpersonal, .family: return .relationships
        case .anxiety, .anger, .tension, .excitement: return .emotions
        case .physicalFatigue, .mentalFatigue, .sleepDeprivation, .discomfort, .sickness, .hunger, .exerciseAndRecovery: return .bodyRecovery
        case .caffeine, .alcohol, .food, .medication, .nicotine: return .substances
        case .social, .temperature, .noise: return .environment
        case .noObviousFactor, .unknown, .other: return .other
        }
    }

    /// “无明显因素”和“不清楚”与具体候选互斥；“其他”可以和具体候选共存。
    public var isExclusive: Bool { self == .noObviousFactor || self == .unknown }
}

public struct SubjectiveFactor: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: SubjectiveFactorKind
    /// 仅 kind == .other 使用；用户输入前可为空，不伪装成系统推断。
    public var customLabel: String?
    public var note: String?
    /// nil 明确表示“发生时间未知”，编辑后不能自动补成当前时间。
    public var occurredAt: Date?
    public var durationMinutes: Int?
    public var quantity: Double?
    public var quantityUnit: String?

    public init(
        id: UUID = UUID(),
        kind: SubjectiveFactorKind,
        customLabel: String? = nil,
        note: String? = nil,
        occurredAt: Date? = nil,
        durationMinutes: Int? = nil,
        quantity: Double? = nil,
        quantityUnit: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.customLabel = customLabel
        self.note = note
        self.occurredAt = occurredAt
        self.durationMinutes = durationMinutes
        self.quantity = quantity
        self.quantityUnit = quantityUnit
    }

    public var displayName: String {
        if kind == .other {
            let trimmed = customLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return kind.displayName
    }
}

/// 用户主动关联的一条已记录状态判断。只保存当时的引用和判定元数据，
/// 不把自评写成原因，也不改写任何传感器事实或当时判断。旧记录没有该字段时为 nil。
public struct SubjectiveRatingJudgmentLink: Codable, Equatable, Hashable, Sendable {
    public var recordKey: String
    public var asOf: Date
    public var recordedAt: Date
    public var status: DeviationStatus
    public var policyVersion: String
    public var ruleFingerprint: String

    public init(
        recordKey: String,
        asOf: Date,
        recordedAt: Date,
        status: DeviationStatus,
        policyVersion: String,
        ruleFingerprint: String
    ) {
        self.recordKey = recordKey
        self.asOf = asOf
        self.recordedAt = recordedAt
        self.status = status
        self.policyVersion = policyVersion
        self.ruleFingerprint = ruleFingerprint
    }
}

public struct SubjectiveRatingSnapshot: Codable, Equatable, Sendable {
    public var occurredAt: Date?
    public var psychologicalStress: SubjectiveRatingLevel
    public var physicalFatigue: SubjectiveRatingLevel?
    public var mentalFatigue: SubjectiveRatingLevel?
    public var factors: [SubjectiveFactor]
    public var note: String
    public var state: SubjectiveRatingState
    /// 可选、由用户明确点选的关联；nil 表示未关联（不猜测附近判断）。
    public var judgmentLink: SubjectiveRatingJudgmentLink?

    public init(
        occurredAt: Date?,
        psychologicalStress: SubjectiveRatingLevel,
        physicalFatigue: SubjectiveRatingLevel? = nil,
        mentalFatigue: SubjectiveRatingLevel? = nil,
        factors: [SubjectiveFactor] = [],
        note: String = "",
        state: SubjectiveRatingState = .active,
        judgmentLink: SubjectiveRatingJudgmentLink? = nil
    ) {
        self.occurredAt = occurredAt
        self.psychologicalStress = psychologicalStress
        self.physicalFatigue = physicalFatigue
        self.mentalFatigue = mentalFatigue
        self.factors = factors
        self.note = note
        self.state = state
        self.judgmentLink = judgmentLink
    }
}

public enum SubjectiveRatingChangeKind: String, Codable, CaseIterable, Sendable {
    case created
    case edited
    case undone
    case withdrawn
    case restored

    public var displayName: String {
        switch self {
        case .created: return "创建"
        case .edited: return "修改"
        case .undone: return "撤销上次修改"
        case .withdrawn: return "撤回"
        case .restored: return "恢复"
        }
    }
}

/// 每次实际内容变化都追加一条 before→after 记录；撤销修改和撤回都不删历史。
public struct SubjectiveRatingChange: Codable, Equatable, Sendable {
    public var at: Date
    public var kind: SubjectiveRatingChangeKind
    public var before: SubjectiveRatingSnapshot?
    public var after: SubjectiveRatingSnapshot

    public init(at: Date, kind: SubjectiveRatingChangeKind, before: SubjectiveRatingSnapshot?, after: SubjectiveRatingSnapshot) {
        self.at = at
        self.kind = kind
        self.before = before
        self.after = after
    }
}

public struct SubjectiveRatingRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// 首次保存的实际时间，不随发生时间或修改而变。
    public var createdAt: Date
    public var updatedAt: Date
    public var occurredAt: Date?
    public var psychologicalStress: SubjectiveRatingLevel
    public var physicalFatigue: SubjectiveRatingLevel?
    public var mentalFatigue: SubjectiveRatingLevel?
    public var factors: [SubjectiveFactor]
    public var note: String
    public var source: SubjectiveRatingSource
    public var sourceDeviceID: String?
    public var context: SubjectiveRatingContext
    public var state: SubjectiveRatingState
    public var changes: [SubjectiveRatingChange]
    /// 与快照同一字段；旧 payload 缺失时按 nil 解码，不补造关联。
    public var judgmentLink: SubjectiveRatingJudgmentLink?
    /// 011h-1：由哪条定时自评提醒产生（缺省 nil，旧记录不补造），用于每日回顾对照实际计划。
    public var scheduledPromptEventID: String?
    /// 011q-11：首次作答所对应的待评事件与具体通知；旧记录缺失时为 nil，不补造。
    public var promptEventID: String?
    /// 具体通知 intent（偏离）或 reminder identifier（定时）；无已生成通知时为 nil。
    public var promptIntentID: String?
    /// 首次作答时所回答那条提醒的原定时间；未知时为 nil，绝不用下一次催评或保存时间填充。
    public var originalReminderAt: Date?

    public init(
        id: UUID = UUID(),
        createdAt: Date,
        occurredAt: Date?,
        psychologicalStress: SubjectiveRatingLevel,
        physicalFatigue: SubjectiveRatingLevel? = nil,
        mentalFatigue: SubjectiveRatingLevel? = nil,
        factors: [SubjectiveFactor] = [],
        note: String = "",
        context: SubjectiveRatingContext = .spontaneous,
        source: SubjectiveRatingSource = .phone,
        sourceDeviceID: String? = nil,
        judgmentLink: SubjectiveRatingJudgmentLink? = nil,
        scheduledPromptEventID: String? = nil,
        promptEventID: String? = nil,
        promptIntentID: String? = nil,
        originalReminderAt: Date? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.occurredAt = occurredAt
        self.psychologicalStress = psychologicalStress
        self.physicalFatigue = physicalFatigue
        self.mentalFatigue = mentalFatigue
        self.factors = factors
        self.note = note
        self.source = source
        self.sourceDeviceID = sourceDeviceID
        self.context = context
        self.state = .active
        self.judgmentLink = judgmentLink
        self.scheduledPromptEventID = scheduledPromptEventID
        self.promptEventID = promptEventID
        self.promptIntentID = promptIntentID
        self.originalReminderAt = originalReminderAt
        self.changes = []
        let initial = snapshot
        self.changes = [SubjectiveRatingChange(at: createdAt, kind: .created, before: nil, after: initial)]
    }

    public var snapshot: SubjectiveRatingSnapshot {
        SubjectiveRatingSnapshot(
            occurredAt: occurredAt,
            psychologicalStress: psychologicalStress,
            physicalFatigue: physicalFatigue,
            mentalFatigue: mentalFatigue,
            factors: factors,
            note: note,
            state: state,
            judgmentLink: judgmentLink
        )
    }

    public var revision: Int { changes.count }
    public var isWithdrawn: Bool { state == .withdrawn }
    public var latestOccurredAt: Date { occurredAt ?? createdAt }

    /// 只修改用户明确提交的字段；没有任何变化时不制造一条空修改。
    @discardableResult
    public mutating func applyEdit(at: Date, _ body: (inout SubjectiveRatingSnapshot) -> Void) -> Bool {
        guard state == .active else { return false }
        let before = snapshot
        var after = before
        body(&after)
        // 状态转换只能走 withdraw / restore；普通编辑不能偷偷改状态。
        after.state = before.state
        guard after != before else { return false }
        self.occurredAt = after.occurredAt
        self.psychologicalStress = after.psychologicalStress
        self.physicalFatigue = after.physicalFatigue
        self.mentalFatigue = after.mentalFatigue
        self.factors = after.factors
        self.note = after.note
        self.judgmentLink = after.judgmentLink
        self.state = after.state
        self.updatedAt = at
        self.changes.append(SubjectiveRatingChange(at: at, kind: .edited, before: before, after: after))
        return true
    }

    public var canUndoLastEdit: Bool { changes.last?.kind == .edited && state == .active }

    /// 撤销紧邻的一次修改：追加一条 before→after 历史，而不是删除原修改。
    @discardableResult
    public mutating func undoLastEdit(at: Date) -> Bool {
        guard canUndoLastEdit, let last = changes.last, let restored = last.before else { return false }
        let before = snapshot
        self.occurredAt = restored.occurredAt
        self.psychologicalStress = restored.psychologicalStress
        self.physicalFatigue = restored.physicalFatigue
        self.mentalFatigue = restored.mentalFatigue
        self.factors = restored.factors
        self.note = restored.note
        self.judgmentLink = restored.judgmentLink
        self.state = .active
        self.updatedAt = at
        self.changes.append(SubjectiveRatingChange(at: at, kind: .undone, before: before, after: restored))
        return true
    }

    /// 撤回保留原记录与变更关系；不会删除传感器事实，也不会删除评分证据。
    @discardableResult
    public mutating func withdraw(at: Date) -> Bool {
        guard state == .active else { return false }
        let before = snapshot
        self.state = .withdrawn
        self.updatedAt = at
        self.changes.append(SubjectiveRatingChange(at: at, kind: .withdrawn, before: before, after: snapshot))
        return true
    }

    @discardableResult
    public mutating func restore(at: Date) -> Bool {
        guard state == .withdrawn else { return false }
        let before = snapshot
        self.state = .active
        self.updatedAt = at
        self.changes.append(SubjectiveRatingChange(at: at, kind: .restored, before: before, after: snapshot))
        return true
    }
}

/// 011j-1：对某条原始提醒回答「我正在睡觉」。它是独立于五档评分的事实，
/// 不生成心理压力分值，也不进入可评分完成率的分母。
public struct SubjectiveSleepAnswer: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let promptID: String
    public let context: SubjectiveRatingContext
    /// 被回答的那条提醒的原定时间，而不是点击或补记的时间。
    /// 011q-11：仅在可核实时有值；旧 payload 没有 originalReminderAt，解码时不再把旧 reminderAt 当作可信原提醒。
    public let reminderAt: Date?
    /// 011q-11：新记录保存的可核原提醒时间；旧记录缺失为 nil（原提醒未知）。
    public let originalReminderAt: Date?
    public let answeredAt: Date
    public let source: SubjectiveRatingSource
    public let sourceDeviceID: String?
    /// 011q-11：首次回答对应的待评事件与具体通知；旧记录缺失时为 nil，不补造。
    public let promptEventID: String?
    public let promptIntentID: String?

    public init(
        id: UUID = UUID(),
        promptID: String,
        context: SubjectiveRatingContext,
        reminderAt: Date?,
        answeredAt: Date,
        source: SubjectiveRatingSource = .phone,
        sourceDeviceID: String? = nil,
        promptEventID: String? = nil,
        promptIntentID: String? = nil,
        originalReminderAt: Date? = nil
    ) {
        self.id = id
        self.promptID = promptID
        self.context = context
        self.reminderAt = reminderAt
        self.originalReminderAt = originalReminderAt ?? reminderAt
        self.answeredAt = answeredAt
        self.source = source
        self.sourceDeviceID = sourceDeviceID
        self.promptEventID = promptEventID
        self.promptIntentID = promptIntentID
    }

    private enum CodingKeys: String, CodingKey {
        case id, promptID, context, reminderAt, originalReminderAt, answeredAt
        case source, sourceDeviceID, promptEventID, promptIntentID
    }

    /// 011q-11：旧 JSON 没有 originalReminderAt/promptEventID/promptIntentID；
    /// 旧 reminderAt 可能来自已修复的“下一次催评当原提醒”逻辑，不能重新当作可核原提醒。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.promptID = try container.decode(String.self, forKey: .promptID)
        self.context = try container.decode(SubjectiveRatingContext.self, forKey: .context)
        let originalReminderAt = try container.decodeIfPresent(Date.self, forKey: .originalReminderAt)
        self.originalReminderAt = originalReminderAt
        self.reminderAt = originalReminderAt == nil ? nil : (try container.decodeIfPresent(Date.self, forKey: .reminderAt) ?? originalReminderAt)
        self.answeredAt = try container.decode(Date.self, forKey: .answeredAt)
        self.source = try container.decode(SubjectiveRatingSource.self, forKey: .source)
        self.sourceDeviceID = try container.decodeIfPresent(String.self, forKey: .sourceDeviceID)
        self.promptEventID = try container.decodeIfPresent(String.self, forKey: .promptEventID)
        self.promptIntentID = try container.decodeIfPresent(String.self, forKey: .promptIntentID)
    }
}

extension SubjectiveFactor {
    /// 切换一个候选因素：其他候选项永远不会因为出现而被视为已确认。
    public static func toggled(
        _ kind: SubjectiveFactorKind,
        in factors: [SubjectiveFactor],
        at date: Date,
        id: UUID = UUID()
    ) -> [SubjectiveFactor] {
        if factors.contains(where: { $0.kind == kind }) {
            return factors.filter { $0.kind != kind }
        }
        let base = kind.isExclusive ? [] : factors.filter { !$0.kind.isExclusive }
        let value = SubjectiveFactor(id: id, kind: kind)
        return base + [value]
    }
}

public extension SubjectiveRatingRecord {
    /// 常用因素仅来自用户过去明确保存的选择；同一数量时按最近使用和目录顺序稳定排序。
    static func frequentFactorKinds(from history: [SubjectiveRatingRecord], limit: Int = 6) -> [SubjectiveFactorKind] {
        guard limit > 0 else { return [] }
        var counts: [SubjectiveFactorKind: Int] = [:]
        var lastUsed: [SubjectiveFactorKind: Date] = [:]
        for record in history where record.state == .active {
            for factor in record.factors {
                counts[factor.kind, default: 0] += 1
                let date = factor.occurredAt ?? record.latestOccurredAt
                lastUsed[factor.kind] = max(lastUsed[factor.kind] ?? .distantPast, date)
            }
        }
        let order = Dictionary(uniqueKeysWithValues: SubjectiveFactorKind.allCases.enumerated().map { ($0.element, $0.offset) })
        return counts.keys.sorted { lhs, rhs in
            let lc = counts[lhs, default: 0], rc = counts[rhs, default: 0]
            if lc != rc { return lc > rc }
            let lt = lastUsed[lhs] ?? .distantPast, rt = lastUsed[rhs] ?? .distantPast
            if lt != rt { return lt > rt }
            return (order[lhs] ?? 0) < (order[rhs] ?? 0)
        }.prefix(limit).map { $0 }
    }
}
