import Foundation
import HealthSyncCore
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - AnyJSON

/// 保留嵌套结构、未知枚举与空值的 JSON 值，避免用字符串二次编码。
enum AnyJSON: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AnyJSON])
    case object([String: AnyJSON])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([AnyJSON].self) { self = .array(value); return }
        if let value = try? container.decode([String: AnyJSON].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 值")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    init?(jsonString: String, using decoder: JSONDecoder = JSONDecoder()) {
        guard let data = jsonString.data(using: .utf8) else { return nil }
        self = (try? decoder.decode(AnyJSON.self, from: data)) ?? .null
    }

    init(any: Any) {
        switch any {
        case is NSNull: self = .null
        case let value as Bool: self = .bool(value)
        case let value as NSNumber: self = .number(value.doubleValue)
        case let value as String: self = .string(value)
        case let value as [Any]: self = .array(value.map { AnyJSON(any: $0) })
        case let value as [String: Any]: self = .object(value.mapValues { AnyJSON(any: $0) })
        default: self = .string(String(describing: any))
        }
    }

    var displayText: String {
        switch self {
        case .null: return "—"
        case .bool(let value): return value ? "是" : "否"
        case .number(let value): return DisplayFormat.number(value, digits: 2)
        case .string(let value): return value
        case .array(let value): return "\(value.count) 项"
        case .object(let value): return value.keys.sorted().prefix(4).joined(separator: "、")
        }
    }
}

enum ExportJSON {
    /// JSONEncoder 不是 Sendable；后台流式构建使用独立实例，避免与主线程共享。
    static func makeEncoder(pretty: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(ISO8601DateFormatter.healthCollectorWithFractional.string(from: date))
        }
        return encoder
    }

    static let encoder: JSONEncoder = makeEncoder()

    static let prettyEncoder: JSONEncoder = makeEncoder(pretty: true)

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = ISO8601DateFormatter.healthCollector.date(from: string)
                ?? ISO8601DateFormatter.healthCollectorWithFractional.date(from: string)
            else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "无效 ISO8601 时间：\(string)")
            }
            return date
        }
        return decoder
    }()

    static func line<T: Encodable>(_ value: T) throws -> Data {
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        return ""
        #endif
    }
}

// MARK: - Records

enum ExportKind: String, Codable, CaseIterable, Equatable, Hashable {
    case full
    case incremental
}

enum ExportScopeMode: String, CaseIterable, Identifiable, Hashable {
    case enabledTypes
    case allLocalData

    var id: String { rawValue }
    var label: String {
        self == .enabledTypes ? "仅已启用类型" : "全部本地数据（含已停用类型）"
    }
    var detail: String {
        self == .enabledTypes
            ? "只导出当前启用的类型；停用的敏感组不会在无说明的情况下混入。"
            : "显式导出本机数据库内所有已采集类型，包括现在已停用的类型；会额外产生说明与 partial 标记。"
    }
}


enum ExportStatus: String, Codable, Equatable, Hashable {
    case completeForSelectedScope
    case partial
    case failed
}

struct ExportSourceRevisionRecord: Codable, Equatable, Sendable {
    let version: String?
    let productType: String?
    let operatingSystemVersion: String?
}

struct ExportDeviceRecord: Codable, Equatable, Sendable {
    let name: String?
    let manufacturer: String?
    let model: String?
    let hardwareVersion: String?
    let firmwareVersion: String?
    let softwareVersion: String?
}

struct ExportSampleRecord: Codable, Equatable, Sendable {
    let uuid: String
    let typeIdentifier: String
    let family: String
    let startDate: Date
    let endDate: Date
    let valueKind: String
    let rawValue: Double?
    let rawUnit: String?
    let rawCategoryCode: Int?
    let rawStringValue: String?
    let value: AnyJSON?
    let sourceName: String?
    let sourceBundleIdentifier: String?
    let sourceRevision: ExportSourceRevisionRecord?
    let device: ExportDeviceRecord?
    let metadata: AnyJSON?
    let sourceTimeZoneIdentifier: String?
    let observedAt: Date
    let environmentID: String?
    let payloadStatus: String
    let schemaVersion: Int
}

