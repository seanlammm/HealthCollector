import XCTest
import HealthSyncCore
@testable import HealthCollector

private enum SelfRatingEditorProbeError: Error, LocalizedError {
    case forced
    var errorDescription: String? { "模拟写入失败" }
}

/// 011j-3：不依赖 SwiftData 的统一自评写入探针，可注入首次/更新失败并统计关联与记录动作。
@MainActor
private final class SelfRatingEditorProbe {
    let prompt: PhonePendingPrompt?
    let context: SubjectiveRatingContext
    var records: [UUID: SubjectiveRatingRecord] = [:]
    var createAttempts = 0
    var updateAttempts = 0
    var undoAttempts = 0
    var withdrawAttempts = 0
    var restoreAttempts = 0
    var linkAttempts = 0
    var rollbackCount = 0
    var acceptedCount = 0
    var failNextCreate = false
    var failNextUpdate = false
    var acceptLink = true
    var promptIsCurrent = true
    var blockedReason: String?
    var onCreate: (() -> Void)?
    /// DEF-011-015：模型内部时钟；测试可推进，验证默认发生时间在选档时刻才取。
    var now = Date(timeIntervalSince1970: 1_790_000_000)
    private(set) var model: SelfRatingEditorModel!

    init(
        prompt: PhonePendingPrompt? = nil,
        context: SubjectiveRatingContext = .spontaneous,
        isDemo: Bool = false,
        initialRecord: SubjectiveRatingRecord? = nil
    ) {
        self.prompt = prompt
        self.context = initialRecord?.context ?? prompt?.ratingContext ?? context
        if let initialRecord { records[initialRecord.id] = initialRecord }
        let resolvedContext = self.context
        let resolvedPrompt = prompt
        let initialOccurredAt = Date(timeIntervalSince1970: 1_790_000_000)
        model = SelfRatingEditorModel(
            prompt: prompt,
            context: resolvedContext,
            initialRecord: initialRecord,
            initialOccurredAt: initialOccurredAt,
            isDemo: isDemo,
            isPromptCurrent: { [unowned self] in promptIsCurrent },
            blockReason: { [unowned self] in blockedReason },
            createRecord: { [unowned self] snapshot, at in
                createAttempts += 1
                if failNextCreate {
                    failNextCreate = false
                    throw SelfRatingEditorProbeError.forced
                }
                onCreate?()
                let record = SubjectiveRatingRecord(
                    createdAt: at,
                    occurredAt: snapshot.occurredAt,
                    psychologicalStress: snapshot.psychologicalStress,
                    physicalFatigue: snapshot.physicalFatigue,
                    mentalFatigue: snapshot.mentalFatigue,
                    factors: snapshot.factors,
                    note: snapshot.note,
                    context: resolvedContext,
                    judgmentLink: snapshot.judgmentLink,
                    scheduledPromptEventID: resolvedContext == .scheduledPrompt ? resolvedPrompt?.id : nil,
                    promptEventID: resolvedPrompt?.id,
                    promptIntentID: resolvedPrompt?.intentID,
                    originalReminderAt: resolvedPrompt?.dueAt
                )
                records[record.id] = record
                return record
            },
            updateRecord: { [unowned self] id, at, snapshot in
                updateAttempts += 1
                if failNextUpdate {
                    failNextUpdate = false
                    throw SelfRatingEditorProbeError.forced
                }
                guard var record = records[id] else { throw SelfRatingEditorProbeError.forced }
                let changed = record.applyEdit(at: at) { current in
                    current.occurredAt = snapshot.occurredAt
                    current.psychologicalStress = snapshot.psychologicalStress
                    current.physicalFatigue = snapshot.physicalFatigue
                    current.mentalFatigue = snapshot.mentalFatigue
                    current.factors = snapshot.factors
                    current.note = snapshot.note
                    current.state = snapshot.state
                    current.judgmentLink = snapshot.judgmentLink
                }
                guard changed else { return record }
                records[id] = record
                return record
            },
            linkRecord: { [unowned self] _, ratingID, _, _ in
                linkAttempts += 1
                return acceptLink && promptIsCurrent && records[ratingID] != nil
            },
            rollback: { [unowned self] in rollbackCount += 1 },
            onRatingAccepted: { [unowned self] in acceptedCount += 1 },
            undoRecord: { [unowned self] id, at in
                undoAttempts += 1
                guard var record = records[id], record.undoLastEdit(at: at) else {
                    throw SelfRatingEditorProbeError.forced
                }
                records[id] = record
                return record
            },
            withdrawRecord: { [unowned self] id, at in
                withdrawAttempts += 1
                guard var record = records[id], record.withdraw(at: at) else {
                    throw SelfRatingEditorProbeError.forced
                }
                records[id] = record
                return record
            },
            restoreRecord: { [unowned self] id, at in
                restoreAttempts += 1
                guard var record = records[id], record.restore(at: at) else {
                    throw SelfRatingEditorProbeError.forced
                }
                records[id] = record
                return record
            },
            now: { [unowned self] in now }
        )
    }
}

