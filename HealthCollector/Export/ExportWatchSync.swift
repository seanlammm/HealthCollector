import Foundation
import HealthSyncCore

/// 手表同步在导出 manifest 中的设备状态口径。
/// 只记录同步元数据（批次、字节、缺口、拒绝、合并计数），不含健康数值。
enum ExportWatchSyncDeviceStatus {
    static let idle = "idle"
    static let pending = "pending"
    static let gaps = "gaps"
    static let rejected = "rejected"
    /// 已退役的历史手表实例：长期未上报，其 pending/gap 不计入本次导出的完整性判断。
    static let retired = "retired"
}

struct ExportWatchDeviceSyncRecord: Codable, Equatable, Sendable {
    let deviceID: String
    let deviceModel: String?
    let watchOSVersion: String?
    let status: String
    let pendingBatchCount: Int
    let pendingSampleCount: Int
    let pendingBytes: Int
    let gapCount: Int
    let gapSamples: Int
    let rejectedBatchCount: Int
    let mergedSamples: Int
    let mergedDeletions: Int
    let importedBatchCount: Int
    let lastBatchAt: Date?
    let firstSeenAt: Date?
    let lastError: String?
    /// 已归并进本台账的历史手表实例（重装/换表后的旧 deviceID）。
    var mergedDeviceIDs: [String]? = nil
    /// 归并前旧实例的缺口计数；仅作历史记录，不计入顶层完整性判定。
    var legacyGapCount: Int? = nil
    /// 归并前旧实例缺口涉及的样本数；仅作历史记录。
    var legacyGapSamples: Int? = nil
}

/// 导出边界时刻的手表同步快照。manifest 只记录“本机 iPhone 已知”的状态：
/// 收件箱里尚未导入的批次、手表上报的待发队列、已导入台账的合并/缺口/拒绝计数。
struct ExportWatchSyncSnapshot: Codable, Equatable, Sendable {
    let contractVersion: Int
    let status: String
    let pendingBatchCount: Int
    let pendingSampleCount: Int
    let pendingBytes: Int
    let gapCount: Int
    let gapSamples: Int
    let rejectedBatchCount: Int
    let devices: [ExportWatchDeviceSyncRecord]

    static let empty = ExportWatchSyncSnapshot(
        contractVersion: 1,
        status: ExportWatchSyncDeviceStatus.idle,
        pendingBatchCount: 0,
        pendingSampleCount: 0,
        pendingBytes: 0,
        gapCount: 0,
        gapSamples: 0,
        rejectedBatchCount: 0,
        devices: []
    )

    var isComplete: Bool { status == ExportWatchSyncDeviceStatus.idle }

    /// 不能判 completeForSelectedScope 的原因；按“拒绝 > 缺口 > 待同步”的严重度排序。
    var statusReasons: [String] {
        var reasons: [String] = []
        if rejectedBatchCount > 0 {
            reasons.append("存在被 iPhone 拒绝的手表批次；本次导出不声称完整。")
        }
        if gapCount > 0 {
            reasons.append("手表待发队列发生过缺口（已丢弃批次）；本次导出不声称完整。")
        }
        if pendingBatchCount > 0 {
            reasons.append("手表端仍有未同步批次；本次导出不声称完整。")
        }
        return reasons
    }

