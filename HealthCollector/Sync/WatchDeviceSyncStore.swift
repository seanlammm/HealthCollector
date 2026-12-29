import Foundation
import HealthSyncCore

/// iPhone 端每台手表已合并批次的稳定台账。
///
/// 与手表上报的 applicationContext 状态分开保存：状态快照会被覆盖，
/// 而这里是“已导入/已拒绝”的累计结果，导出时用于判断是否完整。
struct WatchDeviceSyncRecord: Codable, Equatable, Sendable {
    var deviceID: String
    var deviceModel: String?
    var watchOSVersion: String?
    var lastBatchID: String?
    var lastSequence: Int
    var lastBatchAt: Date?
    var firstSeenAt: Date
    var mergedSamples: Int
    var mergedDeletions: Int
    var skippedTombstoned: Int
    var gapCount: Int
    var gapSamples: Int
    var rejectedBatchCount: Int
    var importedBatchCount: Int
    var lastError: String?
    var processedBatchIDs: [String]
    /// 已归并进本台账的历史手表实例（重装/换表留下的旧 deviceID）。
    var mergedDeviceIDs: [String]? = nil
    /// 归并前旧实例的缺口计数；只作历史记录，不参与完整性判定。
    var legacyGapCount: Int? = nil
    /// 归并前旧实例缺口涉及的样本数；只作历史记录，不参与完整性判定。
    var legacyGapSamples: Int? = nil
}

/// 一次跨 deviceID 台账归并的结果，供诊断与文档记录。
struct WatchDeviceHistoryMerge: Equatable, Sendable {
    let primaryDeviceID: String
    let mergedDeviceIDs: [String]
    let legacyGapCount: Int
    let legacyGapSamples: Int

    var didMerge: Bool { !mergedDeviceIDs.isEmpty }
    static func empty(primaryDeviceID: String) -> WatchDeviceHistoryMerge {
        WatchDeviceHistoryMerge(
            primaryDeviceID: primaryDeviceID,
            mergedDeviceIDs: [],
            legacyGapCount: 0,
            legacyGapSamples: 0
        )
    }
}

