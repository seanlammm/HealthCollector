import Foundation

struct TypeRegistryFile: Codable, Sendable {
    let schemaVersion: Int
    let generatorVersion: String
    let registryVersion: String
    let contentSHA256: String
    let sdkVersion: String
    let sdkBuild: String
    let counts: RegistryCounts
    let differences: RegistryDifferences
    let entries: [TypeRegistryEntry]
}

struct RegistryCounts: Codable, Sendable {
    let quantity: Int
    let category: Int
    let characteristic: Int
    let correlation: Int
    let document: Int
    let scoredAssessment: Int
    let clinical: Int
    let special: Int
    let namedTotal: Int
    let total: Int
    let deprecated: Int
}

struct RegistryDifferences: Codable, Sendable {
    let researchRowsMissingFromSDK: [String]
    let sdkIdentifiersNotInResearch: [String]
    let duplicates: Int
    let note: String
}

struct TypeRegistryEntry: Codable, Identifiable, Hashable, Sendable {
    var key: String
    var identifier: String
    var chineseName: String
    var family: String
    var group: String
    var iosMin: String?
    var watchosMin: String?
    var macCatalystMin: String?
    var macosMin: String?
    var visionosMin: String?
    var watchosProhibited: Bool
    var deprecated: Bool
    var deprecatedAtIOS: String?
    var deprecatedAtWatchOS: String?
    var replacedBy: String?
    var unit: String?
    var aggregation: String?
    var valueClass: String?
    var readRoute: String
    var specialPermission: String?
    var implementationStatus: String
    var evidence: String
    var researchIOS: String?
    var note: String?

    var id: String { key }

    var familyLabel: String {
        switch family {
        case "quantity": return "数值"
        case "category": return "分类/区间"
        case "characteristic": return "基本特征"
        case "correlation": return "组合"
        case "document": return "文档"
        case "scoredAssessment": return "量表"
        case "clinical": return "临床记录"
        case "special": return "特殊对象"
        default: return family
        }
    }

    /// 整数元组比较，避免 17.1 被当成 17.01 的浮点误判。
    func supports(operatingSystemVersion version: OperatingSystemVersion) -> Bool {
        guard let min = iosMin, let required = SemanticVersion(min) else { return true }
        return SemanticVersion(version) >= required
    }

    var isSupportedByCurrentOS: Bool {
        supports(operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersion)
    }

    var requiresSpecialAccess: Bool { specialPermission != nil }
    var isImplemented: Bool { implementationStatus != "notImplemented" }

    var accessGroup: String {
        switch family {
        case "clinical", "document": return "clinical"
        case "special":
            if specialPermission != nil { return "clinical" }
            if key == "special.attachment" { return "attachment" }
            return "special"
        default: return "standard"
        }
    }
}

/// 只用于版本门槛比较的语义版本；不参与发布日期或 SDK 字符串排序。
struct SemanticVersion: Comparable, CustomStringConvertible, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              let major = Int(parts[0]),
              major >= 0
        else { return nil }
        let minor = parts.count > 1 ? Int(parts[1]) : 0
        let patch = parts.count > 2 ? Int(parts[2]) : 0
        guard let minor, let patch, minor >= 0, patch >= 0 else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    init(_ version: OperatingSystemVersion) {
        self.major = version.majorVersion
        self.minor = version.minorVersion
        self.patch = version.patchVersion
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

private final class RegistryBundleToken {}

enum TypeRegistry {
    static let shared: TypeRegistryFile = load()

    static func load(bundle: Bundle = .main) -> TypeRegistryFile {
        let candidates = [bundle, Bundle(for: RegistryBundleToken.self)]
        guard let url = candidates.compactMap({ $0.url(forResource: "TypeRegistry", withExtension: "json") }).first else {
            return TypeRegistryFile.empty(reason: "Bundle 中缺少 TypeRegistry.json")
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(TypeRegistryFile.self, from: data)
        } catch {
            return TypeRegistryFile.empty(reason: "TypeRegistry.json 解码失败：\(error.localizedDescription)")
        }
    }

    static var entries: [TypeRegistryEntry] { shared.entries }
    static var byKey: [String: TypeRegistryEntry] {
        Dictionary(uniqueKeysWithValues: shared.entries.map { ($0.key, $0) })
    }

    /// 精确的目录 key 查询；用于 UI、台账和持久化 ownerKey，不受 SDK 别名影响。
    static func entry(forKey key: String) -> TypeRegistryEntry? {
        shared.entries.first { $0.key == key }
    }

    /// 目录 key 或声明的 identifier 查询。注意：environmentalAudioExposureEvent 的
    /// 运行时 identifier 与旧别名相同，运行时样本请用 canonicalEntry(forRuntimeIdentifier:)。
    static func entry(forIdentifier identifier: String) -> TypeRegistryEntry? {
        if let exactKey = entry(forKey: identifier) { return exactKey }
        return shared.entries.first { $0.identifier == identifier }
    }

    /// 同一个实际 HealthKit 类型可能由多个注册表条目共用（例如旧声音事件别名与
    /// 现代环境声音事件）。运行时 identifier 只对应一个实际类型；这里优先返回
    /// 非弃用条目，避免新样本写成弃用 catalog key，同时不迁移历史行。
    static func canonicalEntry(forRuntimeIdentifier identifier: String) -> TypeRegistryEntry? {
        let matches = entriesByRuntimeIdentifier[identifier] ?? []
        return matches.first(where: { !$0.deprecated }) ?? matches.first
    }

    static func entries(forRuntimeIdentifier identifier: String) -> [TypeRegistryEntry] {
        entriesByRuntimeIdentifier[identifier] ?? []
    }

    /// 由生成器强类型 allow-list 反向建立 runtime identifier 索引；不把任意外部
    /// 字符串送进 HK*Type 构造器。表在首次使用时建立，之后按 identifier 查询。
    private static let entriesByRuntimeIdentifier: [String: [TypeRegistryEntry]] = {
        var result: [String: [TypeRegistryEntry]] = [:]
        for entry in shared.entries {
            guard let identifier = HealthKitTypeFactory.runtimeIdentifier(for: entry) else { continue }
            result[identifier, default: []].append(entry)
        }
        return result
    }()

    static var groups: [(family: String, label: String, count: Int)] {
        let order = ["quantity", "category", "characteristic", "correlation", "document", "scoredAssessment", "clinical", "special"]
        let labels = [
            "quantity": "数值指标",
            "category": "分类、症状与事件",
            "characteristic": "基本特征",
            "correlation": "组合记录",
            "document": "临床文档",
            "scoredAssessment": "心理量表",
            "clinical": "临床记录（FHIR）",
            "special": "特殊对象",
        ]
        return order.map { family in
            (family, labels[family] ?? family, shared.entries.filter { $0.family == family }.count)
        }
    }
}

extension TypeRegistryFile {
    static func empty(reason: String) -> TypeRegistryFile {
        TypeRegistryFile(
            schemaVersion: 0,
            generatorVersion: "missing",
            registryVersion: "unavailable",
            contentSHA256: "",
            sdkVersion: "unavailable",
            sdkBuild: "",
            counts: RegistryCounts(
                quantity: 0, category: 0, characteristic: 0, correlation: 0,
                document: 0, scoredAssessment: 0, clinical: 0, special: 0,
                namedTotal: 0, total: 0, deprecated: 0
            ),
            differences: RegistryDifferences(
                researchRowsMissingFromSDK: [],
                sdkIdentifiersNotInResearch: [],
                duplicates: 0,
                note: reason
            ),
            entries: []
        )
    }
}
