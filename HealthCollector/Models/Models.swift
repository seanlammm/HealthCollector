import Foundation
import SwiftData

// 数据契约版本。导出与持久化都引用这个常量，升级时必须显式迁移。
enum DataContract {
    static let schemaVersion = 1
    static let exportSchemaVersion = "1.0.0"
    static let appVersion = "0.1.0"
}

@Model
final class SampleEntity {
    @Attribute(.unique) var uuid: String
    var typeIdentifier: String
    var family: String
    var startDate: Date
    var endDate: Date
    var valueKind: String
    var rawValue: Double?
    var rawUnit: String?
    var rawCategoryCode: Int?
    var rawStringValue: String?
    var valueJSON: String?
    var sourceName: String?
    var sourceBundleIdentifier: String?
    /// 稳定来源标识（bundle + productType + device），用于筛选与“手机/手表不混加”。
    /// 旧数据可能为空，详情页会按公开字段一次性回填。
    var sourceKey: String = ""
    var sourceRevisionVersion: String?
    var sourceRevisionProductType: String?
    var sourceRevisionOSVersion: String?
    var deviceName: String?
    var deviceModel: String?
    var deviceManufacturer: String?
    var deviceHardwareVersion: String?
    var deviceFirmwareVersion: String?
    var deviceSoftwareVersion: String?
    var metadataJSON: String?
    var sourceTimeZoneIdentifier: String?
    var observedAt: Date
    var modifiedAt: Date
    var environmentID: String?
    var payloadStatus: String
    var payloadError: String?
    var isDemo: Bool
    var schemaVersion: Int

    init(
        uuid: String,
        typeIdentifier: String,
        family: String,
        startDate: Date,
        endDate: Date,
        valueKind: String,
        rawValue: Double? = nil,
        rawUnit: String? = nil,
        rawCategoryCode: Int? = nil,
        rawStringValue: String? = nil,
        valueJSON: String? = nil,
        sourceName: String? = nil,
        sourceBundleIdentifier: String? = nil,
        sourceKey: String? = nil,
        sourceRevisionVersion: String? = nil,
        sourceRevisionProductType: String? = nil,
        sourceRevisionOSVersion: String? = nil,
        deviceName: String? = nil,
        deviceModel: String? = nil,
        deviceManufacturer: String? = nil,
        deviceHardwareVersion: String? = nil,
        deviceFirmwareVersion: String? = nil,
        deviceSoftwareVersion: String? = nil,
        metadataJSON: String? = nil,
        sourceTimeZoneIdentifier: String? = nil,
        observedAt: Date = .now,
        environmentID: String? = nil,
        payloadStatus: String = PayloadStatus.complete.rawValue,
        payloadError: String? = nil,
        isDemo: Bool = false,
        schemaVersion: Int = DataContract.schemaVersion
    ) {
        self.uuid = uuid
        self.typeIdentifier = typeIdentifier
        self.family = family
        self.startDate = startDate
        self.endDate = endDate
        self.valueKind = valueKind
        self.rawValue = rawValue
        self.rawUnit = rawUnit
        self.rawCategoryCode = rawCategoryCode
        self.rawStringValue = rawStringValue
        self.valueJSON = valueJSON
        self.sourceName = sourceName
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.sourceKey = sourceKey ?? SampleSourceIdentity.key(
            sourceName: sourceName,
            bundleIdentifier: sourceBundleIdentifier,
            productType: sourceRevisionProductType,
            deviceModel: deviceModel,
            deviceName: deviceName
        )
        self.sourceRevisionVersion = sourceRevisionVersion
        self.sourceRevisionProductType = sourceRevisionProductType
        self.sourceRevisionOSVersion = sourceRevisionOSVersion
        self.deviceName = deviceName
        self.deviceModel = deviceModel
        self.deviceManufacturer = deviceManufacturer
        self.deviceHardwareVersion = deviceHardwareVersion
        self.deviceFirmwareVersion = deviceFirmwareVersion
        self.deviceSoftwareVersion = deviceSoftwareVersion
        self.metadataJSON = metadataJSON
        self.sourceTimeZoneIdentifier = sourceTimeZoneIdentifier
        self.observedAt = observedAt
        self.modifiedAt = observedAt
        self.environmentID = environmentID
        self.payloadStatus = payloadStatus
        self.payloadError = payloadError
        self.isDemo = isDemo
        self.schemaVersion = schemaVersion
    }
}

