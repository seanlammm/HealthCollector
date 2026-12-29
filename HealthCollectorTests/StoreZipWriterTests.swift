import XCTest
import zlib
@testable import HealthCollector

final class StoreZipWriterTests: XCTestCase {
    private struct Entry {
        let name: String
        let crc: UInt32
        let payload: Data
        let flags: UInt16
        let method: UInt16
    }

    private func u16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func u32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    /// 独立读取 EOCD → central directory → local header 并核对偏移与长度。
    private func parseStoreArchive(_ data: Data) throws -> [Entry] {
        let count = data.count
        guard count >= 22, u32(data, count - 22) == 0x06054b50 else {
            throw NSError(domain: "StoreZipWriterTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少 ZIP EOCD 或尾部注释不为空"])
        }
        let total = Int(u16(data, count - 12))
        let centralSize = Int(u32(data, count - 10))
        let centralStart = Int(u32(data, count - 6))
        XCTAssertEqual(total, Int(u16(data, count - 14)))
        XCTAssertEqual(centralStart + centralSize, count - 22)
        XCTAssertLessThanOrEqual(centralStart, count)
        var result: [Entry] = []
        var cursor = centralStart
        for _ in 0..<total {
            guard cursor + 46 <= count, u32(data, cursor) == 0x02014b50 else {
                throw NSError(domain: "StoreZipWriterTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "central directory 记录无效"])
            }
            let flags = u16(data, cursor + 8)
            let method = u16(data, cursor + 10)
            let crc = u32(data, cursor + 16)
            let storedSize = Int(u32(data, cursor + 20))
            let size = Int(u32(data, cursor + 24))
            let nameLength = Int(u16(data, cursor + 28))
            let extraLength = Int(u16(data, cursor + 30))
            let commentLength = Int(u16(data, cursor + 32))
            let localOffset = Int(u32(data, cursor + 42))
            let nameStart = cursor + 46
            guard nameStart + nameLength <= count, extraLength == 0, commentLength == 0 else {
                throw NSError(domain: "StoreZipWriterTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "central directory 名称字段无效"])
            }
            let nameData = data.subdata(in: nameStart..<(nameStart + nameLength))
            guard let name = String(data: nameData, encoding: .utf8),
                  localOffset + 30 <= count, u32(data, localOffset) == 0x04034b50 else {
                throw NSError(domain: "StoreZipWriterTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "local header 无效"])
            }
            let localFlags = u16(data, localOffset + 6)
            let localMethod = u16(data, localOffset + 8)
            let localCRC = u32(data, localOffset + 14)
            let localSize = Int(u32(data, localOffset + 18))
            let localNameLength = Int(u16(data, localOffset + 26))
            let localExtraLength = Int(u16(data, localOffset + 28))
            let localNameData = data.subdata(in: (localOffset + 30)..<(localOffset + 30 + localNameLength))
            let payloadStart = localOffset + 30 + localNameLength + localExtraLength
            guard flags == localFlags, method == localMethod, crc == localCRC,
                  storedSize == localSize, size == storedSize, localNameData == nameData,
                  payloadStart + size <= count else {
                throw NSError(domain: "StoreZipWriterTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "local header 与 central directory 不一致"])
            }
            result.append(Entry(
                name: name,
                crc: crc,
                payload: data.subdata(in: payloadStart..<(payloadStart + size)),
                flags: flags,
                method: method
            ))
            cursor = nameStart + nameLength + extraLength + commentLength
        }
        XCTAssertEqual(cursor, centralStart + centralSize)
        return result
    }

    func testCRC32StandardVectorAndUTF8StoreEntryMatchIndependentUnzipFixture() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zip-vector-\(UUID().uuidString)", isDirectory: true)
        let package = root.appendingPathComponent("package", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("123456789".utf8)
        try bytes.write(to: package.appendingPathComponent("向量.txt"))
        let zip = root.appendingPathComponent("package.zip")
        try StoreZipWriter.writeDirectory(package, rootName: "导出包", to: zip)
        let entries = try parseStoreArchive(try Data(contentsOf: zip))
        XCTAssertEqual(entries.map(\.name), ["导出包/向量.txt"])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.crc, 0xCBF43926, "ZIP 必须写入标准 CRC-32 向量（123456789）")
        XCTAssertEqual(entry.method, 0)
        XCTAssertNotEqual(entry.flags & 0x0800, 0, "UTF-8 路径必须设置语言编码标志")
        XCTAssertEqual(entry.payload, bytes)
    }

    func testMultiChunkEmptyBinaryAndSortedEntriesRoundTripWithOneShotCRC() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zip-multi-\(UUID().uuidString)", isDirectory: true)
        let package = root.appendingPathComponent("package", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var generator: UInt32 = 0x12345678
        var large = Data(count: 2_500_000)
        for index in large.startIndex..<large.endIndex {
            generator ^= generator << 13
            generator ^= generator >> 17
            generator ^= generator << 5
            large[index] = UInt8(truncatingIfNeeded: generator)
        }
        let files: [(String, Data)] = [
            ("a-empty.json", Data()),
            ("b-large.bin", large),
            ("nested/c-tail.txt", Data("尾部\0字节\n".utf8)),
        ]
        for (path, data) in files {
            let url = package.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let zip = root.appendingPathComponent("package.zip")
        try StoreZipWriter.writeDirectory(package, rootName: "root", to: zip)
        let entries = try parseStoreArchive(try Data(contentsOf: zip))
        XCTAssertEqual(entries.map(\.name), files.map { "root/" + $0.0 }.sorted())
        for (path, expectedData) in files {
            let entry = try XCTUnwrap(entries.first { $0.name == "root/" + path })
            XCTAssertEqual(entry.payload, expectedData, path)
            let expectedCRC: uLong = expectedData.withUnsafeBytes { raw in
                let base = raw.bindMemory(to: Bytef.self).baseAddress
                return zlib.crc32(0, base, uInt(raw.count))
            }
            XCTAssertEqual(entry.crc, UInt32(expectedCRC), path)
            XCTAssertEqual(entry.method, 0, path)
            XCTAssertEqual(entry.flags & 0x0800, 0x0800, path)
            XCTAssertEqual(entry.payload.count, expectedData.count, path)
        }
    }
}