    var diagnostics: [ExportDiagnostic] {
        devices.flatMap { device -> [ExportDiagnostic] in
            if device.status == ExportWatchSyncDeviceStatus.retired {
                return [ExportDiagnostic(
                    code: "watchSyncRetiredDevice",
                    severity: "info",
                    identifier: device.deviceID,
                    message: "手表 \(device.deviceModel ?? device.deviceID) 是已退役的历史实例（长期未上报）；其最后已知待发 \(device.pendingBatchCount) 批、缺口 \(device.gapCount) 个不计入本次完整性判断。"
                )]
            }
            var items: [ExportDiagnostic] = []
            if device.pendingBatchCount > 0 {
                items.append(ExportDiagnostic(
                    code: "watchSyncPendingBatches",
                    severity: "warning",
                    identifier: device.deviceID,
                    message: "手表 \(device.deviceModel ?? device.deviceID) 仍有 \(device.pendingBatchCount) 个批次、\(device.pendingSampleCount) 条样本待同步。"
                ))
            }
            if device.gapCount > 0 {
                items.append(ExportDiagnostic(
                    code: "watchSyncGaps",
                    severity: "warning",
                    identifier: device.deviceID,
                    message: "手表 \(device.deviceModel ?? device.deviceID) 的待发队列出现 \(device.gapCount) 个缺口、涉及 \(device.gapSamples) 条样本。"
                ))
            }
            if device.rejectedBatchCount > 0 {
                items.append(ExportDiagnostic(
                    code: "watchSyncRejectedBatches",
                    severity: "warning",
                    identifier: device.deviceID,
                    message: "手表 \(device.deviceModel ?? device.deviceID) 有 \(device.rejectedBatchCount) 个批次被 iPhone 拒绝。"
                ))
            }
            if let error = device.lastError, !error.isEmpty {
                items.append(ExportDiagnostic(
                    code: "watchSyncLastError",
                    severity: "info",
                    identifier: device.deviceID,
                    message: "手表同步最近错误：\(error)"
                ))
            }
            if let merged = device.mergedDeviceIDs, !merged.isEmpty {
                let legacyGaps = device.legacyGapCount ?? 0
                let legacyGapSamples = device.legacyGapSamples ?? 0
                let gapDetail = legacyGapSamples > 0
                    ? "其中历史缺口 \(legacyGaps) 个、涉及 \(legacyGapSamples) 条样本"
                    : "其中历史缺口 \(legacyGaps) 个"
                items.append(ExportDiagnostic(
                    code: "watchSyncMergedHistory",
                    severity: "info",
                    identifier: device.deviceID,
                    message: "已把 \(merged.count) 个历史手表实例的台账并入当前设备；\(gapDetail)，数据已不可恢复，不计入本次完整性判断。"
                ))
            }
            return items
        }
    }

