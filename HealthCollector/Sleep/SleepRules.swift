import Foundation

/// 010 睡眠规则的唯一版本与参数入口。
/// 规则全文见 docs/analysis/sleep-rules-v1.md；这里只保存可执行参数，不新增医学阈值。
enum SleepRules {
    static let version = "1.0.1"
    static let primarySource: SleepSourceCategory = .appleWatch
    /// 主睡眠合并后，gap 最多 30 分钟，且必须被同设备 awake 完整覆盖。
    static let mergeGapMinutes = 30
    /// 只吸收时间戳舍入：合并时吸收相接误差，判定分期冲突时忽略不超过该值的边界重叠。
    static let touchToleranceSeconds: TimeInterval = 1
    /// 非主睡眠段短于 10 分钟折叠为碎片；不设“最短有效睡眠时长”。
    static let fragmentThresholdMinutes = 10
    /// 未来数据容差；5 分钟内视为记录中，超过则排除。
    static let futureToleranceMinutes = 5
    /// 单个睡眠段/合并 episode 的绝对上限，仅用于识别异常，不是有效夜门槛。
    static let maxSleepDurationMinutes = 1_440
    static let sevenNightWindowDays = 7
    static let sevenNightExtensionDays = 14
    static let baseline7MinNights = 4
    static let baseline30MinNights = 7
    static let shortNightLookbackDays = 28
    static let shortNightMinNights = 7
    static let shortNightPercentile = 10
}

struct SleepParameters: Sendable, Equatable {
    let primarySource: SleepSourceCategory
    let mergeGapMinutes: Int
    let touchToleranceSeconds: TimeInterval
    let fragmentThresholdMinutes: Int
    let futureToleranceMinutes: Int
    let maxSleepDurationMinutes: Int
    let sevenNightWindowDays: Int
    let sevenNightExtensionDays: Int
    let baseline7MinNights: Int
    let baseline30MinNights: Int
    let shortNightLookbackDays: Int
    let shortNightMinNights: Int
    let shortNightPercentile: Int

    static let v1 = SleepParameters(
        primarySource: SleepRules.primarySource,
        mergeGapMinutes: SleepRules.mergeGapMinutes,
        touchToleranceSeconds: SleepRules.touchToleranceSeconds,
        fragmentThresholdMinutes: SleepRules.fragmentThresholdMinutes,
        futureToleranceMinutes: SleepRules.futureToleranceMinutes,
        maxSleepDurationMinutes: SleepRules.maxSleepDurationMinutes,
        sevenNightWindowDays: SleepRules.sevenNightWindowDays,
        sevenNightExtensionDays: SleepRules.sevenNightExtensionDays,
        baseline7MinNights: SleepRules.baseline7MinNights,
        baseline30MinNights: SleepRules.baseline30MinNights,
        shortNightLookbackDays: SleepRules.shortNightLookbackDays,
        shortNightMinNights: SleepRules.shortNightMinNights,
        shortNightPercentile: SleepRules.shortNightPercentile
    )

    var mergeGapSeconds: TimeInterval { TimeInterval(mergeGapMinutes * 60) }
    var fragmentThresholdSeconds: TimeInterval { TimeInterval(fragmentThresholdMinutes * 60) }
    var futureToleranceSeconds: TimeInterval { TimeInterval(futureToleranceMinutes * 60) }
    var maxSleepDurationSeconds: TimeInterval { TimeInterval(maxSleepDurationMinutes * 60) }
}

enum SleepSourceCategory: String, Codable, Sendable, Hashable, CaseIterable {
    case appleWatch
    case autoSleep
    case iphone
    case other
    case unknown

    var label: String {
        switch self {
        case .appleWatch: return "Apple Watch"
        case .autoSleep: return "AutoSleep"
        case .iphone: return "iPhone"
        case .other: return "其他来源"
        case .unknown: return "未知来源"
        }
    }

    var participatesInPrimary: Bool { self == .appleWatch }
}

enum SleepStage: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case inBed
    case unspecified
    case awake
    case core
    case deep
    case rem
    case unknown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .inBed: return "在床"
        case .unspecified: return "睡眠（未分期）"
        case .awake: return "清醒"
        case .core: return "核心睡眠"
        case .deep: return "深度睡眠"
        case .rem: return "REM 睡眠"
        case .unknown: return "未知分期"
        }
    }

    var isAsleep: Bool {
        switch self {
        case .unspecified, .core, .deep, .rem: return true
        default: return false
        }
    }

    /// HealthKit 睡眠分析码：0 在床、1 未分期、2 清醒、3 核心、4 深睡、5 REM。
    /// 未知码不猜测，返回 .unknown 并由分析器记录异常。
    static func from(categoryCode: Int?) -> SleepStage {
        switch categoryCode {
        case 0: return .inBed
        case 1: return .unspecified
        case 2: return .awake
        case 3: return .core
        case 4: return .deep
        case 5: return .rem
        default: return .unknown
        }
    }
}

enum SleepNightState: String, Codable, Sendable, Hashable, CaseIterable {
    case valid
    case recording
    case invalid
    case missing

    var label: String {
        switch self {
        case .valid: return "有效"
        case .recording: return "记录中"
        case .invalid: return "无效"
        case .missing: return "缺测"
        }
    }
}

enum SleepIssueSeverity: String, Codable, Sendable, Hashable {
    case warning
    case blocking
}

enum SleepIssueCode: String, Codable, Sendable, Hashable {
    case invalidInterval
    case durationOver24Hours
    case futureData
    case unknownStageCode
    case sameDeviceStageOverlap
    case sourceClassificationConflict
    case multipleWatchDevices
    case timeZoneInferred
    case timeZoneChanged
    case noPrimarySourceSamples
    case noAsleepIntervals
    case noMainSleepCandidate
    case mainSleepStageOverlap
    case mainSleepIntersectsAnomaly
    case nightRecording
    case nonPrimarySourceOnly
    case noStageBreakdown
    case missingNight
    case manualOnly
    case overrideStale
}
