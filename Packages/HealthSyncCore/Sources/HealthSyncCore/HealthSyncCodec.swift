import Foundation

/// HealthSyncCore 的统一编解码入口，供手表与 iPhone 两侧调用。
///
/// 所有解码都执行契约校验：解码成功但内容不合法（超限、ID 不匹配、
/// 版本不符）时抛错，调用方不得把失败当作可忽略。
public enum HealthSyncCodec {
    public static func encodeBatch(_ batch: WatchSyncBatch) throws -> Data {
        try batch.validate()
        return try HealthSyncJSON.encode(batch)
    }

    public static func decodeBatch(from data: Data) throws -> WatchSyncBatch {
        let batch = try HealthSyncJSON.decode(WatchSyncBatch.self, from: data)
        try batch.validate()
        return batch
    }

    public static func encodeState(_ state: WatchSyncState) throws -> Data {
        try state.validate()
        return try HealthSyncJSON.encode(state)
    }

    public static func decodeState(from data: Data) throws -> WatchSyncState {
        let state = try HealthSyncJSON.decode(WatchSyncState.self, from: data)
        try state.validate()
        return state
    }

    public static func encodeAck(_ ack: SyncAck) throws -> Data {
        try ack.validate()
        return try HealthSyncJSON.encode(ack)
    }

    public static func decodeAck(from data: Data) throws -> SyncAck {
        let ack = try HealthSyncJSON.decode(SyncAck.self, from: data)
        try ack.validate()
        return ack
    }
}