enum PayloadStatus: String, Codable, CaseIterable {
    case complete
    case notFetched
    case fetching
    case partial
    case failed
    case missing
    case onDemandOnly
    case unsupported
}

@Model
final class SampleRelationEntity {
    @Attribute(.unique) var relationKey: String
    var parentUUID: String
    var childUUID: String
    var role: String
    var typeIdentifier: String
    var isDemo: Bool

    init(parentUUID: String, childUUID: String, role: String, typeIdentifier: String, isDemo: Bool) {
        self.relationKey = "\(parentUUID)|\(childUUID)|\(role)"
        self.parentUUID = parentUUID
        self.childUUID = childUUID
        self.role = role
        self.typeIdentifier = typeIdentifier
        self.isDemo = isDemo
    }
}

@Model
final class TypeStateEntity {
    @Attribute(.unique) var key: String
    var identifier: String
    var enabled: Bool
    var historyScope: String
    var authorizationRequested: Bool
    var authorizationRequestedAt: Date?
    var lastAuthorizationResult: String?
    var lastAttemptAt: Date?
    var lastSuccessAt: Date?
    var lastError: String?
    var lastErrorCode: String?
    var queryStart: Date?
    var queryEnd: Date?
    var fetchedCount: Int
    var storedCount: Int
    var deletedCount: Int
    var checkpointStatus: String
    var checkpointAnchorBase64: String?
    var checkpointUpdatedAt: Date?
    var lastSampleDate: Date?
    var payloadStatus: String
    var backgroundDeliveryStatus: String?
    var isDemo: Bool
    var updatedAt: Date

    init(
        identifier: String,
        isDemo: Bool,
        enabled: Bool = false,
        historyScope: String = "all",
        updatedAt: Date = .now
    ) {
        self.key = "\(isDemo ? "demo" : "real")|\(identifier)"
        self.identifier = identifier
        self.enabled = enabled
        self.historyScope = historyScope
        self.authorizationRequested = false
        self.fetchedCount = 0
        self.storedCount = 0
        self.deletedCount = 0
        self.checkpointStatus = "notStarted"
        self.payloadStatus = PayloadStatus.notFetched.rawValue
        self.isDemo = isDemo
        self.updatedAt = updatedAt
    }
}

@Model
final class SyncCheckpointEntity {
    @Attribute(.unique) var key: String
    var identifier: String
    var scope: String
    var anchorBase64: String?
    var lastSampleEnd: Date?
    var predicateStart: Date?
    var predicateEnd: Date?
    var predicateFingerprint: String?
    var lastDeletionSequence: Int?
    var updatedAt: Date
    var isComplete: Bool
    var isDemo: Bool

    init(identifier: String, scope: String, isDemo: Bool, lastSampleEnd: Date? = nil) {
        self.key = "\(isDemo ? "demo" : "real")|\(identifier)|\(scope)"
        self.identifier = identifier
        self.scope = scope
        self.lastSampleEnd = lastSampleEnd
        self.updatedAt = .now
        self.isComplete = false
        self.isDemo = isDemo
    }
}

@Model
final class DeletionEntity {
    @Attribute(.unique) var deletionKey: String
    var uuid: String
    var typeIdentifier: String
    /// HealthKit 的 HKDeletedObject 不公开系统删除时间；未知时为 nil。
    /// 绝不能把第一次观测时间写成系统删除时间。
    var deletedAt: Date?
    /// 固定为 "unknown"（系统时间未知）或 "reported"（导入端明确提供）。
    var deletedAtSource: String = "unknown"
    /// App 第一次观测到该删除的时间；重放时不得改写。
    var observedAt: Date
    var sequence: Int
    var isDemo: Bool

    init(
        uuid: String,
        typeIdentifier: String,
        deletedAt: Date? = nil,
        deletedAtSource: String = "unknown",
        observedAt: Date = .now,
        sequence: Int,
        isDemo: Bool
    ) {
        self.deletionKey = uuid
        self.uuid = uuid
        self.typeIdentifier = typeIdentifier
        self.deletedAt = deletedAt
        self.deletedAtSource = deletedAtSource
        self.observedAt = observedAt
        self.sequence = sequence
        self.isDemo = isDemo
    }
}

@Model
final class CharacteristicSnapshotEntity {
    @Attribute(.unique) var snapshotKey: String
    var typeIdentifier: String
    var observedAt: Date
    var valueJSON: String
    var displayValue: String
    var isDemo: Bool
    var schemaVersion: Int

