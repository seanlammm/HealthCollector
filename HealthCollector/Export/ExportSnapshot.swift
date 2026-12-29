import Foundation
import SwiftData
import HealthSyncCore

/// 生产导出使用的冻结计划。只包含值类型；不携带任何 SwiftData 实体或上下文。
/// 导出锁持有期间由 ExportSnapshotBuilder 分批读取并写入文件型快照。
struct ExportIncludedType: Sendable, Equatable {
    let identifier: String
    let family: String
}

/// 类型台账的值快照；只保留 catalog 行需要的字段，数量上限为注册表条目数。
struct ExportTypeStateSnapshot: Sendable, Equatable {
    let identifier: String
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
}

/// catalog 的不可变种子；样本/载荷计数与导出状态在流式扫描结束后补齐。
struct ExportCatalogSeed: Sendable, Equatable {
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
}

struct ExportSnapshotPlan: Sendable {
    let exportID: String
    let datasetID: String
    let kind: ExportKind
    let parentExportID: String?
    let sequence: Int
    let createdAt: Date
    let boundary: Date
    let previousBoundary: Date?
    let scopeMode: ExportScopeMode
    let appVersion: String
    let registryVersion: String
    let registrySHA256: String
    let includedTypes: [ExportIncludedType]
    let catalogSeeds: [ExportCatalogSeed]
    let environments: [ExportEnvironmentRecord]
    let baseDiagnostics: [ExportDiagnostic]
    let collectionComplete: Bool
    let note: String?
    let payloadRoot: URL
    let batchSize: Int
    let sampleChunkSize: Int
    /// 计划阶段（导出开始时）冻结的手表同步状态；为空快照表示没有手表同步元数据。
    var watchSync: ExportWatchSyncSnapshot = .empty
}

struct ExportSnapshotStats: Sendable, Equatable {
    var batchCount = 0
    var maxBatchSize = 0
    var sampleRows = 0
    var characteristicRowsScanned = 0
    var relationRowsScanned = 0
    var deletionRowsScanned = 0
    var annotationRowsScanned = 0
    var payloadRowsScanned = 0
    var payloadRowsExported = 0
    var payloadFilesCopied = 0
    var orphanPayloadsRemoved = 0
    var createdFiles = 0
}

struct ExportSnapshotReport: Sendable {
    let manifest: ExportManifest
    let stats: ExportSnapshotStats
}

enum ExportSnapshotLayout {
    static let metadataName = "snapshot.json"
    static let contentName = "frozen"

    static func metadataURL(in stagingRoot: URL) -> URL {
        stagingRoot.appendingPathComponent(metadataName)
    }

    static func contentDirectory(in stagingRoot: URL) -> URL {
        stagingRoot.appendingPathComponent(contentName, isDirectory: true)
    }
}

/// 流式写入文件并同步计算 SHA-256/字节数；不会把整个文件内容留在内存。
final class SnapshotFileWriter {
    let relativePath: String
    let kind: String
    private let output: SnapshotOutput
    private let url: URL
    private let handle: FileHandle
    private let encoder: JSONEncoder
    private var hasher = Hashing.SHA256Accumulator()
    private(set) var bytes = 0
    private(set) var recordCount = 0
    private var closed = false

    fileprivate init(output: SnapshotOutput, path: String, kind: String) throws {
        self.output = output
        self.relativePath = path
        self.kind = kind
        self.url = try SafePath.url(base: output.root, relativePath: path)
        self.encoder = ExportJSON.makeEncoder()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw ExportError.writeFailed("无法创建快照文件：\(path)")
        }
        self.handle = try FileHandle(forWritingTo: url)
    }

    deinit {
        if !closed { try? handle.close() }
    }

    func write(_ data: Data) throws {
        guard !closed else { throw ExportError.writeFailed("快照文件已关闭：\(relativePath)") }
        try handle.write(contentsOf: data)
        hasher.update(data)
        bytes += data.count
    }

    func writeJSONLine<T: Encodable>(_ value: T) throws {
        var data = try encoder.encode(value)
        data.append(0x0A)
        try write(data)
        recordCount += 1
    }

    func writeJSONItem<T: Encodable>(_ value: T, first: Bool) throws {
        if !first { try write(Data(",".utf8)) }
        try write(try encoder.encode(value))
        recordCount += 1
    }

    /// 顶层对象中已经手工写好的字段（如 diagnostics 的 items），仍需计入记录数。
    func noteRecord() throws {
        guard !closed else { throw ExportError.writeFailed("快照文件已关闭：\(relativePath)") }
        recordCount += 1
    }

    func finish() throws -> ExportManifestFile {
        guard !closed else { throw ExportError.writeFailed("快照文件重复关闭：\(relativePath)") }
        try handle.synchronize()
        try handle.close()
        closed = true
        return ExportManifestFile(
            path: relativePath,
            bytes: bytes,
            sha256: hasher.finalizeHex(),
            recordCount: recordCount,
            kind: kind
        )
    }
}

/// 只写文件、不持有实体。files 数量与导出文件数同阶，不随样本数增长。
final class SnapshotOutput {
    let root: URL
    private(set) var files: [ExportManifestFile] = []

    init(root: URL) throws {
        self.root = root
        let fm = FileManager.default
        if fm.fileExists(atPath: root.path) {
            try fm.removeItem(at: root)
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func begin(path: String, kind: String) throws -> SnapshotFileWriter {
        try SnapshotFileWriter(output: self, path: path, kind: kind)
    }

    @discardableResult
    func finish(_ writer: SnapshotFileWriter) throws -> ExportManifestFile {
        let file = try writer.finish()
        files.append(file)
        return file
    }

    @discardableResult
    func write(_ data: Data, path: String, kind: String, recordCount: Int) throws -> ExportManifestFile {
        let url = try SafePath.url(base: root, relativePath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        let file = ExportManifestFile(
            path: path,
            bytes: data.count,
            sha256: Hashing.sha256Hex(data),
            recordCount: recordCount,
            kind: kind
        )
        files.append(file)
        return file
    }

    @discardableResult
    func writeJSON<T: Encodable>(_ value: T, path: String, kind: String, count: Int) throws -> ExportManifestFile {
        let encoder = ExportJSON.makeEncoder()
        return try write(try encoder.encode(value), path: path, kind: kind, recordCount: count)
    }

    @discardableResult
    func writeJSONArray<T: Encodable>(_ values: [T], path: String, kind: String) throws -> ExportManifestFile {
        let writer = try begin(path: path, kind: kind)
        try writer.write(Data("[\n".utf8))
        var first = true
        for value in values {
            try writer.writeJSONItem(value, first: first)
            first = false
        }
        try writer.write(Data("\n]\n".utf8))
        return try finish(writer)
    }

    /// 复制载荷并流式计算实际大小/哈希。返回的 manifest 文件使用实际值，
    /// 与数据库记录不一致时由调用方把载荷行标为 partial。
    @discardableResult
    func copyAndHash(
        source: URL,
        path: String,
        kind: String,
        recordCount: Int
    ) throws -> (file: ExportManifestFile, bytes: Int, sha256: String) {
        let destination = try SafePath.url(base: root, relativePath: path)
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw ExportError.writeFailed("无法创建载荷副本：\(path)")
        }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: destination)
        var hasher = Hashing.SHA256Accumulator()
        var written = 0
        defer {
            try? input.close()
            try? output.close()
        }
        while true {
            // 每 1 MiB 一个 pool：FileHandle/Data/哈希桥接临时对象随块释放。
            let outcome: (bytes: Int, eof: Bool) = try autoreleasepool {
                let chunk = try input.read(upToCount: 1_048_576) ?? Data()
                if chunk.isEmpty { return (0, true) }
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
                hasher.update(chunk)
                return (chunk.count, false)
            }
            if outcome.eof { break }
            written += outcome.bytes
        }
        try output.synchronize()
        let hash = hasher.finalizeHex()
        let file = ExportManifestFile(
            path: path,
            bytes: written,
            sha256: hash,
            recordCount: recordCount,
            kind: kind
        )
        files.append(file)
        return (file, written, hash)
    }
}

enum ExportSnapshotBuilder {
    static let defaultBatchSize = 500
    static let sampleChunkSize = 2_000

