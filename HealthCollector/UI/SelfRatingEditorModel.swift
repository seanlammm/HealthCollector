import Foundation
import HealthSyncCore
import Observation

/// 011j-3：所有手机端自评共用的一份本地草稿。未选心理压力时也可以先填选填项；
/// 首次选档才创建记录，此后改档/补填/清空都写入同一条记录。
struct SelfRatingDraft: Equatable {
    var occurredAt: Date?
    var level: SubjectiveRatingLevel?
    var physicalFatigue: SubjectiveRatingLevel?
    var mentalFatigue: SubjectiveRatingLevel?
    var factors: [SubjectiveFactor]
    var note: String
    var judgmentLink: SubjectiveRatingJudgmentLink?

    init(
        occurredAt: Date?,
        level: SubjectiveRatingLevel? = nil,
        physicalFatigue: SubjectiveRatingLevel? = nil,
        mentalFatigue: SubjectiveRatingLevel? = nil,
        factors: [SubjectiveFactor] = [],
        note: String = "",
        judgmentLink: SubjectiveRatingJudgmentLink? = nil
    ) {
        self.occurredAt = occurredAt
        self.level = level
        self.physicalFatigue = physicalFatigue
        self.mentalFatigue = mentalFatigue
        self.factors = factors
        self.note = note
        self.judgmentLink = judgmentLink
    }

    init(record: SubjectiveRatingRecord) {
        occurredAt = record.occurredAt
        level = record.psychologicalStress
        physicalFatigue = record.physicalFatigue
        mentalFatigue = record.mentalFatigue
        factors = record.factors
        note = record.note
        judgmentLink = record.judgmentLink
    }

    var hasChosenLevel: Bool { level != nil }

    /// DEF-011-016：备注统一去掉首尾空白/控制字符，纯空白视为未填（空串）。
    static func normalizedNote(_ note: String) -> String {
        note.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    }

    func snapshot(level: SubjectiveRatingLevel) -> SubjectiveRatingSnapshot {
        SubjectiveRatingSnapshot(
            occurredAt: occurredAt,
            psychologicalStress: level,
            physicalFatigue: physicalFatigue,
            mentalFatigue: mentalFatigue,
            factors: factors,
            note: SelfRatingDraft.normalizedNote(note),
            state: .active,
            judgmentLink: judgmentLink
        )
    }
}

/// DEF-011-017：每次点开补记都按点开时刻重新计算默认发生时间（-1h），
/// 不用列表初始化时刻，也不复用上次打开的值。
struct SelfRatingBackfillRequest: Identifiable, Equatable {
    let id: UUID
    let occurredAt: Date

    init(now: Date = Date(), id: UUID = UUID()) {
        self.id = id
        self.occurredAt = now.addingTimeInterval(-3600)
    }
}

/// 011j-3 的统一写入器：提醒、待评卡、主动自评、补记和已有自评编辑都经过这里。
/// 写入失败时草稿与第一条记录 ID 都保留，重试只写回同一条；写入中拒绝重复操作。
@MainActor
@Observable
final class SelfRatingEditorModel {
    let prompt: PhonePendingPrompt?
    let context: SubjectiveRatingContext
    private let isDemo: Bool
    private let isPromptCurrent: () -> Bool
    private let blockReason: () -> String?
    private let createRecord: (SubjectiveRatingSnapshot, Date) throws -> SubjectiveRatingRecord
    private let updateRecord: (UUID, Date, SubjectiveRatingSnapshot) throws -> SubjectiveRatingRecord
    private let linkRecord: (String, UUID, SubjectiveRatingLevel, Date) -> Bool
    private let rollback: () -> Void
    private let onRatingAccepted: () -> Void
    private let undoRecord: ((UUID, Date) throws -> SubjectiveRatingRecord)?
    private let withdrawRecord: ((UUID, Date) throws -> SubjectiveRatingRecord)?
    private let restoreRecord: ((UUID, Date) throws -> SubjectiveRatingRecord)?
    private let now: () -> Date

