import Foundation

/// 评分文件的版本化容器。未知的更高版本必须明确失败，不能用空数据覆盖。
public struct SubjectiveRatingArchive: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var records: [SubjectiveRatingRecord]

    public init(schemaVersion: Int = 1, records: [SubjectiveRatingRecord] = []) {
        self.schemaVersion = schemaVersion
        self.records = records
    }
}

public enum SubjectiveRatingFileStoreError: Error, Equatable, LocalizedError {
    case unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            return "评分文件版本 \(version) 高于当前支持的版本 1，未覆盖原文件。"
        }
    }
}

/// 011b 的两端共享本地评分文件。每次写入以原子写替换，读取失败时不改写文件。
/// iPhone 的 SwiftData 存储是独立路径；此类用于 Watch 的离线评分和跨启动复核。
public struct SubjectiveRatingFileStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// 文件不存在是合法的首次启动状态；读到损坏或不支持的内容时直接抛出，
    /// 让界面能提示用户，而不是默默清空历史。
    public func load() throws -> [SubjectiveRatingRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        let archive = try HealthSyncJSON.decode(SubjectiveRatingArchive.self, from: data)
        guard archive.schemaVersion == 1 else {
            throw SubjectiveRatingFileStoreError.unsupportedSchema(archive.schemaVersion)
        }
        return archive.records
    }

    public func save(_ records: [SubjectiveRatingRecord]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archive = SubjectiveRatingArchive(records: records)
        let data = try HealthSyncJSON.encode(archive)
        try data.write(to: fileURL, options: .atomic)
    }

    /// 新增或替换一条评分后立即落盘；返回写入后的全部记录。
    @discardableResult
    public func upsert(_ record: SubjectiveRatingRecord) throws -> [SubjectiveRatingRecord] {
        var records = try load()
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        try save(records)
        return records
    }
}
