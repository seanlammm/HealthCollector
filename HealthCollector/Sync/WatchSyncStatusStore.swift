import Foundation
import HealthSyncCore

/// iPhone 端保存每台手表最近一次状态快照（applicationContext，覆盖写）。
/// 一条手表状态快照及其文件更新时间；导出时用时间判断实例是否已退役。
struct WatchSyncStateEntry: Sendable {
    let state: WatchSyncState
    let modifiedAt: Date
}

actor WatchSyncStatusStore {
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
        return base.appendingPathComponent("watch-sync/state", isDirectory: true)
    }

    func save(_ state: WatchSyncState) throws {
        try state.validate()
        let url = fileURL(for: state.deviceID)
        let data = try HealthSyncCodec.encodeState(state)
        try data.write(
            to: url,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    func load(deviceID: String) throws -> WatchSyncState? {
        let url = fileURL(for: deviceID)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try HealthSyncCodec.decodeState(from: data)
    }

    func allStates() -> [WatchSyncState] {
        allStateEntries().map(\.state)
    }

    /// 全部状态快照及各自的文件更新时间（按 deviceID 排序）。
    ///
    /// 导出需要区分「仍在服役的手表」和「重装/换表后留下的历史实例」：
    /// 历史实例的 pending/gap 永远等不到新数据，不能让每次导出都保持 partial。
    func allStateEntries() -> [WatchSyncStateEntry] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> WatchSyncStateEntry? in
                guard let state = (try? Data(contentsOf: url)).flatMap({ try? HealthSyncCodec.decodeState(from: $0) }) else {
                    return nil
                }
                let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return WatchSyncStateEntry(state: state, modifiedAt: modifiedAt)
            }
            .sorted { $0.state.deviceID < $1.state.deviceID }
    }

    /// 只返回最近仍在更新的状态快照。
    ///
    /// 旧设备（重装/换表后不再上报）的状态文件会一直留着；按过期状态补发回执
    /// 只会产生 ackDeviceMismatch 噪声（2026-12-08 真机：旧设备 pending 175 的
    /// 状态在每次后台刷新时都被重发，手表侧全部拒绝）。
    func recentStates(within interval: TimeInterval, now: Date = Date()) -> [WatchSyncState] {
        let cutoff = now.addingTimeInterval(-interval)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> WatchSyncState? in
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                guard let modified, modified >= cutoff else { return nil }
                return (try? Data(contentsOf: url)).flatMap { try? HealthSyncCodec.decodeState(from: $0) }
            }
            .sorted { $0.deviceID < $1.deviceID }
    }

    /// 把指定历史实例的状态快照移到 archived/ 子目录归档。
    ///
    /// 只在台账已把该实例归并进当前设备后调用：清掉旧状态，导出 manifest 不再
    /// 按多个 deviceID 分裂展示，也不会再对旧实例补发回执。
    /// 返回实际归档的 deviceID（文件不存在或不是合法状态的跳过）。
    @discardableResult
    func archiveStates(deviceIDs: [String]) throws -> [String] {
        guard !deviceIDs.isEmpty else { return [] }
        let archiveDirectory = directory.appendingPathComponent("archived", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
        var archived: [String] = []
        for deviceID in deviceIDs {
            let url = fileURL(for: deviceID)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let stamp = String(Int(Date().timeIntervalSince1970))
            var destination = archiveDirectory.appendingPathComponent("\(deviceID)-\(stamp).json")
            var suffix = 1
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = archiveDirectory.appendingPathComponent("\(deviceID)-\(stamp)-\(suffix).json")
                suffix += 1
            }
            do {
                try FileManager.default.moveItem(at: url, to: destination)
                archived.append(deviceID)
            } catch {
                continue
            }
        }
        return archived
    }

    /// 已归档状态快照里这些历史实例的缺口合计。
    ///
    /// 用于归并已发生、缺口却还没记进台账的补救：旧状态文件已移入 archived/，
    /// 其中的 gapCount 仍能还原成 legacyGap，避免 manifest 显示 0 把历史缺口洗掉。
    func archivedGapTotals(deviceIDs: Set<String>) -> Int {
        guard !deviceIDs.isEmpty else { return 0 }
        let archiveDirectory = directory.appendingPathComponent("archived", isDirectory: true)
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: archiveDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        var gapCount = 0
        var seen = Set<String>()
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let state = try? HealthSyncCodec.decodeState(from: data),
                  deviceIDs.contains(state.deviceID),
                  seen.insert(state.deviceID).inserted
            else { continue }
            gapCount += state.gapCount
        }
        return gapCount
    }

    private func fileURL(for deviceID: String) -> URL {
        directory.appendingPathComponent(deviceID + ".json")
    }
}
