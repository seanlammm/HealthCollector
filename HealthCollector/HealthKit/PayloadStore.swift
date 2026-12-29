import Foundation
import SwiftData

enum PayloadWriteError: LocalizedError {
    case writeFailed(payloadID: String, message: String)

    var errorDescription: String? {
        switch self {
        case .writeFailed(let payloadID, let message):
            return "载荷 \(payloadID) 写入失败：\(message)"
        }
    }
}

struct PayloadDraft {
    let payloadID: String
    let sampleUUID: String?
    let ownerKey: String
    let kind: String
    let fileName: String
    let data: Data
    let recordCount: Int
}

final class PayloadStore {
    private let baseDirectory: URL
    private let isDemo: Bool

    init(isDemo: Bool) {
        self.isDemo = isDemo
        self.baseDirectory = isDemo ? StoragePaths.demoPayloadsDirectory : StoragePaths.payloadsDirectory
    }

    /// 测试/导出快照可注入只读载荷根目录；生产仍使用 StoragePaths。
    init(baseDirectory: URL, isDemo: Bool) {
        self.isDemo = isDemo
        self.baseDirectory = baseDirectory
    }

    func write(_ draft: PayloadDraft, context: ModelContext) throws -> SpecialPayloadEntity {
        let relativePath = "\(draft.kind)/\(draft.fileName)"
        do {
            let url = try SafePath.url(base: baseDirectory, relativePath: relativePath)
            try ProtectedFileWriter.write(draft.data, to: url)
            let entity = SpecialPayloadEntity(
                payloadID: draft.payloadID,
                sampleUUID: draft.sampleUUID,
                ownerKey: draft.ownerKey,
                kind: draft.kind,
                relativePath: relativePath,
                byteCount: draft.data.count,
                sha256: Hashing.sha256Hex(draft.data),
                recordCount: draft.recordCount,
                status: PayloadStatus.complete.rawValue,
                isDemo: isDemo
            )
            entity.attemptCount = (existingPayload(draft.payloadID, context: context)?.attemptCount ?? 0) + 1
            entity.lastAttemptAt = .now
            entity.nextRetryAt = nil
            upsertPayload(entity, context: context)
            return entity
        } catch {
            recordFailure(
                payloadID: draft.payloadID,
                sampleUUID: draft.sampleUUID,
                ownerKey: draft.ownerKey,
                kind: draft.kind,
                relativePath: relativePath,
                errorMessage: error.localizedDescription,
                context: context
            )
            throw PayloadWriteError.writeFailed(payloadID: draft.payloadID, message: error.localizedDescription)
        }
    }

