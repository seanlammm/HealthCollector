import Foundation

/// 011f：Watch App 与表盘扩展共享的只读快照文件。
/// 文件只含三档/方向/过期或基线不足状态；结构上没有待评或通知计数。
public enum WatchComplicationFileStore {
    public static let appGroupIdentifier = "group.com.example.HealthCollector"
    public static let fileName = "watch-complication.json"
    /// v2：同一文件携带手机权威来源的单调 revision；旧 v1 无来源证明，不能再当手机结果展示。
    public static let supportedSchemaVersion = 2

    public struct Document: Codable, Equatable, Sendable {
        public let schemaVersion: Int
        public let snapshot: WatchComplicationSnapshot?
        public let sourceRevision: Int64?

        public init(
            snapshot: WatchComplicationSnapshot?,
            schemaVersion: Int = WatchComplicationFileStore.supportedSchemaVersion,
            sourceRevision: Int64? = nil
        ) {
            self.schemaVersion = schemaVersion
            self.snapshot = snapshot
            self.sourceRevision = sourceRevision
        }
    }

    public static func snapshotURL(containerURL: URL) -> URL {
        containerURL.appendingPathComponent(fileName, isDirectory: false)
    }

    public static func defaultContainerURL(fileManager: FileManager = .default) -> URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    public static func defaultSnapshotURL(fileManager: FileManager = .default) -> URL? {
        defaultContainerURL(fileManager: fileManager).map(snapshotURL(containerURL:))
    }

    /// 缺文件、损坏、未知 schema 或非法 revision 都 fail closed 为 nil，表盘显示「尚未同步」。
    public static func loadDocument(at url: URL) -> Document? {
        guard let data = try? Data(contentsOf: url),
              let document = try? HealthSyncJSON.decode(Document.self, from: data),
              document.schemaVersion == supportedSchemaVersion,
              let sourceRevision = document.sourceRevision,
              sourceRevision > 0
        else { return nil }
        return document
    }

    public static func loadSnapshot(from url: URL) -> WatchComplicationSnapshot? {
        loadDocument(at: url)?.snapshot
    }

    public static func save(
        _ snapshot: WatchComplicationSnapshot?,
        to url: URL,
        sourceRevision: Int64? = nil
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let document = Document(snapshot: snapshot, sourceRevision: sourceRevision)
        let data = try HealthSyncJSON.encode(document)
        try data.write(to: url, options: .atomic)
    }
}