    static func build(
        plan: ExportSnapshotPlan,
        container: ModelContainer,
        stagingRoot: URL,
        cancellationCheck: () -> Bool = { Task.isCancelled }
    ) throws -> ExportSnapshotReport {
        try checkCancellation(cancellationCheck)
        let content = ExportSnapshotLayout.contentDirectory(in: stagingRoot)
        let output = try SnapshotOutput(root: content)
        let includedIdentifiers = Set(plan.includedTypes.map(\.identifier))
        let payloadStore = PayloadStore(baseDirectory: plan.payloadRoot, isDemo: false)
        var stats = ExportSnapshotStats()

        let diagnosticsWriter = try output.begin(path: "diagnostics.json", kind: "diagnostics")
        let diagnosticsEncoder = ExportJSON.makeEncoder()
        var diagnosticsPrefix = Data()
        diagnosticsPrefix.append(Data("{\"schemaVersion\":".utf8))
        diagnosticsPrefix.append(try diagnosticsEncoder.encode(DataContract.exportSchemaVersion))
        diagnosticsPrefix.append(Data(",\"generatedAt\":".utf8))
        diagnosticsPrefix.append(try diagnosticsEncoder.encode(plan.createdAt))
        diagnosticsPrefix.append(Data(",\"boundary\":".utf8))
        diagnosticsPrefix.append(try diagnosticsEncoder.encode(plan.boundary))
        diagnosticsPrefix.append(Data(",\"items\":[\n".utf8))
        try diagnosticsWriter.write(diagnosticsPrefix)
        var firstDiagnostic = true
        let appendDiagnostic: (ExportDiagnostic) throws -> Void = { diagnostic in
            if !firstDiagnostic { try diagnosticsWriter.write(Data(",\n".utf8)) }
            try diagnosticsWriter.write(try diagnosticsEncoder.encode(diagnostic))
            try diagnosticsWriter.noteRecord()
            firstDiagnostic = false
        }
        for diagnostic in plan.baseDiagnostics {
            try appendDiagnostic(diagnostic)
        }

        var sampleCountsByType: [String: Int] = [:]
        var sampleCountsByFamilyAndType: [String: Int] = [:]
        var incompletePayloadSamples = 0
        // 011u：自评/判断文件读取失败时仍尽量保留已完成的行，但包不能标成完整。
        var unavailableReasons: [String] = []

        // 样本：按类型分页。SwiftData 的 SortDescriptor 在真机数据上并不保证
        // 同 startDate 的记录再按 UUID 排序（实测按数据库内部顺序返回），
        // 因此不能用 (startDate, uuid) 做 keyset 游标，否则真机会重复或漏行。
        // 这里改为按 startDate 单键分页：每页中除最后一组外都是完整日期组；
        // 最后一组可能被 fetchLimit 截断，就整组重取，再在内存里按
        // (startDate, uuid) 排序后写出。UUID 排序只依赖内存，游标只用到日期。
        // 同一日期的样本数通常很小；极端同秒数据会整组驻留，这是明确取舍。
        // fetch→DTO→JSON 编码→写文件仍放进同一个 autoreleasepool：NSDate、
        // ISO8601/JSONEncoder/NSString 等桥接临时对象在每批结束时释放。
        for included in plan.includedTypes.sorted(by: {
            ($0.family, $0.identifier) < ($1.family, $1.identifier)
        }) {
            try checkCancellation(cancellationCheck)
            var cursorDate: Date?
            var lastKey: (Date, String)?
            var writer: SnapshotFileWriter?
            var chunkIndex = 0
            var chunkCount = 0

            while true {
                try checkCancellation(cancellationCheck)
                let outcome: (rows: Int, pageRows: Int, lastKey: (Date, String)?, lastDate: Date?)
                    = try autoreleasepool {
                    let descriptor = sampleDescriptor(for: included, plan: plan, after: cursorDate)
                    let context = ModelContext(container)
                    var pageDescriptor = descriptor
                    pageDescriptor.fetchLimit = plan.batchSize
                    let page = try context.fetch(pageDescriptor)
                    guard let lastDate = page.last?.startDate else { return (0, 0, nil, nil) }

                    let rows: [SampleEntity]
                    if page.count >= plan.batchSize {
                        // fetchLimit 可能截断最后一组；整组重取保证该组不重不漏。
                        let earlier = page.filter { $0.startDate < lastDate }
                        let groupDescriptor = sampleDateGroupDescriptor(
                            for: included,
                            plan: plan,
                            startDate: lastDate
                        )
                        rows = earlier + (try context.fetch(groupDescriptor))
                    } else {
                        // 不足一页说明查询已到末尾，最末日期组也是完整的。
                        rows = page
                    }

                    let decoder = JSONDecoder()
                    var records: [ExportSampleRecord] = rows.map { entity in
                        sampleRecord(from: entity, decoder: decoder)
                    }
                    records.sort { lhs, rhs in
                        if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
                        return lhs.uuid < rhs.uuid
                    }

                    var pageLastKey = lastKey
                    for record in records {
                        if let pageLastKey {
                            guard record.startDate > pageLastKey.0
                                || (record.startDate == pageLastKey.0 && record.uuid > pageLastKey.1)
                            else {
                                throw ExportError.incomplete("样本分页顺序不稳定，检测到重复或逆序 UUID：\(record.uuid)")
                            }
                        }
                        pageLastKey = (record.startDate, record.uuid)
                        if writer == nil {
                            let family = records.first?.family ?? included.family
                            let path = "samples/\(ExportBuilder.sanitize(family))/"
                                + "\(ExportBuilder.sanitize(included.identifier))-\(String(format: "%04d", chunkIndex + 1)).jsonl"
                            writer = try output.begin(path: path, kind: "samples")
                        }
                        try writer?.writeJSONLine(record)
                        chunkCount += 1
                        if chunkCount >= plan.sampleChunkSize {
                            if let writer { try output.finish(writer) }
                            writer = nil
                            chunkCount = 0
                            chunkIndex += 1
                        }
                        sampleCountsByType[record.typeIdentifier, default: 0] += 1
                        sampleCountsByFamilyAndType["\(record.family)|\(record.typeIdentifier)", default: 0] += 1
                        if incompletePayloadStatuses.contains(record.payloadStatus) {
                            incompletePayloadSamples += 1
                        }
                    }
                    return (records.count, page.count, pageLastKey, lastDate)
                }
                if outcome.rows == 0 { break }
                stats.batchCount += 1
                stats.maxBatchSize = max(stats.maxBatchSize, outcome.pageRows)
                stats.sampleRows += outcome.rows
                lastKey = outcome.lastKey
                cursorDate = outcome.lastDate
                if outcome.pageRows < plan.batchSize { break }
            }
            if let writer { try output.finish(writer) }
        }

        if incompletePayloadSamples > 0 {
            try appendDiagnostic(ExportDiagnostic(
                code: "samplePayloadIncomplete",
                severity: "warning",
                identifier: nil,
                message: "\(incompletePayloadSamples) 条记录存在未完整读取的载荷或单位。"
            ))
        }

        // 特征快照：分页扫描后按包含范围过滤；只保留值类型数组。
        let characteristicWriter = try output.begin(path: "characteristics.json", kind: "characteristics")
        try characteristicWriter.write(Data("[\n".utf8))
        var firstCharacteristic = true
        var characteristicCount = 0
        var characteristicOffset = 0
        while true {
            try checkCancellation(cancellationCheck)
            let scanned: (rows: Int, written: Int) = try autoreleasepool {
                let context = ModelContext(container)
                var descriptor = characteristicDescriptor(plan: plan)
                descriptor.fetchOffset = characteristicOffset
                descriptor.fetchLimit = plan.batchSize
                let entities = try context.fetch(descriptor)
                guard !entities.isEmpty else { return (0, 0) }
                // 过滤可能让整页为空，但仍使用原始扫描数推进 offset。
                let decoder = JSONDecoder()
                let records = entities.compactMap { entity -> ExportCharacteristicRecord? in
                    guard includedIdentifiers.contains(entity.typeIdentifier) else { return nil }
                    return ExportCharacteristicRecord(
                        typeIdentifier: entity.typeIdentifier,
                        observedAt: entity.observedAt,
                        value: AnyJSON(jsonString: entity.valueJSON, using: decoder) ?? .null,
                        displayValue: entity.displayValue,
                        schemaVersion: entity.schemaVersion
                    )
                }
                for record in records {
                    try characteristicWriter.writeJSONItem(record, first: firstCharacteristic)
                    firstCharacteristic = false
                }
                return (entities.count, records.count)
            }
            if scanned.rows == 0 { break }
            stats.batchCount += 1
            stats.maxBatchSize = max(stats.maxBatchSize, scanned.rows)
            stats.characteristicRowsScanned += scanned.rows
            characteristicCount += scanned.written
            characteristicOffset += scanned.rows
            if scanned.rows < plan.batchSize { break }
        }
        try characteristicWriter.write(Data("\n]\n".utf8))
        try output.finish(characteristicWriter)

        // 关系：批量取端点 membership，按页做有界 UUID 集合判断，不保留全库字典。
        let relationWriter = try output.begin(path: "relationships.jsonl", kind: "relationships")
        var relationCount = 0
        var relationOffset = 0
        while true {
            try checkCancellation(cancellationCheck)
            let scanned: (rows: Int, written: Int) = try autoreleasepool {
                let context = ModelContext(container)
                var descriptor = relationDescriptor()
                descriptor.fetchOffset = relationOffset
                descriptor.fetchLimit = plan.batchSize
                let entities = try context.fetch(descriptor)
                guard !entities.isEmpty else { return (0, 0) }
                var endpointIDs = Set<String>()
                for entity in entities {
                    endpointIDs.insert(entity.parentUUID)
                    endpointIDs.insert(entity.childUUID)
                }
                let membership = try sampleMembership(
                    context: context,
                    uuids: endpointIDs,
                    plan: plan,
                    includedIdentifiers: includedIdentifiers
                )
                var written = 0
                for entity in entities {
                    let parentSelected = membership.selected.contains(entity.parentUUID)
                    let childSelected = membership.selected.contains(entity.childUUID)
                    let include: Bool
                    if plan.kind == .full || plan.scopeMode == .enabledTypes {
                        include = parentSelected && childSelected
                    } else {
                        include = (parentSelected || childSelected)
                            && membership.existing.contains(entity.parentUUID)
                            && membership.existing.contains(entity.childUUID)
                    }
                    guard include else { continue }
                    try relationWriter.writeJSONLine(ExportRelationRecord(
                        parentUUID: entity.parentUUID,
                        childUUID: entity.childUUID,
                        role: entity.role,
                        typeIdentifier: entity.typeIdentifier
                    ))
                    written += 1
                }
                return (entities.count, written)
            }
            if scanned.rows == 0 { break }
            stats.batchCount += 1
            stats.maxBatchSize = max(stats.maxBatchSize, scanned.rows)
            stats.relationRowsScanned += scanned.rows
            relationCount += scanned.written
            relationOffset += scanned.rows
            if scanned.rows < plan.batchSize { break }
        }
        try output.finish(relationWriter)

        // 删除墓碑。
        let deletionWriter = try output.begin(path: "deletions.jsonl", kind: "deletions")
        var deletionCount = 0
        var deletionOffset = 0
        while true {
            try checkCancellation(cancellationCheck)
            let scanned: (rows: Int, written: Int) = try autoreleasepool {
                let context = ModelContext(container)
                var descriptor = deletionDescriptor(plan: plan)
                descriptor.fetchOffset = deletionOffset
                descriptor.fetchLimit = plan.batchSize
                let entities = try context.fetch(descriptor)
                guard !entities.isEmpty else { return (0, 0) }
                var written = 0
                for entity in entities {
                    guard includedIdentifiers.contains(entity.typeIdentifier) else { continue }
                    try deletionWriter.writeJSONLine(ExportDeletionRecord(
                        uuid: entity.uuid,
                        typeIdentifier: entity.typeIdentifier,
                        deletedAt: entity.deletedAt,
                        deletedAtSource: entity.deletedAtSource,
                        observedAt: entity.observedAt,
                        sequence: entity.sequence
                    ))
                    written += 1
                }
                return (entities.count, written)
            }
            if scanned.rows == 0 { break }
            stats.batchCount += 1
            stats.maxBatchSize = max(stats.maxBatchSize, scanned.rows)
            stats.deletionRowsScanned += scanned.rows
            deletionCount += scanned.written
            deletionOffset += scanned.rows
            if scanned.rows < plan.batchSize { break }
        }
        try output.finish(deletionWriter)

        // 标注：固定排序 + offset 分页；快照期间标注写入被拒绝，offset 在固定排序上稳定。
        let annotationWriter = try output.begin(path: "annotations.jsonl", kind: "annotations")
        var annotationCount = 0
        var annotationOffset = 0
        while true {
            try checkCancellation(cancellationCheck)
            let scanned: (rows: Int, written: Int) = try autoreleasepool {
                let context = ModelContext(container)
                var descriptor = annotationDescriptor(plan: plan)
                descriptor.fetchOffset = annotationOffset
                descriptor.fetchLimit = plan.batchSize
                let entities = try context.fetch(descriptor)
                guard !entities.isEmpty else { return (0, 0) }
                var written = 0
                for entity in entities {
                    try annotationWriter.writeJSONLine(ExportAnnotationRecord(
                        annotationID: entity.annotationID,
                        createdAt: entity.createdAt,
                        occurredAt: entity.occurredAt,
                        kind: entity.kind,
                        title: entity.title,
                        note: entity.note,
                        rating: entity.rating
                    ))
                    written += 1
                }
                return (entities.count, written)
            }
            if scanned.rows == 0 { break }
            stats.batchCount += 1
            stats.maxBatchSize = max(stats.maxBatchSize, scanned.rows)
            stats.annotationRowsScanned += scanned.rows
            annotationCount += scanned.written
            annotationOffset += scanned.rows
            if scanned.rows < plan.batchSize { break }
        }
        try output.finish(annotationWriter)

        // 011u：自评和已记录判断独立成文件。samples 保持原始事实的结构，不嵌入自评；
        // 自评也不改写当时判断。完整包全量输出，增量包仅补上次边界后有变更/新增的行。
        let selfRatingWriter = try output.begin(path: "self_ratings.jsonl", kind: "self_ratings")
        var selfRatingCount = 0
        do {
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<SubjectiveRatingEntity>(
                predicate: #Predicate<SubjectiveRatingEntity> { $0.isDemo == false },
                sortBy: [
                    SortDescriptor(\.updatedAt, order: .forward),
                    SortDescriptor(\.ratingID, order: .forward)
                ]
            )
            let entities = try context.fetch(descriptor)
            for entity in entities where entity.updatedAt <= plan.boundary {
                if let previous = plan.previousBoundary, entity.updatedAt <= previous { continue }
                try selfRatingWriter.writeJSONLine(ExportSelfRatingRecord(try entity.decodeRecord()))
                selfRatingCount += 1
            }
        } catch {
            unavailableReasons.append("用户自评未能完整读取；self_ratings.jsonl 可能缺少记录。")
            try appendDiagnostic(ExportDiagnostic(
                code: "selfRatingsUnavailable",
                severity: "warning",
                identifier: nil,
                message: "用户自评表无法完整读取：\(error.localizedDescription)"
            ))
        }
        try output.finish(selfRatingWriter)

        // 011j-1：睡眠回答独立成文件，不与五档数值评分混写；增量只补上次边界后新回答的记录。
        let sleepAnswerWriter = try output.begin(path: "sleep_answers.jsonl", kind: "sleep_answers")
        var sleepAnswerCount = 0
        do {
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<SubjectiveSleepAnswerEntity>(
                predicate: #Predicate<SubjectiveSleepAnswerEntity> { $0.isDemo == false },
                sortBy: [
                    SortDescriptor(\.answeredAt, order: .forward),
                    SortDescriptor(\.answerID, order: .forward)
                ]
            )
            let entities = try context.fetch(descriptor)
            for entity in entities where entity.answeredAt <= plan.boundary {
                if let previous = plan.previousBoundary, entity.answeredAt <= previous { continue }
                try sleepAnswerWriter.writeJSONLine(ExportSleepAnswerRecord(try entity.decodeAnswer()))
                sleepAnswerCount += 1
            }
        } catch {
            unavailableReasons.append("睡眠回答未能完整读取；sleep_answers.jsonl 可能缺少记录。")
            try appendDiagnostic(ExportDiagnostic(
                code: "sleepAnswersUnavailable",
                severity: "warning",
                identifier: nil,
                message: "睡眠回答表无法完整读取：\(error.localizedDescription)"
            ))
        }
        try output.finish(sleepAnswerWriter)

        let judgmentWriter = try output.begin(path: "status_judgments.jsonl", kind: "status_judgments")
        var judgmentCount = 0
        do {
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<PhoneStatusHistoryEntity>(
                predicate: #Predicate<PhoneStatusHistoryEntity> { $0.isDemo == false }
            )
            let entities = try context.fetch(descriptor)
                .filter { $0.asOf <= plan.boundary && $0.recordedAt <= plan.boundary }
                .filter { entity in
                    guard let previous = plan.previousBoundary else { return true }
                    return entity.recordedAt > previous
                }
                .sorted { lhs, rhs in
                    if lhs.asOf != rhs.asOf { return lhs.asOf < rhs.asOf }
                    if lhs.policyVersion != rhs.policyVersion {
                        return lhs.policyVersion < rhs.policyVersion
                    }
                    return lhs.recordKey < rhs.recordKey
                }
            for entity in entities {
                try judgmentWriter.writeJSONLine(Self.statusJudgmentRecord(from: entity))
                judgmentCount += 1
            }
        } catch {
            unavailableReasons.append("已记录状态判断未能完整读取；status_judgments.jsonl 可能缺少记录。")
            try appendDiagnostic(ExportDiagnostic(
                code: "statusJudgmentsUnavailable",
                severity: "warning",
                identifier: nil,
                message: "已记录状态判断无法完整读取：\(error.localizedDescription)"
            ))
        }
        try output.finish(judgmentWriter)

        // 睡眠夜表：派生数据，不替代 samples/。任何失败都不能阻断原始样本导出；
        // 文件始终写出（可为 0 行），并用诊断说明不可用原因。
        let sleepWriter = try output.begin(path: "sleep_nights.jsonl", kind: "sleep_nights")
        var sleepNightCount = 0
        do {
            let dashboard = try SleepQueryService.loadForExport(
                container: container,
                boundary: plan.boundary
            )
            for record in SleepExportSelection.records(dashboard: dashboard) {
                try sleepWriter.writeJSONLine(record)
                sleepNightCount += 1
            }
        } catch {
            try appendDiagnostic(ExportDiagnostic(
                code: "sleepNightsUnavailable",
                severity: "warning",
                identifier: nil,
                message: "睡眠夜表生成失败：\(error.localizedDescription)"
            ))
        }
        try output.finish(sleepWriter)

        // 环境快照数量很小；仍使用值数组，不保留实体。
        try output.writeJSON(
            plan.environments,
            path: "environments.json",
            kind: "environments",
            count: plan.environments.count
        )

        // 载荷：固定排序 + offset 分页；孤儿载荷延后到扫描结束清理，避免 offset 跳行。
        let payloadWriter = try output.begin(path: "payload_index.json", kind: "payload_index")
        try payloadWriter.write(Data("[\n".utf8))
        var firstPayload = true
        var payloadCount = 0
        var payloadFileCount = 0
        var payloadCountsByType: [String: Int] = [:]
        var payloadReasons: [String] = []
        var orphanPayloadIDs: [String] = []
        var payloadOffset = 0
        while true {
            try checkCancellation(cancellationCheck)
            let scanned: (
                scanned: Int,
                exported: Int,
                copied: Int,
                orphans: Int,
                reasons: [String]
            ) = try autoreleasepool {
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<SpecialPayloadEntity>(
                    predicate: #Predicate { payload in
                        payload.isDemo == false
                    },
                    sortBy: [SortDescriptor(\.payloadID, order: .forward)]
                )
                descriptor.fetchOffset = payloadOffset
                descriptor.fetchLimit = plan.batchSize
                let entities = try context.fetch(descriptor)
                if entities.isEmpty {
                    return (0, 0, 0, 0, [])
                }
                var reasons: [String] = []
                var orphanCount = 0
                var copied = 0
                var written = 0

                for payload in entities {
                    let sample = try sampleEntity(
                        context: context,
                        uuid: payload.sampleUUID
                    )
                    if payload.sampleUUID != nil, sample == nil {
                        // offset 扫描期间不能删行，否则后续 offset 会跳行；
                        // 先记下 ID，扫描结束后统一清理。
                        orphanPayloadIDs.append(payload.payloadID)
                        orphanCount += 1
                        continue
                    }
                    let selected: Bool
                    if let sample {
                        selected = isSelected(sample, plan: plan, includedIdentifiers: includedIdentifiers)
                    } else {
                        selected = includedIdentifiers.contains(payload.ownerKey)
                    }
                    guard selected else { continue }

                    let original = ExportPayloadRecord(
                        payloadID: payload.payloadID,
                        sampleUUID: payload.sampleUUID,
                        ownerKey: payload.ownerKey,
                        kind: payload.kind,
                        status: payload.status,
                        byteCount: payload.byteCount,
                        sha256: payload.sha256,
                        recordCount: payload.recordCount,
                        relativePath: payload.relativePath,
                        errorMessage: payload.errorMessage
                    )
                    payloadCountsByType[payload.ownerKey, default: 0] += 1
                    var record = original

                    if payload.status != PayloadStatusValue.complete {
                        try appendDiagnostic(ExportDiagnostic(
                            code: "payloadNotComplete",
                            severity: payload.status == PayloadStatusValue.failed ? "warning" : "info",
                            identifier: payload.ownerKey,
                            message: "载荷 \(payload.kind) 状态为 \(payload.status)，未作为完整载荷导出。"
                        ))
                        if payload.status == PayloadStatusValue.failed {
                            try appendDiagnostic(ExportDiagnostic(
                                code: "specialPayloadFailed",
                                severity: "warning",
                                identifier: payload.ownerKey,
                                message: "载荷 \(payload.kind) 读取失败，包被标记为 partial。"
                            ))
                        }
                        if payload.status == PayloadStatusValue.failed
                            || payload.status == PayloadStatusValue.missing {
                            reasons.append("载荷 \(payload.kind) 未完整读取。")
                        }
                        try payloadWriter.writeJSONItem(record, first: firstPayload)
                        firstPayload = false
                        written += 1
                        continue
                    }

                    guard let sourceURL = payloadStore.url(for: payload),
                          FileManager.default.fileExists(atPath: sourceURL.path)
                    else {
                        try appendDiagnostic(ExportDiagnostic(
                            code: "payloadFileMissing",
                            severity: "warning",
                            identifier: payload.ownerKey,
                            message: "载荷 \(payload.kind) 的本地文件缺失。"
                        ))
                        reasons.append("载荷 \(payload.kind) 的本地文件缺失。")
                        record = record.replacing(
                            status: PayloadStatusValue.missing,
                            errorMessage: "本地载荷文件缺失"
                        )
                        try payloadWriter.writeJSONItem(record, first: firstPayload)
                        firstPayload = false
                        written += 1
                        continue
                    }

                    let owner = ExportBuilder.sanitize(payload.sampleUUID ?? payload.ownerKey)
                    let fileName = ExportBuilder.sanitize(sourceURL.lastPathComponent)
                    let path = "payloads/\(ExportBuilder.sanitize(payload.kind))/\(owner)-\(fileName)"
                    let copiedFile = try output.copyAndHash(
                        source: sourceURL,
                        path: path,
                        kind: "payload",
                        recordCount: payload.recordCount
                    )
                    copied += 1
                    if payload.byteCount > 0 && payload.byteCount != copiedFile.bytes {
                        try appendDiagnostic(ExportDiagnostic(
                            code: "payloadSizeMismatch",
                            severity: "warning",
                            identifier: payload.ownerKey,
                            message: "载荷 \(payload.kind) 的记录字节数与本地文件不一致。"
                        ))
                        reasons.append("载荷 \(payload.kind) 的字节数不一致。")
                        record = record.replacing(
                            status: PayloadStatusValue.partial,
                            errorMessage: "载荷字节数与数据库记录不一致"
                        )
                    }
                    if !payload.sha256.isEmpty && payload.sha256 != copiedFile.sha256 {
                        try appendDiagnostic(ExportDiagnostic(
                            code: "payloadHashMismatch",
                            severity: "warning",
                            identifier: payload.ownerKey,
                            message: "载荷 \(payload.kind) 的记录哈希与本地文件不一致。"
                        ))
                        reasons.append("载荷 \(payload.kind) 的哈希不一致。")
                        record = record.replacing(
                            status: PayloadStatusValue.partial,
                            errorMessage: "载荷哈希与数据库记录不一致"
                        )
                    }
                    try payloadWriter.writeJSONItem(record, first: firstPayload)
                    firstPayload = false
                    written += 1
                }
                return (entities.count, written, copied, orphanCount, reasons)
            }

            if scanned.scanned == 0 { break }
            stats.batchCount += 1
            stats.maxBatchSize = max(stats.maxBatchSize, scanned.scanned)
            stats.payloadRowsScanned += scanned.scanned
            stats.payloadRowsExported += scanned.exported
            stats.payloadFilesCopied += scanned.copied
            stats.orphanPayloadsRemoved += scanned.orphans
            payloadCount += scanned.exported
            for reason in scanned.reasons where !payloadReasons.contains(reason) {
                payloadReasons.append(reason)
            }
            payloadFileCount += scanned.copied
            payloadOffset += scanned.scanned
            if scanned.scanned < plan.batchSize { break }
        }
        try payloadWriter.write(Data("\n]\n".utf8))
        try output.finish(payloadWriter)

