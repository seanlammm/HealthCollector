import Foundation
import HealthSyncCore

/// 导入/拒绝/失败事件。只记录批次标识、计数和错误码，不写任何健康数值。
struct WatchSyncEvent: Codable, Equatable, Sendable {
    var at: Date
    var kind: String
    var deviceID: String?
    var batchID: String?
    var detail: String?
    var sampleCount: Int?
    var deletionCount: Int?
}

/// 追加式 JSONL 事件日志，超过上限时保留最近一半行，避免无限增长。
actor WatchSyncEventLog {
    private let fileURL: URL
    private let maxBytes: Int
    private let encoder: JSONEncoder

    init(directory: URL, maxBytes: Int = 512 * 1024) throws {
        self.fileURL = directory.appendingPathComponent("events.jsonl")
        self.maxBytes = maxBytes
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("watch-sync/events", isDirectory: true)
    }

    func append(_ event: WatchSyncEvent) throws {
        var data = try encoder.encode(event)
        data.append(0x0A)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try rotateIfNeeded()
    }

    func recent(limit: Int = 100) -> [WatchSyncEvent] {
        guard limit > 0, let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let lines = data.split(separator: 0x0A)
        return lines.suffix(limit).compactMap { line in
            try? decoder.decode(WatchSyncEvent.self, from: Data(line))
        }
    }

    func removeAll() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    private func rotateIfNeeded() throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        guard size > maxBytes, let data = try? Data(contentsOf: fileURL) else { return }
        let lines = data.split(separator: 0x0A)
        let keep = lines.suffix(max(1, lines.count / 2))
        var output = Data()
        for line in keep {
            output.append(line)
            output.append(0x0A)
        }
        try output.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
