import Foundation
import zlib

/// 标准兼容 store（不压缩）ZIP 写入器。刻意不引入第三方依赖。
///
/// 限制：单文件与归档总大小必须小于 4 GiB；不写加密条目。导出包在 manifest 中
/// 记录每个文件的 SHA-256，Mac 端仍以清单校验为准，而不是只信 ZIP。
enum StoreZipWriter {
    struct CentralEntry {
        let name: Data
        let crc: UInt32
        let size: UInt32
        let offset: UInt32
        let modTime: UInt16
        let modDate: UInt16
    }

    static func writeDirectory(_ directory: URL, rootName: String, to zipURL: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: zipURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: zipURL.path) {
            try fileManager.removeItem(at: zipURL)
        }
        guard fileManager.createFile(atPath: zipURL.path, contents: nil) else {
            throw ExportError.writeFailed("无法创建 ZIP：\(zipURL.lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: zipURL)
        defer { try? handle.close() }

        let rootPrefix = rootName.hasSuffix("/") ? rootName : rootName + "/"
        var entries = try collectFiles(directory)
        entries.sort { $0.0 < $1.0 }
        var central: [CentralEntry] = []
        var offset: UInt32 = 0

        for (relativePath, url) in entries {
            try Task.checkCancellation()
            let name = rootPrefix + relativePath
            let nameData = Data(name.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw ExportError.writeFailed("ZIP 路径过长：\(name)")
            }
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, size >= 0, size <= Int(UInt32.max) else {
                throw ExportError.writeFailed("ZIP 文件过大或大小未知：\(relativePath)")
            }
            let crc = try crc32(fileURL: url)
            let (time, date) = dosTimestamp(Date())
            let projected = UInt64(offset) + UInt64(30 + nameData.count + size)
            guard projected <= UInt64(UInt32.max) else {
                throw ExportError.writeFailed("ZIP 超过 4 GiB 限制。")
            }
            let headerOffset = offset
            var header = Data()
            header.appendLE(UInt32(0x04034b50))
            header.appendLE(UInt16(20))
            header.appendLE(UInt16(0x0800))
            header.appendLE(UInt16(0))
            header.appendLE(time)
            header.appendLE(date)
            header.appendLE(crc)
            header.appendLE(UInt32(size))
            header.appendLE(UInt32(size))
            header.appendLE(UInt16(nameData.count))
            header.appendLE(UInt16(0))
            header.append(nameData)
            try handle.write(contentsOf: header)
            offset = offset &+ UInt32(header.count)
            try streamFile(url, to: handle)
            offset = offset &+ UInt32(size)
            central.append(
                CentralEntry(
                    name: nameData,
                    crc: crc,
                    size: UInt32(size),
                    offset: headerOffset,
                    modTime: time,
                    modDate: date
                )
            )
        }

        let centralStart = offset
        for entry in central {
            var record = Data()
            record.appendLE(UInt32(0x02014b50))
            record.appendLE(UInt16(20))
            record.appendLE(UInt16(20))
            record.appendLE(UInt16(0x0800))
            record.appendLE(UInt16(0))
            record.appendLE(entry.modTime)
            record.appendLE(entry.modDate)
            record.appendLE(entry.crc)
            record.appendLE(entry.size)
            record.appendLE(entry.size)
            record.appendLE(UInt16(entry.name.count))
            record.appendLE(UInt16(0))
            record.appendLE(UInt16(0))
            record.appendLE(UInt16(0))
            record.appendLE(UInt16(0))
            record.appendLE(UInt32(0))
            record.appendLE(entry.offset)
            record.append(entry.name)
            try handle.write(contentsOf: record)
            offset = offset &+ UInt32(record.count)
        }
        let centralSize = offset &- centralStart
        guard central.count <= Int(UInt16.max) else {
            throw ExportError.writeFailed("ZIP 条目过多。")
        }
        var end = Data()
        end.appendLE(UInt32(0x06054b50))
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(central.count))
        end.appendLE(UInt16(central.count))
        end.appendLE(centralSize)
        end.appendLE(centralStart)
        end.appendLE(UInt16(0))
        try handle.write(contentsOf: end)
        try handle.synchronize()
    }

    private static func collectFiles(_ directory: URL) throws -> [(String, URL)] {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw ExportError.writeFailed("无法枚举导出目录。")
        }
        var result: [(String, URL)] = []
        let basePath = directory.standardizedFileURL.path
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw ExportError.writeFailed("导出目录中不允许符号链接：\(url.lastPathComponent)")
            }
            guard values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(basePath + "/") else {
                throw ExportError.unsafePath(url.lastPathComponent)
            }
            result.append((String(path.dropFirst(basePath.count + 1)), url))
        }
        return result
    }

    private static func streamFile(_ url: URL, to handle: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        while true {
            // 每块独立 pool，避免 Data/FileHandle 桥接临时对象随整个 ZIP 累积。
            let outcome: (bytes: Int, eof: Bool) = try autoreleasepool {
                try Task.checkCancellation()
                let data = try input.read(upToCount: 1_048_576) ?? Data()
                if data.isEmpty { return (0, true) }
                try handle.write(contentsOf: data)
                return (data.count, false)
            }
            if outcome.eof { break }
        }
    }

    private static func crc32(fileURL: URL) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        // 每块直接使用系统 zlib 的 CRC-32；逐位 Swift 实现在 300 MB 级导出包上
        // 需要数分钟，而 ZIP 的 CRC 只是标准校验，不需要自行重写位运算。
        var crc: uLong = zlib.crc32(0, nil, 0)
        while true {
            let next: (crc: uLong, eof: Bool) = try autoreleasepool {
                try Task.checkCancellation()
                let data = try handle.read(upToCount: 1_048_576) ?? Data()
                if data.isEmpty { return (crc, true) }
                let updated = data.withUnsafeBytes { raw -> uLong in
                    guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return crc }
                    return zlib.crc32(crc, base, uInt(raw.count))
                }
                return (updated, false)
            }
            crc = next.crc
            if next.eof { break }
        }
        return UInt32(truncatingIfNeeded: crc)
    }

    private static func dosTimestamp(_ date: Date) -> (UInt16, UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, components.year ?? 1980))
        let month = max(1, min(12, components.month ?? 1))
        let day = max(1, min(31, components.day ?? 1))
        let hour = max(0, min(23, components.hour ?? 0))
        let minute = max(0, min(59, components.minute ?? 0))
        let second = max(0, min(59, components.second ?? 0))
        let time = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dateValue = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (time, dateValue)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