/// 每设备一个 JSON 文件。批次号按内容寻址，重复导入只记一次。
actor WatchDeviceSyncStore {
    private let directory: URL
    private static let processedLimit = 500
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(directory: URL) throws {
        self.directory = directory
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("watch-sync/ledger", isDirectory: true)
    }

    func isImported(batchID: String, deviceID: String) -> Bool {
        record(deviceID: deviceID)?.processedBatchIDs.contains(batchID) ?? false
    }

    func record(deviceID: String) -> WatchDeviceSyncRecord? {
        let url = fileURL(for: deviceID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(WatchDeviceSyncRecord.self, from: data)
    }

    func allRecords() -> [WatchDeviceSyncRecord] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(WatchDeviceSyncRecord.self, from: data)
            }
            .sorted { $0.deviceID < $1.deviceID }
    }

    @discardableResult
    func recordImported(
        batch: WatchSyncBatch,
        inserted: Int,
        updated: Int,
        skippedTombstoned: Int,
        deletions: Int
    ) throws -> WatchDeviceSyncRecord {
        var value = existingRecord(for: batch)
        if !value.processedBatchIDs.contains(batch.batchID) {
            value.processedBatchIDs.append(batch.batchID)
            value.importedBatchCount += 1
        }
        value.mergedSamples += inserted + updated
        value.skippedTombstoned += skippedTombstoned
        value.mergedDeletions += deletions
        value.gapCount += batch.gaps.reduce(0) { $0 + max(1, $1.droppedBatchCount) }
        value.gapSamples += batch.gaps.reduce(0) { $0 + $1.sampleCount }
        value.lastBatchID = batch.batchID
        value.lastSequence = max(value.lastSequence, batch.sequence)
        value.lastBatchAt = batch.createdAt
        value.deviceModel = value.deviceModel ?? batch.deviceModel
        value.watchOSVersion = value.watchOSVersion ?? batch.watchOSVersion
        trimProcessedIDs(&value)
        try save(value)
        return value
    }

    @discardableResult
    func recordRejected(batch: WatchSyncBatch, reason: String) throws -> WatchDeviceSyncRecord {
        var value = existingRecord(for: batch)
        value.rejectedBatchCount += 1
        if !value.processedBatchIDs.contains(batch.batchID) {
            value.processedBatchIDs.append(batch.batchID)
        }
        value.lastError = reason
        trimProcessedIDs(&value)
        try save(value)
        return value
    }

    /// 把已退役实例（重装/换表后遗留的 deviceID）的台账并入当前设备。
    ///
    /// 背景（2026-12-09 真机）：免费签名到期导致手表 App 被移除，重装后 deviceID
    /// 由 2C3FA21E 变为 28914F66；旧台账留在目录里，导出 manifest 因此按 4 个
    /// deviceID 分裂统计，旧实例的缺口只能靠 retired 语义挡住。
    ///
    /// 归并规则（只动同步元数据，不碰健康样本）：
    /// - 批次/样本/删除/跳过/拒绝计数累加；lastSequence 取最大、firstSeenAt 取最小；
    /// - processedBatchIDs 合并去重并保留最近 500 个，旧批次不会因归并再次被导入；
    /// - 旧实例的缺口移入 legacyGapCount/legacyGapSamples，仅作历史记录，
    ///   不参与导出完整性判定（数据本身已不可恢复，不能因此永久 partial）；
    /// - 旧台账文件移到 merged/ 子目录归档，allRecords() 不再返回它们。
    ///
    /// 只合并超过 `staleAfter`（默认 12 小时）没有更新的旧台账，避免把另一台
    /// 仍在服役的手表误并。幂等：文件移走后再次调用不会重复累加。
    @discardableResult
    func mergeHistoricalRecords(
        into primaryDeviceID: String,
        now: Date = Date(),
        staleAfter: TimeInterval = 12 * 60 * 60
    ) throws -> WatchDeviceHistoryMerge {
        guard var primary = record(deviceID: primaryDeviceID) else {
            return .empty(primaryDeviceID: primaryDeviceID)
        }
        var mergedDeviceIDs: [String] = []
        var legacyGapCount = primary.legacyGapCount ?? 0
        var legacyGapSamples = primary.legacyGapSamples ?? 0
        var mergedProcessedIDs: [String] = []
        // 先认领（把 .json 改名为 .merged-* 临时文件）再累加：认领失败就整条跳过，
        // 保证「已并入」与「文件已移出扫描范围」同进同退，不会重复计数。
        var claimed: [(temporary: URL, original: URL, deviceID: String)] = []
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for url in urls where url.pathExtension == "json" {
            let deviceID = url.deletingPathExtension().lastPathComponent
            guard deviceID != primaryDeviceID else { continue }
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard now.timeIntervalSince(modifiedAt) > staleAfter else { continue }
            guard let data = try? Data(contentsOf: url),
                  let old = try? decoder.decode(WatchDeviceSyncRecord.self, from: data)
            else { continue }
            guard let temporary = try? claimLedgerFile(at: url, deviceID: deviceID) else { continue }

            claimed.append((temporary: temporary, original: url, deviceID: deviceID))
            mergedDeviceIDs.append(deviceID)
            mergedDeviceIDs.append(contentsOf: old.mergedDeviceIDs ?? [])
            primary.importedBatchCount += old.importedBatchCount
            primary.mergedSamples += old.mergedSamples
            primary.mergedDeletions += old.mergedDeletions
            primary.skippedTombstoned += old.skippedTombstoned
            primary.rejectedBatchCount += old.rejectedBatchCount
            legacyGapCount += (old.legacyGapCount ?? 0) + old.gapCount
            legacyGapSamples += (old.legacyGapSamples ?? 0) + old.gapSamples
            primary.lastSequence = max(primary.lastSequence, old.lastSequence)
            if let last = old.lastBatchAt {
                primary.lastBatchAt = max(primary.lastBatchAt ?? last, last)
            }
            primary.firstSeenAt = min(primary.firstSeenAt, old.firstSeenAt)
            mergedProcessedIDs.append(contentsOf: old.processedBatchIDs)
        }
        guard !mergedDeviceIDs.isEmpty else {
            return .empty(primaryDeviceID: primaryDeviceID)
        }
        // 去重同时保留顺序：旧实例的批次在前，当前设备最近批次在后，
        // acknowledgePending 的 suffix(200) 仍优先覆盖当前设备。
        var seen = Set<String>()
        var uniqueMerged: [String] = []
        for id in mergedDeviceIDs where seen.insert(id).inserted {
            uniqueMerged.append(id)
        }
        primary.mergedDeviceIDs = (primary.mergedDeviceIDs ?? []) + uniqueMerged
        primary.legacyGapCount = legacyGapCount
        primary.legacyGapSamples = legacyGapSamples
        var existingSeen = Set(primary.processedBatchIDs)
        primary.processedBatchIDs = mergedProcessedIDs.filter { existingSeen.insert($0).inserted }
            + primary.processedBatchIDs
        trimProcessedIDs(&primary)
        do {
            try save(primary)
        } catch {
            // 主台账写失败时把认领的文件放回去，避免元数据与文件状态不一致。
            for item in claimed {
                try? FileManager.default.moveItem(at: item.temporary, to: item.original)
            }
            throw error
        }
        for item in claimed {
            try? archiveLedgerFile(at: item.temporary, deviceID: item.deviceID)
        }
        return WatchDeviceHistoryMerge(
            primaryDeviceID: primaryDeviceID,
            mergedDeviceIDs: uniqueMerged,
            legacyGapCount: legacyGapCount,
            legacyGapSamples: legacyGapSamples
        )
    }

    /// 把旧台账改名成非 .json 的临时文件，先从扫描范围里移出；失败则整条不并。
    private func claimLedgerFile(at url: URL, deviceID: String) throws -> URL {
        let stamp = String(Int(Date().timeIntervalSince1970))
        var destination = directory.appendingPathComponent("\(deviceID).merged-\(stamp)")
        var suffix = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = directory.appendingPathComponent("\(deviceID).merged-\(stamp)-\(suffix)")
            suffix += 1
        }
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }

    /// 把历史实例的缺口补记进当前台账（只增不减，幂等）。
    ///
    /// 缺口 31 这类信息原先只存在于旧实例的状态快照里；归并归档状态文件后
    /// 若不补记，manifest 的 legacyGapCount 会显示 0，等于把历史缺口洗掉了。
    @discardableResult
    func recordLegacyGaps(
        deviceID: String,
        gapCount: Int,
        gapSamples: Int
    ) throws -> WatchDeviceSyncRecord? {
        guard gapCount > 0 || gapSamples > 0 else { return nil }
        guard var value = record(deviceID: deviceID) else { return nil }
        guard let mergedIDs = value.mergedDeviceIDs, !mergedIDs.isEmpty else { return nil }
        let current = value.legacyGapCount ?? 0
        guard gapCount > current else { return value }
        value.legacyGapCount = gapCount
        value.legacyGapSamples = max(value.legacyGapSamples ?? 0, gapSamples)
        try save(value)
        return value
    }

    private func archiveLedgerFile(at url: URL, deviceID: String) throws {
        let archiveDirectory = directory.appendingPathComponent("merged", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
        let stamp = String(Int(Date().timeIntervalSince1970))
        var destination = archiveDirectory.appendingPathComponent("\(deviceID)-\(stamp).json")
        var suffix = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = archiveDirectory.appendingPathComponent("\(deviceID)-\(stamp)-\(suffix).json")
            suffix += 1
        }
        try FileManager.default.moveItem(at: url, to: destination)
    }

    func save(_ value: WatchDeviceSyncRecord) throws {
        let data = try encoder.encode(value)
        try data.write(
            to: fileURL(for: value.deviceID),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    private func existingRecord(for batch: WatchSyncBatch) -> WatchDeviceSyncRecord {
        if let existing = record(deviceID: batch.deviceID) { return existing }
        return WatchDeviceSyncRecord(
            deviceID: batch.deviceID,
            deviceModel: batch.deviceModel,
            watchOSVersion: batch.watchOSVersion,
            lastBatchID: nil,
            lastSequence: 0,
            lastBatchAt: nil,
            firstSeenAt: .now,
            mergedSamples: 0,
            mergedDeletions: 0,
            skippedTombstoned: 0,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            importedBatchCount: 0,
            lastError: nil,
            processedBatchIDs: []
        )
    }

    private func trimProcessedIDs(_ value: inout WatchDeviceSyncRecord) {
        if value.processedBatchIDs.count > Self.processedLimit {
            value.processedBatchIDs = Array(value.processedBatchIDs.suffix(Self.processedLimit))
        }
    }

    private func fileURL(for deviceID: String) -> URL {
        directory.appendingPathComponent(deviceID + ".json")
    }
}
