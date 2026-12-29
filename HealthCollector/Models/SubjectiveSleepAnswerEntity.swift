import Foundation
import HealthSyncCore
import SwiftData

/// 011j-1：「当时正在睡觉」是独立于五档压力评分的回答，不写入 SubjectiveRatingEntity。
/// 同一提醒只保存一条；原提醒时间与回答时间分开留痕，用于重开后展示与导出。
@Model
final class SubjectiveSleepAnswerEntity {
    @Attribute(.unique) var answerID: String
    var promptID: String
    var contextRaw: String
    var sourceRaw: String
    var sourceDeviceID: String?
    /// 旧列保持非可选，不改既有表的列可选性；它只是旧版原提醒提示，不再用于展示/导出，以 payload 为准。
    var reminderAt: Date
    /// 011q-11：只新增可选列；旧行缺失为 nil，表示原提醒未知，不补造。
    var originalReminderAt: Date?
    var promptEventID: String?
    var promptIntentID: String?
    var answeredAt: Date
    var payloadJSON: Data
    var isDemo: Bool

    init(answer: SubjectiveSleepAnswer, isDemo: Bool) {
        self.answerID = answer.id.uuidString
        self.promptID = answer.promptID
        self.contextRaw = answer.context.rawValue
        self.sourceRaw = answer.source.rawValue
        self.sourceDeviceID = answer.sourceDeviceID
        // 旧非可选列没有语义，只在未知时放一个确定的占位值以满足既有存储结构；不参与展示或导出。
        self.reminderAt = answer.originalReminderAt ?? answer.answeredAt
        self.originalReminderAt = answer.originalReminderAt
        self.promptEventID = answer.promptEventID
        self.promptIntentID = answer.promptIntentID
        self.answeredAt = answer.answeredAt
        self.payloadJSON = (try? HealthSyncJSON.encode(answer)) ?? Data()
        self.isDemo = isDemo
    }

    func decodeAnswer() throws -> SubjectiveSleepAnswer {
        try HealthSyncJSON.decode(SubjectiveSleepAnswer.self, from: payloadJSON)
    }
}

@MainActor
final class SubjectiveSleepAnswerRepository {
    let context: ModelContext
    let isDemo: Bool

    init(context: ModelContext, isDemo: Bool) {
        self.context = context
        self.isDemo = isDemo
    }

    nonisolated static func allAnswers(context: ModelContext, isDemo: Bool) throws -> [SubjectiveSleepAnswer] {
        let demo = isDemo
        let descriptor = FetchDescriptor<SubjectiveSleepAnswerEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.answeredAt, order: .reverse)]
        )
        return try context.fetch(descriptor).map { try $0.decodeAnswer() }.sorted {
            if $0.answeredAt != $1.answeredAt { return $0.answeredAt > $1.answeredAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    func allAnswers() throws -> [SubjectiveSleepAnswer] {
        try Self.allAnswers(context: context, isDemo: isDemo)
    }

    func answer(for promptID: String) throws -> SubjectiveSleepAnswer? {
        try entity(promptID: promptID)?.decodeAnswer()
    }

    /// 幂等：同一模式同一提醒重复点击返回原回答，不新增记录，也不覆盖原提醒时间。
    @discardableResult
    func record(
        promptID: String,
        context ratingContext: SubjectiveRatingContext,
        reminderAt: Date?,
        at answeredAt: Date,
        id: UUID = UUID(),
        promptEventID: String? = nil,
        promptIntentID: String? = nil
    ) throws -> SubjectiveSleepAnswer {
        if let existing = try answer(for: promptID) { return existing }
        let answer = SubjectiveSleepAnswer(
            id: id, promptID: promptID, context: ratingContext,
            reminderAt: reminderAt, answeredAt: answeredAt, source: .phone,
            promptEventID: promptEventID, promptIntentID: promptIntentID,
            originalReminderAt: reminderAt
        )
        context.insert(SubjectiveSleepAnswerEntity(answer: answer, isDemo: isDemo))
        try context.save()
        return answer
    }

    private func entity(promptID: String) throws -> SubjectiveSleepAnswerEntity? {
        let key = promptID
        let demo = isDemo
        let descriptor = FetchDescriptor<SubjectiveSleepAnswerEntity>(
            predicate: #Predicate { $0.promptID == key && $0.isDemo == demo }
        )
        return try context.fetch(descriptor).first
    }
}
