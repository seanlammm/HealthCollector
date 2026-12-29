import Foundation

/// 手表发往 iPhone 的一批增量数据。
///
/// batchID 是内容寻址的：对除 batchID 外的全部字段做规范 JSON 编码后取
/// SHA-256。重发同一内容得到同一个 ID，iPhone 端可据此幂等。
public struct WatchSyncBatch: Codable, Equatable, Sendable {
    public var contractVersion: Int
    public private(set) var batchID: String
    public var deviceID: String
    public var deviceModel: String?
    public var deviceLocalizedName: String?
    public var watchOSVersion: String
    public var appVersion: String
    public var sequence: Int
    public var createdAt: Date
    public var rangeStart: Date
    public var rangeEnd: Date
    public var samples: [WatchSampleDTO]
    public var deletions: [WatchDeletionDTO]
    public var gaps: [WatchGapDTO]

    /// 构造并计算 batchID，同时执行契约校验。
    ///
    /// - Throws: HealthSyncValidationError；内容超限或 ID 不合法时不会产生
    ///   可发送的批次。
    public init(
        deviceID: String,
        deviceModel: String? = nil,
        deviceLocalizedName: String? = nil,
        watchOSVersion: String,
        appVersion: String,
        sequence: Int,
        createdAt: Date = .now,
        rangeStart: Date,
        rangeEnd: Date,
        samples: [WatchSampleDTO],
        deletions: [WatchDeletionDTO] = [],
        gaps: [WatchGapDTO] = [],
        contractVersion: Int = HealthSyncContract.version
    ) throws {
        self.contractVersion = contractVersion
        self.batchID = ""
        self.deviceID = deviceID
        self.deviceModel = deviceModel
        self.deviceLocalizedName = deviceLocalizedName
        self.watchOSVersion = watchOSVersion
        self.appVersion = appVersion
        self.sequence = sequence
        self.createdAt = createdAt
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.samples = samples
        self.deletions = deletions
        self.gaps = gaps
        self.batchID = try computedBatchID()
        try validate()
    }

    /// 对当前字段重新计算内容寻址 ID（不读取 batchID）。
    public func computedBatchID() throws -> String {
        let digest = DigestPayload(
            contractVersion: contractVersion,
            deviceID: deviceID,
            deviceModel: deviceModel,
            deviceLocalizedName: deviceLocalizedName,
            watchOSVersion: watchOSVersion,
            appVersion: appVersion,
            sequence: sequence,
            createdAt: createdAt,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd,
            samples: samples,
            deletions: deletions,
            gaps: gaps
        )
        let data = try HealthSyncJSON.canonicalData(digest)
        return HealthSyncContract.batchIDPrefix + HealthSyncJSON.sha256Hex(data)
    }

    /// 内容寻址的输入字段；新增字段必须同步加到这里，否则 ID 不覆盖新内容。
    private struct DigestPayload: Codable, Equatable, Sendable {
        var contractVersion: Int
        var deviceID: String
        var deviceModel: String?
        var deviceLocalizedName: String?
        var watchOSVersion: String
        var appVersion: String
        var sequence: Int
        var createdAt: Date
        var rangeStart: Date
        var rangeEnd: Date
        var samples: [WatchSampleDTO]
        var deletions: [WatchDeletionDTO]
        var gaps: [WatchGapDTO]
    }
}