struct ExportCharacteristicRecord: Codable, Equatable, Sendable {
    let typeIdentifier: String
    let observedAt: Date
    let value: AnyJSON
    let displayValue: String
    let schemaVersion: Int
}

struct ExportRelationRecord: Codable, Equatable, Sendable {
    let parentUUID: String
    let childUUID: String
    let role: String
    let typeIdentifier: String
}

struct ExportDeletionRecord: Codable, Equatable, Sendable {
    let uuid: String
    let typeIdentifier: String
    /// HKDeletedObject 不公开系统删除时间；未知时为 null，绝不伪造。
    let deletedAt: Date?
    let deletedAtSource: String
    let observedAt: Date
    let sequence: Int

    enum CodingKeys: String, CodingKey {
        case uuid, typeIdentifier, deletedAt, deletedAtSource, observedAt, sequence
    }

    /// 合成的 Codable 会用 encodeIfPresent 省略 nil；删除时间必须显式输出 null，
    /// 让跨实现明确区分“系统时间未知”和“字段缺失”。
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(typeIdentifier, forKey: .typeIdentifier)
        try container.encode(deletedAt, forKey: .deletedAt)
        try container.encode(deletedAtSource, forKey: .deletedAtSource)
        try container.encode(observedAt, forKey: .observedAt)
        try container.encode(sequence, forKey: .sequence)
    }
}

struct ExportAnnotationRecord: Codable, Equatable, Sendable {
    let annotationID: String
    let createdAt: Date
    let occurredAt: Date
    let kind: String
    let title: String
    let note: String
    let rating: Int?
}

/// 011u：用户主动保存的自评。独立于传感器样本和系统判定；包含完整变更史，
/// 其中 judgmentLink 只可能是用户主动选择或解除的关联。
struct ExportSelfRatingRecord: Codable, Equatable, Sendable {
    let recordClass: String
    let record: SubjectiveRatingRecord

    init(_ record: SubjectiveRatingRecord) {
        self.recordClass = "userSelfRating"
        self.record = record
    }
}

/// 011j-1：用户对某条提醒回答的「当时正在睡觉」。它是独立回答，不属于五档自评；
/// 原提醒时间与回答时间分开保留，不生成压力数值，也不计入可评分完成率。
struct ExportSleepAnswerRecord: Codable, Equatable, Sendable {
    let recordClass: String
    let record: SubjectiveSleepAnswer

    init(_ answer: SubjectiveSleepAnswer) {
        self.recordClass = "userSleepAtReminder"
        self.record = answer
    }
}

/// 011u：当时已记录的状态判断。只读历史点，不因自评写入而改写；
/// 与 samples（原始事实）和 self_ratings（用户自评）分文件。
/// 011q-10：可选来源/结果/评估时刻与通知观察等追溯字段；旧记录和未知值省略（nil），
/// 不伪装成实时判定，也不推断通知送达。
struct ExportStatusJudgmentRecord: Codable, Equatable, Sendable {
    let recordClass: String
    let recordKey: String
    let asOf: Date
    let recordedAt: Date
    let status: String
    let statusDisplayName: String
    let policyVersion: String
    let ruleFingerprint: String
    // 011q-10 可选追溯字段。nil 编码时省略键，旧解码器与旧记录仍可往返。
    let source: String?
    let outcome: String?
    let evaluatedAt: Date?
    let completedAt: Date?
    let evidenceCutoff: Date?
    let evidenceCount: Int?
    let episodeEventID: String?
    let basisFingerprint: String?
    let usedSnapshot: Bool?
    let errorSummary: String?
    let notification: PhoneStatusNotificationObservation?