@MainActor
final class SelfRatingEditorModelTests: XCTestCase {
    private func prompt() -> PhonePendingPrompt {
        PhonePendingPrompt(
            id: "deviation-notification-test",
            dueAt: Date(timeIntervalSince1970: 1_800_000_000),
            message: "偏离提醒",
            ratingContext: .deviationPrompt
        )
    }

    func testDraftBeforeLevelThenFirstSelectionPersistsWholeDraftAndReusesSameRecord() throws {
        let probe = SelfRatingEditorProbe(context: .backfill)
        let model = probe.model!
        let occurredAt = Date(timeIntervalSince1970: 1_789_000_000)

        model.setOccurredAt(occurredAt)
        model.setPhysicalFatigue(.mild)
        model.setMentalFatigue(.high)
        model.toggleFactor(.work)
        model.setNote("先填的详细资料")
        XCTAssertEqual(probe.createAttempts, 0, "未选心理压力不应创建空记录")
        XCTAssertEqual(probe.updateAttempts, 0)
        XCTAssertFalse(model.hasSavedLevel)
        XCTAssertFalse(model.hasChosenLevel)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertFalse(model.confirmExit())
        XCTAssertEqual(model.draft.note, "先填的详细资料")

        model.chooseLevel(.moderate)
        let id = try XCTUnwrap(model.savedRecord?.id)
        XCTAssertEqual(probe.createAttempts, 1)
        XCTAssertEqual(probe.updateAttempts, 0)
        XCTAssertEqual(probe.records.count, 1)
        XCTAssertEqual(probe.linkAttempts, 0, "无提醒的主动/补记不自造提醒关联")
        XCTAssertEqual(model.savedRecord?.occurredAt, occurredAt)
        XCTAssertEqual(model.savedRecord?.psychologicalStress, .moderate)
        XCTAssertEqual(model.savedRecord?.physicalFatigue, .mild)
        XCTAssertEqual(model.savedRecord?.mentalFatigue, .high)
        XCTAssertEqual(model.savedRecord?.factors.map(\.kind), [.work])
        XCTAssertEqual(model.savedRecord?.note, "先填的详细资料")
        XCTAssertEqual(model.notice, "心理压力已保存")
        XCTAssertFalse(model.noticeIsError)
        XCTAssertTrue(model.hasSavedLevel)
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertTrue(model.confirmExit())

        model.chooseLevel(.high)
        model.setNote("")
        model.setPhysicalFatigue(nil)
        model.toggleFactor(.work)
        XCTAssertEqual(probe.createAttempts, 1)
        XCTAssertEqual(probe.updateAttempts, 4)
        XCTAssertEqual(probe.records.count, 1)
        XCTAssertEqual(model.savedRecord?.id, id)
        XCTAssertEqual(model.savedRecord?.psychologicalStress, .high)
        XCTAssertNil(model.savedRecord?.physicalFatigue)
        XCTAssertEqual(model.savedRecord?.factors.count, 0)
        XCTAssertEqual(model.savedRecord?.note, "")
        XCTAssertEqual(probe.records[id], model.savedRecord)
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertTrue(model.confirmExit())
    }

    func testFailedFirstSaveRetainsDraftAndRetryCreatesOnlyOneRecordAndLink() throws {
        let probe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        let model = probe.model!
        probe.failNextCreate = true
        model.setNote("失败也保留")

        model.chooseLevel(.high)
        XCTAssertEqual(model.draft.level, .high)
        XCTAssertEqual(model.draft.note, "失败也保留")
        XCTAssertNil(model.savedRecord)
        XCTAssertTrue(model.noticeIsError)
        XCTAssertTrue(model.retryPending)
        XCTAssertTrue(model.notice?.contains("保存失败") ?? false)
        XCTAssertTrue(model.notice?.contains("输入已保留") ?? false)
        XCTAssertEqual(probe.createAttempts, 1)
        XCTAssertEqual(probe.linkAttempts, 0)
        XCTAssertTrue(probe.records.isEmpty)
        XCTAssertEqual(probe.rollbackCount, 1)
        XCTAssertFalse(model.confirmExit())
        XCTAssertEqual(probe.createAttempts, 1)

        model.retry()
        let id = try XCTUnwrap(model.savedRecord?.id)
        XCTAssertEqual(probe.createAttempts, 2)
        XCTAssertEqual(probe.records.count, 1)
        XCTAssertEqual(probe.linkAttempts, 1)
        XCTAssertEqual(probe.acceptedCount, 1)
        XCTAssertEqual(model.savedRecord?.note, "失败也保留")
        XCTAssertFalse(model.retryPending)
        XCTAssertFalse(model.noticeIsError)
        XCTAssertEqual(model.notice, "心理压力已保存")
        XCTAssertTrue(model.confirmExit())

        model.chooseLevel(.extreme)
        XCTAssertEqual(model.savedRecord?.id, id)
        XCTAssertEqual(model.savedRecord?.psychologicalStress, .extreme)
        XCTAssertEqual(probe.records.count, 1)
        XCTAssertEqual(probe.linkAttempts, 1, "后续改档不应重复关联提醒")
    }