        if !orphanPayloadIDs.isEmpty {
            try removeOrphanPayloads(
                ids: orphanPayloadIDs,
                container: container,
                payloadRoot: plan.payloadRoot
            )
        }

        if stats.orphanPayloadsRemoved > 0 {
            try appendDiagnostic(ExportDiagnostic(
                code: "orphanPayloadRemoved",
                severity: "info",
                identifier: nil,
                message: "已清理 \(stats.orphanPayloadsRemoved) 个没有样本引用的孤儿载荷。"
            ))
        }
        // diagnostics 文件在载荷诊断之后才关闭；全程流式追加，不重写整文件。
        try diagnosticsWriter.write(Data("\n]}\n".utf8))
        try output.finish(diagnosticsWriter)

        // catalog：计数来自流式扫描，内存中只有 ≤ 注册表条目数的种子与行。
        let catalogRows = plan.catalogSeeds.map { seed in
            catalogRow(
                seed: seed,
                sampleCount: sampleCountsByType[seed.identifier] ?? 0,
                payloadCount: payloadCountsByType[seed.identifier] ?? 0,
                plan: plan
            )
        }
        try output.writeJSONArray(catalogRows, path: "type_catalog.json", kind: "type_catalog")

        let csv = derivedCSV(counts: sampleCountsByFamilyAndType)
        try output.write(
            Data(csv.utf8),
            path: "derived_csv/type_counts.csv",
            kind: "derived_csv",
            recordCount: stats.sampleRows
        )