    /// 把已按块写好的临时文件登记为载荷，移动后重新计算大小与哈希。
    func registerExistingFile(
        payloadID: String,
        sampleUUID: String?,
        ownerKey: String,
        kind: String,
        fileName: String,
        sourceURL: URL,
        recordCount: Int,
        context: ModelContext
    ) throws -> SpecialPayloadEntity {
        let relativePath = "\(kind)/\(fileName)"
        do {
            let destination = try SafePath.url(base: baseDirectory, relativePath: relativePath)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: sourceURL, to: destination)
            try StoragePaths.applyProtection(to: destination)
            try StoragePaths.excludeFromBackup(destination)
            let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path)
            let size = (attributes?[.size] as? Int) ?? 0
            let sha = try Hashing.sha256Hex(fileAt: destination)
            let entity = SpecialPayloadEntity(
                payloadID: payloadID,
                sampleUUID: sampleUUID,
                ownerKey: ownerKey,
                kind: kind,
                relativePath: relativePath,
                byteCount: size,
                sha256: sha,
                recordCount: recordCount,
                status: PayloadStatus.complete.rawValue,
                isDemo: isDemo
            )
            entity.attemptCount = (existingPayload(payloadID, context: context)?.attemptCount ?? 0) + 1
            entity.lastAttemptAt = .now
            entity.nextRetryAt = nil
            upsertPayload(entity, context: context)
            return entity
        } catch {
            try? FileManager.default.removeItem(at: sourceURL)
            recordFailure(
                payloadID: payloadID,
                sampleUUID: sampleUUID,
                ownerKey: ownerKey,
                kind: kind,
                relativePath: relativePath,
                errorMessage: error.localizedDescription,
                context: context
            )
            throw PayloadWriteError.writeFailed(payloadID: payloadID, message: error.localizedDescription)
        }
    }

    /// 同一 payloadID 重读时更新而不是插入重复行，保持导入/重试幂等。
    func upsertPayload(_ entity: SpecialPayloadEntity, context: ModelContext) {
        let payloadID = entity.payloadID
        if let existing = try? context.fetch(
            FetchDescriptor<SpecialPayloadEntity>(predicate: #Predicate { $0.payloadID == payloadID })
        ).first {
            existing.sampleUUID = entity.sampleUUID
            existing.ownerKey = entity.ownerKey
            existing.kind = entity.kind
            existing.relativePath = entity.relativePath
            existing.byteCount = entity.byteCount
            existing.sha256 = entity.sha256
            existing.recordCount = entity.recordCount
            existing.status = entity.status
            existing.errorMessage = entity.errorMessage
            existing.attemptCount = entity.attemptCount
            existing.lastAttemptAt = entity.lastAttemptAt
            existing.nextRetryAt = entity.nextRetryAt
            existing.updatedAt = .now
        } else {
            context.insert(entity)
        }
    }

    func recordFailure(
        payloadID: String,
        sampleUUID: String?,
        ownerKey: String,
        kind: String,
        relativePath: String,
        errorMessage: String,
        context: ModelContext
    ) {
        let existing = existingPayload(payloadID, context: context)
        let attempt = (existing?.attemptCount ?? 0) + 1
        let delay = min(pow(2.0, Double(max(0, attempt - 1))) * 60, 3600)
        let entity = SpecialPayloadEntity(
            payloadID: payloadID,
            sampleUUID: sampleUUID,
            ownerKey: ownerKey,
            kind: kind,
            relativePath: relativePath,
            status: PayloadStatus.failed.rawValue,
            errorMessage: errorMessage,
            isDemo: isDemo
        )
        entity.attemptCount = attempt
        entity.lastAttemptAt = .now
        entity.nextRetryAt = .now.addingTimeInterval(delay)
        upsertPayload(entity, context: context)
    }

    func existingPayload(_ payloadID: String, context: ModelContext) -> SpecialPayloadEntity? {
        try? context.fetch(
            FetchDescriptor<SpecialPayloadEntity>(predicate: #Predicate { $0.payloadID == payloadID })
        ).first
    }

    func remove(_ payload: SpecialPayloadEntity, context: ModelContext) {
        if let url = url(for: payload) {
            try? FileManager.default.removeItem(at: url)
        }
        context.delete(payload)
    }

    func url(for payload: SpecialPayloadEntity) -> URL? {
        try? SafePath.url(base: baseDirectory, relativePath: payload.relativePath)
    }

    func data(for payload: SpecialPayloadEntity) -> Data? {
        guard let url = url(for: payload) else { return nil }
        return try? Data(contentsOf: url)
    }
}

enum JSONValue {
    static func safe(_ value: Any) -> Any {
        switch value {
        case let value as String: return value
        case let value as Bool: return value
        case let value as NSNumber: return value
        case let value as Int: return value
        case let value as Double: return value
        case let value as Date: return ISO8601DateFormatter.healthCollectorWithFractional.string(from: value)
        case let value as Data: return value.base64EncodedString()
        case let value as URL: return value.absoluteString
        case let value as [Any]: return value.map { safe($0) }
        case let value as [String: Any]: return value.mapValues { safe($0) }
        case let value as NSUUID: return value.uuidString
        default: return String(describing: value)
        }
    }

    static func string(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    static func data(_ object: Any) throws -> Data {
        let safeObject = safe(object)
        guard JSONSerialization.isValidJSONObject(safeObject) else {
            throw ExportError.writeFailed("对象不能序列化为 JSON")
        }
        return try JSONSerialization.data(withJSONObject: safeObject, options: [.sortedKeys])
    }

    static func lines(_ records: [[String: Any]]) throws -> Data {
        var output = Data()
        for record in records {
            output.append(try JSONValue.data(record))
            output.append(0x0A)
        }
        return output
    }
}