    func testFailedUpdateKeepsDraftAndConfirmExitRetriesBeforeAllowingClose() throws {
        let probe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        let model = probe.model!
        model.chooseLevel(.mild)
        let id = try XCTUnwrap(model.savedRecord?.id)

        probe.failNextUpdate = true
        model.setNote("保留的备注")
        XCTAssertEqual(model.draft.note, "保留的备注")
        XCTAssertEqual(model.savedRecord?.note, "")
        XCTAssertEqual(probe.records[id]?.note, "")
        XCTAssertTrue(model.retryPending)
        XCTAssertTrue(model.noticeIsError)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(probe.updateAttempts, 1)
        XCTAssertEqual(probe.rollbackCount, 1)

        probe.failNextUpdate = true
        XCTAssertFalse(model.confirmExit())
        XCTAssertEqual(model.draft.note, "保留的备注")
        XCTAssertEqual(probe.records[id]?.note, "")
        XCTAssertTrue(model.retryPending)
        XCTAssertEqual(probe.updateAttempts, 2)

        model.retry()
        XCTAssertEqual(probe.updateAttempts, 3)
        XCTAssertEqual(model.savedRecord?.note, "保留的备注")
        XCTAssertEqual(probe.records[id]?.note, "保留的备注")
        XCTAssertFalse(model.retryPending)
        XCTAssertFalse(model.noticeIsError)
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertTrue(model.confirmExit())
        XCTAssertEqual(probe.createAttempts, 1)
        XCTAssertEqual(probe.linkAttempts, 1)
    }

