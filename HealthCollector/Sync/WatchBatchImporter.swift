import Foundation
import HealthSyncCore
import SwiftData

enum WatchImportError: Error, Equatable {
    case unsupportedContractVersion(Int)
    case invalidBatch(String)
    case mappingFailed(String)
    case storageFailed(String)
}

struct WatchImportResult: Equatable {
    let batchID: String
    let deviceID: String
    let inserted: Int
    let updated: Int
    let skippedTombstoned: Int
    let deletionCount: Int
    let gapCount: Int
    let gapSamples: Int
}

/// 把一批手表样本合并进 iPhone 主库。
///
/// 先完成整批判定与映射，再写库；校验/映射失败不会留下半批数据。
/// 导入只做 UUID 幂等合并，不覆盖 iPhone 本地首次观察时间。
@MainActor
final class WatchBatchImporter {
    private let container: ModelContainer

    init(container: ModelContainer) {
        self.container = container
    }

    func importBatch(_ batch: WatchSyncBatch) throws -> WatchImportResult {
        guard batch.contractVersion == HealthSyncContract.version else {
            throw WatchImportError.unsupportedContractVersion(batch.contractVersion)
        }
        try batch.validate()

        let context = container.mainContext
        let environmentID = latestEnvironmentID(in: context)
        var mapped: [MappedSample] = []
        mapped.reserveCapacity(batch.samples.count)

        for dto in batch.samples {
            guard UUID(uuidString: dto.id) != nil else {
                throw WatchImportError.invalidBatch("invalidSampleUUID")
            }
            guard dto.schemaVersion <= DataContract.schemaVersion else {
                throw WatchImportError.mappingFailed("unsupportedSampleSchemaVersion")
            }
            guard let entry = TypeRegistry.canonicalEntry(forRuntimeIdentifier: dto.typeIdentifier) else {
                throw WatchImportError.mappingFailed("unknownType:" + dto.typeIdentifier)
            }
            let status = PayloadStatus(rawValue: dto.payloadStatus) ?? .partial
            let entity = SampleEntity(
                uuid: dto.id,
                typeIdentifier: entry.identifier,
                family: dto.family,
                startDate: dto.startDate,
                endDate: dto.endDate,
                valueKind: dto.valueKind,
                rawValue: dto.rawValue,
                rawUnit: dto.rawUnit,
                rawCategoryCode: dto.categoryCode,
                rawStringValue: dto.rawStringValue,
                valueJSON: dto.valueJSON,
                sourceName: dto.sourceName,
                sourceBundleIdentifier: dto.sourceBundleIdentifier,
                sourceRevisionVersion: dto.sourceRevisionVersion,
                sourceRevisionProductType: dto.sourceRevisionProductType,
                sourceRevisionOSVersion: dto.sourceRevisionOSVersion ?? batch.watchOSVersion,
                deviceName: dto.deviceName ?? batch.deviceLocalizedName,
                deviceModel: dto.deviceModel ?? batch.deviceModel,
                deviceManufacturer: dto.deviceManufacturer,
                deviceHardwareVersion: dto.deviceHardwareVersion,
                deviceFirmwareVersion: dto.deviceFirmwareVersion,
                deviceSoftwareVersion: dto.deviceSoftwareVersion,
                metadataJSON: dto.metadataJSON,
                sourceTimeZoneIdentifier: dto.sourceTimeZoneIdentifier,
                observedAt: dto.observedAt,
                environmentID: environmentID,
                payloadStatus: status.rawValue,
                isDemo: false,
                schemaVersion: dto.schemaVersion
            )
            mapped.append(MappedSample(entity: entity, relations: []))
        }

        var deletionGroups: [String: [(uuid: UUID, deletedAt: Date?, deletedAtSource: String)]] = [:]
        for deletion in batch.deletions {
            guard let uuid = UUID(uuidString: deletion.id) else {
                throw WatchImportError.invalidBatch("invalidDeletionUUID")
            }
            guard let entry = TypeRegistry.canonicalEntry(forRuntimeIdentifier: deletion.typeIdentifier) else {
                throw WatchImportError.mappingFailed("unknownDeletionType:" + deletion.typeIdentifier)
            }
            let source = deletion.deletedAt == nil ? "unknown" : "reported"
            deletionGroups[entry.identifier, default: []].append((uuid, deletion.deletedAt, source))
        }

        let persisted: PersistResult
        do {
            persisted = try SampleUpserter.persist(mapped: mapped, context: context)
        } catch {
            throw WatchImportError.storageFailed(error.localizedDescription)
        }

        var deletionCount = 0
        do {
            for (typeIdentifier, deletions) in deletionGroups {
                deletionCount += try SampleUpserter.persistDeletions(
                    deletions,
                    typeIdentifier: typeIdentifier,
                    context: context
                )
            }
        } catch {
            throw WatchImportError.storageFailed(error.localizedDescription)
        }

        return WatchImportResult(
            batchID: batch.batchID,
            deviceID: batch.deviceID,
            inserted: persisted.inserted,
            updated: persisted.updated,
            skippedTombstoned: persisted.skippedTombstoned,
            deletionCount: deletionCount,
            gapCount: batch.gaps.reduce(0) { $0 + max(1, $1.droppedBatchCount) },
            gapSamples: batch.gaps.reduce(0) { $0 + $1.sampleCount }
        )
    }

    private func latestEnvironmentID(in context: ModelContext) -> String? {
        var descriptor = FetchDescriptor<CollectionEnvironmentEntity>(
            predicate: #Predicate { environment in environment.isDemo == false },
            sortBy: [SortDescriptor(\.effectiveFrom, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.environmentID
    }
}