        let readme = readmeText(plan: plan, catalogCount: catalogRows.count)
        try output.write(
            Data(readme.utf8),
            path: "README.txt",
            kind: "readme",
            recordCount: 0
        )

        let resolution = ExportBoundaryStatus.resolve(
            collectionComplete: plan.collectionComplete,
            watchSync: plan.watchSync,
            payloadReasons: payloadReasons,
            samplePayloadIncompleteCount: incompletePayloadSamples,
            additionalReasons: unavailableReasons
        )
        let status = resolution.status
        let reasons = resolution.reasons
        let counts = ExportManifestCounts(
            samples: stats.sampleRows,
            characteristics: characteristicCount,
            relations: relationCount,
            deletions: deletionCount,
            annotations: annotationCount,
            payloads: payloadCount,
            payloadFiles: payloadFileCount,
            typeCatalog: catalogRows.count,
            diagnostics: diagnosticsWriter.recordCount,
            files: output.files.count,
            bytes: output.files.reduce(0) { $0 + $1.bytes },
            sleepNights: sleepNightCount,
            selfRatings: selfRatingCount,
            statusJudgments: judgmentCount,
            sleepAnswers: sleepAnswerCount
        )
        let manifest = ExportManifest(
            schemaVersion: DataContract.exportSchemaVersion,
            exportID: plan.exportID,
            datasetID: plan.datasetID,
            kind: plan.kind,
            parentExportID: plan.parentExportID,
            sequence: plan.sequence,
            createdAt: plan.createdAt,
            boundary: plan.boundary,
            appVersion: plan.appVersion,
            registryVersion: plan.registryVersion,
            registrySHA256: plan.registrySHA256,
            status: status,
            statusReasons: reasons,
            environmentIDs: plan.environments.map(\.environmentID),
            counts: counts,
            files: output.files.sorted { $0.path < $1.path },
            note: plan.note,
            watchSync: plan.watchSync
        )
        let metadataURL = ExportSnapshotLayout.metadataURL(in: stagingRoot)
        try FileManager.default.createDirectory(
            at: stagingRoot,
            withIntermediateDirectories: true
        )
        let metadata = try ExportJSON.makeEncoder(pretty: true).encode(manifest)
        try metadata.write(to: metadataURL, options: .atomic)
        stats.createdFiles = output.files.count
        return ExportSnapshotReport(manifest: manifest, stats: stats)
    }

