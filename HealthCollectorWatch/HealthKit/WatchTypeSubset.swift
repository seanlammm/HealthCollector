import Foundation

/// 手表读取的 11 个类型。与 iPhone DefaultTypeSelection.json（集合版本 2）的
/// key/identifier 完全一致；本文件是手表端静态子集，改动需同步两端文档。
/// v2 新增 HRV RMSSD，要求 watchOS 27 或更高。
enum WatchTypeKind: String, Sendable {
    case quantity
    case category
    case workout
}

/// 需要额外硬件能力才能产生数据的类型。
enum WatchDeviceCapability: String, Sendable {
    case wristTemperature
}

struct WatchTypeRequirement: Equatable, Sendable {
    let identifier: String
    let displayName: String
    let kind: WatchTypeKind
    let minimumWatchOS: OperatingSystemVersion
    let requiredCapability: WatchDeviceCapability?
    /// 注册表 aggregation（Cumulative/Discrete）；用于和 iPhone SampleEntity 的 valueKind 对齐。
    let aggregation: String?

    init(
        identifier: String,
        displayName: String,
        kind: WatchTypeKind,
        minimumWatchOS: OperatingSystemVersion,
        requiredCapability: WatchDeviceCapability? = nil,
        aggregation: String? = nil
    ) {
        self.identifier = identifier
        self.displayName = displayName
        self.kind = kind
        self.minimumWatchOS = minimumWatchOS
        self.requiredCapability = requiredCapability
        self.aggregation = aggregation
    }

    /// 与 iPhone SampleEntity.family 对齐（训练在注册表中属于 special）。
    var family: String {
        switch kind {
        case .quantity: return "quantity"
        case .category: return "category"
        case .workout: return "special"
        }
    }

    // OperatingSystemVersion 在 watchOS 上不保证 Equatable，这里按字段显式比较。
    static func == (lhs: WatchTypeRequirement, rhs: WatchTypeRequirement) -> Bool {
        lhs.identifier == rhs.identifier
            && lhs.displayName == rhs.displayName
            && lhs.kind == rhs.kind
            && lhs.minimumWatchOS.majorVersion == rhs.minimumWatchOS.majorVersion
            && lhs.minimumWatchOS.minorVersion == rhs.minimumWatchOS.minorVersion
            && lhs.minimumWatchOS.patchVersion == rhs.minimumWatchOS.patchVersion
            && lhs.requiredCapability == rhs.requiredCapability
            && lhs.aggregation == rhs.aggregation
    }
}

enum WatchTypeSubset {
    static let requirements: [WatchTypeRequirement] = [
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierHeartRate",
            displayName: "心率",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierRestingHeartRate",
            displayName: "静息心率",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 4, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            displayName: "心率变异性",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 4, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD",
            displayName: "心率变异性 RMSSD",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKWorkoutTypeIdentifier",
            displayName: "训练",
            kind: .workout,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierActiveEnergyBurned",
            displayName: "活动能量",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0),
            aggregation: "Cumulative"
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierStepCount",
            displayName: "步数",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0),
            aggregation: "Cumulative"
        ),
        WatchTypeRequirement(
            identifier: "HKCategoryTypeIdentifierSleepAnalysis",
            displayName: "睡眠分析",
            kind: .category,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierRespiratoryRate",
            displayName: "呼吸频率",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0)
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierAppleSleepingWristTemperature",
            displayName: "睡眠腕温",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 9, minorVersion: 0, patchVersion: 0),
            requiredCapability: .wristTemperature
        ),
        WatchTypeRequirement(
            identifier: "HKQuantityTypeIdentifierOxygenSaturation",
            displayName: "血氧",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 2, minorVersion: 0, patchVersion: 0)
        ),
    ]

    /// 采集调度顺序：后台执行预算有限，先保证睡眠与生命体征，再补活动类指标。
    /// 授权仍用 requirements（顺序不重要），只有采集按此顺序。
    static let collectionOrder: [String] = [
        "HKCategoryTypeIdentifierSleepAnalysis",
        "HKQuantityTypeIdentifierHeartRate",
        "HKQuantityTypeIdentifierRespiratoryRate",
        "HKQuantityTypeIdentifierAppleSleepingWristTemperature",
        "HKQuantityTypeIdentifierOxygenSaturation",
        "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
        "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD",
        "HKQuantityTypeIdentifierRestingHeartRate",
        "HKWorkoutTypeIdentifier",
        "HKQuantityTypeIdentifierActiveEnergyBurned",
        "HKQuantityTypeIdentifierStepCount",
    ]

    static let collectionRequirements: [WatchTypeRequirement] = {
        let rank = Dictionary(
            uniqueKeysWithValues: collectionOrder.enumerated().map { ($0.element, $0.offset) }
        )
        return requirements.sorted {
            let left = rank[$0.identifier] ?? Int.max
            let right = rank[$1.identifier] ?? Int.max
            if left == right { return $0.identifier < $1.identifier }
            return left < right
        }
    }()

    static let identifiers: [String] = requirements.map(\.identifier)
}