    func testStalePromptBlockedWriteAndDemoPromptSemantics() {
        let staleProbe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        staleProbe.promptIsCurrent = false
        staleProbe.model.setNote("不应丢弃")
        staleProbe.model.chooseLevel(.mild)
        XCTAssertEqual(staleProbe.model.draft.level, .mild)
        XCTAssertEqual(staleProbe.model.draft.note, "不应丢弃")
        XCTAssertNil(staleProbe.model.savedRecord)
        XCTAssertEqual(staleProbe.createAttempts, 0)
        XCTAssertEqual(staleProbe.linkAttempts, 0)
        XCTAssertTrue(staleProbe.model.noticeIsError)
        XCTAssertTrue(staleProbe.model.retryPending)
        XCTAssertTrue(staleProbe.model.canAbandonUnsavedInput)
        XCTAssertTrue(staleProbe.model.notice?.contains("已处理或已失效") ?? false)
        XCTAssertFalse(staleProbe.model.confirmExit())

        let blockedProbe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        blockedProbe.blockedReason = "正在导出快照，暂时不能保存。"
        blockedProbe.model.chooseLevel(.high)
        XCTAssertEqual(blockedProbe.model.draft.level, .high)
        XCTAssertNil(blockedProbe.model.savedRecord)
        XCTAssertEqual(blockedProbe.model.notice, "正在导出快照，暂时不能保存。")
        XCTAssertTrue(blockedProbe.model.retryPending)
        XCTAssertEqual(blockedProbe.createAttempts, 0)
        blockedProbe.blockedReason = nil
        blockedProbe.model.retry()
        XCTAssertNotNil(blockedProbe.model.savedRecord)
        XCTAssertEqual(blockedProbe.linkAttempts, 1)
        XCTAssertFalse(blockedProbe.model.retryPending)
        XCTAssertEqual(blockedProbe.model.notice, "心理压力已保存")

        let demoProbe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt, isDemo: true)
        demoProbe.model.chooseLevel(.high)
        XCTAssertNotNil(demoProbe.model.savedRecord)
        XCTAssertEqual(demoProbe.createAttempts, 1)
        XCTAssertEqual(demoProbe.linkAttempts, 0, "演示提醒只保存合成自评，不写真实提醒关联")
        XCTAssertEqual(demoProbe.acceptedCount, 0)
        XCTAssertEqual(demoProbe.model.notice, "心理压力已保存")
    }

    func testRejectedLinkDoesNotClaimSuccessOrRelinkOnLaterEdits() throws {
        let probe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        let model = probe.model!
        probe.acceptLink = false

        model.chooseLevel(.moderate)
        XCTAssertNotNil(model.savedRecord)
        XCTAssertEqual(probe.records.count, 1)
        XCTAssertEqual(probe.linkAttempts, 1)
        XCTAssertTrue(model.noticeIsError)
        XCTAssertFalse(model.retryPending)
        XCTAssertNotEqual(model.notice, "心理压力已保存")
        XCTAssertTrue(model.notice?.contains("评分已保存") ?? false)
        XCTAssertTrue(model.hasSavedLevel)

        model.chooseLevel(.high)
        XCTAssertEqual(probe.linkAttempts, 1)
        XCTAssertEqual(probe.records.count, 1)
        XCTAssertEqual(model.savedRecord?.psychologicalStress, .high)
        XCTAssertEqual(model.notice, "心理压力已保存")
        XCTAssertTrue(model.confirmExit())
    }

    func testExistingRecordEditsUndoWithdrawRestoreGoThroughSameModel() throws {
        let original = SubjectiveRatingRecord(
            createdAt: Date(timeIntervalSince1970: 1_789_000_000),
            occurredAt: Date(timeIntervalSince1970: 1_789_000_100),
            psychologicalStress: .moderate,
            physicalFatigue: .mild,
            factors: [SubjectiveFactor(kind: .work)],
            note: "旧备注",
            context: .bedtime
        )
        let probe = SelfRatingEditorProbe(initialRecord: original)
        let model = probe.model!
        XCTAssertEqual(model.draft.level, .moderate)
        XCTAssertEqual(model.draft.note, "旧备注")
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertTrue(model.confirmExit())

        model.chooseLevel(.high)
        XCTAssertEqual(probe.updateAttempts, 1)
        XCTAssertEqual(probe.createAttempts, 0)
        XCTAssertEqual(model.savedRecord?.id, original.id)
        model.setNote("改备注")
        XCTAssertEqual(probe.updateAttempts, 2)

        XCTAssertTrue(model.undoLastEdit())
        XCTAssertEqual(probe.undoAttempts, 1)
        XCTAssertEqual(model.savedRecord?.note, "旧备注")
        XCTAssertEqual(model.savedRecord?.psychologicalStress, .high)
        XCTAssertEqual(model.notice, "已撤销上次修改")
        XCTAssertEqual(probe.acceptedCount, 0, "撤销只改回草稿，不触发提醒重算")

        XCTAssertTrue(model.withdraw())
        XCTAssertEqual(probe.withdrawAttempts, 1)
        XCTAssertTrue(model.isWithdrawn)
        XCTAssertEqual(probe.acceptedCount, 1)
        let updatesBeforeBlockedEdit = probe.updateAttempts
        model.setNote("撤回后不能再改")
        model.chooseLevel(.mild)
        XCTAssertEqual(probe.updateAttempts, updatesBeforeBlockedEdit)
        XCTAssertEqual(model.draft.note, "旧备注")

        XCTAssertTrue(model.restore())
        XCTAssertEqual(probe.restoreAttempts, 1)
        XCTAssertFalse(model.isWithdrawn)
        XCTAssertEqual(probe.acceptedCount, 2)
        model.setNote("恢复后可改")
        XCTAssertEqual(model.savedRecord?.note, "恢复后可改")
        XCTAssertTrue(model.confirmExit())
    }

    func testWorkingGuardRejectsReentrantEditsDuringWrite() {
        let probe = SelfRatingEditorProbe(context: .spontaneous)
        var reentered = false
        probe.onCreate = {
            reentered = true
            probe.model.setNote("不应写入")
            probe.model.chooseLevel(.extreme)
        }
        probe.model.chooseLevel(.mild)
        XCTAssertTrue(reentered)
        XCTAssertEqual(probe.createAttempts, 1)
        XCTAssertEqual(probe.updateAttempts, 0)
        XCTAssertEqual(probe.model.savedRecord?.psychologicalStress, .mild)
        XCTAssertEqual(probe.model.draft.level, .mild)
        XCTAssertEqual(probe.model.draft.note, "")
    }
