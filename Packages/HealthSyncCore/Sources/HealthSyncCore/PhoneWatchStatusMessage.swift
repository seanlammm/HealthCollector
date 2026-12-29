import Foundation

/// 011f-1：手机主动下发的当前状态。仅含判定所需的状态、方向、弃权原因及采样时间，
/// 不含健康数值或明细；revision 用于接收端拒绝重复、乱序和旧包。
public struct PhoneWatchStatusMessage: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public let schemaVersion: Int
    public let revision: Int64
    public let snapshot: WatchComplicationSnapshot

    public init(
        revision: Int64,
        snapshot: WatchComplicationSnapshot,
        schemaVersion: Int = PhoneWatchStatusMessage.schemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.snapshot = snapshot
    }

    public var isValid: Bool {
        schemaVersion == Self.schemaVersion && revision > 0
    }
}
