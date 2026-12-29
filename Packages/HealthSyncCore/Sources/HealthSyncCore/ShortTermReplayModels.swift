import Foundation

/// 011r-2 离线回放输入。该模型只承载回放边界，不参与 App、通知或线上评分。
/// `arrivalAt` 缺失/为 null 不会被默认成 sampledAt；模拟只在独立结果档进行。
public struct ShortTermReplayInput: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let timeZone: String?
    public let rulesVersion: String
    public let observations: [ShortTermReplayObservation]
    public let confirmedExclusions: [ShortTermReplayExclusion]
    /// 整行结构不合法（含类型错误）的观测数；不保留、也不回显坏行内容。
    public let undecodableObservationCount: Int

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, timeZone, rulesVersion, observations, confirmedExclusions
    }

    public init(
        schemaVersion: Int = 1,
        timeZone: String? = nil,
        rulesVersion: String,
        observations: [ShortTermReplayObservation],
        confirmedExclusions: [ShortTermReplayExclusion] = [],
        undecodableObservationCount: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.timeZone = timeZone
        self.rulesVersion = rulesVersion
        self.observations = observations
        self.confirmedExclusions = confirmedExclusions
        self.undecodableObservationCount = undecodableObservationCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        timeZone = try c.decodeIfPresent(String.self, forKey: .timeZone)
        rulesVersion = try c.decode(String.self, forKey: .rulesVersion)
        confirmedExclusions = try c.decodeIfPresent([ShortTermReplayExclusion].self, forKey: .confirmedExclusions) ?? []
        let wrappers = try c.decode([FailableObservation].self, forKey: .observations)
        observations = wrappers.compactMap(\.value)
        undecodableObservationCount = wrappers.filter { $0.value == nil }.count
    }

    private struct FailableObservation: Decodable {
        let value: ShortTermReplayObservation?

        init(from decoder: Decoder) {
            value = try? ShortTermReplayObservation(from: decoder)
        }
    }
}

/// 输入观测的原始边界值；metric、unit、quality 在引擎中显式校验并计数。
public struct ShortTermReplayObservation: Codable, Equatable, Sendable {
    public let id: String
    public let metric: String
    public let value: Double
    public let unit: String
    public let sampledAt: Date
    public let sampleEndedAt: Date?
    public let arrivalAt: Date?
    public let quality: String?

    public init(
        id: String,
        metric: String,
        value: Double,
        unit: String,
        sampledAt: Date,
        sampleEndedAt: Date? = nil,
        arrivalAt: Date? = nil,
        quality: String? = nil
    ) {
        self.id = id
        self.metric = metric
        self.value = value
        self.unit = unit
        self.sampledAt = sampledAt
        self.sampleEndedAt = sampleEndedAt
        self.arrivalAt = arrivalAt
        self.quality = quality
    }
}

public struct ShortTermReplayExclusion: Codable, Equatable, Sendable {
    public let id: String
    public let kind: BaselineExclusionKind
    public let start: Date
    public let end: Date
    public let confirmedAt: Date

    public init(id: String, kind: BaselineExclusionKind, start: Date, end: Date, confirmedAt: Date) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.confirmedAt = confirmedAt
    }
}

public enum ShortTermReplayMetric: String, Codable, CaseIterable, Hashable, Sendable {
    case heartRate, hrvSDNN

    public var baselineMetric: BaselineMetric {
        switch self {
        case .heartRate: return .heartRate
        case .hrvSDNN: return .hrvSDNN
        }
    }

    /// 暴露给汇总的诊断窗口；主指标只使用首选窗口。
    public var windowMinutes: [Int] {
        switch self {
        case .heartRate: return [15, 30, 60]
        case .hrvSDNN: return [120, 240, 360]
        }
    }

    public var preferredWindowMinutes: Int {
        switch self {
        case .heartRate: return 30
        case .hrvSDNN: return 240
        }
    }
}
