import Foundation
import HealthSyncCore

/// 接收队列统计。与手表端 WatchQueueStats 字段一致，但属于 iOS 模块，避免跨 target 依赖。
struct WatchInboxStats: Equatable, Sendable {
    var batchCount: Int
    var sampleCount: Int
    var deletionCount: Int
    var byteCount: Int
    var gapCount: Int
    var acknowledgedBatchIDCount: Int
}

/// 接收批次的摘要。索引从磁盘扫描重建，不额外维护 manifest。
struct WatchInboxBatchSummary: Codable, Equatable, Sendable {
    var batchID: String
    var deviceID: String
    var sequence: Int
    var sampleCount: Int
    var deletionCount: Int
    var byteCount: Int
    var rangeStart: Date
    var rangeEnd: Date
    var receivedAt: Date
}

/// iPhone 端的待导入批次收件箱。
///
/// 每批一个 JSON 文件，文件名由内容寻址 batchID 决定；重复投递幂等。
/// 只有导入流水线确认合并后才由上层删除，收件本身不发送成功回执。
actor WatchSyncInboxStore {
    private let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("watch-sync/inbox", isDirectory: true)
    }

    func ingest(_ batch: WatchSyncBatch) throws -> WatchInboxBatchSummary {
        try batch.validate()
        let url = fileURL(for: batch.batchID)

        if let data = try? Data(contentsOf: url),
           let existing = try? HealthSyncCodec.decodeBatch(from: data),
           existing.batchID == batch.batchID {
            return summary(for: existing, byteCount: data.count)
        }

        let data = try HealthSyncCodec.encodeBatch(batch)
        try data.write(
            to: url,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        return summary(for: batch, byteCount: data.count)
    }

    func summaries() -> [WatchInboxBatchSummary] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> WatchInboxBatchSummary? in
                guard let data = try? Data(contentsOf: url),
                      let batch = try? HealthSyncCodec.decodeBatch(from: data) else { return nil }
                return summary(for: batch, byteCount: data.count)
            }
            .sorted { $0.sequence < $1.sequence }
    }

    func pendingBatches() -> [WatchSyncBatch] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                (try? Data(contentsOf: url)).flatMap { try? HealthSyncCodec.decodeBatch(from: $0) }
            }
            .sorted { $0.sequence < $1.sequence }
    }

    @discardableResult
    func remove(batchIDs: [String]) throws -> Int {
        var removed = 0
        for batchID in batchIDs {
            let url = fileURL(for: batchID)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
                removed += 1
            }
        }
        return removed
    }

    func stats() -> WatchInboxStats {
        let items = summaries()
        return WatchInboxStats(
            batchCount: items.count,
            sampleCount: items.reduce(0) { $0 + $1.sampleCount },
            deletionCount: items.reduce(0) { $0 + $1.deletionCount },
            byteCount: items.reduce(0) { $0 + $1.byteCount },
            gapCount: 0,
            acknowledgedBatchIDCount: 0
        )
    }

    private func fileURL(for batchID: String) -> URL {
        directory.appendingPathComponent(batchID.replacingOccurrences(of: ":", with: "_") + ".json")
    }

    private func summary(for batch: WatchSyncBatch, byteCount: Int) -> WatchInboxBatchSummary {
        WatchInboxBatchSummary(
            batchID: batch.batchID,
            deviceID: batch.deviceID,
            sequence: batch.sequence,
            sampleCount: batch.samples.count,
            deletionCount: batch.deletions.count,
            byteCount: byteCount,
            rangeStart: batch.rangeStart,
            rangeEnd: batch.rangeEnd,
            receivedAt: Date.now
        )
    }
}