    init(
        recordKey: String,
        asOf: Date,
        recordedAt: Date,
        status: String,
        statusDisplayName: String,
        policyVersion: String,
        ruleFingerprint: String,
        source: String? = nil,
        outcome: String? = nil,
        evaluatedAt: Date? = nil,
        completedAt: Date? = nil,
        evidenceCutoff: Date? = nil,
        evidenceCount: Int? = nil,
        episodeEventID: String? = nil,
        basisFingerprint: String? = nil,
        usedSnapshot: Bool? = nil,
        errorSummary: String? = nil,
        notification: PhoneStatusNotificationObservation? = nil
    ) {
        self.recordClass = "recordedStatusJudgment"
        self.recordKey = recordKey
        self.asOf = asOf
        self.recordedAt = recordedAt
        self.status = status
        self.statusDisplayName = statusDisplayName
        self.policyVersion = policyVersion
        self.ruleFingerprint = ruleFingerprint
        self.source = source
        self.outcome = outcome
        self.evaluatedAt = evaluatedAt
        self.completedAt = completedAt
        self.evidenceCutoff = evidenceCutoff
        self.evidenceCount = evidenceCount
        self.episodeEventID = episodeEventID
        self.basisFingerprint = basisFingerprint
        self.usedSnapshot = usedSnapshot
        self.errorSummary = errorSummary
        self.notification = notification
    }
}

struct ExportPayloadRecord: Codable, Equatable, Sendable {
    let payloadID: String
    let sampleUUID: String?
    let ownerKey: String
    let kind: String
    let status: String
    let byteCount: Int
    let sha256: String
    let recordCount: Int
    let relativePath: String?
    let errorMessage: String?

    func replacing(status: String, errorMessage: String? = nil) -> ExportPayloadRecord {
        ExportPayloadRecord(
            payloadID: payloadID,
            sampleUUID: sampleUUID,
            ownerKey: ownerKey,
            kind: kind,
            status: status,
            byteCount: byteCount,
            sha256: sha256,
            recordCount: recordCount,
            relativePath: relativePath,
            errorMessage: errorMessage ?? self.errorMessage
        )
    }
}

struct ExportEnvironmentRecord: Codable, Equatable, Sendable {
    let environmentID: String
    let createdAt: Date
    let effectiveFrom: Date
    let iphoneModel: String
    let iosVersion: String
    let watchModel: String?
    let watchOSVersion: String?
    let region: String?
    let notes: String?
    let isUserEntered: Bool
}

struct ExportTypeCatalogRow: Codable, Equatable, Sendable {
    let key: String
    let identifier: String
    let chineseName: String
    let family: String
    let group: String
    let iosMin: String?
    let watchosMin: String?
    let watchosProhibited: Bool
    let deprecated: Bool
    let replacedBy: String?
    let unit: String?
    let aggregation: String?
    let readRoute: String
    let specialPermission: String?
    let implementationStatus: String
    let evidence: String
    let supportedByOS: Bool
    let enabled: Bool
    let authorizationRequested: Bool
    let authorizationResult: String?
    let queryStart: Date?
    let queryEnd: Date?
    let checkpointStatus: String
    let fetchedCount: Int
    let storedCount: Int
    let deletedCount: Int
    let lastSampleDate: Date?
    let lastError: String?
    let exportCount: Int
    let exportPayloadCount: Int
    let exportStatus: String
}

struct ExportDiagnostic: Codable, Equatable, Sendable {
    let code: String
    let severity: String
    let identifier: String?
    let message: String
}

struct ExportPayloadInput: Sendable {
    let record: ExportPayloadRecord
    let sourceURL: URL?
}

