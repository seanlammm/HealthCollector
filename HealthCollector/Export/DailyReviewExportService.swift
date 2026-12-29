import Foundation
import HealthSyncCore

/// 011h：每日回顾的独立导出副本。写两份可脱离 App 读取的 JSON：
/// `daily_reviews.json`（数据）与 `manifest.json`（状态、同步口径、文件大小与 SHA-256）。
/// 不会生成 HealthKit 数值导出，不会写系统通知，不修改任何评分或传感器事实。
struct DailyReviewExportOutcome: Equatable, Sendable {
    let directoryURL: URL
    let manifestURL: URL
    let payloadURL: URL
    let manifest: DailyReviewExportManifest
    let payload: DailyReviewExportPayload
}

enum DailyReviewExportError: LocalizedError, Equatable {
    case demoDataBlocked
    case unsafeFileEntry(String)
    case missingFile(String)
    case manifestInvalid(String)
    case payloadInvalid(String)
    case verificationFailed(String)

    var errorDescription: String? {
        switch self {
        case .demoDataBlocked:
            return "演示模式使用合成数据，不生成每日回顾导出副本；请切换到真实采集模式。"
        case .unsafeFileEntry(let path): return "导出清单含不安全文件路径：\(path)"
        case .missingFile(let path): return "导出副本缺少文件：\(path)"
        case .manifestInvalid(let reason): return "导出清单无效：\(reason)"
        case .payloadInvalid(let reason): return "导出数据无效：\(reason)"
        case .verificationFailed(let reason): return "导出副本校验失败：\(reason)"
        }
    }
}

enum DailyReviewExportService {
    static let schemaVersion = 1
    static let exportKind = "dailyReview"
    static let payloadFileName = "daily_reviews.json"
    static let manifestFileName = "manifest.json"

    /// 把 iPhone 已知的手表同步快照转成导出清单口径。
    /// 只对“本机已知”的状态负责；pending/gap/rejected 有任何一项都不得声称完整。
    static func watchSyncMarker(for snapshot: ExportWatchSyncSnapshot) -> DailyReviewExportWatchSync {
        let isComplete = snapshot.isComplete && snapshot.statusReasons.isEmpty
        let reasons: [String]
        if isComplete {
            reasons = []
        } else if snapshot.statusReasons.isEmpty {
            reasons = ["手表同步状态为 \(snapshot.status)，尚不能确认全部同步；本次导出不声称完整。"]
        } else {
            reasons = snapshot.statusReasons
        }
        let countParts: [String] = [
            snapshot.pendingBatchCount > 0 ? "待同步 \(snapshot.pendingBatchCount) 批 / \(snapshot.pendingSampleCount) 条样本 / \(snapshot.pendingBytes) 字节" : nil,
            snapshot.gapCount > 0 ? "队列缺口 \(snapshot.gapCount) 个 / 涉及 \(snapshot.gapSamples) 条样本" : nil,
            snapshot.rejectedBatchCount > 0 ? "被拒绝批次 \(snapshot.rejectedBatchCount) 批" : nil
        ].compactMap { $0 }
        let notice: String
        if isComplete {
            notice = "iPhone 已知的手表同步状态为 idle，无待同步批次。"
        } else if countParts.isEmpty {
            notice = "未同步：手表同步状态为 \(snapshot.status)，尚不能确认全部同步。本次导出不声称完整。"
        } else {
            notice = "未同步：" + countParts.joined(separator: "；") + "。本次导出不声称完整。"
        }
        return DailyReviewExportWatchSync(
            isComplete: isComplete,
            status: snapshot.status,
            pendingBatchCount: snapshot.pendingBatchCount,
            pendingSampleCount: snapshot.pendingSampleCount,
            pendingBytes: snapshot.pendingBytes,
            gapCount: snapshot.gapCount,
            gapSamples: snapshot.gapSamples,
            rejectedBatchCount: snapshot.rejectedBatchCount,
            statusReasons: reasons,
            notice: notice
        )
    }