extension WatchSyncBatch {
    /// 校验版本、大小、ID 与基本字段一致性。解码后必须调用。
    public func validate() throws {
        guard contractVersion == HealthSyncContract.version else {
            throw HealthSyncValidationError.unsupportedContractVersion(contractVersion)
        }
        guard samples.count <= HealthSyncContract.maxSamplesPerBatch else {
            throw HealthSyncValidationError.tooManySamples(samples.count)
        }
        let encoded = try HealthSyncJSON.encode(self)
        guard encoded.count <= HealthSyncContract.maxBatchBytes else {
            throw HealthSyncValidationError.payloadTooLarge(encoded.count)
        }
        guard batchID.hasPrefix(HealthSyncContract.batchIDPrefix) else {
            throw HealthSyncValidationError.invalidBatchID(batchID)
        }
        let recomputed = try computedBatchID()
        guard recomputed == batchID else {
            throw HealthSyncValidationError.batchIDMismatch(expected: recomputed, actual: batchID)
        }
        guard UUID(uuidString: deviceID) != nil else {
            throw HealthSyncValidationError.invalidDeviceID
        }
        guard sequence > 0 else {
            throw HealthSyncValidationError.invalidSequence(sequence)
        }
        guard rangeStart <= rangeEnd else {
            throw HealthSyncValidationError.invalidDateRange
        }

        var seenSamples = Set<String>()
        for sample in samples {
            guard UUID(uuidString: sample.id) != nil else {
                throw HealthSyncValidationError.invalidSampleID(sample.id)
            }
            guard seenSamples.insert(sample.id).inserted else {
                throw HealthSyncValidationError.duplicateSampleID(sample.id)
            }
            guard sample.startDate <= sample.endDate else {
                throw HealthSyncValidationError.sampleDateRangeInvalid(sample.id)
            }
            if let rawValue = sample.rawValue, !rawValue.isFinite {
                throw HealthSyncValidationError.nonFiniteValue(sample.id)
            }
        }

        var seenDeletions = Set<String>()
        for deletion in deletions {
            guard UUID(uuidString: deletion.id) != nil else {
                throw HealthSyncValidationError.invalidDeletionID(deletion.id)
            }
            guard seenDeletions.insert(deletion.id).inserted else {
                throw HealthSyncValidationError.duplicateDeletionID(deletion.id)
            }
        }

        for gap in gaps {
            guard gap.rangeStart <= gap.rangeEnd else {
                throw HealthSyncValidationError.invalidGapRange
            }
            guard gap.sampleCount >= 0, gap.droppedBatchCount >= 0 else {
                throw HealthSyncValidationError.invalidGapRange
            }
        }
    }
}

public enum HealthSyncValidationError: Error, Equatable, CustomStringConvertible {
    case unsupportedContractVersion(Int)
    case tooManySamples(Int)
    case payloadTooLarge(Int)
    case invalidBatchID(String)
    case batchIDMismatch(expected: String, actual: String)
    case invalidDeviceID
    case invalidSampleID(String)
    case invalidDeletionID(String)
    case duplicateSampleID(String)
    case duplicateDeletionID(String)
    case invalidSequence(Int)
    case invalidDateRange
    case sampleDateRangeInvalid(String)
    case nonFiniteValue(String)
    case invalidGapRange
    case invalidPendingBatchIDs

    public var description: String {
        switch self {
        case .unsupportedContractVersion(let version):
            return "不支持的同步契约版本：" + String(version)
        case .tooManySamples(let count):
            return "单批样本超过上限：" + String(count)
        case .payloadTooLarge(let bytes):
            return "单批字节数超过上限：" + String(bytes)
        case .invalidBatchID(let id):
            return "batchID 格式不合法：" + id
        case .batchIDMismatch(let expected, let actual):
            return "batchID 校验失败：期望 " + expected + "，实际 " + actual
        case .invalidDeviceID:
            return "deviceID 不是合法 UUID"
        case .invalidSampleID(let id):
            return "样本 ID 不是合法 UUID：" + id
        case .invalidDeletionID(let id):
            return "删除事件 ID 不是合法 UUID：" + id
        case .duplicateSampleID(let id):
            return "批次内样本 ID 重复：" + id
        case .duplicateDeletionID(let id):
            return "批次内删除事件 ID 重复：" + id
        case .invalidSequence(let sequence):
            return "批次序号必须大于 0：" + String(sequence)
        case .invalidDateRange:
            return "批次时间范围起止颠倒"
        case .sampleDateRangeInvalid(let id):
            return "样本时间范围起止颠倒：" + id
        case .nonFiniteValue(let id):
            return "样本数值不是有限数：" + id
        case .invalidGapRange:
            return "缺口区间或计数不合法"
        case .invalidPendingBatchIDs:
            return "待发批次 ID 列表不合法（为空、重复或超过 64 个）"
        }
    }
}