struct ExportInput: Sendable {
    let exportID: String
    let datasetID: String
    let kind: ExportKind
    let parentExportID: String?
    let sequence: Int
    let createdAt: Date
    let boundary: Date
    let appVersion: String
    let registryVersion: String
    let registrySHA256: String
    let environments: [ExportEnvironmentRecord]
    let samples: [ExportSampleRecord]
    let characteristics: [ExportCharacteristicRecord]
    let relations: [ExportRelationRecord]
    let deletions: [ExportDeletionRecord]
    let annotations: [ExportAnnotationRecord]
    let payloads: [ExportPayloadInput]
    let catalog: [ExportTypeCatalogRow]
    let diagnostics: [ExportDiagnostic]
    let collectionComplete: Bool
    let statusOverride: ExportStatus?
    let note: String?
    /// 派生的睡眠夜表；旧调用方不提供时为空，构建器仍会写出 0 行文件。
    var sleepNights: [SleepNightExportRecord] = []
    /// 011u：自评与当时已记录状态判断分文件输出；旧调用方为空时仍写 0 行文件。
    var selfRatings: [ExportSelfRatingRecord] = []
    var statusJudgments: [ExportStatusJudgmentRecord] = []
    var sleepAnswers: [ExportSleepAnswerRecord] = []
}

// MARK: - Manifest

struct ExportManifestFile: Codable, Equatable, Sendable {
    let path: String
    let bytes: Int
    let sha256: String
    let recordCount: Int
    let kind: String
}

struct ExportManifestCounts: Codable, Equatable, Sendable {
    let samples: Int
    let characteristics: Int
    let relations: Int
    let deletions: Int
    let annotations: Int
    let payloads: Int
    let payloadFiles: Int
    let typeCatalog: Int
    let diagnostics: Int
    let files: Int
    let bytes: Int
    /// 可选扩展；旧包没有该字段时按 0 处理。
    var sleepNights: Int? = nil
    /// 011u：用户自评（含全部变更史与可选 judgmentLink）。
    var selfRatings: Int? = nil
    /// 011u：已记录的状态判断历史点。
    var statusJudgments: Int? = nil
    /// 011j-1：当时正在睡觉的独立回答；不进入五档自评，也不进入评分完成率。
    var sleepAnswers: Int? = nil
}

struct ExportManifest: Codable, Equatable, Sendable {
    let schemaVersion: String
    let exportID: String
    let datasetID: String
    let kind: ExportKind
    let parentExportID: String?
    let sequence: Int
    let createdAt: Date
    let boundary: Date
    let appVersion: String
    let registryVersion: String
    let registrySHA256: String
    let status: ExportStatus
    let statusReasons: [String]
    let environmentIDs: [String]
    let counts: ExportManifestCounts
    let files: [ExportManifestFile]
    let note: String?
    /// 手表同步元数据；没有配对/同步时为空快照（status=idle），不伪造设备。
    var watchSync: ExportWatchSyncSnapshot = .empty
}

struct ExportBuildResult: Sendable {
    let manifest: ExportManifest
    let manifestData: Data
    let manifestSHA256: String
    let packageDirectory: URL
    let zipURL: URL
}

// MARK: - Builder

enum ExportBuilder {
    static let sampleChunkSize = 2_000

