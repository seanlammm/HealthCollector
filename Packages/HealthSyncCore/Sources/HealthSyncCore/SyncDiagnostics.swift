import Foundation

/// 跨端同步诊断事件：只记录链路状态、批次 ID 与计数，不含健康数值。
///
/// 真机排查发现 WCSession 回执可能「iPhone 发出不报错、手表却收不到」，
/// 两端各自把关键节点写成 JSONL，方便从 App 容器里取证对比。
public struct SyncDiagnosticEvent: Codable, Equatable, Sendable {
    public var at: Date
    public var side: String
    public var kind: String
    public var detail: String?

    public init(at: Date = Date(), side: String, kind: String, detail: String? = nil) {
        self.at = at
        self.side = side
        self.kind = kind
        self.detail = detail
    }
}

public enum SyncDiagnostics {
    public static let fileName = "diagnostics.jsonl"

    /// 追加一条诊断；目录不存在时创建。超过上限只保留最近一半，避免无限增长。
    public static func append(
        _ event: SyncDiagnosticEvent,
        toDirectory directory: URL,
        maxEvents: Int = 400
    ) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(fileName)
            var lines = existingLines(at: url)
            guard let data = try? HealthSyncJSON.encode(event),
                  let line = String(data: data, encoding: .utf8) else { return }
            lines.append(line)
            if lines.count > maxEvents {
                lines = Array(lines.suffix(max(maxEvents / 2, 1)))
            }
            let body = lines.joined(separator: "\n") + "\n"
            try Data(body.utf8).write(to: url, options: [.atomic])
        } catch {
            // 诊断写入失败不影响主链路。
        }
    }

    public static func events(atDirectory directory: URL) -> [SyncDiagnosticEvent] {
        let url = directory.appendingPathComponent(fileName)
        return existingLines(at: url).compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? HealthSyncJSON.decode(SyncDiagnosticEvent.self, from: data)
        }
    }

    private static func existingLines(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }
}