    init(typeIdentifier: String, observedAt: Date, valueJSON: String, displayValue: String, isDemo: Bool) {
        self.snapshotKey = "\(isDemo ? "demo" : "real")|\(typeIdentifier)|\(observedAt.timeIntervalSince1970)|\(Hashing.sha256Hex(Data(valueJSON.utf8)).prefix(8))"
        self.typeIdentifier = typeIdentifier
        self.observedAt = observedAt
        self.valueJSON = valueJSON
        self.displayValue = displayValue
        self.isDemo = isDemo
        self.schemaVersion = DataContract.schemaVersion
    }
}

@Model
final class SpecialPayloadEntity {
    @Attribute(.unique) var payloadID: String
    var sampleUUID: String?
    var ownerKey: String
    var kind: String
    var relativePath: String
    var byteCount: Int
    var sha256: String
    var recordCount: Int
    var status: String
    var createdAt: Date
    var updatedAt: Date
    var errorMessage: String?
    var attemptCount: Int?
    var lastAttemptAt: Date?
    var nextRetryAt: Date?
    var isDemo: Bool
    var schemaVersion: Int

    init(
        payloadID: String,
        sampleUUID: String?,
        ownerKey: String,
        kind: String,
        relativePath: String,
        byteCount: Int = 0,
        sha256: String = "",
        recordCount: Int = 0,
        status: String,
        errorMessage: String? = nil,
        isDemo: Bool
    ) {
        self.payloadID = payloadID
        self.sampleUUID = sampleUUID
        self.ownerKey = ownerKey
        self.kind = kind
        self.relativePath = relativePath
        self.byteCount = byteCount
        self.sha256 = sha256
        self.recordCount = recordCount
        self.status = status
        self.createdAt = .now
        self.updatedAt = .now
        self.errorMessage = errorMessage
        self.attemptCount = 0
        self.lastAttemptAt = nil
        self.nextRetryAt = nil
        self.isDemo = isDemo
        self.schemaVersion = DataContract.schemaVersion
    }
}

@Model
final class CollectionEnvironmentEntity {
    @Attribute(.unique) var environmentID: String
    var createdAt: Date
    var effectiveFrom: Date
    var iphoneModel: String
    var iosVersion: String
    var watchModel: String?
    var watchOSVersion: String?
    var region: String?
    var notes: String?
    var isUserEntered: Bool
    var isDemo: Bool

    init(
        environmentID: String = UUID().uuidString,
        createdAt: Date = .now,
        effectiveFrom: Date = .now,
        iphoneModel: String,
        iosVersion: String,
        watchModel: String? = nil,
        watchOSVersion: String? = nil,
        region: String? = nil,
        notes: String? = nil,
        isUserEntered: Bool = true,
        isDemo: Bool = false
    ) {
        self.environmentID = environmentID
        self.createdAt = createdAt
        self.effectiveFrom = effectiveFrom
        self.iphoneModel = iphoneModel
        self.iosVersion = iosVersion
        self.watchModel = watchModel
        self.watchOSVersion = watchOSVersion
        self.region = region
        self.notes = notes
        self.isUserEntered = isUserEntered
        self.isDemo = isDemo
    }
}

@Model
final class AnnotationEntity {
    @Attribute(.unique) var annotationID: String
    var createdAt: Date
    var occurredAt: Date
    var kind: String
    var title: String
    var note: String
    var rating: Int?
    var isDemo: Bool

    init(
        annotationID: String = UUID().uuidString,
        createdAt: Date = .now,
        occurredAt: Date = .now,
        kind: String,
        title: String,
        note: String = "",
        rating: Int? = nil,
        isDemo: Bool = false
    ) {
        self.annotationID = annotationID
        self.createdAt = createdAt
        self.occurredAt = occurredAt
        self.kind = kind
        self.title = title
        self.note = note
        self.rating = rating
        self.isDemo = isDemo
    }
}

@Model
final class ExportHistoryEntity {
    @Attribute(.unique) var exportID: String
    var datasetID: String
    var kind: String
    var parentExportID: String?
    var sequence: Int
    var createdAt: Date
    var boundary: Date
    var status: String
    var packageRelativePath: String
    var manifestSHA256: String
    var sampleCount: Int
    var fileCount: Int
    var totalBytes: Int
    var macVerifiedAt: Date?
    var receiptJSON: String?
    var errorMessage: String?
    var isDemo: Bool

