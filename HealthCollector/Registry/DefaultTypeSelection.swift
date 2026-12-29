import Foundation

struct DefaultTypeSelectionFile: Codable, Sendable {
    let schemaVersion: Int
    /// 集合版本：只有大于本机已应用版本时，旧库才会被重设为新的默认集合。
    let version: Int
    let purpose: String?
    let keys: [String]
}

private final class DefaultTypeSelectionBundleToken {}

/// 当前默认采集范围（集合版本 2；iPhone 与 watchOS 共用的 11 类）。
///
/// 单一事实源是 `HealthCollector/Resources/DefaultTypeSelection.json`：
/// 清单文档由 `scripts/generate_type_inventory.py` 读取同一文件生成。
/// 加载失败时回退为空集合（默认不采集），绝不回退成“全部类型”，
/// 避免一次资源缺失就触发全量授权。
enum DefaultTypeSelection {
    static let shared: DefaultTypeSelectionFile = load()

    static func load(bundle: Bundle = .main) -> DefaultTypeSelectionFile {
        let candidates = [bundle, Bundle(for: DefaultTypeSelectionBundleToken.self)]
        guard let url = candidates.compactMap({ $0.url(forResource: "DefaultTypeSelection", withExtension: "json") }).first else {
            return .empty(reason: "Bundle 中缺少 DefaultTypeSelection.json")
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(DefaultTypeSelectionFile.self, from: data)
        } catch {
            return .empty(reason: "DefaultTypeSelection.json 解码失败：\(error.localizedDescription)")
        }
    }

    static var keys: [String] { shared.keys }
    static var version: Int { shared.version }

    /// v1 → v2 只补开的类型：升级时不清空其他手动启停状态。
    static let version2AddedKeys: Set<String> = [
        "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD",
    ]

    static func includes(key: String) -> Bool {
        shared.keys.contains(key)
    }

    static func includes(entry: TypeRegistryEntry) -> Bool {
        includes(key: entry.key)
    }
}

extension DefaultTypeSelectionFile {
    static func empty(reason: String) -> DefaultTypeSelectionFile {
        DefaultTypeSelectionFile(schemaVersion: 0, version: 0, purpose: reason, keys: [])
    }
}
