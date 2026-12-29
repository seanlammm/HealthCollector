import Foundation

/// iPhone 拒绝某一批的原因。手表端据此决定重发、丢弃还是停止采集。
public enum SyncRejectionReason: String, Codable, Equatable, Sendable {
    case unsupportedContractVersion
    case invalidPayload
    case digestMismatch
    case mappingFailed
    case storageFailed
}

public struct SyncRejectedBatch: Codable, Equatable, Sendable {
    public var batchID: String
    public var reason: SyncRejectionReason

    public init(batchID: String, reason: SyncRejectionReason) {
        self.batchID = batchID
        self.reason = reason
    }
}

/// iPhone 回执，通过 transferUserInfo 发送（可靠、按序）。
public struct SyncAck: Codable, Equatable, Sendable {
    public var contractVersion: Int
    public var deviceID: String
    public var serverTime: Date
    public var ackedBatchIDs: [String]
    public var rejected: [SyncRejectedBatch]

    public init(
        deviceID: String,
        serverTime: Date = .now,
        ackedBatchIDs: [String] = [],
        rejected: [SyncRejectedBatch] = [],
        contractVersion: Int = HealthSyncContract.version
    ) {
        self.contractVersion = contractVersion
        self.deviceID = deviceID
        self.serverTime = serverTime
        self.ackedBatchIDs = ackedBatchIDs
        self.rejected = rejected
    }

    /// 校验回执可以安全应用到本地队列。
    public func validate() throws {
        guard contractVersion == HealthSyncContract.version else {
            throw HealthSyncValidationError.unsupportedContractVersion(contractVersion)
        }
        guard UUID(uuidString: deviceID) != nil else {
            throw HealthSyncValidationError.invalidDeviceID
        }
        for batchID in ackedBatchIDs {
            guard batchID.hasPrefix(HealthSyncContract.batchIDPrefix) else {
                throw HealthSyncValidationError.invalidBatchID(batchID)
            }
        }
        for rejection in rejected {
            guard rejection.batchID.hasPrefix(HealthSyncContract.batchIDPrefix) else {
                throw HealthSyncValidationError.invalidBatchID(rejection.batchID)
            }
        }
    }
}
