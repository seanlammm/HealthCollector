import Foundation
import HealthSyncCore
import Observation

/// Watch 本机自评持久化：所有改动立即写 JSON；不依赖手机连接。
/// 011b 先保证退出、重启可读回；跨设备同步留给后续子项。
@MainActor
@Observable
final class WatchSubjectiveRatingStore {
    static let shared = WatchSubjectiveRatingStore()

    private(set) var records: [SubjectiveRatingRecord] = []
    private(set) var lastError: String?
    let fileURL: URL

    private let fileStore: SubjectiveRatingFileStore
    private var hasLoadFailure = false

    init(fileURL: URL? = nil) {
        let url = fileURL ?? Self.defaultFileURL()
        self.fileURL = url
        self.fileStore = SubjectiveRatingFileStore(fileURL: url)
        reload()
    }

    nonisolated static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HealthCollectorWatch", isDirectory: true)
            .appendingPathComponent("SubjectiveRatings", isDirectory: true)
            .appendingPathComponent("ratings.json")
    }

    @discardableResult
    func reload() -> [SubjectiveRatingRecord] {
        do {
            let loaded = try fileStore.load()
            records = Self.sorted(loaded)
            hasLoadFailure = false
            lastError = nil
        } catch {
            records = []
            hasLoadFailure = true
            lastError = "读取自评失败：\(error.localizedDescription)"
        }
        return records
    }

    @discardableResult
    func create(
        at date: Date = Date(),
        psychologicalStress: SubjectiveRatingLevel,
        sourceDeviceID: String? = nil
    ) -> SubjectiveRatingRecord? {
        guard !hasLoadFailure else {
            lastError = "自评文件无法读取；为避免覆盖原文件，暂不写入。"
            return nil
        }
        let record = SubjectiveRatingRecord(
            createdAt: date,
            occurredAt: date,
            psychologicalStress: psychologicalStress,
            context: .spontaneous,
            source: .watch,
            sourceDeviceID: sourceDeviceID
        )
        return commit(record)
    }

    @discardableResult
    func applyEdit(
        id: UUID,
        at date: Date = Date(),
        _ body: (inout SubjectiveRatingSnapshot) -> Void
    ) -> SubjectiveRatingRecord? {
        guard let old = record(id: id) else { return nil }
        guard old.state == .active else {
            lastError = "这条自评当前不可修改；请先恢复后再试。"
            return nil
        }
        var updated = old
        guard updated.applyEdit(at: date, body) else { return updated }
        return commit(updated)
    }

    /// DEF-011-001：把系统提醒的评分按固定 ratingID 落盘，重发同一条不会新增。
    /// 手机回的远端原始记录也走这里，保留设备来源与提交时间，展示时由账本按轮次去重。
    @discardableResult
    func createPromptLinked(
        id: UUID,
        at date: Date,
        level: SubjectiveRatingLevel,
        promptEventID: String,
        promptIntentID: String,
        originalReminderAt: Date?,
        context: SubjectiveRatingContext = .deviationPrompt,
        source: SubjectiveRatingSource = .watch,
        sourceDeviceID: String? = nil
    ) -> SubjectiveRatingRecord? {
        if let existing = records.first(where: { $0.id == id }) { return existing }
        guard !hasLoadFailure else {
            lastError = "自评文件无法读取；为避免覆盖原文件，暂不写入。"
            return nil
        }
        let record = SubjectiveRatingRecord(
            id: id,
            createdAt: date,
            occurredAt: date,
            psychologicalStress: level,
            context: context,
            source: source,
            sourceDeviceID: sourceDeviceID,
            promptEventID: promptEventID,
            promptIntentID: promptIntentID,
            originalReminderAt: originalReminderAt
        )
        return commit(record)
    }

    @discardableResult
    func undoLastEdit(id: UUID, at date: Date = Date()) -> SubjectiveRatingRecord? {
        guard let old = record(id: id) else { return nil }
        guard old.state == .active else {
            lastError = "这条自评当前不可修改；请先恢复后再试。"
            return nil
        }
        var updated = old
        guard updated.undoLastEdit(at: date) else { return updated }
        return commit(updated)
    }

    @discardableResult
    func withdraw(id: UUID, at date: Date = Date()) -> SubjectiveRatingRecord? {
        guard var updated = record(id: id) else { return nil }
        guard updated.withdraw(at: date) else {
            lastError = "这条自评当前不可修改；请先恢复后再试。"
            return nil
        }
        return commit(updated)
    }

    @discardableResult
    func restore(id: UUID, at date: Date = Date()) -> SubjectiveRatingRecord? {
        guard var updated = record(id: id) else { return nil }
        guard updated.restore(at: date) else {
            lastError = "这条自评当前不可修改；请先恢复后再试。"
            return nil
        }
        return commit(updated)
    }

    func record(id: UUID) -> SubjectiveRatingRecord? {
        guard let found = records.first(where: { $0.id == id }) else {
            lastError = "未找到这条自评。"
            return nil
        }
        return found
    }

    private func commit(_ updated: SubjectiveRatingRecord) -> SubjectiveRatingRecord? {
        var next = records
        if let index = next.firstIndex(where: { $0.id == updated.id }) {
            next[index] = updated
        } else {
            next.append(updated)
        }
        do {
            let sorted = Self.sorted(next)
            try fileStore.save(sorted)
            records = sorted
            hasLoadFailure = false
            lastError = nil
            return updated
        } catch {
            lastError = "写入自评失败：\(error.localizedDescription)"
            return nil
        }
    }

    private static func sorted(_ input: [SubjectiveRatingRecord]) -> [SubjectiveRatingRecord] {
        input.sorted { lhs, rhs in
            if lhs.latestOccurredAt != rhs.latestOccurredAt {
                return lhs.latestOccurredAt > rhs.latestOccurredAt
            }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}