    private(set) var draft: SelfRatingDraft
    private(set) var savedRecord: SubjectiveRatingRecord?
    private(set) var notice: String?
    private(set) var noticeIsError = false
    private(set) var retryPending = false
    private(set) var isWorking = false
    /// DEF-011-015：尚未手选发生时间、且不是补记时，默认时间延迟到首次选档那一刻。
    private var defersOccurredAtToSelection: Bool

    init(
        prompt: PhonePendingPrompt? = nil,
        context: SubjectiveRatingContext = .spontaneous,
        initialRecord: SubjectiveRatingRecord? = nil,
        initialOccurredAt: Date? = Date(),
        isDemo: Bool,
        isPromptCurrent: @escaping () -> Bool = { true },
        blockReason: @escaping () -> String? = { nil },
        createRecord: @escaping (SubjectiveRatingSnapshot, Date) throws -> SubjectiveRatingRecord,
        updateRecord: @escaping (UUID, Date, SubjectiveRatingSnapshot) throws -> SubjectiveRatingRecord,
        linkRecord: @escaping (String, UUID, SubjectiveRatingLevel, Date) -> Bool = { _, _, _, _ in true },
        rollback: @escaping () -> Void = {},
        onRatingAccepted: @escaping () -> Void = {},
        undoRecord: ((UUID, Date) throws -> SubjectiveRatingRecord)? = nil,
        withdrawRecord: ((UUID, Date) throws -> SubjectiveRatingRecord)? = nil,
        restoreRecord: ((UUID, Date) throws -> SubjectiveRatingRecord)? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        let resolvedContext = initialRecord?.context ?? prompt?.ratingContext ?? context
        self.prompt = prompt
        self.context = resolvedContext
        self.isDemo = isDemo
        self.now = now
        self.defersOccurredAtToSelection = initialRecord == nil && resolvedContext != .backfill
        self.isPromptCurrent = isPromptCurrent
        self.blockReason = blockReason
        self.createRecord = createRecord
        self.updateRecord = updateRecord
        self.linkRecord = linkRecord
        self.rollback = rollback
        self.onRatingAccepted = onRatingAccepted
        self.undoRecord = undoRecord
        self.withdrawRecord = withdrawRecord
        self.restoreRecord = restoreRecord
        if let initialRecord {
            self.savedRecord = initialRecord
            self.draft = SelfRatingDraft(record: initialRecord)
        } else {
            self.savedRecord = nil
            self.draft = SelfRatingDraft(occurredAt: initialOccurredAt)
        }
    }

    var hasSavedLevel: Bool { savedRecord != nil }
    var hasChosenLevel: Bool { draft.level != nil }
    var isWithdrawn: Bool { savedRecord?.isWithdrawn ?? false }

    /// 已保存内容与当前草稿不同（例如写入失败后）。确认退出会先重试保存。
    var hasUnsavedChanges: Bool {
        guard let record = savedRecord else {
            return draft.level != nil
                || draft.physicalFatigue != nil
                || draft.mentalFatigue != nil
                || !draft.factors.isEmpty
                || !SelfRatingDraft.normalizedNote(draft.note).isEmpty
        }
        return draft.occurredAt != record.occurredAt
            || draft.level != record.psychologicalStress
            || draft.physicalFatigue != record.physicalFatigue
            || draft.mentalFatigue != record.mentalFatigue
            || draft.factors != record.factors
            || SelfRatingDraft.normalizedNote(draft.note) != SelfRatingDraft.normalizedNote(record.note)
            || draft.judgmentLink != record.judgmentLink
    }

    /// 首次选档写入被拒或失败后，允许明确放弃尚未保存的输入并安全退出。
    var canAbandonUnsavedInput: Bool {
        savedRecord == nil && hasChosenLevel && (retryPending || noticeIsError)
    }

    /// 选档并保存；首次选档一次写入已填的详细资料，已保存时只改同一条记录。
    func chooseLevel(_ level: SubjectiveRatingLevel) {
        guard !isWorking, !isWithdrawn else { return }
        if savedRecord == nil {
            if draft.level == level {
                if retryPending { retry() }
                return
            }
            let date = now()
            if defersOccurredAtToSelection {
                draft.occurredAt = date
                defersOccurredAtToSelection = false
            }
            draft.level = level
            createSavedRecord(at: date)
            return
        }
        guard draft.level != level else {
            if retryPending { retry() }
            return
        }
        draft.level = level
        persistDraft(at: now(), success: "心理压力已保存")
    }

