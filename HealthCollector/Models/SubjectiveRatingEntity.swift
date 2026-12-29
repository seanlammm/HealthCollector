import Foundation
import HealthSyncCore
import SwiftData

/// 011b 的 iPhone 本地评分行。规范记录（含五档、因素与变更史）以共享 Codable JSON
/// 存在 payloadJSON 中，列只用于排序和查询；它不是传感器样本，也不参与自动压力推断。
@Model
final class SubjectiveRatingEntity {
    @Attribute(.unique) var ratingID: String
    var createdAt: Date
    var updatedAt: Date
    var occurredAt: Date?
    var psychologicalStressRaw: Int
    var physicalFatigueRaw: Int?
    var mentalFatigueRaw: Int?
    var sourceRaw: String
    var contextRaw: String
    var stateRaw: String
    var revision: Int
    var payloadJSON: Data
    var isDemo: Bool

    init(record: SubjectiveRatingRecord, isDemo: Bool) {
        self.ratingID = record.id.uuidString
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
        self.occurredAt = record.occurredAt
        self.psychologicalStressRaw = record.psychologicalStress.rawValue
        self.physicalFatigueRaw = record.physicalFatigue?.rawValue
        self.mentalFatigueRaw = record.mentalFatigue?.rawValue
        self.sourceRaw = record.source.rawValue
        self.contextRaw = record.context.rawValue
        self.stateRaw = record.state.rawValue
        self.revision = record.revision
        self.payloadJSON = (try? HealthSyncJSON.encode(record)) ?? Data()
        self.isDemo = isDemo
    }

    func apply(_ record: SubjectiveRatingRecord) throws {
        let encoded = try HealthSyncJSON.encode(record)
        self.ratingID = record.id.uuidString
        self.createdAt = record.createdAt
        self.updatedAt = record.updatedAt
        self.occurredAt = record.occurredAt
        self.psychologicalStressRaw = record.psychologicalStress.rawValue
        self.physicalFatigueRaw = record.physicalFatigue?.rawValue
        self.mentalFatigueRaw = record.mentalFatigue?.rawValue
        self.sourceRaw = record.source.rawValue
        self.contextRaw = record.context.rawValue
        self.stateRaw = record.state.rawValue
        self.revision = record.revision
        self.payloadJSON = encoded
    }

    func decodeRecord() throws -> SubjectiveRatingRecord {
        try HealthSyncJSON.decode(SubjectiveRatingRecord.self, from: payloadJSON)
    }
}

enum SubjectiveRatingRepositoryError: LocalizedError, Equatable {
    case notFound
    case notEditable

    var errorDescription: String? {
        switch self {
        case .notFound: return "未找到这条自评；它可能来自另一个模式。"
        case .notEditable: return "这条自评当前不可修改；请先恢复后再试。"
        }
    }
}

/// 所有 iPhone 自评写入只经过这里：每次变化立即 context.save，保留同一条记录及变更史。
@MainActor
final class SubjectiveRatingRepository {
    let context: ModelContext
    let isDemo: Bool

    init(context: ModelContext, isDemo: Bool) {
        self.context = context
        self.isDemo = isDemo
    }

    /// 011o：后台快照读取使用同一条查询与同一套排序，不经过 MainActor 的仓库实例。
    nonisolated static func allRecords(context: ModelContext, isDemo: Bool) throws -> [SubjectiveRatingRecord] {
        let demo = isDemo
        let descriptor = FetchDescriptor<SubjectiveRatingEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return try context.fetch(descriptor).map { try $0.decodeRecord() }.sorted {
            if $0.latestOccurredAt != $1.latestOccurredAt { return $0.latestOccurredAt > $1.latestOccurredAt }
            return $0.createdAt > $1.createdAt
        }
    }

    func allRecords() throws -> [SubjectiveRatingRecord] {
        try Self.allRecords(context: context, isDemo: isDemo)
    }

    func record(id: UUID) throws -> SubjectiveRatingRecord? {
        try entity(id: id)?.decodeRecord()
    }