// MARK: - DEF-011-013 提醒失效：保留输入，可重试或安全退出

    func testStalePromptChoiceKeepsDraftAllowsRetryThenSaves() throws {
        let probe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        let model = probe.model!
        probe.promptIsCurrent = false
        model.setNote("还应保留")

        model.chooseLevel(.mild)
        XCTAssertEqual(model.draft.level, .mild)
        XCTAssertEqual(model.draft.note, "还应保留")
        XCTAssertNil(model.savedRecord)
        XCTAssertTrue(model.hasChosenLevel)
        XCTAssertEqual(probe.createAttempts, 0)
        XCTAssertEqual(probe.linkAttempts, 0)
        XCTAssertTrue(probe.records.isEmpty)
        XCTAssertTrue(model.noticeIsError)
        XCTAssertTrue(model.retryPending)
        XCTAssertTrue(model.notice?.contains("已处理或已失效") ?? false)
        XCTAssertTrue(model.notice?.contains("未保存") ?? false)
        XCTAssertFalse(model.notice?.contains("心理压力已保存") ?? true)
        XCTAssertTrue(model.canAbandonUnsavedInput)

        model.retry()
        XCTAssertNil(model.savedRecord)
        XCTAssertEqual(probe.createAttempts, 0)
        XCTAssertTrue(model.retryPending)
        XCTAssertEqual(model.draft.level, .mild)
        XCTAssertEqual(model.draft.note, "还应保留")

        probe.promptIsCurrent = true
        model.retry()
        let saved = try XCTUnwrap(model.savedRecord)
        XCTAssertEqual(probe.createAttempts, 1)
        XCTAssertEqual(probe.linkAttempts, 1)
        XCTAssertEqual(saved.psychologicalStress, .mild)
        XCTAssertEqual(saved.note, "还应保留")
        XCTAssertFalse(model.retryPending)
        XCTAssertFalse(model.noticeIsError)
        XCTAssertEqual(model.notice, "心理压力已保存")
        XCTAssertFalse(model.canAbandonUnsavedInput)
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testStalePromptChoiceCanBeDiscardedWithoutWritingScore() {
        let probe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        let model = probe.model!
        probe.promptIsCurrent = false
        model.setNote("未保存")
        model.chooseLevel(.mild)
        XCTAssertTrue(model.canAbandonUnsavedInput)

        XCTAssertTrue(model.discardUnsavedInputAndExit())
        XCTAssertNil(model.savedRecord)
        XCTAssertEqual(probe.createAttempts, 0)
        XCTAssertEqual(probe.linkAttempts, 0)
        XCTAssertTrue(probe.records.isEmpty)
        XCTAssertFalse(model.hasChosenLevel)
        XCTAssertNil(model.draft.level)
        XCTAssertEqual(model.draft.note, "")
        XCTAssertFalse(model.retryPending)
        XCTAssertFalse(model.noticeIsError)
        XCTAssertNil(model.notice)
        XCTAssertFalse(model.canAbandonUnsavedInput)
        XCTAssertFalse(model.confirmExit())
        XCTAssertFalse(model.discardUnsavedInputAndExit())
    }

    // MARK: - DEF-011-014 失败待重试时不得静默丢弃草稿

    func testUndoWhileRetryPendingDoesNotSilentlyDiscardDraft() throws {
        let original = SubjectiveRatingRecord(
            createdAt: Date(timeIntervalSince1970: 1_789_000_000),
            occurredAt: Date(timeIntervalSince1970: 1_789_000_100),
            psychologicalStress: .moderate,
            physicalFatigue: .mild,
            factors: [SubjectiveFactor(kind: .work)],
            note: "旧备注",
            context: .bedtime
        )
        let probe = SelfRatingEditorProbe(initialRecord: original)
        let model = probe.model!
        model.chooseLevel(.high)
        model.setNote("已保存的备注")
        XCTAssertEqual(probe.updateAttempts, 2)
        XCTAssertEqual(model.savedRecord?.note, "已保存的备注")

        probe.failNextUpdate = true
        model.setNote("失败后保留的草稿")
        XCTAssertTrue(model.retryPending)
        XCTAssertEqual(probe.updateAttempts, 3)
        XCTAssertEqual(model.savedRecord?.note, "已保存的备注")
        XCTAssertEqual(model.draft.note, "失败后保留的草稿")
        XCTAssertEqual(model.draft.level, .high)
        XCTAssertEqual(probe.undoAttempts, 0)

        XCTAssertFalse(model.undoLastEdit())
        XCTAssertEqual(probe.undoAttempts, 0)
        XCTAssertEqual(model.draft.note, "失败后保留的草稿")
        XCTAssertEqual(model.draft.level, .high)
        XCTAssertEqual(model.savedRecord?.note, "已保存的备注")
        XCTAssertTrue(model.retryPending)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertTrue(model.noticeIsError)
        XCTAssertTrue(model.notice?.contains("未保存") ?? false)

        model.retry()
        XCTAssertEqual(probe.updateAttempts, 4)
        XCTAssertEqual(model.savedRecord?.note, "失败后保留的草稿")
        XCTAssertFalse(model.retryPending)

        XCTAssertTrue(model.undoLastEdit())
        XCTAssertEqual(probe.undoAttempts, 1)
        XCTAssertEqual(model.savedRecord?.note, "已保存的备注")
        XCTAssertEqual(model.draft.note, "已保存的备注")
        XCTAssertEqual(model.notice, "已撤销上次修改")
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testExplicitDiscardUndoRollsBackAfterRetryPending() {
        let original = SubjectiveRatingRecord(
            createdAt: Date(timeIntervalSince1970: 1_789_000_000),
            occurredAt: Date(timeIntervalSince1970: 1_789_000_100),
            psychologicalStress: .moderate,
            physicalFatigue: .mild,
            factors: [SubjectiveFactor(kind: .work)],
            note: "旧备注",
            context: .bedtime
        )
        let probe = SelfRatingEditorProbe(initialRecord: original)
        let model = probe.model!
        model.chooseLevel(.high)
        model.setNote("已保存的备注")
        probe.failNextUpdate = true
        model.setNote("未保存草稿")
        XCTAssertTrue(model.retryPending)
        XCTAssertEqual(model.draft.note, "未保存草稿")

        XCTAssertTrue(model.undoLastEdit(discardingUnsavedChanges: true))
        XCTAssertEqual(probe.undoAttempts, 1)
        // 撤销的是上一次已成功保存的「已保存的备注」编辑，回到只改过档位时的状态。
        XCTAssertEqual(model.savedRecord?.psychologicalStress, .high)
        XCTAssertEqual(model.savedRecord?.note, "旧备注")
        XCTAssertEqual(model.draft.note, "旧备注")
        XCTAssertFalse(model.retryPending)
        XCTAssertFalse(model.noticeIsError)
        XCTAssertEqual(model.notice, "已撤销上次修改")
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testWithdrawRemainsProtectedWhileRetryPending() {
        let original = SubjectiveRatingRecord(
            createdAt: Date(timeIntervalSince1970: 1_789_000_000),
            occurredAt: Date(timeIntervalSince1970: 1_789_000_100),
            psychologicalStress: .moderate,
            physicalFatigue: .mild,
            factors: [SubjectiveFactor(kind: .work)],
            note: "旧备注",
            context: .bedtime
        )
        let probe = SelfRatingEditorProbe(initialRecord: original)
        let model = probe.model!
        model.chooseLevel(.high)
        probe.failNextUpdate = true
        model.setNote("待重试草稿")
        XCTAssertTrue(model.retryPending)

        XCTAssertFalse(model.withdraw())
        XCTAssertEqual(probe.withdrawAttempts, 0)
        XCTAssertEqual(model.draft.note, "待重试草稿")
        XCTAssertTrue(model.retryPending)
        XCTAssertTrue(model.noticeIsError)

        model.retry()
        XCTAssertEqual(model.savedRecord?.note, "待重试草稿")
        XCTAssertTrue(model.withdraw())
        XCTAssertEqual(probe.withdrawAttempts, 1)
        XCTAssertTrue(model.isWithdrawn)
        XCTAssertTrue(model.restore())
        XCTAssertFalse(model.isWithdrawn)
        XCTAssertEqual(probe.restoreAttempts, 1)
    }

    // MARK: - DEF-011-015 首次选档取选档时当前时间，用户选择优先

    func testFirstLevelSelectionUsesSelectionTimeInsteadOfEditorOpenTime() throws {
        let probe = SelfRatingEditorProbe(context: .spontaneous)
        let opened = probe.now
        let selection = opened.addingTimeInterval(600)
        probe.now = selection

        probe.model.chooseLevel(.moderate)
        let saved = try XCTUnwrap(probe.model.savedRecord)
        XCTAssertEqual(saved.occurredAt, selection)
        XCTAssertEqual(saved.createdAt, selection)
        XCTAssertNotEqual(saved.occurredAt, opened)
    }

    func testPendingPromptFirstLevelSelectionAlsoUsesSelectionTime() throws {
        let probe = SelfRatingEditorProbe(prompt: prompt(), context: .deviationPrompt)
        let opened = probe.now
        let selection = opened.addingTimeInterval(120)
        probe.now = selection

        probe.model.chooseLevel(.mild)
        let saved = try XCTUnwrap(probe.model.savedRecord)
        XCTAssertEqual(saved.occurredAt, selection)
        XCTAssertEqual(saved.createdAt, selection)
    }

    func testUserChosenOccurredAtOrUnknownIsNotOverwritten() throws {
        let manuallySet = Date(timeIntervalSince1970: 1_788_888_888)
        let manualProbe = SelfRatingEditorProbe(context: .spontaneous)
        manualProbe.model.setOccurredAt(manuallySet)
        manualProbe.now = Date(timeIntervalSince1970: 1_790_000_600)
        manualProbe.model.chooseLevel(.mild)
        XCTAssertEqual(manualProbe.model.savedRecord?.occurredAt, manuallySet)

        // 即使手选时间恰好等于打开时的默认值，也属于用户明确选择，不得再被覆写。
        let sameValueProbe = SelfRatingEditorProbe(context: .spontaneous)
        let opened = sameValueProbe.now
        sameValueProbe.model.setOccurredAt(opened)
        sameValueProbe.now = opened.addingTimeInterval(600)
        sameValueProbe.model.chooseLevel(.mild)
        XCTAssertEqual(sameValueProbe.model.savedRecord?.occurredAt, opened)

        let unknownProbe = SelfRatingEditorProbe(context: .spontaneous)
        unknownProbe.model.setOccurredAt(nil)
        unknownProbe.now = Date(timeIntervalSince1970: 1_790_000_600)
        unknownProbe.model.chooseLevel(.mild)
        XCTAssertNil(unknownProbe.model.savedRecord?.occurredAt)
    }

    func testBackfillKeepsOneHourBeforeOpenAfterWaiting() throws {
        let probe = SelfRatingEditorProbe(context: .backfill)
        let opened = probe.now
        probe.now = opened.addingTimeInterval(1800)

        probe.model.chooseLevel(.moderate)
        let saved = try XCTUnwrap(probe.model.savedRecord)
        XCTAssertEqual(saved.occurredAt, opened)
        XCTAssertEqual(probe.model.draft.occurredAt, opened)
        XCTAssertEqual(saved.createdAt, opened.addingTimeInterval(1800))
    }

    func testRetryAfterFirstSelectionDoesNotRefreshOccurredAt() throws {
        let probe = SelfRatingEditorProbe(context: .spontaneous)
        let opened = probe.now
        let selection = opened.addingTimeInterval(600)
        probe.now = selection
        probe.failNextCreate = true
        probe.model.setNote("重试保留")

        probe.model.chooseLevel(.moderate)
        XCTAssertNil(probe.model.savedRecord)
        XCTAssertEqual(probe.model.draft.occurredAt, selection)
        XCTAssertEqual(probe.model.draft.note, "重试保留")

        probe.now = selection.addingTimeInterval(900)
        probe.model.retry()
        let saved = try XCTUnwrap(probe.model.savedRecord)
        XCTAssertEqual(saved.occurredAt, selection)
        XCTAssertEqual(saved.createdAt, selection.addingTimeInterval(900))
        XCTAssertEqual(saved.note, "重试保留")
    }

    // MARK: - DEF-011-017 补记默认时间取点开时刻，每次都重新生成

    func testBackfillRequestUsesPointOfOpenAndIsFreshEachTime() {
        let firstOpen = Date(timeIntervalSince1970: 1_790_000_000)
        let secondOpen = firstOpen.addingTimeInterval(130)
        let first = SelfRatingBackfillRequest(now: firstOpen)
        let second = SelfRatingBackfillRequest(now: secondOpen)

        XCTAssertEqual(first.occurredAt, firstOpen.addingTimeInterval(-3600))
        XCTAssertEqual(second.occurredAt, secondOpen.addingTimeInterval(-3600))
        XCTAssertNotEqual(first.occurredAt, second.occurredAt)
        XCTAssertNotEqual(first.id, second.id)
    }

    // MARK: - DEF-011-016 清空或纯空白备注规范为空串

    func testBlankOrControlOnlyNoteIsNormalizedToEmptyWithoutTouchingOtherFields() throws {
        let probe = SelfRatingEditorProbe(context: .spontaneous)
        let model = probe.model!
        model.setNote("  \n\t\u{0008}  ")
        XCTAssertEqual(model.draft.note, "")
        model.chooseLevel(.mild)
        let saved = try XCTUnwrap(model.savedRecord)
        XCTAssertEqual(saved.note, "")
        XCTAssertEqual(model.draft.note, "")
        XCTAssertEqual(saved.psychologicalStress, .mild)
        XCTAssertNil(saved.physicalFatigue)
        XCTAssertNil(saved.mentalFatigue)
        XCTAssertEqual(saved.factors, [])
        XCTAssertNil(saved.judgmentLink)

        let editProbe = SelfRatingEditorProbe(initialRecord: saved)
        let editModel = editProbe.model!
        editModel.setNote("真实备注")
        let before = try XCTUnwrap(editModel.savedRecord)
        XCTAssertEqual(before.note, "真实备注")

        editModel.setNote(" \u{0008}\n ")
        let after = try XCTUnwrap(editModel.savedRecord)
        XCTAssertEqual(after.note, "")
        XCTAssertEqual(editModel.draft.note, "")
        XCTAssertFalse(editModel.hasUnsavedChanges)
        XCTAssertEqual(editProbe.updateAttempts, 2)
        XCTAssertEqual(after.psychologicalStress, before.psychologicalStress)
        XCTAssertEqual(after.occurredAt, before.occurredAt)
        XCTAssertEqual(after.physicalFatigue, before.physicalFatigue)
        XCTAssertEqual(after.mentalFatigue, before.mentalFatigue)
        XCTAssertEqual(after.factors, before.factors)
        XCTAssertEqual(after.judgmentLink, before.judgmentLink)
        XCTAssertEqual(after.createdAt, before.createdAt)
        XCTAssertEqual(after.context, before.context)
    }

    func testNoteTrimsSurroundingWhitespaceButKeepsTypedDraftText() {
        let probe = SelfRatingEditorProbe(context: .spontaneous)
        let model = probe.model!
        model.chooseLevel(.moderate)
        model.setNote("  真实备注  ")
        XCTAssertEqual(model.savedRecord?.note, "真实备注")
        XCTAssertEqual(model.draft.note, "  真实备注  ")
        XCTAssertFalse(model.hasUnsavedChanges)

        model.setPhysicalFatigue(.mild)
        XCTAssertEqual(model.savedRecord?.note, "真实备注")
        XCTAssertEqual(model.savedRecord?.physicalFatigue, .mild)
        XCTAssertEqual(model.draft.note, "  真实备注  ")

        model.setNote("")
        XCTAssertEqual(model.savedRecord?.note, "")
        XCTAssertEqual(model.draft.note, "")
        XCTAssertEqual(model.savedRecord?.physicalFatigue, .mild)
    }

    /// 011q-11：首次选档保存真实 createdAt 与原提醒/具体通知关联；后续编辑不改这些字段。
    func testFirstSaveKeepsOriginalReminderAndEditDoesNotRewriteTraceOrCreatedAt() throws {
        let reminderAt = Date(timeIntervalSince1970: 1_700_000_200)
        let prompt = PhonePendingPrompt(
            id: "event-trace-1",
            dueAt: reminderAt,
            intentID: "intent-trace-1",
            message: "偏离提醒",
            ratingContext: .deviationPrompt
        )
        let probe = SelfRatingEditorProbe(prompt: prompt, context: .deviationPrompt)
        let opened = probe.now
        let firstSave = opened.addingTimeInterval(600)
        XCTAssertNotEqual(firstSave, reminderAt)
        probe.now = firstSave
        probe.model.chooseLevel(.mild)
        let first = try XCTUnwrap(probe.model.savedRecord)
        XCTAssertEqual(first.createdAt, firstSave, "首次作答时间取真实保存时刻，不取原提醒时间")
        XCTAssertNotEqual(first.createdAt, reminderAt)
        XCTAssertEqual(first.promptEventID, "event-trace-1")
        XCTAssertEqual(first.promptIntentID, "intent-trace-1")
        XCTAssertEqual(first.originalReminderAt, reminderAt)
        XCTAssertNil(first.scheduledPromptEventID, "偏离待评不写入定时计划字段")

        let editAt = firstSave.addingTimeInterval(90)
        probe.now = editAt
        probe.model.setNote("事后补充")
        probe.model.chooseLevel(.high)
        let edited = try XCTUnwrap(probe.model.savedRecord)
        XCTAssertEqual(edited.id, first.id)
        XCTAssertEqual(edited.createdAt, firstSave)
        XCTAssertNotEqual(edited.updatedAt, firstSave)
        XCTAssertEqual(edited.promptEventID, "event-trace-1")
        XCTAssertEqual(edited.promptIntentID, "intent-trace-1")
        XCTAssertEqual(edited.originalReminderAt, reminderAt)
        XCTAssertNil(edited.scheduledPromptEventID)
    }
}
