import Foundation

/// 011-0 能力摸底：只记录能力链路（通知、采样到达、电量），不包含健康数值。
/// 这些模型跨端共享，便于后续手表端复用同一 JSON 结构。
public enum CapabilityProbeTrigger: String, Codable, Sendable, CaseIterable {
    case simulated
    case deviation
}

public struct CapabilityProbeSession: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var side: String
    public var startedAt: Date
    public var endedAt: Date?
    public var plannedHours: Double
    public var startBatteryPercent: Double?
    public var endBatteryPercent: Double?
    public var startBatteryState: String?
    public var endBatteryState: String?
    public var appMode: String?
    public var deviceModel: String?
    public var systemVersion: String?
    public var appVersion: String?

    public init(
        id: String,
        side: String,
        startedAt: Date,
        endedAt: Date? = nil,
        plannedHours: Double,
        startBatteryPercent: Double? = nil,
        endBatteryPercent: Double? = nil,
        startBatteryState: String? = nil,
        endBatteryState: String? = nil,
        appMode: String? = nil,
        deviceModel: String? = nil,
        systemVersion: String? = nil,
        appVersion: String? = nil
    ) {
        self.id = id
        self.side = side
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.plannedHours = plannedHours
        self.startBatteryPercent = startBatteryPercent
        self.endBatteryPercent = endBatteryPercent
        self.startBatteryState = startBatteryState
        self.endBatteryState = endBatteryState
        self.appMode = appMode
        self.deviceModel = deviceModel
        self.systemVersion = systemVersion
        self.appVersion = appVersion
    }

    public var plannedDurationSeconds: TimeInterval { plannedHours * 3600 }

    public func durationSeconds(endedAt fallback: Date = Date()) -> TimeInterval {
        max(0, (endedAt ?? fallback).timeIntervalSince(startedAt))
    }
}

/// 一条模拟通知的全生命周期证据。所有时间点可缺省；缺省表示没有观察到。
public struct CapabilityProbeNotificationRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var sessionID: String
    public var trigger: CapabilityProbeTrigger
    public var scheduledAt: Date
    public var fireAt: Date
    public var addedAt: Date?
    public var addError: String?
    public var willPresentAt: Date?
    public var systemNotificationDate: Date?
    public var deliveredObservedAt: Date?
    public var responseAt: Date?
    public var responseAction: String?
    public var responseDefaultAction: Bool?
    public var pendingAtEnd: Bool?

    public init(
        id: String,
        sessionID: String,
        trigger: CapabilityProbeTrigger,
        scheduledAt: Date = Date(),
        fireAt: Date,
        addedAt: Date? = nil,
        addError: String? = nil,
        willPresentAt: Date? = nil,
        systemNotificationDate: Date? = nil,
        deliveredObservedAt: Date? = nil,
        responseAt: Date? = nil,
        responseAction: String? = nil,
        responseDefaultAction: Bool? = nil,
        pendingAtEnd: Bool? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.trigger = trigger
        self.scheduledAt = scheduledAt
        self.fireAt = fireAt
        self.addedAt = addedAt
        self.addError = addError
        self.willPresentAt = willPresentAt
        self.systemNotificationDate = systemNotificationDate
        self.deliveredObservedAt = deliveredObservedAt
        self.responseAt = responseAt
        self.responseAction = responseAction
        self.responseDefaultAction = responseDefaultAction
        self.pendingAtEnd = pendingAtEnd
    }

    /// 任意可观测信号（前台呈现、系统投递列表、用户响应）都算「有投递证据」。
    public var hasDeliveryEvidence: Bool {
        willPresentAt != nil || systemNotificationDate != nil
            || deliveredObservedAt != nil || responseAt != nil
    }
}

public struct CapabilityProbeBatteryPoint: Codable, Equatable, Sendable {
    public var at: Date
    public var percent: Double?
    public var state: String
    public var lowPowerMode: Bool
    public var context: String

    public init(at: Date = Date(), percent: Double?, state: String, lowPowerMode: Bool, context: String) {
        self.at = at
        self.percent = percent
        self.state = state
        self.lowPowerMode = lowPowerMode
        self.context = context
    }
}