    static func build(input: ExportInput, stagingRoot: URL, zipURL: URL) throws -> ExportBuildResult {
        let fileManager = FileManager.default
        let packageName = "HealthExport_\(input.exportID)"
        let packageDirectory = stagingRoot.appendingPathComponent(packageName, isDirectory: true)
        if fileManager.fileExists(atPath: packageDirectory.path) {
            try fileManager.removeItem(at: packageDirectory)
        }
        try fileManager.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        var files: [ExportManifestFile] = []
        var reasons: [String] = []
        var payloadFileCount = 0
        var diagnostics = input.diagnostics

        if !input.collectionComplete {
            reasons.append("存在未完成、失败或未开始的已启用类型；本次不是该范围的完整快照。")
        }

        // samples，按家族/类型/时间分块。
        let grouped = Dictionary(grouping: input.samples) { "\($0.family)|\($0.typeIdentifier)" }
        for key in grouped.keys.sorted() {
            try Task.checkCancellation()
            guard let records = grouped[key] else { continue }
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let family = parts.first ?? "unknown"
            let identifier = parts.count > 1 ? parts[1] : "unknown"
            let ordered = records.sorted {
                if $0.startDate == $1.startDate { return $0.uuid < $1.uuid }
                return $0.startDate < $1.startDate
            }
            for (index, chunkStart) in stride(from: 0, to: ordered.count, by: sampleChunkSize).enumerated() {
                try Task.checkCancellation()
                let chunk = Array(ordered[chunkStart..<min(chunkStart + sampleChunkSize, ordered.count)])
                let chunkName = String(format: "%04d", index + 1)
                let path = "samples/\(sanitize(family))/\(sanitize(identifier))-\(chunkName).jsonl"
                var data = Data()
                for record in chunk { data.append(try ExportJSON.line(record)) }
                files.append(try write(data, path: path, kind: "samples", recordCount: chunk.count, to: packageDirectory))
            }
        }

        files.append(try writeJSON(input.characteristics, path: "characteristics.json", kind: "characteristics", count: input.characteristics.count, to: packageDirectory))
        files.append(try writeJSONLines(input.relations, path: "relationships.jsonl", kind: "relationships", to: packageDirectory))
        files.append(try writeJSONLines(input.deletions, path: "deletions.jsonl", kind: "deletions", to: packageDirectory))
        files.append(try writeJSONLines(input.annotations, path: "annotations.jsonl", kind: "annotations", to: packageDirectory))
        files.append(try writeJSONLines(input.sleepNights, path: "sleep_nights.jsonl", kind: "sleep_nights", to: packageDirectory))
        files.append(try writeJSONLines(input.selfRatings, path: "self_ratings.jsonl", kind: "self_ratings", to: packageDirectory))
        files.append(try writeJSONLines(input.statusJudgments, path: "status_judgments.jsonl", kind: "status_judgments", to: packageDirectory))
        files.append(try writeJSONLines(input.sleepAnswers, path: "sleep_answers.jsonl", kind: "sleep_answers", to: packageDirectory))
        files.append(try writeJSON(input.environments, path: "environments.json", kind: "environments", count: input.environments.count, to: packageDirectory))
        files.append(try writeJSON(input.catalog, path: "type_catalog.json", kind: "type_catalog", count: input.catalog.count, to: packageDirectory))
        // 载荷文件：保留相对路径、大小与 SHA-256；缺失不静默。
        var payloadRecords = input.payloads.map(\.record)
        for (index, payload) in input.payloads.enumerated() {
            try Task.checkCancellation()
            guard payload.record.status == PayloadStatusValue.complete else {
                diagnostics.append(
                    ExportDiagnostic(
                        code: "payloadNotComplete",
                        severity: payload.record.status == PayloadStatusValue.failed ? "warning" : "info",
                        identifier: payload.record.ownerKey,
                        message: "载荷 \(payload.record.kind) 状态为 \(payload.record.status)，未作为完整载荷导出。"
                    )
                )
                if payload.record.status == PayloadStatusValue.failed || payload.record.status == PayloadStatusValue.missing {
                    reasons.append("载荷 \(payload.record.kind) 未完整读取。")
                }
                continue
            }
            guard let sourceURL = payload.sourceURL,
                  fileManager.fileExists(atPath: sourceURL.path)
            else {
                diagnostics.append(
                    ExportDiagnostic(
                        code: "payloadFileMissing",
                        severity: "warning",
                        identifier: payload.record.ownerKey,
                        message: "载荷 \(payload.record.kind) 的本地文件缺失。"
                    )
                )
                reasons.append("载荷 \(payload.record.kind) 的本地文件缺失。")
                payloadRecords[index] = payload.record.replacing(
                    status: "missing",
                    errorMessage: "本地载荷文件缺失"
                )
                continue
            }
            let actualSize = (try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let actualHash = (try? Hashing.sha256Hex(fileAt: sourceURL)) ?? ""
            if payload.record.byteCount > 0 && payload.record.byteCount != actualSize {
                diagnostics.append(
                    ExportDiagnostic(
                        code: "payloadSizeMismatch",
                        severity: "warning",
                        identifier: payload.record.ownerKey,
                        message: "载荷 \(payload.record.kind) 的记录字节数与本地文件不一致。"
                    )
                )
                reasons.append("载荷 \(payload.record.kind) 的字节数不一致。")
                payloadRecords[index] = payload.record.replacing(
                    status: "partial",
                    errorMessage: "载荷字节数与数据库记录不一致"
                )
            }
            if !payload.record.sha256.isEmpty && payload.record.sha256 != actualHash {
                diagnostics.append(
                    ExportDiagnostic(
                        code: "payloadHashMismatch",
                        severity: "warning",
                        identifier: payload.record.ownerKey,
                        message: "载荷 \(payload.record.kind) 的记录哈希与本地文件不一致。"
                    )
                )
                reasons.append("载荷 \(payload.record.kind) 的哈希不一致。")
                payloadRecords[index] = payload.record.replacing(
                    status: "partial",
                    errorMessage: "载荷哈希与数据库记录不一致"
                )
            }
            let owner = sanitize(payload.record.sampleUUID ?? payload.record.ownerKey)
            let fileName = sanitize(sourceURL.lastPathComponent)
            let path = "payloads/\(sanitize(payload.record.kind))/\(owner)-\(fileName)"
            files.append(
                try copyFile(
                    sourceURL,
                    path: path,
                    kind: "payload",
                    recordCount: payload.record.recordCount,
                    expectedHash: actualHash,
                    to: packageDirectory
                )
            )
            payloadFileCount += 1
        }
        files.append(try writeJSON(payloadRecords, path: "payload_index.json", kind: "payload_index", count: payloadRecords.count, to: packageDirectory))

        // 诊断只包含状态/错误码，不含健康明细。
        let diagnosticsData = try ExportJSON.prettyEncoder.encode(DiagnosticsFile(
            schemaVersion: "1.0.0",
            generatedAt: input.createdAt,
            boundary: input.boundary,
            items: diagnostics
        ))
        files.append(
            try write(diagnosticsData, path: "diagnostics.json", kind: "diagnostics", recordCount: diagnostics.count, to: packageDirectory)
        )

        // 可选的查看辅助 CSV：只有类型计数，不含健康值。
        let csv = derivedCSV(samples: input.samples)
        files.append(
            try write(Data(csv.utf8), path: "derived_csv/type_counts.csv", kind: "derived_csv", recordCount: input.samples.count, to: packageDirectory)
        )

        let readme = readmeText(input: input)
        files.append(
            try write(Data(readme.utf8), path: "README.txt", kind: "readme", recordCount: 0, to: packageDirectory)
        )

        let status: ExportStatus
        if let override = input.statusOverride {
            status = override
        } else if !reasons.isEmpty {
            status = .partial
        } else {
            status = .completeForSelectedScope
        }
        if status != .completeForSelectedScope && reasons.isEmpty {
            reasons.append("导出被调用方标记为 \(status.rawValue)。")
        }

        let counts = ExportManifestCounts(
            samples: input.samples.count,
            characteristics: input.characteristics.count,
            relations: input.relations.count,
            deletions: input.deletions.count,
            annotations: input.annotations.count,
            payloads: input.payloads.count,
            payloadFiles: payloadFileCount,
            typeCatalog: input.catalog.count,
            diagnostics: diagnostics.count,
            files: files.count,
            bytes: files.reduce(0) { $0 + $1.bytes },
            sleepNights: input.sleepNights.count,
            selfRatings: input.selfRatings.count,
            statusJudgments: input.statusJudgments.count,
            sleepAnswers: input.sleepAnswers.count
        )
        let manifest = ExportManifest(
            schemaVersion: "1.0.0",
            exportID: input.exportID,
            datasetID: input.datasetID,
            kind: input.kind,
            parentExportID: input.parentExportID,
            sequence: input.sequence,
            createdAt: input.createdAt,
            boundary: input.boundary,
            appVersion: input.appVersion,
            registryVersion: input.registryVersion,
            registrySHA256: input.registrySHA256,
            status: status,
            statusReasons: reasons,
            environmentIDs: input.environments.map(\.environmentID),
            counts: counts,
            files: files.sorted { $0.path < $1.path },
            note: input.note
        )
        let manifestData = try ExportJSON.prettyEncoder.encode(manifest)
        try writeUnregistered(manifestData, path: "manifest.json", to: packageDirectory)

        // store 模式 ZIP（标准兼容；不使用第三方依赖，不用加密）。
        try StoreZipWriter.writeDirectory(
            packageDirectory,
            rootName: packageName,
            to: zipURL
        )
        return ExportBuildResult(
            manifest: manifest,
            manifestData: manifestData,
            manifestSHA256: ExportJSON.sha256Hex(manifestData),
            packageDirectory: packageDirectory,
            zipURL: zipURL
        )
    }

    // MARK: helpers

    static func sanitize(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let scalars = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(scalars)
        return result.isEmpty ? "unknown" : result
    }

    private static func writeJSON<T: Encodable>(_ value: T, path: String, kind: String, count: Int, to base: URL) throws -> ExportManifestFile {
        let data = try ExportJSON.prettyEncoder.encode(value)
        return try write(data, path: path, kind: kind, recordCount: count, to: base)
    }

    private static func writeJSONLines<T: Encodable>(_ values: [T], path: String, kind: String, to base: URL) throws -> ExportManifestFile {
        var data = Data()
        for value in values { data.append(try ExportJSON.line(value)) }
        return try write(data, path: path, kind: kind, recordCount: values.count, to: base)
    }

    private static func write(_ data: Data, path: String, kind: String, recordCount: Int, to base: URL) throws -> ExportManifestFile {
        let url = try SafePath.url(base: base, relativePath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return ExportManifestFile(
            path: path,
            bytes: data.count,
            sha256: ExportJSON.sha256Hex(data),
            recordCount: recordCount,
            kind: kind
        )
    }

    private static func copyFile(
        _ source: URL,
        path: String,
        kind: String,
        recordCount: Int,
        expectedHash: String,
        to base: URL
    ) throws -> ExportManifestFile {
        let destination = try SafePath.url(base: base, relativePath: path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw ExportError.writeFailed("无法创建载荷文件：\(path)")
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        defer {
            try? input.close()
            try? output.close()
        }
        var written = 0
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
            written += chunk.count
        }
        try output.synchronize()
        return ExportManifestFile(
            path: path,
            bytes: written,
            sha256: expectedHash,
            recordCount: recordCount,
            kind: kind
        )
    }

    private static func writeUnregistered(_ data: Data, path: String, to base: URL) throws {
        let url = try SafePath.url(base: base, relativePath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private static func derivedCSV(samples: [ExportSampleRecord]) -> String {
        let counts = Dictionary(grouping: samples, by: { "\($0.family)|\($0.typeIdentifier)" })
            .mapValues(\.count)
            .sorted { $0.key < $1.key }
        var lines = ["family,type_identifier,exported_record_count"]
        for (key, count) in counts {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            lines.append("\(csvEscape(parts.first ?? "")),\(csvEscape(parts.count > 1 ? parts[1] : "")),\(count)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    private static func readmeText(input: ExportInput) -> String {
        """
        健康全量采集导出包
        ==================

        导出 ID：\(input.exportID)
        数据集 ID：\(input.datasetID)
        包类型：\(input.kind.rawValue)（\(input.kind == .full ? "完整快照" : "增量快照")）
        父包 ID：\(input.parentExportID ?? "无")
        序号：\(input.sequence)
        生成时间：\(ISO8601DateFormatter.healthCollector.string(from: input.createdAt))
        固定导出边界：\(ISO8601DateFormatter.healthCollector.string(from: input.boundary))
        schemaVersion：1.0.0
        App 版本：\(input.appVersion)
        注册表版本：\(input.registryVersion)
        注册表 SHA-256：\(input.registrySHA256)

        权威格式
        --------
        manifest.json 登记每个文件的相对路径、字节数、SHA-256、记录数。
        samples/*.jsonl、characteristics.json、relationships.jsonl、deletions.jsonl、
        annotations.jsonl、payload_index.json 与 payloads/ 是权威数据。
        sleep_nights.jsonl 是按规则从睡眠原始样本派生的夜表，不替代 samples/；
        它只包含有主来源睡眠样本的完整夜，缺测与记录中的今夜不写入。
        self_ratings.jsonl 是用户主动保存的五档自评、因素、时间与修改/撤销史；
        可选 judgmentLink 仅由用户主动选择关联，不自动归因，也不改写传感器事实。
        可选 promptEventID、promptIntentID、originalReminderAt 只在首次保存评分时写入，
        表示所回答的具体待评事件、已生成的具体通知与原定提醒；旧记录或未知时为 null 或省略该键，
        不补造、不把下一次催评时间当原提醒，也不表示通知已送达。编辑不改变首次关联。
        sleep_answers.jsonl 的可选 originalReminderAt、promptEventID、promptIntentID 同样只在首次回答时写入；
        未知与旧记录为 null 或省略该键，旧格式缺少 originalReminderAt 时不再把旧 reminderAt 视为可核原提醒。
        status_judgments.jsonl 是当时已记录的状态判断只读历史，不新增判定，也不回填提醒/作答关联或推断送达。
        011q-10 可选追溯字段：source（realtime_assessment / snapshot_recompute / legacy_snapshot）、
        outcome（completed / failed / cancelled / timed_out / legacy）、evaluatedAt、completedAt、evidenceCutoff、
        evidenceCount、episodeEventID、basisFingerprint、usedSnapshot、errorSummary 与 notification。
        旧记录或未知值省略这些键（不写 null）；无载荷的旧行不写 source/outcome，不得当作实时判定。
        只有 realtime_assessment 是实时来源，snapshot_recompute 是事后快照复算；失败/取消/超时的 status 为 unavailable、
        没有判定结论（显示名如「无判定（失败）」）。notification 的 deliveryState/systemExecutionState=unknown 表示未观测，不代表已送达。
        derived_csv/ 只用于查看，不能替代 JSON/JSONL。
        CSV 不包含嵌套字段、未知枚举或完整精度。

        读取与计数
        ----------
        每个 JSONL 文件一行一条记录；samples 按类型分块（最多 \(sampleChunkSize) 行/块）。
        空结果不代表用户拒绝授权，也不代表硬件不支持。
        数值记录同时保留原始值、单位、单位来源、时间和可用的源时区；没有唯一原始显示单位时，
        使用 HealthKit 公开的 preferred/compatible unit，并记录 unitSource=preferredUnit。
        分类记录保留原始编码与标签，不把编码当作连续数值。

        特殊载荷
        --------
        ECG、心搏、路线、临床 FHIR、CDA、可验证凭证等载荷按文件保存；payload_index.json
        和 manifest 记录状态。status 为 partial 或 failed 时，不应把该包当作完整快照。
        Mac 端必须先运行 validate_export.py，再运行 import_export.py；分享完成不等于 Mac 已校验。

        隐私
        ----
        包内可能包含敏感健康数据。只通过用户主动选择的 AirDrop 或数据线传输；
        不要上传到网络服务；不要把包提交到 Git。
        """
    }
}

struct DiagnosticsFile: Codable {
    let schemaVersion: String
    let generatedAt: Date
    let boundary: Date
    let items: [ExportDiagnostic]
}

enum PayloadStatusValue {
    static let complete = "complete"
    static let failed = "failed"
    static let missing = "missing"
    static let notFetched = "notFetched"
    static let partial = "partial"
    static let onDemandOnly = "onDemandOnly"
}