    /// 写出独立副本。status=complete 仅当手表同步完好且不包含固定样例数据。
    /// 任一 incomplete 条件都会使 status=partial 并写明确原因；哈希固定按磁盘字节计算。
    static func export(
        reviews: [DailyReviewSnapshot],
        watchSync: ExportWatchSyncSnapshot,
        generatedAt: Date = Date(),
        appVersion: String = DataContract.appVersion,
        timeZoneIdentifier: String = TimeZone.current.identifier,
        exportsDirectory: URL = StoragePaths.exportsDirectory,
        isDemoMode: Bool = false
    ) throws -> DailyReviewExportOutcome {
        let containsFixtureData = reviews.contains { $0.isFixture }
        // 普通演示模式只有合成数据，不能产出可被当成真实个人记录的副本（DEF-011-011）。
        // 仅保留既有的固定样例 partial 导出（明确标 isFixture），供界面/格式验收。
        if isDemoMode && !containsFixtureData {
            throw DailyReviewExportError.demoDataBlocked
        }
        let marker = watchSyncMarker(for: watchSync)
        var reasons = marker.statusReasons
        if containsFixtureData {
            reasons.append("包含固定样例数据（isFixture=true），不能作为真实个人记录。")
        }
        let status: DailyReviewExportStatus = marker.isComplete && !containsFixtureData ? .complete : .partial
        let exportID = UUID().uuidString.lowercased()
        let directoryURL = exportsDirectory.appendingPathComponent("DailyReviewExport_\(exportID)", isDirectory: true)
        let payloadURL = directoryURL.appendingPathComponent(payloadFileName)
        let manifestURL = directoryURL.appendingPathComponent(manifestFileName)
        let payload = DailyReviewExportPayload(
            schemaVersion: schemaVersion,
            generatedAt: generatedAt,
            timeZoneIdentifier: timeZoneIdentifier,
            reviews: reviews
        )
        do {
            let payloadData = try HealthSyncJSON.encode(payload)
            try ProtectedFileWriter.write(payloadData, to: payloadURL, excludeFromBackup: true)
            let payloadEntry = DailyReviewExportFileEntry(
                path: payloadFileName,
                bytes: payloadData.count,
                sha256: HealthSyncJSON.sha256Hex(payloadData)
            )
            let manifest = DailyReviewExportManifest(
                schemaVersion: schemaVersion,
                exportKind: exportKind,
                exportID: exportID,
                generatedAt: generatedAt,
                appVersion: appVersion,
                timeZoneIdentifier: timeZoneIdentifier,
                status: status,
                statusReasons: reasons,
                reviewCount: reviews.count,
                containsFixtureData: containsFixtureData,
                watchSync: marker,
                files: [payloadEntry]
            )
            let manifestData = try HealthSyncJSON.encode(manifest)
            try ProtectedFileWriter.write(manifestData, to: manifestURL, excludeFromBackup: true)
            let outcome = DailyReviewExportOutcome(
                directoryURL: directoryURL,
                manifestURL: manifestURL,
                payloadURL: payloadURL,
                manifest: manifest,
                payload: payload
            )
            _ = try verifyExport(at: directoryURL)
            return outcome
        } catch {
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }
    }

    /// 从目录读取并验证清单与文件哈希；也用于导出后自检与离线读取测试。
    static func verifyExport(at directoryURL: URL) throws -> DailyReviewExportOutcome {
        let manifestURL = directoryURL.appendingPathComponent(manifestFileName)
        let manifestData: Data
        do { manifestData = try Data(contentsOf: manifestURL) } catch { throw DailyReviewExportError.missingFile(manifestFileName) }
        let manifest: DailyReviewExportManifest
        do { manifest = try HealthSyncJSON.decode(DailyReviewExportManifest.self, from: manifestData) } catch {
            throw DailyReviewExportError.manifestInvalid("JSON 无法解码：\(error.localizedDescription)")
        }
        guard manifest.schemaVersion == schemaVersion else { throw DailyReviewExportError.manifestInvalid("schemaVersion 不是 1") }
        guard manifest.exportKind == exportKind else { throw DailyReviewExportError.manifestInvalid("exportKind 不是 dailyReview") }
        guard manifest.exportID == directoryURL.lastPathComponent.replacingOccurrences(of: "DailyReviewExport_", with: "") else {
            throw DailyReviewExportError.manifestInvalid("exportID 与目录名不一致")
        }
        guard !manifest.files.isEmpty else { throw DailyReviewExportError.manifestInvalid("files 为空") }
        var seenPaths = Set<String>()
        for entry in manifest.files {
            guard !seenPaths.contains(entry.path) else { throw DailyReviewExportError.manifestInvalid("files 路径重复：\(entry.path)") }
            seenPaths.insert(entry.path)
            guard (try? SafePath.validatedRelativePath(entry.path)) == entry.path else {
                throw DailyReviewExportError.unsafeFileEntry(entry.path)
            }
            let url = directoryURL.appendingPathComponent(entry.path)
            let data: Data
            do { data = try Data(contentsOf: url) } catch { throw DailyReviewExportError.missingFile(entry.path) }
            guard data.count == entry.bytes else { throw DailyReviewExportError.verificationFailed("\(entry.path) 字节数 \(data.count) 不等于清单 \(entry.bytes)") }
            guard HealthSyncJSON.sha256Hex(data) == entry.sha256 else { throw DailyReviewExportError.verificationFailed("\(entry.path) SHA-256 不匹配") }
        }
        guard seenPaths.contains(payloadFileName) else { throw DailyReviewExportError.manifestInvalid("files 未列出 daily_reviews.json") }
        let payloadURL = directoryURL.appendingPathComponent(payloadFileName)
        let payloadData = try Data(contentsOf: payloadURL)
        let payload: DailyReviewExportPayload
        do { payload = try HealthSyncJSON.decode(DailyReviewExportPayload.self, from: payloadData) } catch {
            throw DailyReviewExportError.payloadInvalid("JSON 无法解码：\(error.localizedDescription)")
        }
        guard payload.schemaVersion == 1 else { throw DailyReviewExportError.payloadInvalid("schemaVersion 不是 1") }
        guard payload.reviews.count == manifest.reviewCount else { throw DailyReviewExportError.payloadInvalid("reviewCount 与 reviews 数量不一致") }
        guard payload.reviews.contains(where: { $0.isFixture }) == manifest.containsFixtureData else {
            throw DailyReviewExportError.payloadInvalid("containsFixtureData 与 reviews 不一致")
        }
        guard manifest.status == .complete ? (manifest.watchSync.isComplete && !manifest.containsFixtureData) : true else {
            throw DailyReviewExportError.manifestInvalid("complete 状态与同步/样例标记不一致")
        }
        if manifest.status == .partial && manifest.statusReasons.isEmpty {
            throw DailyReviewExportError.manifestInvalid("partial 状态缺少原因")
        }
        return DailyReviewExportOutcome(directoryURL: directoryURL, manifestURL: manifestURL, payloadURL: payloadURL, manifest: manifest, payload: payload)
    }
}
