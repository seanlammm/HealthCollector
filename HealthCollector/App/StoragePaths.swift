import Foundation

enum StorageError: LocalizedError {
    case protectionFailed(String, String)
    case backupExclusionFailed(String, String)
    case directoryCreationFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .protectionFailed(let path, let reason):
            return "无法为 \(path) 设置文件保护：\(reason)"
        case .backupExclusionFailed(let path, let reason):
            return "无法把 \(path) 排除出备份：\(reason)"
        case .directoryCreationFailed(let path, let reason):
            return "无法创建目录 \(path)：\(reason)"
        }
    }
}

enum StoragePaths {
    static let appFolderName = "HealthCollector"

    static var applicationSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(appFolderName, isDirectory: true)
    }

    static var storeDirectory: URL { applicationSupport.appendingPathComponent("Store", isDirectory: true) }
    static var storeURL: URL { storeDirectory.appendingPathComponent("HealthCollector.store") }
    static var payloadsDirectory: URL { applicationSupport.appendingPathComponent("Payloads", isDirectory: true) }
    /// 011-0 能力摸底的本机状态（不含健康数值，只有计数/时间/电量）。
    static var capabilityProbeDirectory: URL { applicationSupport.appendingPathComponent("CapabilityProbe", isDirectory: true) }
    /// 011h 每日回顾的选填反馈（演示与真实模式分文件隔离）。
    static var dailyReviewDirectory: URL { applicationSupport.appendingPathComponent("DailyReview", isDirectory: true) }
    /// 011i 诊断实验参数文件（仅阈值与修改历史，不含健康明细）。
    static var diagnosticsDirectory: URL { applicationSupport.appendingPathComponent("Diagnostics", isDirectory: true) }
    /// 011j 手机实时偏离提醒状态（事件、待评卡、通知 intent 标识与响应时间；不含健康数值）。
    static var statusIntegrationDirectory: URL { applicationSupport.appendingPathComponent("StatusIntegration", isDirectory: true) }
    static var statusIntegrationStateURL: URL { statusIntegrationDirectory.appendingPathComponent("state.json") }
    static var demoPayloadsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("HealthCollectorDemoPayloads", isDirectory: true)
    }
    static var exportsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("HealthExports", isDirectory: true)
    }

    /// 保护/备份排除失败必须抛错；调用方据此阻止真实采集，而不是静默报告已启用。
    @discardableResult
    static func prepare() throws -> URL {
        let fm = FileManager.default
        let protectedDirectories = [applicationSupport, storeDirectory, payloadsDirectory, exportsDirectory, capabilityProbeDirectory, dailyReviewDirectory, diagnosticsDirectory, statusIntegrationDirectory]
        for directory in protectedDirectories + [demoPayloadsDirectory] {
            do {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw StorageError.directoryCreationFailed(directory.path, error.localizedDescription)
            }
        }
        for directory in protectedDirectories {
            try applyProtection(to: directory)
            try excludeFromBackup(directory)
        }
        return applicationSupport
    }

    static func applyProtection(to url: URL) throws {
        #if os(iOS)
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            throw StorageError.protectionFailed(url.path, error.localizedDescription)
        }
        #endif
    }

    static func applyProtectionRecursively(to url: URL) throws {
        try applyProtection(to: url)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let child as URL in enumerator {
            let values = try child.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                try applyProtection(to: child)
            }
        }
    }

    static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        do {
            try mutable.setResourceValues(values)
        } catch {
            throw StorageError.backupExclusionFailed(url.path, error.localizedDescription)
        }
    }
}

enum AppMode: String, CaseIterable, Identifiable, Hashable {
    case demo
    case real

    var id: String { rawValue }
    var label: String { self == .demo ? "演示模式" : "真实采集模式" }
    var detail: String {
        self == .demo
            ? "内存合成数据；不访问健康库、不写入真实记录、不允许真实导出。"
            : "本机 HealthKit 只读采集；数据仅保存在本机，导出由你主动触发。"
    }
}
