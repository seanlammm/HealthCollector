import CryptoKit
import Foundation

enum Hashing {
    /// 增量 SHA-256。导出按行/按块写入时同步计算，不把整个文件或整个样本集合放入内存。
    struct SHA256Accumulator {
        private var hasher = SHA256()

        mutating func update(_ data: Data) {
            hasher.update(data: data)
        }

        mutating func finalizeHex() -> String {
            hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 流式读取文件计算哈希。旧实现 `Data(contentsOf:)` 会把大载荷整文件读入；
    /// 这里按 1 MiB 块读取，内存上界与载荷大小无关。
    static func sha256Hex(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum CanonicalJSON {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(ISO8601DateFormatter.healthCollectorWithFractional.string(from: date))
        }
        return encoder
    }()

    static let prettyEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(ISO8601DateFormatter.healthCollectorWithFractional.string(from: date))
        }
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = ISO8601DateFormatter.healthCollector.date(from: string)
                ?? ISO8601DateFormatter.healthCollectorSeconds.date(from: string)
                ?? ISO8601DateFormatter.healthCollectorWithFractional.date(from: string)
            else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "无效 ISO8601 时间：\(string)")
            }
            return date
        }
        return decoder
    }()

    static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }
}

extension ISO8601DateFormatter {
    static let healthCollector: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    static let healthCollectorSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    static let healthCollectorWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
}

enum SafePath {
    /// 只允许包内的相对路径。拒绝绝对路径、`..`、空路径和 NUL。
    static func validatedRelativePath(_ raw: String) throws -> String {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\0") else {
            throw ExportError.unsafePath(raw)
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ExportError.unsafePath(raw)
        }
        return raw
    }

    static func url(base: URL, relativePath: String) throws -> URL {
        let safe = try validatedRelativePath(relativePath)
        let url = base.appendingPathComponent(safe)
        let standardizedBase = base.standardizedFileURL.path
        let standardizedTarget = url.standardizedFileURL.path
        guard standardizedTarget.hasPrefix(standardizedBase + "/") else {
            throw ExportError.unsafePath(relativePath)
        }
        return url
    }
}

#if os(iOS)
enum ProtectedFileWriter {
    static func write(_ data: Data, to url: URL, excludeFromBackup: Bool = true) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if excludeFromBackup {
            try StoragePaths.excludeFromBackup(url)
        }
    }

    static func copy(from source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        try StoragePaths.excludeFromBackup(destination)
    }
}
#else
/// macOS 合成 fixture/测试编译用；iOS 才使用 data protection。
enum ProtectedFileWriter {
    static func write(_ data: Data, to url: URL, excludeFromBackup: Bool = true) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        if excludeFromBackup {
            try? StoragePaths.excludeFromBackup(url)
        }
    }

    static func copy(from source: URL, to destination: URL) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        try? StoragePaths.excludeFromBackup(destination)
    }
}
#endif

enum ExportError: LocalizedError, Equatable {
    case unsafePath(String)
    case demoMode
    case noData
    case incomplete(String)
    case writeFailed(String)
    case cancelled
    case invalidPackage(String)
    /// 已有导出操作（快照或 ZIP/finalize/cleanup）持有全局所有权。
    case busy(String)

    var errorDescription: String? {
        switch self {
        case .unsafePath(let path): return "不安全的相对路径：\(path)"
        case .demoMode: return "演示模式不允许生成真实导出。"
        case .noData: return "选定范围内没有可导出的数据。"
        case .incomplete(let reason): return "导出不完整：\(reason)"
        case .writeFailed(let reason): return "写入失败：\(reason)"
        case .cancelled: return "导出已取消。"
        case .invalidPackage(let reason): return "导出包无效：\(reason)"
        case .busy(let reason): return "已有导出操作在运行：\(reason)"
        }
    }
}

enum DisplayFormat {
    static let dateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static let date: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static let dateTimeSeconds: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static let dateTimeFractional: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    static func number(_ value: Double, digits: Int = 1) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.maximumFractionDigits = digits
        formatter.minimumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    static func relative(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前" }
        return "\(Int(seconds / 86_400)) 天前"
    }
}

extension Date {
    func startOfDay(calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: self)
    }

    func adding(days: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: days, to: self) ?? self
    }
}

enum SanitizeFileName {
    static func safe(_ name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let scalars = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(scalars)
        return result.isEmpty ? "attachment" : String(result.prefix(120))
    }
}
