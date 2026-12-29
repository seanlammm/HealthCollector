import Foundation

/// 手表端 HealthKit 样本的传输形态。
///
/// 字段与 iPhone 端 SampleEntity 对齐，但本包不依赖 HealthKit 或 SwiftData。
/// id 是 HealthKit 样本 UUID；所有设备共用它作为幂等主键。
public struct WatchSampleDTO: Codable, Equatable, Sendable {
    public var id: String
    public var typeIdentifier: String
    public var family: String
    public var valueKind: String
    public var startDate: Date
    public var endDate: Date
    public var observedAt: Date
    public var rawValue: Double?
    public var rawUnit: String?
    public var categoryCode: Int?
    public var rawStringValue: String?
    public var valueJSON: String?
    public var metadataJSON: String?
    public var sourceName: String?
    public var sourceBundleIdentifier: String?
    public var sourceRevisionVersion: String?
    public var sourceRevisionProductType: String?
    public var sourceRevisionOSVersion: String?
    public var deviceName: String?
    public var deviceModel: String?
    public var deviceManufacturer: String?
    public var deviceHardwareVersion: String?
    public var deviceFirmwareVersion: String?
    public var deviceSoftwareVersion: String?
    public var sourceTimeZoneIdentifier: String?
    public var payloadStatus: String
    public var schemaVersion: Int

    public init(
        id: String,
        typeIdentifier: String,
        family: String,
        valueKind: String,
        startDate: Date,
        endDate: Date,
        observedAt: Date = .now,
        rawValue: Double? = nil,
        rawUnit: String? = nil,
        categoryCode: Int? = nil,
        rawStringValue: String? = nil,
        valueJSON: String? = nil,
        metadataJSON: String? = nil,
        sourceName: String? = nil,
        sourceBundleIdentifier: String? = nil,
        sourceRevisionVersion: String? = nil,
        sourceRevisionProductType: String? = nil,
        sourceRevisionOSVersion: String? = nil,
        deviceName: String? = nil,
        deviceModel: String? = nil,
        deviceManufacturer: String? = nil,
        deviceHardwareVersion: String? = nil,
        deviceFirmwareVersion: String? = nil,
        deviceSoftwareVersion: String? = nil,
        sourceTimeZoneIdentifier: String? = nil,
        payloadStatus: String = "complete",
        schemaVersion: Int = HealthSyncContract.version
    ) {
        self.id = id
        self.typeIdentifier = typeIdentifier
        self.family = family
        self.valueKind = valueKind
        self.startDate = startDate
        self.endDate = endDate
        self.observedAt = observedAt
        self.rawValue = rawValue
        self.rawUnit = rawUnit
        self.categoryCode = categoryCode
        self.rawStringValue = rawStringValue
        self.valueJSON = valueJSON
        self.metadataJSON = metadataJSON
        self.sourceName = sourceName
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.sourceRevisionVersion = sourceRevisionVersion
        self.sourceRevisionProductType = sourceRevisionProductType
        self.sourceRevisionOSVersion = sourceRevisionOSVersion
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.deviceManufacturer = deviceManufacturer
        self.deviceHardwareVersion = deviceHardwareVersion
        self.deviceFirmwareVersion = deviceFirmwareVersion
        self.deviceSoftwareVersion = deviceSoftwareVersion
        self.sourceTimeZoneIdentifier = sourceTimeZoneIdentifier
        self.payloadStatus = payloadStatus
        self.schemaVersion = schemaVersion
    }
}

/// 手表端删除事件。iPhone 端写 tombstone，而不是物理删除历史。
public struct WatchDeletionDTO: Codable, Equatable, Sendable {
    public var id: String
    public var typeIdentifier: String
    public var deletedAt: Date?

    public init(id: String, typeIdentifier: String, deletedAt: Date? = nil) {
        self.id = id
        self.typeIdentifier = typeIdentifier
        self.deletedAt = deletedAt
    }
}

/// 队列淘汰或批次丢弃造成的缺口，随下一批上报，供导出标记 partial。
public struct WatchGapDTO: Codable, Equatable, Sendable {
    public var rangeStart: Date
    public var rangeEnd: Date
    public var sampleCount: Int
    public var droppedBatchCount: Int
    public var reason: String?

    public init(
        rangeStart: Date,
        rangeEnd: Date,
        sampleCount: Int,
        droppedBatchCount: Int = 1,
        reason: String? = nil
    ) {
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.sampleCount = sampleCount
        self.droppedBatchCount = droppedBatchCount
        self.reason = reason
    }
}
