import Foundation
import HealthSyncCore

/// 待发队列的容量上限。
///
/// 计划 6.4 初值为 8 MB / 20,000 样本 / 200 批；2026-12-02 真机首启 30 天回填实测
/// 约 26 MB（66 批）后，8 MB 导致 31 批被淘汰并产生 gap，故上调到 64 MB /
/// 100,000 样本 / 600 批：队列仍只是传输缓冲，不是第二份长期库。
struct WatchQueueLimits: Equatable, Sendable {
    var maxBytes: Int = 64 * 1024 * 1024
    var maxSamples: Int = 100_000
    var maxBatches: Int = 600
    var recentAckLimit: Int = 500

    static let standard = WatchQueueLimits()
}

struct WatchPendingBatchEntry: Codable, Equatable, Sendable {
    var batchID: String
    var fileName: String
    var sequence: Int
    var sampleCount: Int
    var deletionCount: Int
    var byteCount: Int
    var createdAt: Date
    var rangeStart: Date
    var rangeEnd: Date
    /// 最近一次交给 WCSession 的时间；用于重试与防止同一批无限重发。
    var lastSentAt: Date? = nil
    /// 累计交给 WCSession 的次数；用于指数退避。旧 manifest 无此字段时为 nil，按 0 处理。
    var sendAttempts: Int? = nil

    /// 已发送次数（旧数据按 0 计）。
    var attemptCount: Int { sendAttempts ?? 0 }
}

struct WatchQueueManifest: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var entries: [WatchPendingBatchEntry] = []
    var gaps: [WatchGapDTO] = []
    var recentAckBatchIDs: [String] = []
}

struct WatchQueueStats: Equatable, Sendable {
    var batchCount: Int
    var sampleCount: Int
    var deletionCount: Int
    var byteCount: Int
    var gapCount: Int
    var acknowledgedBatchIDCount: Int

    static let empty = WatchQueueStats(
        batchCount: 0,
        sampleCount: 0,
        deletionCount: 0,
        byteCount: 0,
        gapCount: 0,
        acknowledgedBatchIDCount: 0
    )
}

