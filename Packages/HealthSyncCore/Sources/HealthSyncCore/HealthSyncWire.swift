import Foundation

/// WatchConnectivity 上的轻量信封。
///
/// WCSession 的 applicationContext / userInfo / 文件 metadata 只接受 plist
/// 类型；这里把契约 JSON 放在 `payload` 字符串里，避免逐字段桥接。
/// 该层只做信封与编解码，不依赖 WatchConnectivity，便于两端单测。
public enum HealthSyncWireError: Error, Equatable {
    case invalidUTF8Payload
}

public enum HealthSyncWire {
    public static let typeKey = "type"
    public static let payloadKey = "payload"
    public static let contractVersionKey = "contractVersion"
    public static let batchIDKey = "batchID"
    public static let deviceIDKey = "deviceID"

    public static let batchType = "batch"
    public static let stateType = "state"
    public static let ackType = "ack"
    public static let phoneStatusType = "phoneStatus"
    /// DEF-011-001：双端提醒/评分/账本共享同一个独立信封类型，不占用状态表盘通道。
    public static let deviceNotificationType = "deviceNotification"

    /// 把已编码的契约 JSON 包成 WCSession 可传输的字典。
    public static func envelope(
        type: String,
        payloadData: Data,
        contractVersion: Int = HealthSyncContract.version
    ) throws -> [String: Any] {
        guard let payload = String(data: payloadData, encoding: .utf8) else {
            throw HealthSyncWireError.invalidUTF8Payload
        }
        return [
            typeKey: type,
            payloadKey: payload,
            contractVersionKey: contractVersion
        ]
    }

    /// 从信封取出契约 JSON；类型或版本不符返回 nil。
    public static func payloadData(from envelope: [String: Any], expectedType: String) -> Data? {
        guard let type = envelope[typeKey] as? String, type == expectedType else { return nil }
        guard let version = envelope[contractVersionKey] as? Int,
              version == HealthSyncContract.version else { return nil }
        guard let payload = envelope[payloadKey] as? String else { return nil }
        return Data(payload.utf8)
    }

    public static func batchMetadata(for batch: WatchSyncBatch) -> [String: Any] {
        [
            typeKey: batchType,
            batchIDKey: batch.batchID,
            deviceIDKey: batch.deviceID,
            contractVersionKey: batch.contractVersion
        ]
    }

    public static func stateContext(for state: WatchSyncState) throws -> [String: Any] {
        try envelope(type: stateType, payloadData: HealthSyncCodec.encodeState(state))
    }

    public static func ackUserInfo(for ack: SyncAck) throws -> [String: Any] {
        try envelope(type: ackType, payloadData: HealthSyncCodec.encodeAck(ack))
    }

    /// 011f-1：手机当前状态下发走可靠的 userInfo 队列，不占用回执使用的 applicationContext。
    public static func phoneStatusUserInfo(for message: PhoneWatchStatusMessage) throws -> [String: Any] {
        try envelope(type: phoneStatusType, payloadData: HealthSyncJSON.encode(message))
    }

    public static func decodePhoneStatus(from envelope: [String: Any]) -> PhoneWatchStatusMessage? {
        guard let data = payloadData(from: envelope, expectedType: phoneStatusType),
              let message = try? HealthSyncJSON.decode(PhoneWatchStatusMessage.self, from: data),
              message.isValid else { return nil }
        return message
    }

    public static func deviceNotificationUserInfo(for message: DeviceNotificationSyncMessage) throws -> [String: Any] {
        try envelope(type: deviceNotificationType, payloadData: HealthSyncJSON.encode(message))
    }

    public static func decodeDeviceNotification(from envelope: [String: Any]) -> DeviceNotificationSyncMessage? {
        guard let data = payloadData(from: envelope, expectedType: deviceNotificationType),
              let message = try? HealthSyncJSON.decode(DeviceNotificationSyncMessage.self, from: data),
              message.isValid else { return nil }
        return message
    }

    /// 解码手表状态；类型不符、版本不符或内容校验失败返回 nil。
    public static func decodeState(from envelope: [String: Any]) -> WatchSyncState? {
        guard let data = payloadData(from: envelope, expectedType: stateType),
              let state = try? HealthSyncCodec.decodeState(from: data) else { return nil }
        return state
    }

    /// 解码 iPhone 回执；类型不符、版本不符或内容校验失败返回 nil。
    public static func decodeAck(from envelope: [String: Any]) -> SyncAck? {
        guard let data = payloadData(from: envelope, expectedType: ackType),
              let ack = try? HealthSyncCodec.decodeAck(from: data) else { return nil }
        return ack
    }

    public static func decodeBatch(from data: Data) -> WatchSyncBatch? {
        try? HealthSyncCodec.decodeBatch(from: data)
    }
}