    func setPhysicalFatigue(_ level: SubjectiveRatingLevel?) {
        guard !isWorking, !isWithdrawn, draft.physicalFatigue != level else { return }
        draft.physicalFatigue = level
        autoPersist()
    }

    func setMentalFatigue(_ level: SubjectiveRatingLevel?) {
        guard !isWorking, !isWithdrawn, draft.mentalFatigue != level else { return }
        draft.mentalFatigue = level
        autoPersist()
    }

    func setNote(_ text: String) {
        guard !isWorking, !isWithdrawn else { return }
        // 清空或只输入空白/控制符时，草稿本身也立即规范为空串（非空文本保留原文以便继续输入）。
        let value = SelfRatingDraft.normalizedNote(text).isEmpty ? "" : text
        guard draft.note != value else { return }
        draft.note = value
        autoPersist()
    }

    func setOccurredAt(_ date: Date?) {
        guard !isWorking, !isWithdrawn else { return }
        // 用户手选（或明确选“未知”）优先，之后首次选档不再用当前时间覆盖。
        defersOccurredAtToSelection = false
        guard draft.occurredAt != date else { return }
        draft.occurredAt = date
        autoPersist()
    }

    func toggleFactor(_ kind: SubjectiveFactorKind) {
        guard !isWorking, !isWithdrawn else { return }
        let next = SubjectiveFactor.toggled(kind, in: draft.factors, at: Date())
        guard next != draft.factors else { return }
        draft.factors = next
        autoPersist()
    }

    func setOtherLabel(_ text: String) {
        guard !isWorking, !isWithdrawn,
              let index = draft.factors.firstIndex(where: { $0.kind == .other }),
              draft.factors[index].customLabel != text else { return }
        draft.factors[index].customLabel = text
        autoPersist()
    }

    func setFactor(_ updated: SubjectiveFactor) {
        guard !isWorking, !isWithdrawn,
              let index = draft.factors.firstIndex(where: { $0.id == updated.id }),
              draft.factors[index] != updated else { return }
        draft.factors[index] = updated
        autoPersist()
    }

    func setJudgmentLink(_ link: SubjectiveRatingJudgmentLink?) {
        guard !isWorking, !isWithdrawn, draft.judgmentLink != link else { return }
        draft.judgmentLink = link
        autoPersist()
    }

    /// 重试最近一次失败的写入；使用当前草稿及已保存记录 ID。
    func retry() {
        guard !isWorking else { return }
        if savedRecord == nil {
            guard draft.level != nil else { return }
            createSavedRecord(at: now())
        } else {
            persistDraft(at: now(), success: "已保存")
        }
    }

    /// 底部固定「确认退出」：无待写内容直接返回 true；若上次写入失败，先重试一次，
    /// 只有没有未保存输入时才允许关闭。写入中不会重复调度。
    @discardableResult
    func confirmExit() -> Bool {
        guard !isWorking, savedRecord != nil else { return false }
        if hasUnsavedChanges {
            retry()
            return !hasUnsavedChanges
        }
        return true
    }

    /// DEF-011-013：明确放弃尚未保存的首次输入并关闭编辑器，不写入任何评分。
    @discardableResult
    func discardUnsavedInputAndExit() -> Bool {
        guard !isWorking, canAbandonUnsavedInput else { return false }
        draft = SelfRatingDraft(occurredAt: nil)
        notice = nil
        noticeIsError = false
        retryPending = false
        if context != .backfill { defersOccurredAtToSelection = true }
        return true
    }

    @discardableResult
    func undoLastEdit(discardingUnsavedChanges: Bool = false) -> Bool {
        runRecordAction(undoRecord, failurePrefix: "撤销失败：", success: "已撤销上次修改",
                        discardingUnsavedChanges: discardingUnsavedChanges)
    }

    @discardableResult
    func withdraw(discardingUnsavedChanges: Bool = false) -> Bool {
        runRecordAction(withdrawRecord, failurePrefix: "撤回失败：", success: "已撤回这条自评",
                        discardingUnsavedChanges: discardingUnsavedChanges)
    }

