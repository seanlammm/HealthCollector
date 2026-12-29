import Foundation

/// 手表端单项授权状态。unsupported 表示该类型在 watchOS 上不可读。
public enum WatchAuthorizationStatus: String, Codable, Equatable, Sendable {
    /// 已确认可写（本 App 只读，正常不会出现）。
    case granted
    /// 授权请求失败或系统限制；读取被拒绝本身无法由 HealthKit 确认。
    case denied
    /// 尚未发起系统授权请求。
    case notDetermined
    /// 已发起过系统授权请求；HealthKit 不公开读取权限是否授予。
    case requested
    /// 当前系统或硬件不支持该类型。
    case unsupported
}

/// 某个类型最近一次成功发出（或确认）的批次，用于 iPhone 端展示进度。
public struct WatchLastBatch: Codable, Equatable, Sendable {
    public var batchID: String
    public var rangeEnd: Date

    public init(batchID: String, rangeEnd: Date) {
        self.batchID = batchID
        self.rangeEnd = rangeEnd
    }
}

/// 通过 WCSession applicationContext 发送的手表状态快照。
///
/// 这是唯一走 applicationContext 的载荷：体积小、覆盖写、可在 iPhone
/// 未运行时排队。批量样本不走这里。
public struct WatchSyncState: Codable, Equatable, Sendable {
    public var contractVersion: Int
    public var deviceID: String
    public var deviceModel: String?
    public var deviceLocalizedName: String?
    public var watchOSVersion: String
    public var appVersion: String
    public var authorization: [String: WatchAuthorizationStatus]
    public var pendingBatchCount: Int
    public var pendingSampleCount: Int
    public var pendingBytes: Int
    /// 手表当前待发批次 ID（最旧优先，最多 32 个）。
    ///
    /// 回执可能因系统安装态缓存失效整段丢失；iPhone 可以按这份清单 + 本地台账
    /// 对账补发回执，不再只依赖「最近 200 个已处理批次」窗口。
    /// 可选以兼容没有该字段的旧状态文件。
    public var pendingBatchIDs: [String]?
    public var lastCollectionAt: Date?
    public var lastFlushAttemptAt: Date?
    public var lastBatchByType: [String: WatchLastBatch]
    public var gapCount: Int
    public var rejectedBatchCount: Int
    public var lastErrorCode: String?

    public init(
        deviceID: String,
        deviceModel: String? = nil,
        deviceLocalizedName: String? = nil,
        watchOSVersion: String,
        appVersion: String,
        authorization: [String: WatchAuthorizationStatus] = [:],
        pendingBatchCount: Int = 0,
        pendingSampleCount: Int = 0,
        pendingBytes: Int = 0,
        pendingBatchIDs: [String]? = nil,
        lastCollectionAt: Date? = nil,
        lastFlushAttemptAt: Date? = nil,
        lastBatchByType: [String: WatchLastBatch] = [:],
        gapCount: Int = 0,
        rejectedBatchCount: Int = 0,
        lastErrorCode: String? = nil,
        contractVersion: Int = HealthSyncContract.version
    ) {
        self.contractVersion = contractVersion
        self.deviceID = deviceID
        self.deviceModel = deviceModel
        self.deviceLocalizedName = deviceLocalizedName
        self.watchOSVersion = watchOSVersion
        self.appVersion = appVersion
        self.authorization = authorization
        self.pendingBatchCount = pendingBatchCount
        self.pendingSampleCount = pendingSampleCount
        self.pendingBytes = pendingBytes
        self.pendingBatchIDs = pendingBatchIDs
        self.lastCollectionAt = lastCollectionAt
        self.lastFlushAttemptAt = lastFlushAttemptAt
        self.lastBatchByType = lastBatchByType
        self.gapCount = gapCount
        self.rejectedBatchCount = rejectedBatchCount
        self.lastErrorCode = lastErrorCode
    }

    /// 校验 iPhone 端可以安全消费该状态。
    public func validate() throws {
        guard contractVersion == HealthSyncContract.version else {
            throw HealthSyncValidationError.unsupportedContractVersion(contractVersion)
        }
        guard UUID(uuidString: deviceID) != nil else {
            throw HealthSyncValidationError.invalidDeviceID
        }
        guard pendingBatchCount >= 0, pendingSampleCount >= 0, pendingBytes >= 0,
              gapCount >= 0, rejectedBatchCount >= 0 else {
            throw HealthSyncValidationError.invalidGapRange
        }
        if let pendingBatchIDs {
            guard pendingBatchIDs.count <= 64,
                  pendingBatchIDs.allSatisfy({ !$0.isEmpty }),
                  Set(pendingBatchIDs).count == pendingBatchIDs.count else {
                throw HealthSyncValidationError.invalidPendingBatchIDs
            }
        }
    }
}
