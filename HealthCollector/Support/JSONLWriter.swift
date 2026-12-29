import Foundation

/// 逐条 JSONL 写入器，用于 ECG、心搏、路线等大载荷，避免整段数组驻留内存。
final class JSONLWriter: @unchecked Sendable {
    private let handle: FileHandle
    private(set) var count = 0

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ExportError.writeFailed("无法创建载荷文件。")
        }
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        data.append(0x0A)
        try handle.write(contentsOf: data)
        count += 1
    }

    func close() throws {
        try handle.synchronize()
        try handle.close()
    }
}