    /// 纯函数聚合，便于单元测试；输入都已是 iPhone 端可读的同步元数据。
    /// - Parameters:
    ///   - stateModifiedAt: 各设备状态文件的最后更新时间；用于识别退役实例。
    ///   - now: 判定退役的基准时间（测试注入）。
    ///   - retireAfter: 距最近一次状态更新超过多久视为退役；必须在所有新状态都更新过之后才生效，
    ///     避免只在其中一台手表短暂离线时把仍在服役的设备误判为退役。
    static func make(
        inboxSummaries: [WatchInboxBatchSummary],
        records: [WatchDeviceSyncRecord],
        states: [WatchSyncState],
        stateModifiedAt: [String: Date] = [:],
        now: Date = Date(),
        retireAfter: TimeInterval = 12 * 60 * 60
    ) -> ExportWatchSyncSnapshot {
        let inboxDeviceIDs = Set(inboxSummaries.map(\.deviceID))
        let newestStateDate = stateModifiedAt.values.max()
        func isRetired(_ deviceID: String) -> Bool {
            guard !inboxDeviceIDs.contains(deviceID),
                  let newest = newestStateDate,
                  let modified = stateModifiedAt[deviceID]
            else { return false }
            return now.timeIntervalSince(modified) > retireAfter
                && newest.timeIntervalSince(modified) > retireAfter
        }

        struct Aggregate {
            var pendingBatches = 0
            var pendingSamples = 0
            var pendingBytes = 0
            var gapCount = 0
            var gapSamples = 0
            var rejectedBatches = 0
            var mergedSamples = 0
            var mergedDeletions = 0
            var importedBatches = 0
            var lastBatchAt: Date?
            var firstSeenAt: Date?
            var deviceModel: String?
            var watchOSVersion: String?
            var lastError: String?
            var retired = false
            var mergedDeviceIDs: [String] = []
            var legacyGapCount = 0
            var legacyGapSamples = 0
        }

        var aggregates: [String: Aggregate] = [:]

        for summary in inboxSummaries {
            var value = aggregates[summary.deviceID] ?? Aggregate()
            value.pendingBatches += 1
            value.pendingSamples += summary.sampleCount
            value.pendingBytes += summary.byteCount
            aggregates[summary.deviceID] = value
        }

        for record in records {
            var value = aggregates[record.deviceID] ?? Aggregate()
            value.gapCount = max(value.gapCount, record.gapCount)
            value.gapSamples = max(value.gapSamples, record.gapSamples)
            value.rejectedBatches = max(value.rejectedBatches, record.rejectedBatchCount)
            value.mergedSamples = max(value.mergedSamples, record.mergedSamples)
            value.mergedDeletions = max(value.mergedDeletions, record.mergedDeletions)
            value.importedBatches = max(value.importedBatches, record.importedBatchCount)
            if let last = record.lastBatchAt {
                value.lastBatchAt = max(value.lastBatchAt ?? last, last)
            }
            if let first = value.firstSeenAt {
                value.firstSeenAt = min(first, record.firstSeenAt)
            } else {
                value.firstSeenAt = record.firstSeenAt
            }
            value.deviceModel = value.deviceModel ?? record.deviceModel
            value.watchOSVersion = value.watchOSVersion ?? record.watchOSVersion
            value.lastError = value.lastError ?? record.lastError
            value.legacyGapCount = max(value.legacyGapCount, record.legacyGapCount ?? 0)
            value.legacyGapSamples = max(value.legacyGapSamples, record.legacyGapSamples ?? 0)
            if let merged = record.mergedDeviceIDs {
                value.mergedDeviceIDs.append(contentsOf: merged)
            }
            aggregates[record.deviceID] = value
        }

        for state in states {
            var value = aggregates[state.deviceID] ?? Aggregate()
            if isRetired(state.deviceID) { value.retired = true }
            // 手表上报的待发队列可能大于本机收件箱（例如 ack 未送达、文件尚未抵达）；
            // 取较大值，避免把“手表认为还没发完”误判成已完成。
            value.pendingBatches = max(value.pendingBatches, state.pendingBatchCount)
            value.pendingSamples = max(value.pendingSamples, state.pendingSampleCount)
            value.pendingBytes = max(value.pendingBytes, state.pendingBytes)
            value.gapCount = max(value.gapCount, state.gapCount)
            value.rejectedBatches = max(value.rejectedBatches, state.rejectedBatchCount)
            value.deviceModel = value.deviceModel ?? state.deviceModel ?? state.deviceLocalizedName
            value.watchOSVersion = value.watchOSVersion ?? state.watchOSVersion
            value.lastError = value.lastError ?? state.lastErrorCode
            aggregates[state.deviceID] = value
        }

        let devices = aggregates.keys.sorted().compactMap { deviceID -> ExportWatchDeviceSyncRecord? in
            guard let value = aggregates[deviceID] else { return nil }
            let status: String
            if value.retired {
                status = ExportWatchSyncDeviceStatus.retired
            } else if value.rejectedBatches > 0 {
                status = ExportWatchSyncDeviceStatus.rejected
            } else if value.gapCount > 0 {
                status = ExportWatchSyncDeviceStatus.gaps
            } else if value.pendingBatches > 0 {
                status = ExportWatchSyncDeviceStatus.pending
            } else {
                status = ExportWatchSyncDeviceStatus.idle
            }
            return ExportWatchDeviceSyncRecord(
                deviceID: deviceID,
                deviceModel: value.deviceModel,
                watchOSVersion: value.watchOSVersion,
                status: status,
                pendingBatchCount: value.pendingBatches,
                pendingSampleCount: value.pendingSamples,
                pendingBytes: value.pendingBytes,
                gapCount: value.gapCount,
                gapSamples: value.gapSamples,
                rejectedBatchCount: value.rejectedBatches,
                mergedSamples: value.mergedSamples,
                mergedDeletions: value.mergedDeletions,
                importedBatchCount: value.importedBatches,
                lastBatchAt: value.lastBatchAt,
                firstSeenAt: value.firstSeenAt,
                lastError: value.lastError,
                mergedDeviceIDs: value.mergedDeviceIDs.isEmpty ? nil : value.mergedDeviceIDs,
                legacyGapCount: value.legacyGapCount > 0 ? value.legacyGapCount : nil,
                legacyGapSamples: value.legacyGapSamples > 0 ? value.legacyGapSamples : nil
            )
        }

        // 退役实例的计数只保留在 devices 明细里，不参与本次导出的完整性判定。
        let activeDevices = devices.filter { $0.status != ExportWatchSyncDeviceStatus.retired }
        let pendingBatches = activeDevices.reduce(0) { $0 + $1.pendingBatchCount }
        let pendingSamples = activeDevices.reduce(0) { $0 + $1.pendingSampleCount }
        let pendingBytes = activeDevices.reduce(0) { $0 + $1.pendingBytes }
        let gapCount = activeDevices.reduce(0) { $0 + $1.gapCount }
        let gapSamples = activeDevices.reduce(0) { $0 + $1.gapSamples }
        let rejected = activeDevices.reduce(0) { $0 + $1.rejectedBatchCount }
        let status: String
        if rejected > 0 {
            status = ExportWatchSyncDeviceStatus.rejected
        } else if gapCount > 0 {
            status = ExportWatchSyncDeviceStatus.gaps
        } else if pendingBatches > 0 {
            status = ExportWatchSyncDeviceStatus.pending
        } else {
            status = ExportWatchSyncDeviceStatus.idle
        }

        return ExportWatchSyncSnapshot(
            contractVersion: 1,
            status: status,
            pendingBatchCount: pendingBatches,
            pendingSampleCount: pendingSamples,
            pendingBytes: pendingBytes,
            gapCount: gapCount,
            gapSamples: gapSamples,
            rejectedBatchCount: rejected,
            devices: devices
        )
    }
}