    init(
        exportID: String,
        datasetID: String,
        kind: String,
        parentExportID: String?,
        sequence: Int,
        boundary: Date,
        status: String,
        packageRelativePath: String,
        manifestSHA256: String = "",
        sampleCount: Int = 0,
        fileCount: Int = 0,
        totalBytes: Int = 0,
        isDemo: Bool = false
    ) {
        self.exportID = exportID
        self.datasetID = datasetID
        self.kind = kind
        self.parentExportID = parentExportID
        self.sequence = sequence
        self.createdAt = .now
        self.boundary = boundary
        self.status = status
        self.packageRelativePath = packageRelativePath
        self.manifestSHA256 = manifestSHA256
        self.sampleCount = sampleCount
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.isDemo = isDemo
    }
}

/// 本地药物身份映射。公开的 HKHealthConceptIdentifier 只有 domain，没有
/// 字符串 UUID；这里保存其安全归档，并用 isEqual 匹配，分配稳定的 App 内 UUID。
/// 不允许把显示名或 relatedCodings 当作唯一身份。
@Model
final class MedicationIdentityEntity {
    @Attribute(.unique) var appUUID: String
    var identifierArchiveBase64: String
    var identifierDomain: String
    var firstDisplayText: String
    var lastDisplayText: String
    var relatedCodingsJSON: String?
    var createdAt: Date
    var updatedAt: Date
    var isDemo: Bool
    var schemaVersion: Int

    init(
        appUUID: String = UUID().uuidString,
        identifierArchiveBase64: String,
        identifierDomain: String,
        firstDisplayText: String,
        lastDisplayText: String? = nil,
        relatedCodingsJSON: String? = nil,
        isDemo: Bool,
        createdAt: Date = .now
    ) {
        self.appUUID = appUUID
        self.identifierArchiveBase64 = identifierArchiveBase64
        self.identifierDomain = identifierDomain
        self.firstDisplayText = firstDisplayText
        self.lastDisplayText = lastDisplayText ?? firstDisplayText
        self.relatedCodingsJSON = relatedCodingsJSON
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.isDemo = isDemo
        self.schemaVersion = DataContract.schemaVersion
    }
}

/// 类型 × 稳定来源的目录。避免详情页为了来源筛选项加载全库样本。
@Model
final class SampleSourceEntity {
    @Attribute(.unique) var key: String
    var typeIdentifier: String
    var sourceKey: String
    var displayName: String
    var detail: String
    var bundleIdentifier: String?
    var productType: String?
    var deviceModel: String?
    var firstSeenAt: Date
    var lastSeenAt: Date
    var isDemo: Bool

    init(
        typeIdentifier: String,
        sourceKey: String,
        displayName: String,
        detail: String,
        bundleIdentifier: String?,
        productType: String?,
        deviceModel: String?,
        isDemo: Bool,
        seenAt: Date = .now
    ) {
        self.key = "\(isDemo ? "demo" : "real")|\(typeIdentifier)|\(sourceKey)"
        self.typeIdentifier = typeIdentifier
        self.sourceKey = sourceKey
        self.displayName = displayName
        self.detail = detail
        self.bundleIdentifier = bundleIdentifier
        self.productType = productType
        self.deviceModel = deviceModel
        self.firstSeenAt = seenAt
        self.lastSeenAt = seenAt
        self.isDemo = isDemo
    }
}

enum AppSchema {
    static let models: [any PersistentModel.Type] = [
        SampleEntity.self,
        SampleSourceEntity.self,
        MedicationIdentityEntity.self,
        SampleRelationEntity.self,
        TypeStateEntity.self,
        SyncCheckpointEntity.self,
        DeletionEntity.self,
        CharacteristicSnapshotEntity.self,
        SpecialPayloadEntity.self,
        CollectionEnvironmentEntity.self,
        AnnotationEntity.self,
        ExportHistoryEntity.self,
        SubjectiveRatingEntity.self,
        SubjectiveSleepAnswerEntity.self,
        PhoneStatusSnapshotEntity.self,
        PhoneStatusHistoryEntity.self,
        // 011q-14：历史补算为独立实体，不改变实时快照/实时历史的模型语义。
        PhoneStatusHistoryBackfillEntity.self,
    ]

    static var schema: Schema { Schema(models) }
}