/// 手表端待发批次队列：每批一个 JSON 文件，manifest 记录索引与缺口。
///
/// 写入顺序固定为「先写批次文件，再写 manifest」，原子写避免半写文件；
/// 启动时以 manifest 与磁盘文件互校，残片/无效文件删除，未登记的有效文件收养。
actor WatchPendingQueue {
    static let manifestFileName = "manifest.json"

    private let directory: URL
    private let limits: WatchQueueLimits
    private var manifest: WatchQueueManifest

    init(directory: URL, limits: WatchQueueLimits = .standard) throws {
        self.directory = directory
        self.limits = limits
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.manifest = try Self.loadReconciledManifest(directory: directory, limits: limits)
        try Self.persistManifest(manifest, directory: directory)
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("watch-sync/queue", isDirectory: true)
    }

    // MARK: - 查询

    func pendingEntries() -> [WatchPendingBatchEntry] {
        manifest.entries
    }

    func pendingBatchIDs() -> [String] {
        manifest.entries.map(\.batchID)
    }

    func stats() -> WatchQueueStats {
        WatchQueueStats(
            batchCount: manifest.entries.count,
            sampleCount: manifest.entries.reduce(0) { $0 + $1.sampleCount },
            deletionCount: manifest.entries.reduce(0) { $0 + $1.deletionCount },
            byteCount: manifest.entries.reduce(0) { $0 + $1.byteCount },
            gapCount: manifest.gaps.reduce(0) { $0 + $1.droppedBatchCount },
            acknowledgedBatchIDCount: manifest.recentAckBatchIDs.count
        )
    }

    /// 批次文件 URL；发送时直接把队列中的文件交给 WCSession。
    func batchFileURL(for batchID: String) -> URL? {
        guard let entry = manifest.entries.first(where: { $0.batchID == batchID }) else {
            return nil
        }
        let url = directory.appendingPathComponent(entry.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func loadBatch(batchID: String) throws -> WatchSyncBatch? {
        guard let entry = manifest.entries.first(where: { $0.batchID == batchID }) else {
            return nil
        }
        let url = directory.appendingPathComponent(entry.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let batch = try HealthSyncJSON.decode(WatchSyncBatch.self, from: Data(contentsOf: url))
        try batch.validate()
        return batch
    }

    // MARK: - 入队与缺口

    /// 入队；超过上限时淘汰最旧批次并返回新增 gap（同时持久化到 manifest）。
    @discardableResult
    func enqueue(_ batch: WatchSyncBatch) throws -> [WatchGapDTO] {
        try batch.validate()
        let fileName = Self.fileName(for: batch.batchID)
        let url = directory.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            let data = try HealthSyncJSON.encode(batch)
            try Self.writeAtomically(data, to: url)
            manifest.entries.append(WatchPendingBatchEntry(
                batchID: batch.batchID,
                fileName: fileName,
                sequence: batch.sequence,
                sampleCount: batch.samples.count,
                deletionCount: batch.deletions.count,
                byteCount: data.count,
                createdAt: batch.createdAt,
                rangeStart: batch.rangeStart,
                rangeEnd: batch.rangeEnd
            ))
        }

        let evictedGaps = evictIfNeeded()
        manifest.gaps.append(contentsOf: evictedGaps)
        try Self.persistManifest(manifest, directory: directory)
        return evictedGaps
    }

    /// 取走待上报缺口（随下一批发送）；返回后清空。
    func drainGaps() throws -> [WatchGapDTO] {
        guard !manifest.gaps.isEmpty else { return [] }
        let gaps = manifest.gaps
        manifest.gaps = []
        try Self.persistManifest(manifest, directory: directory)
        return gaps
    }

    // MARK: - 确认与拒绝

    /// 成功导入确认：删除批次文件并保留最近批 ID 供诊断/幂等。
    @discardableResult
    func acknowledge(batchIDs: [String]) throws -> Int {
        let removed = try remove(batchIDs: batchIDs)
        let unique = batchIDs.filter { !manifest.recentAckBatchIDs.contains($0) }
        manifest.recentAckBatchIDs.append(contentsOf: unique)
        if manifest.recentAckBatchIDs.count > limits.recentAckLimit {
            manifest.recentAckBatchIDs.removeFirst(manifest.recentAckBatchIDs.count - limits.recentAckLimit)
        }
        try Self.persistManifest(manifest, directory: directory)
        return removed
    }

    /// 被拒绝的批次同样删除，但不计入成功确认。
    @discardableResult
    func discard(batchIDs: [String]) throws -> Int {
        try remove(batchIDs: batchIDs)
    }

    /// 记录批次已交给 WCSession（尚未收到回执）；用于重试节流。
    @discardableResult
    func markSent(batchIDs: [String], at date: Date) throws -> Int {
        let ids = Set(batchIDs)
        var updated = 0
        for index in manifest.entries.indices where ids.contains(manifest.entries[index].batchID) {
            manifest.entries[index].lastSentAt = date
            manifest.entries[index].sendAttempts = (manifest.entries[index].sendAttempts ?? 0) + 1
            updated += 1
        }
        if updated > 0 {
            try Self.persistManifest(manifest, directory: directory)
        }
        return updated
    }

    /// 传输失败时清除发送标记，让下一轮立即重试。
    @discardableResult
    func clearSent(batchIDs: [String]) throws -> Int {
        let ids = Set(batchIDs)
        var updated = 0
        for index in manifest.entries.indices where ids.contains(manifest.entries[index].batchID) {
            guard manifest.entries[index].lastSentAt != nil else { continue }
            manifest.entries[index].lastSentAt = nil
            updated += 1
        }
        if updated > 0 {
            try Self.persistManifest(manifest, directory: directory)
        }
        return updated
    }

    // MARK: - 内部

    private func remove(batchIDs: [String]) throws -> Int {
        let ids = Set(batchIDs)
        var removed = 0
        manifest.entries.removeAll { entry in
            guard ids.contains(entry.batchID) else { return false }
            let url = directory.appendingPathComponent(entry.fileName)
            try? FileManager.default.removeItem(at: url)
            removed += 1
            return true
        }
        try Self.persistManifest(manifest, directory: directory)
        return removed
    }

    private func evictIfNeeded() -> [WatchGapDTO] {
        var gaps: [WatchGapDTO] = []
        func overLimit(_ stats: WatchQueueStats) -> Bool {
            stats.batchCount > limits.maxBatches
                || stats.sampleCount > limits.maxSamples
                || stats.byteCount > limits.maxBytes
        }
        func currentStats() -> WatchQueueStats {
            WatchQueueStats(
                batchCount: manifest.entries.count,
                sampleCount: manifest.entries.reduce(0) { $0 + $1.sampleCount },
                deletionCount: manifest.entries.reduce(0) { $0 + $1.deletionCount },
                byteCount: manifest.entries.reduce(0) { $0 + $1.byteCount },
                gapCount: manifest.gaps.count,
                acknowledgedBatchIDCount: manifest.recentAckBatchIDs.count
            )
        }

        while overLimit(currentStats()), !manifest.entries.isEmpty {
            let entry = manifest.entries.removeFirst()
            let url = directory.appendingPathComponent(entry.fileName)
            try? FileManager.default.removeItem(at: url)
            gaps.append(WatchGapDTO(
                rangeStart: entry.rangeStart,
                rangeEnd: entry.rangeEnd,
                sampleCount: entry.sampleCount,
                droppedBatchCount: 1,
                reason: "queueLimit"
            ))
        }
        return gaps
    }

    // MARK: - 文件互校

    private static func loadReconciledManifest(directory: URL, limits: WatchQueueLimits) throws -> WatchQueueManifest {
        let fm = FileManager.default
        let contents = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in contents where url.lastPathComponent.hasSuffix(".tmp") {
            try? fm.removeItem(at: url)
        }

        var loaded = WatchQueueManifest()
        let manifestURL = directory.appendingPathComponent(manifestFileName)
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? HealthSyncJSON.decode(WatchQueueManifest.self, from: data) {
            loaded = decoded
        }

        var validEntries: [WatchPendingBatchEntry] = []
        for entry in loaded.entries {
            let url = directory.appendingPathComponent(entry.fileName)
            guard let data = try? Data(contentsOf: url),
                  let batch = try? HealthSyncJSON.decode(WatchSyncBatch.self, from: data),
                  (try? batch.validate()) != nil,
                  batch.batchID == entry.batchID else {
                continue
            }
            var fixed = entry
            fixed.lastSentAt = entry.lastSentAt
            fixed.sampleCount = batch.samples.count
            fixed.deletionCount = batch.deletions.count
            fixed.byteCount = data.count
            fixed.sequence = batch.sequence
            fixed.createdAt = batch.createdAt
            fixed.rangeStart = batch.rangeStart
            fixed.rangeEnd = batch.rangeEnd
            validEntries.append(fixed)
        }

        // manifest 丢失或崩溃在写 manifest 之前：收养磁盘上已验证的有效批次。
        var knownIDs = Set(validEntries.map(\.batchID))
        var knownFiles = Set(validEntries.map(\.fileName))
        for url in contents where url.pathExtension == "json" && url.lastPathComponent != manifestFileName {
            guard !knownFiles.contains(url.lastPathComponent) else { continue }
            guard let data = try? Data(contentsOf: url),
                  let batch = try? HealthSyncJSON.decode(WatchSyncBatch.self, from: data),
                  (try? batch.validate()) != nil,
                  !knownIDs.contains(batch.batchID) else {
                try? fm.removeItem(at: url)
                continue
            }
            validEntries.append(WatchPendingBatchEntry(
                batchID: batch.batchID,
                fileName: url.lastPathComponent,
                sequence: batch.sequence,
                sampleCount: batch.samples.count,
                deletionCount: batch.deletions.count,
                byteCount: data.count,
                createdAt: batch.createdAt,
                rangeStart: batch.rangeStart,
                rangeEnd: batch.rangeEnd
            ))
            knownIDs.insert(batch.batchID)
            knownFiles.insert(url.lastPathComponent)
        }

        loaded.entries = validEntries.sorted { $0.sequence < $1.sequence }
        if loaded.recentAckBatchIDs.count > limits.recentAckLimit {
            loaded.recentAckBatchIDs.removeFirst(loaded.recentAckBatchIDs.count - limits.recentAckLimit)
        }
        return loaded
    }

    private static func persistManifest(_ manifest: WatchQueueManifest, directory: URL) throws {
        let url = directory.appendingPathComponent(manifestFileName)
        let data = try HealthSyncJSON.encode(manifest)
        try writeAtomically(data, to: url)
    }

    private static func writeAtomically(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    static func fileName(for batchID: String) -> String {
        batchID.replacingOccurrences(of: ":", with: "_") + ".json"
    }
}