/// 导出完整性状态的统一判定：类型采集完整性、载荷原因与手表同步原因合并。
enum ExportBoundaryStatus {
    struct Resolution: Equatable {
        let status: ExportStatus
        let reasons: [String]
    }

    static func resolve(
        collectionComplete: Bool,
        watchSync: ExportWatchSyncSnapshot,
        payloadReasons: [String],
        samplePayloadIncompleteCount: Int = 0,
        additionalReasons: [String] = []
    ) -> Resolution {
        var reasons: [String] = []
        if !collectionComplete {
            reasons.append("存在未完成、失败或未开始的已启用类型；本次不是该范围的完整快照。")
        }
        if samplePayloadIncompleteCount > 0 {
            // 2026-12-09：4B72F0D2 的 partial 实际来自 29 条心率样本的载荷/单位不完整
            // （HealthKit 原始值就没有 unit），不是类型检查点。分开写明原因，
            // 避免用户按「检查点」方向反复补采也消不掉。
            reasons.append("有 \(samplePayloadIncompleteCount) 条记录存在未完整读取的载荷或单位；本次不是该范围的完整快照。")
        }
        for reason in payloadReasons where !reasons.contains(reason) {
            reasons.append(reason)
        }
        for reason in watchSync.statusReasons where !reasons.contains(reason) {
            reasons.append(reason)
        }
        for reason in additionalReasons where !reasons.contains(reason) {
            reasons.append(reason)
        }
        let status: ExportStatus = reasons.isEmpty ? .completeForSelectedScope : .partial
        return Resolution(status: status, reasons: reasons)
    }
}