    @discardableResult
    func restore(discardingUnsavedChanges: Bool = false) -> Bool {
        runRecordAction(restoreRecord, failurePrefix: "恢复失败：", success: "已恢复这条自评",
                        discardingUnsavedChanges: discardingUnsavedChanges)
    }

    private func autoPersist() {
        guard !isWorking, !isWithdrawn, savedRecord != nil, !retryPending else { return }
        persistDraft(at: now(), success: "已保存")
    }

    private func createSavedRecord(at date: Date) {
        guard !isWorking, let level = draft.level else { return }
        if let blocked = blockReason() { fail(blocked, retryable: true); return }
        if prompt != nil, !isDemo, !isPromptCurrent() {
            fail("此提醒已处理或已失效，评分未保存。输入已保留，可重试保存，或放弃未保存的输入并退出。", retryable: true)
            return
        }
        let typedNote = draft.note
        let desired = draft.snapshot(level: level)
        isWorking = true
        defer { isWorking = false }
        do {
            let record = try createRecord(desired, date)
            adoptRecord(record, keepingTypedNote: typedNote)
            guard let prompt else {
                succeed("心理压力已保存")
                return
            }
            if isDemo {
                succeed("心理压力已保存")
                return
            }
            if linkRecord(prompt.id, record.id, level, date) {
                succeed("心理压力已保存")
                onRatingAccepted()
            } else {
                notice = "此提醒已处理或已失效；评分已保存，可在自评列表继续编辑。"
                noticeIsError = true
                retryPending = false
            }
        } catch {
            rollback()
            fail("保存失败：\(error.localizedDescription)。输入已保留，请点「重试保存」。", retryable: true)
        }
    }

    private func persistDraft(at date: Date, success: String) {
        guard !isWorking, !isWithdrawn, let record = savedRecord, let level = draft.level else { return }
        if let blocked = blockReason() { fail(blocked, retryable: true); return }
        let typedNote = draft.note
        let desired = draft.snapshot(level: level)
        isWorking = true
        defer { isWorking = false }
        do {
            let updated = try updateRecord(record.id, date, desired)
            adoptRecord(updated, keepingTypedNote: typedNote)
            succeed(success)
        } catch {
            rollback()
            fail("保存失败：\(error.localizedDescription)。输入已保留，请点「重试保存」。", retryable: true)
        }
    }

    /// 草稿保存到记录后同步为已保存内容；打字中的非空首尾空格暂留草稿，
    /// 避免自动保存回写把输入框里的空白抹掉（写入记录的仍是规范化备注）。
    private func adoptRecord(_ record: SubjectiveRatingRecord, keepingTypedNote typedNote: String? = nil) {
        savedRecord = record
        draft = SelfRatingDraft(record: record)
        guard let typedNote, !record.note.isEmpty,
              SelfRatingDraft.normalizedNote(typedNote) == record.note else { return }
        draft.note = typedNote
    }

    private func runRecordAction(
        _ action: ((UUID, Date) throws -> SubjectiveRatingRecord)?,
        failurePrefix: String,
        success: String,
        discardingUnsavedChanges: Bool = false
    ) -> Bool {
        guard !isWorking, let record = savedRecord, let action else { return false }
        if retryPending, hasUnsavedChanges, !discardingUnsavedChanges {
            notice = "还有未保存的修改，未执行此操作。请先点「重试保存」，或明确放弃未保存的修改后再继续。"
            noticeIsError = true
            return false
        }
        if let blocked = blockReason() { fail(blocked, retryable: true); return false }
        isWorking = true
        defer { isWorking = false }
        do {
            let updated = try action(record.id, now())
            savedRecord = updated
            draft = SelfRatingDraft(record: updated)
            succeed(success)
            if success != "已撤销上次修改" { onRatingAccepted() }
            return true
        } catch {
            rollback()
            notice = "\(failurePrefix)\(error.localizedDescription)"
            noticeIsError = true
            retryPending = false
            return false
        }
    }

    private func succeed(_ message: String) {
        notice = message
        noticeIsError = false
        retryPending = false
    }

    private func fail(_ message: String, retryable: Bool) {
        notice = message
        noticeIsError = true
        retryPending = retryable
    }
}