public struct CapabilityProbeActivationPoint: Codable, Equatable, Sendable {
    public var at: Date
    public var reason: String
    public var applicationState: String
    public var lowPowerMode: Bool

    public init(at: Date = Date(), reason: String, applicationState: String, lowPowerMode: Bool) {
        self.at = at
        self.reason = reason
        self.applicationState = applicationState
        self.lowPowerMode = lowPowerMode
    }
}

public struct CapabilityProbePermissionSnapshot: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var authorizationStatus: String
    public var alertSetting: String
    public var soundSetting: String
    public var notificationCenterSetting: String
    public var timeSensitiveSetting: String
    public var scheduledDeliverySetting: String
    public var lockScreenSetting: String?
    public var criticalAlertSetting: String?

    public init(
        capturedAt: Date = Date(),
        authorizationStatus: String,
        alertSetting: String,
        soundSetting: String,
        notificationCenterSetting: String,
        timeSensitiveSetting: String,
        scheduledDeliverySetting: String,
        lockScreenSetting: String? = nil,
        criticalAlertSetting: String? = nil
    ) {
        self.capturedAt = capturedAt
        self.authorizationStatus = authorizationStatus
        self.alertSetting = alertSetting
        self.soundSetting = soundSetting
        self.notificationCenterSetting = notificationCenterSetting
        self.timeSensitiveSetting = timeSensitiveSetting
        self.scheduledDeliverySetting = scheduledDeliverySetting
        self.lockScreenSetting = lockScreenSetting
        self.criticalAlertSetting = criticalAlertSetting
    }
}

public struct CapabilityProbeCountBucket: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var count: Int

    public init(id: String, count: Int) {
        self.id = id
        self.count = count
    }
}

public enum CapabilityProbeAggregation {
    public static func buckets(_ values: [String]) -> [CapabilityProbeCountBucket] {
        let counts = Dictionary(grouping: values, by: { $0 }).mapValues(\.count)
        return counts
            .map { CapabilityProbeCountBucket(id: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.id < rhs.id
            }
    }
}

/// 延迟汇总：输入单位为秒，负数不纳入分位（只计 negativeCount）。
/// 分位采用 nearest-rank（ceil(p·n)），p99 即排序后第 ceil(0.99·n) 个。
public struct CapabilityProbeTimingSummary: Codable, Equatable, Sendable {
    public var count: Int
    public var usableCount: Int
    public var negativeCount: Int
    public var p50Seconds: Double?
    public var p85Seconds: Double?
    public var p90Seconds: Double?
    public var p99Seconds: Double?
    public var minSeconds: Double?
    public var maxSeconds: Double?
    public var meanSeconds: Double?
    public var within5MinutesCount: Int
    public var within15MinutesCount: Int
    public var beyond15MinutesCount: Int

    public init(offsetsSeconds: [Double] = []) {
        let usable = offsetsSeconds.filter { $0 >= 0 }.sorted()
        count = offsetsSeconds.count
        usableCount = usable.count
        negativeCount = offsetsSeconds.count - usable.count
        p50Seconds = Self.nearestRank(usable, percentile: 0.50)
        p85Seconds = Self.nearestRank(usable, percentile: 0.85)
        p90Seconds = Self.nearestRank(usable, percentile: 0.90)
        p99Seconds = Self.nearestRank(usable, percentile: 0.99)
        minSeconds = usable.first
        maxSeconds = usable.last
        meanSeconds = usable.isEmpty ? nil : usable.reduce(0, +) / Double(usable.count)
        within5MinutesCount = usable.filter { $0 <= 300 }.count
        within15MinutesCount = usable.filter { $0 <= 900 }.count
        beyond15MinutesCount = usable.filter { $0 > 900 }.count
    }

    private static func nearestRank(_ sorted: [Double], percentile: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        let rank = Int(ceil(percentile * Double(sorted.count)))
        let index = min(max(rank - 1, 0), sorted.count - 1)
        return sorted[index]
    }
}