    @discardableResult
    func save(_ record: SubjectiveRatingRecord) throws -> SubjectiveRatingRecord {
        if let entity = try entity(id: record.id) {
            try entity.apply(record)
        } else {
            context.insert(SubjectiveRatingEntity(record: record, isDemo: isDemo))
        }
        try context.save()
        return record
    }

    @discardableResult
    func create(
        at date: Date,
        occurredAt: Date?,
        psychologicalStress: SubjectiveRatingLevel,
        context ratingContext: SubjectiveRatingContext = .spontaneous,
        scheduledPromptEventID: String? = nil,
        promptEventID: String? = nil,
        promptIntentID: String? = nil,
        originalReminderAt: Date? = nil
    ) throws -> SubjectiveRatingRecord {
        let record = SubjectiveRatingRecord(
            createdAt: date,
            occurredAt: occurredAt,
            psychologicalStress: psychologicalStress,
            context: ratingContext,
            source: .phone,
            scheduledPromptEventID: scheduledPromptEventID,
            promptEventID: promptEventID,
            promptIntentID: promptIntentID,
            originalReminderAt: originalReminderAt
        )
        return try save(record)
    }

    /// 011j-3：首次选档时一次写入心理压力与已填的选填项，不额外制造一条“补齐详情”的修改。
    @discardableResult
    func create(
        at date: Date,
        snapshot: SubjectiveRatingSnapshot,
        context ratingContext: SubjectiveRatingContext,
        scheduledPromptEventID: String? = nil,
        promptEventID: String? = nil,
        promptIntentID: String? = nil,
        originalReminderAt: Date? = nil
    ) throws -> SubjectiveRatingRecord {
        let record = SubjectiveRatingRecord(
            createdAt: date,
            occurredAt: snapshot.occurredAt,
            psychologicalStress: snapshot.psychologicalStress,
            physicalFatigue: snapshot.physicalFatigue,
            mentalFatigue: snapshot.mentalFatigue,
            factors: snapshot.factors,
            note: snapshot.note,
            context: ratingContext,
            source: .phone,
            judgmentLink: snapshot.judgmentLink,
            scheduledPromptEventID: scheduledPromptEventID,
            promptEventID: promptEventID,
            promptIntentID: promptIntentID,
            originalReminderAt: originalReminderAt
        )
        return try save(record)
    }

    @discardableResult
    func applyEdit(
        id: UUID,
        at date: Date,
        _ body: (inout SubjectiveRatingSnapshot) -> Void
    ) throws -> SubjectiveRatingRecord {
        guard var record = try record(id: id) else { throw SubjectiveRatingRepositoryError.notFound }
        guard record.applyEdit(at: date, body) else {
            if record.state == .withdrawn { throw SubjectiveRatingRepositoryError.notEditable }
            return record
        }
        return try save(record)
    }

    @discardableResult
    func undoLastEdit(id: UUID, at date: Date) throws -> SubjectiveRatingRecord {
        guard var record = try record(id: id) else { throw SubjectiveRatingRepositoryError.notFound }
        guard record.undoLastEdit(at: date) else {
            if record.state == .withdrawn { throw SubjectiveRatingRepositoryError.notEditable }
            return record
        }
        return try save(record)
    }

    @discardableResult
    func withdraw(id: UUID, at date: Date) throws -> SubjectiveRatingRecord {
        guard var record = try record(id: id) else { throw SubjectiveRatingRepositoryError.notFound }
        guard record.withdraw(at: date) else { throw SubjectiveRatingRepositoryError.notEditable }
        return try save(record)
    }

    @discardableResult
    func restore(id: UUID, at date: Date) throws -> SubjectiveRatingRecord {
        guard var record = try record(id: id) else { throw SubjectiveRatingRepositoryError.notFound }
        guard record.restore(at: date) else { throw SubjectiveRatingRepositoryError.notEditable }
        return try save(record)
    }

    private func entity(id: UUID) throws -> SubjectiveRatingEntity? {
        let key = id.uuidString
        let demo = isDemo
        let descriptor = FetchDescriptor<SubjectiveRatingEntity>(
            predicate: #Predicate { $0.ratingID == key && $0.isDemo == demo }
        )
        return try context.fetch(descriptor).first
    }
}