    /// 显式注入的取消判定与真实 Task 取消都生效；测试可据此在第 N 个批次
    /// 触发中途取消，验证没有写出 metadata、且只清理本次 staging。
    private static func checkCancellation(_ cancellationCheck: () -> Bool) throws {
        if cancellationCheck() || Task.isCancelled { throw CancellationError() }
    }

    // MARK: - Descriptors

    /// 单键（startDate）分页查询；不能把 uuid 放进谓词/二级排序：
    /// SwiftData 在真机上不保证同日期记录按 UUID 的顺序，SQL 谓词会与返回顺序不一致。
    private static func sampleDescriptor(
        for type: ExportIncludedType,
        plan: ExportSnapshotPlan,
        after date: Date?
    ) -> FetchDescriptor<SampleEntity> {
        let identifier = type.identifier
        let boundary = plan.boundary
        let sort = [SortDescriptor(\SampleEntity.startDate, order: .forward)]
        let previous = plan.previousBoundary
        if let previous, let date {
            return FetchDescriptor(
                predicate: #Predicate<SampleEntity> { sample in
                    sample.isDemo == false
                        && sample.typeIdentifier == identifier
                        && sample.observedAt <= boundary
                        && (sample.observedAt > previous || sample.modifiedAt > previous)
                        && sample.startDate > date
                },
                sortBy: sort
            )
        }
        if let previous {
            return FetchDescriptor(
                predicate: #Predicate<SampleEntity> { sample in
                    sample.isDemo == false
                        && sample.typeIdentifier == identifier
                        && sample.observedAt <= boundary
                        && (sample.observedAt > previous || sample.modifiedAt > previous)
                },
                sortBy: sort
            )
        }
        if let date {
            return FetchDescriptor(
                predicate: #Predicate<SampleEntity> { sample in
                    sample.isDemo == false
                        && sample.typeIdentifier == identifier
                        && sample.observedAt <= boundary
                        && sample.startDate > date
                },
                sortBy: sort
            )
        }
        return FetchDescriptor(
            predicate: #Predicate<SampleEntity> { sample in
                sample.isDemo == false
                    && sample.typeIdentifier == identifier
                    && sample.observedAt <= boundary
            },
            sortBy: sort
        )
    }

    /// 取同一 startDate 的整组样本；调用方在内存里按 UUID 排序，避免依赖
    /// SwiftData 对同日记录未定义的 UUID 次序，也不会跨页截断同一日期组。
    private static func sampleDateGroupDescriptor(
        for type: ExportIncludedType,
        plan: ExportSnapshotPlan,
        startDate: Date
    ) -> FetchDescriptor<SampleEntity> {
        let identifier = type.identifier
        let boundary = plan.boundary
        let previous = plan.previousBoundary
        let sort = [SortDescriptor(\SampleEntity.startDate, order: .forward)]
        if let previous {
            return FetchDescriptor(
                predicate: #Predicate<SampleEntity> { sample in
                    sample.isDemo == false
                        && sample.typeIdentifier == identifier
                        && sample.observedAt <= boundary
                        && (sample.observedAt > previous || sample.modifiedAt > previous)
                        && sample.startDate == startDate
                },
                sortBy: sort
            )
        }
        return FetchDescriptor(
            predicate: #Predicate<SampleEntity> { sample in
                sample.isDemo == false
                    && sample.typeIdentifier == identifier
                    && sample.observedAt <= boundary
                    && sample.startDate == startDate
            },
            sortBy: sort
        )
    }

    private static func characteristicDescriptor(plan: ExportSnapshotPlan) -> FetchDescriptor<CharacteristicSnapshotEntity> {
        let boundary = plan.boundary
        let sort = [
            SortDescriptor(\CharacteristicSnapshotEntity.observedAt, order: .forward),
            SortDescriptor(\CharacteristicSnapshotEntity.snapshotKey, order: .forward),
        ]
        if let previous = plan.previousBoundary {
            return FetchDescriptor(
                predicate: #Predicate<CharacteristicSnapshotEntity> { snapshot in
                    snapshot.isDemo == false
                        && snapshot.observedAt <= boundary
                        && snapshot.observedAt > previous
                },
                sortBy: sort
            )
        }
        return FetchDescriptor(
            predicate: #Predicate<CharacteristicSnapshotEntity> { snapshot in
                snapshot.isDemo == false && snapshot.observedAt <= boundary
            },
            sortBy: sort
        )
    }

    /// 关系用 offset 分页：relationKey 是字符串，SwiftData 的字符串排序使用
    /// localized 比较器，与 SQL 的 > 谓词不一致，keyset 会重复或漏行。
    /// 快照期间持有排他锁、没有写入，offset 在固定排序上是稳定的。
    private static func relationDescriptor() -> FetchDescriptor<SampleRelationEntity> {
        FetchDescriptor(
            predicate: #Predicate<SampleRelationEntity> { relation in
                relation.isDemo == false
            },
            sortBy: [SortDescriptor(\SampleRelationEntity.relationKey, order: .forward)]
        )
    }

    /// 删除墓碑同样改用 offset：deletionKey 是字符串，keyset 的字符串比较
    /// 与 SwiftData 的 localized 排序不一致。排序仍按 (sequence, deletionKey)。
    private static func deletionDescriptor(plan: ExportSnapshotPlan) -> FetchDescriptor<DeletionEntity> {
        let boundary = plan.boundary
        let sort = [
            SortDescriptor(\DeletionEntity.sequence, order: .forward),
            SortDescriptor(\DeletionEntity.deletionKey, order: .forward),
        ]
        if let previous = plan.previousBoundary {
            return FetchDescriptor(
                predicate: #Predicate<DeletionEntity> { deletion in
                    deletion.isDemo == false
                        && deletion.observedAt <= boundary
                        && deletion.observedAt > previous
                },
                sortBy: sort
            )
        }
        return FetchDescriptor(
            predicate: #Predicate<DeletionEntity> { deletion in
                deletion.isDemo == false && deletion.observedAt <= boundary
            },
            sortBy: sort
        )
    }

    /// 标注用 offset 分页：annotationID 是字符串，keyset 的字符串比较与
    /// SwiftData 的 localized 排序不一致。快照期间标注写入被拒绝，offset 稳定。
    private static func annotationDescriptor(plan: ExportSnapshotPlan) -> FetchDescriptor<AnnotationEntity> {
        let boundary = plan.boundary
        let sort = [
            SortDescriptor(\AnnotationEntity.createdAt, order: .forward),
            SortDescriptor(\AnnotationEntity.annotationID, order: .forward),
        ]
        if let previous = plan.previousBoundary {
            return FetchDescriptor(
                predicate: #Predicate<AnnotationEntity> { annotation in
                    annotation.isDemo == false
                        && annotation.createdAt <= boundary
                        && annotation.createdAt > previous
                },
                sortBy: sort
            )
        }
        return FetchDescriptor(
            predicate: #Predicate<AnnotationEntity> { annotation in
                annotation.isDemo == false
                    && annotation.createdAt <= boundary
            },
            sortBy: sort
        )
    }

    // MARK: - Mapping

    private static let incompletePayloadStatuses: Set<String> = [
        PayloadStatus.partial.rawValue,
        PayloadStatus.failed.rawValue,
        PayloadStatus.missing.rawValue,
        PayloadStatus.notFetched.rawValue,
        PayloadStatus.fetching.rawValue,
    ]

    /// 011q-10：状态判断导出的追溯版本。旧行（无载荷的旧版快照）保持旧字段，
    /// 不写 source/outcome 或任何未观测的追溯值，交给审计按疑似旧行处理。
    private static func statusJudgmentRecord(from entity: PhoneStatusHistoryEntity) -> ExportStatusJudgmentRecord {
        let entry = PhoneStatusEvaluationJournal.entry(from: entity)
        if entry.isLegacy {
            return ExportStatusJudgmentRecord(
                recordKey: entry.recordKey,
                asOf: entry.asOf,
                recordedAt: entry.recordedAt,
                status: entry.statusRaw,
                statusDisplayName: DeviationStatus(rawValue: entry.statusRaw)?.displayName
                    ?? entry.statusRaw,
                policyVersion: entry.policyVersion,
                ruleFingerprint: entry.ruleFingerprint
            )
        }
        let displayName: String
        if let status = entry.status {
            displayName = status.displayName
        } else if entry.statusRaw == PhoneStatusEvaluationJournal.unavailableStatusRaw {
            displayName = unavailableJudgmentDisplayName(for: entry.outcome)
        } else {
            displayName = entry.statusRaw
        }
        return ExportStatusJudgmentRecord(
            recordKey: entry.recordKey,
            asOf: entry.asOf,
            recordedAt: entry.recordedAt,
            status: entry.statusRaw,
            statusDisplayName: displayName,
            policyVersion: entry.policyVersion,
            ruleFingerprint: entry.ruleFingerprint,
            source: entry.source.rawValue,
            outcome: entry.outcome.rawValue,
            evaluatedAt: entry.evaluatedAt,
            completedAt: entry.completedAt,
            evidenceCutoff: entry.evidenceCutoff,
            evidenceCount: entry.evidenceCount,
            episodeEventID: entry.episodeEventID,
            basisFingerprint: entry.basisFingerprint,
            usedSnapshot: entry.usedSnapshot,
            errorSummary: entry.errorSummary,
            notification: entry.notification
        )
    }

    /// 无判定结论行（statusRaw=unavailable）的中文显示名；不作为可评分的 DeviationStatus。
    private static func unavailableJudgmentDisplayName(for outcome: PhoneStatusEvaluationOutcome) -> String {
        switch outcome {
        case .failed: return "无判定（失败）"
        case .cancelled: return "无判定（已取消）"
        case .timedOut: return "无判定（超时）"
        case .completed: return "无判定（结果缺失）"
        case .legacy: return "无判定（未观测）"
        }
    }

    private static func sampleRecord(from sample: SampleEntity, decoder: JSONDecoder) -> ExportSampleRecord {
        ExportSampleRecord(
            uuid: sample.uuid,
            typeIdentifier: sample.typeIdentifier,
            family: sample.family,
            startDate: sample.startDate,
            endDate: sample.endDate,
            valueKind: sample.valueKind,
            rawValue: sample.rawValue,
            rawUnit: sample.rawUnit,
            rawCategoryCode: sample.rawCategoryCode,
            rawStringValue: sample.rawStringValue,
            value: sample.valueJSON.flatMap { AnyJSON(jsonString: $0, using: decoder) },
            sourceName: sample.sourceName,
            sourceBundleIdentifier: sample.sourceBundleIdentifier,
            sourceRevision: ExportSourceRevisionRecord(
                version: sample.sourceRevisionVersion,
                productType: sample.sourceRevisionProductType,
                operatingSystemVersion: sample.sourceRevisionOSVersion
            ),
            device: ExportDeviceRecord(
                name: sample.deviceName,
                manufacturer: sample.deviceManufacturer,
                model: sample.deviceModel,
                hardwareVersion: sample.deviceHardwareVersion,
                firmwareVersion: sample.deviceFirmwareVersion,
                softwareVersion: sample.deviceSoftwareVersion
            ),
            metadata: sample.metadataJSON.flatMap { AnyJSON(jsonString: $0, using: decoder) },
            sourceTimeZoneIdentifier: sample.sourceTimeZoneIdentifier,
            observedAt: sample.observedAt,
            environmentID: sample.environmentID,
            payloadStatus: sample.payloadStatus,
            schemaVersion: sample.schemaVersion
        )
    }

    private static func isSelected(
        _ sample: SampleEntity,
        plan: ExportSnapshotPlan,
        includedIdentifiers: Set<String>
    ) -> Bool {
        guard includedIdentifiers.contains(sample.typeIdentifier) else { return false }
        guard sample.observedAt <= plan.boundary else { return false }
        if let previous = plan.previousBoundary {
            return sample.observedAt > previous || sample.modifiedAt > previous
        }
        return true
    }

    /// 载荷扫描完成后再删除孤儿，避免 offset 分页在删除过程中跳行。
    private static func removeOrphanPayloads(
        ids: [String],
        container: ModelContainer,
        payloadRoot: URL
    ) throws {
        guard !ids.isEmpty else { return }
        let store = PayloadStore(baseDirectory: payloadRoot, isDemo: false)
        for start in stride(from: 0, to: ids.count, by: 400) {
            let chunk = Array(ids[start..<min(start + 400, ids.count)])
            try autoreleasepool {
                let context = ModelContext(container)
                let entities = try context.fetch(FetchDescriptor<SpecialPayloadEntity>(
                    predicate: #Predicate { chunk.contains($0.payloadID) }
                ))
                for entity in entities {
                    store.remove(entity, context: context)
                }
                try context.save()
            }
        }
    }

    private static func sampleMembership(
        context: ModelContext,
        uuids: Set<String>,
        plan: ExportSnapshotPlan,
        includedIdentifiers: Set<String>
    ) throws -> (existing: Set<String>, selected: Set<String>) {
        var existing = Set<String>()
        var selected = Set<String>()
        let all = Array(uuids)
        for start in stride(from: 0, to: all.count, by: 400) {
            let chunk = Array(all[start..<min(start + 400, all.count)])
            let descriptor = FetchDescriptor<SampleEntity>(
                predicate: #Predicate<SampleEntity> { sample in
                    sample.isDemo == false && chunk.contains(sample.uuid)
                }
            )
            for sample in try context.fetch(descriptor) {
                existing.insert(sample.uuid)
                if isSelected(sample, plan: plan, includedIdentifiers: includedIdentifiers) {
                    selected.insert(sample.uuid)
                }
            }
        }
        return (existing, selected)
    }

    private static func sampleEntity(
        context: ModelContext,
        uuid: String?
    ) throws -> SampleEntity? {
        guard let uuid else { return nil }
        var descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate<SampleEntity> { sample in
                sample.isDemo == false && sample.uuid == uuid
            }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private static func catalogRow(
        seed: ExportCatalogSeed,
        sampleCount: Int,
        payloadCount: Int,
        plan: ExportSnapshotPlan
    ) -> ExportTypeCatalogRow {
        let implemented = seed.implementationStatus != "notImplemented"
        let requiresSpecialAccess = seed.specialPermission != nil
        let status: String
        if !seed.supportedByOS {
            status = "unsupportedOS"
        } else if !implemented {
            status = "notImplemented"
        } else if seed.checkpointStatus == "failed" {
            status = "failed"
        } else if sampleCount > 0 {
            status = "exported"
        } else if !seed.enabled && plan.scopeMode == .enabledTypes {
            status = "notEnabled"
        } else if seed.key == "special.attachment" {
            status = "requiresOnDemandAccess"
        } else if requiresSpecialAccess,
                  seed.authorizationResult?.hasPrefix("requiresSpecialAccess") == true {
            status = "requiresSpecialAccess"
        } else if seed.checkpointStatus == "complete" {
            status = "noReadableSamples"
        } else {
            status = "notCompleted"
        }
        return ExportTypeCatalogRow(
            key: seed.key,
            identifier: seed.identifier,
            chineseName: seed.chineseName,
            family: seed.family,
            group: seed.group,
            iosMin: seed.iosMin,
            watchosMin: seed.watchosMin,
            watchosProhibited: seed.watchosProhibited,
            deprecated: seed.deprecated,
            replacedBy: seed.replacedBy,
            unit: seed.unit,
            aggregation: seed.aggregation,
            readRoute: seed.readRoute,
            specialPermission: seed.specialPermission,
            implementationStatus: seed.implementationStatus,
            evidence: seed.evidence,
            supportedByOS: seed.supportedByOS,
            enabled: seed.enabled,
            authorizationRequested: seed.authorizationRequested,
            authorizationResult: seed.authorizationResult,
            queryStart: seed.queryStart,
            queryEnd: seed.queryEnd,
            checkpointStatus: seed.checkpointStatus,
            fetchedCount: seed.fetchedCount,
            storedCount: seed.storedCount,
            deletedCount: seed.deletedCount,
            lastSampleDate: seed.lastSampleDate,
            lastError: seed.lastError,
            exportCount: sampleCount,
            exportPayloadCount: payloadCount,
            exportStatus: status
        )
    }

    private static func derivedCSV(counts: [String: Int]) -> String {
        var lines = ["family,type_identifier,exported_record_count"]
        for key in counts.keys.sorted() {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let family = parts.first ?? ""
            let identifier = parts.count > 1 ? parts[1] : ""
            lines.append("\(csvEscape(family)),\(csvEscape(identifier)),\(counts[key] ?? 0)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }

    private static func readmeText(plan: ExportSnapshotPlan, catalogCount: Int) -> String {
        """
        健康全量采集导出包
        ==================

        导出 ID：\(plan.exportID)
        数据集 ID：\(plan.datasetID)
        包类型：\(plan.kind.rawValue)（\(plan.kind == .full ? "完整快照" : "增量快照")）
        父包 ID：\(plan.parentExportID ?? "无")
        序号：\(plan.sequence)
        生成时间：\(ISO8601DateFormatter.healthCollector.string(from: plan.createdAt))
        固定导出边界：\(ISO8601DateFormatter.healthCollector.string(from: plan.boundary))
        schemaVersion：\(DataContract.exportSchemaVersion)
        App 版本：\(plan.appVersion)
        注册表版本：\(plan.registryVersion)
        注册表 SHA-256：\(plan.registrySHA256)
        类型目录行数：\(catalogCount)

        权威格式
        --------
        manifest.json 登记每个文件的相对路径、字节数、SHA-256、记录数。
        samples/*.jsonl、characteristics.json、relationships.jsonl、deletions.jsonl、
        annotations.jsonl、payload_index.json 与 payloads/ 是权威数据。
        sleep_nights.jsonl 是按规则从睡眠原始样本派生的夜表，不替代 samples/；
        它只包含有主来源睡眠样本的完整夜，缺测与记录中的今夜不写入。
        self_ratings.jsonl 只记录用户主动填写的五档自评、因素、时间与修改/撤销史；
        其中可选 judgmentLink 是用户主动选择关联的一条已记录状态判断。
        可选 promptEventID、promptIntentID、originalReminderAt 只在首次保存评分时写入，
        表示所回答的具体待评事件、已生成的具体通知与原定提醒；旧记录或未知时为 null 或省略该键，
        不补造、不把下一次催评时间当原提醒，也不表示通知已送达。编辑不改变首次关联。
        sleep_answers.jsonl 只记录「当时正在睡觉」的独立回答：原提醒时间、回答时间、
        提醒与来源；它不生成压力分数，不进入五档分布，也不进入可评分完成率的分母。
        其中 originalReminderAt、promptEventID、promptIntentID 只在首次回答时写入，
        未知与旧记录为 null 或省略该键；旧格式缺少 originalReminderAt 时不再把旧 reminderAt 视为可核原提醒。
        status_judgments.jsonl 只引述已记录判断的时点、状态、规则版本与指纹，不新增判定，
        不包含提醒/作答追溯字段，不回溯补造旧记录的原提醒，也不推断通知送达。
        011q-10 可选追溯字段：source（realtime_assessment / snapshot_recompute / legacy_snapshot）、
        outcome（completed / failed / cancelled / timed_out / legacy）、evaluatedAt、completedAt、evidenceCutoff、
        evidenceCount、episodeEventID、basisFingerprint、usedSnapshot、errorSummary 与 notification。
        旧记录或未知值省略这些键（不写 null）；无载荷的旧行不写 source/outcome，不得当作实时判定。
        只有 realtime_assessment 是实时来源，snapshot_recompute 是事后快照复算；失败/取消/超时的 status 为 unavailable、
        没有判定结论（显示名如「无判定（失败）」）。notification 的 deliveryState/systemExecutionState=unknown 表示未观测，不代表已送达。
        原始传感器事实仍以 samples/ 等为权威；自评或关联不会修改它们，也不代表因果结论。
        derived_csv/ 只用于查看，不能替代 JSON/JSONL。
        CSV 不包含嵌套字段、未知枚举或完整精度。

        读取与计数
        ----------
        每个 JSONL 文件一行一条记录；samples 按类型分块（最多 \(plan.sampleChunkSize) 行/块）。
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

/// 从文件型 frozen snapshot 组装最终包。此阶段不再访问数据库；样本/关系/载荷均已被
/// 快照阶段冻结为文件，因而可在导出锁释放后继续构建、可取消、失败清理 staging。
enum ExportSnapshotPackageBuilder {
    static func build(stagingRoot: URL, zipURL: URL) throws -> ExportBuildResult {
        let metadataURL = ExportSnapshotLayout.metadataURL(in: stagingRoot)
        let metadataData = try Data(contentsOf: metadataURL)
        let manifest = try ExportJSON.decoder.decode(ExportManifest.self, from: metadataData)
        let content = ExportSnapshotLayout.contentDirectory(in: stagingRoot)
        let fileManager = FileManager.default
        let packageName = "HealthExport_\(manifest.exportID)"
        let packageDirectory = stagingRoot.appendingPathComponent(packageName, isDirectory: true)
        if fileManager.fileExists(atPath: packageDirectory.path) {
            try fileManager.removeItem(at: packageDirectory)
        }
        try fileManager.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        for file in manifest.files {
            try Task.checkCancellation()
            let source = try SafePath.url(base: content, relativePath: file.path)
            let destination = try SafePath.url(base: packageDirectory, relativePath: file.path)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard fileManager.fileExists(atPath: source.path) else {
                throw ExportError.writeFailed("冻结快照缺少文件：\(file.path)")
            }
            let sourceSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            guard sourceSize == file.bytes else {
                throw ExportError.writeFailed("冻结快照文件大小不一致：\(file.path)")
            }
            try fileManager.copyItem(at: source, to: destination)
        }
        let manifestData = try ExportJSON.makeEncoder(pretty: true).encode(manifest)
        let manifestURL = packageDirectory.appendingPathComponent("manifest.json")
        try manifestData.write(to: manifestURL, options: .atomic)
        try StoreZipWriter.writeDirectory(
            packageDirectory,
            rootName: packageName,
            to: zipURL
        )
        return ExportBuildResult(
            manifest: manifest,
            manifestData: manifestData,
            manifestSHA256: Hashing.sha256Hex(manifestData),
            packageDirectory: packageDirectory,
            zipURL: zipURL
        )
    }
}
