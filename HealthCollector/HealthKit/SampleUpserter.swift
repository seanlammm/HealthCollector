import Foundation
import HealthKit
import SwiftData

struct PersistResult: Equatable {
    var inserted = 0
    var updated = 0
    var skippedTombstoned = 0
}

/// 幂等落盘与删除传播。独立出来后可用内存 SwiftData 做合成测试，
/// 不依赖 HealthKit 查询或真实健康数据。
///
/// 不可变原始事实：UUID、类型、家族、起止时间、值类型/原始值/原始单位、
/// 分类编码、来源与设备标识、源时区、首次观测时间、schemaVersion。
/// 可更新内容：结构化 valueJSON（载荷修复/补全）、metadataJSON、payloadStatus、
/// payloadError、environmentID 和 modifiedAt。这样合法重试不会变成冲突，
/// 也不会用后来的观测覆盖首次 observedAt。
enum SampleUpserter {
    @discardableResult
    static func persist(mapped: [MappedSample], context: ModelContext) throws -> PersistResult {
        var result = PersistResult()
        var seen = Set<String>()
        var items: [MappedSample] = []
        for item in mapped where !seen.contains(item.entity.uuid) {
            seen.insert(item.entity.uuid)
            items.append(item)
        }
        guard !items.isEmpty else { return result }

        let uuids = items.map(\.entity.uuid)
        var existingSamples: [String: SampleEntity] = [:]
        for start in stride(from: 0, to: uuids.count, by: 400) {
            let chunk = Array(uuids[start..<min(start + 400, uuids.count)])
            let found = try context.fetch(
                FetchDescriptor<SampleEntity>(predicate: #Predicate { chunk.contains($0.uuid) })
            )
            for sample in found { existingSamples[sample.uuid] = sample }
        }
        let tombstones = Set(
            try context.fetch(FetchDescriptor<DeletionEntity>()).map(\.uuid)
        )

        var relations: [SampleRelationEntity] = []
        var seenRelations = Set<String>()
        for item in items {
            guard !tombstones.contains(item.entity.uuid) else {
                result.skippedTombstoned += 1
                continue
            }
            if let existing = existingSamples[item.entity.uuid] {
                if applyUpdate(from: item.entity, to: existing) {
                    result.updated += 1
                }
            } else {
                context.insert(item.entity)
                existingSamples[item.entity.uuid] = item.entity
                result.inserted += 1
            }
            for relation in item.relations where !seenRelations.contains(relation.relationKey)
                && !tombstones.contains(relation.parentUUID)
                && !tombstones.contains(relation.childUUID) {
                seenRelations.insert(relation.relationKey)
                relations.append(relation)
            }
        }
        if !relations.isEmpty {
            var existingRelationKeys = Set<String>()
            let relationKeys = relations.map(\.relationKey)
            for start in stride(from: 0, to: relationKeys.count, by: 400) {
                let chunk = Array(relationKeys[start..<min(start + 400, relationKeys.count)])
                let existingRelations = try context.fetch(
                    FetchDescriptor<SampleRelationEntity>(predicate: #Predicate { chunk.contains($0.relationKey) })
                )
                existingRelationKeys.formUnion(existingRelations.map(\.relationKey))
            }
            for relation in relations where !existingRelationKeys.contains(relation.relationKey) {
                context.insert(relation)
            }
        }
        // 详情页只读来源目录，不为筛选加载全库样本。
        let activeEntities = items
            .map(\.entity)
            .filter { !tombstones.contains($0.uuid) }
        try SampleSourceCatalog.upsert(samples: activeEntities, context: context)
        try context.save()
        return result
    }

    /// 只允许契约定义的可更新字段变化；原始事实不同不在这里悄悄覆盖。
    private static func applyUpdate(from incoming: SampleEntity, to existing: SampleEntity) -> Bool {
        var changed = false
        if existing.valueJSON != incoming.valueJSON {
            existing.valueJSON = incoming.valueJSON
            changed = true
        }
        if existing.metadataJSON != incoming.metadataJSON {
            existing.metadataJSON = incoming.metadataJSON
            changed = true
        }
        if existing.environmentID == nil, let environmentID = incoming.environmentID {
            existing.environmentID = environmentID
            changed = true
        }
        if let incomingError = incoming.payloadError {
            existing.payloadError = incomingError
        }
        if incoming.payloadStatus == PayloadStatus.complete.rawValue {
            if existing.payloadStatus != PayloadStatus.complete.rawValue {
                existing.payloadStatus = PayloadStatus.complete.rawValue
                existing.payloadError = nil
                changed = true
            }
        } else if existing.payloadStatus == PayloadStatus.notFetched.rawValue
                    || existing.payloadStatus == PayloadStatus.fetching.rawValue {
            // 不让一次瞬时失败覆盖已经 complete 的载荷；未完成状态可被失败/部分修正。
            if incoming.payloadStatus == PayloadStatus.failed.rawValue
                || incoming.payloadStatus == PayloadStatus.partial.rawValue
                || incoming.payloadStatus == PayloadStatus.missing.rawValue {
                existing.payloadStatus = incoming.payloadStatus
                changed = true
            }
        }
        if changed {
            existing.modifiedAt = .now
        }
        return changed
    }

    /// 记录删除 tombstone 并清理样本、关系与载荷引用。
    /// HKDeletedObject 不公开系统删除时间，因此 deletedAt 传 nil，observedAt 是首次观测时间。
    /// deletionKey = uuid 保证重放幂等；不会因为当前时间不同而新增墓碑。
    @discardableResult
    static func persistDeletions(
        _ deleted: [(uuid: UUID, deletedAt: Date?, deletedAtSource: String)],
        typeIdentifier: String,
        context: ModelContext
    ) throws -> Int {
        guard !deleted.isEmpty else { return 0 }
        var sequenceDescriptor = FetchDescriptor<DeletionEntity>(
            sortBy: [SortDescriptor(\.sequence, order: .reverse)]
        )
        sequenceDescriptor.fetchLimit = 1
        var sequence = try context.fetch(sequenceDescriptor).first?.sequence ?? 0
        var inserted = 0
        for object in deleted {
            let uuid = object.uuid.uuidString
            if try context.fetch(
                FetchDescriptor<DeletionEntity>(predicate: #Predicate { $0.uuid == uuid })
            ).first != nil {
                // 已存在的墓碑保持首次 observedAt，不因重放改变时间或新增行。
                continue
            }
            sequence += 1
            let deletion = DeletionEntity(
                uuid: uuid,
                typeIdentifier: typeIdentifier,
                deletedAt: object.deletedAt,
                deletedAtSource: object.deletedAtSource,
                observedAt: .now,
                sequence: sequence,
                isDemo: false
            )
            context.insert(deletion)
            inserted += 1
            let parentRelations = try context.fetch(
                FetchDescriptor<SampleRelationEntity>(predicate: #Predicate { $0.parentUUID == uuid })
            )
            let childRelations = try context.fetch(
                FetchDescriptor<SampleRelationEntity>(predicate: #Predicate { $0.childUUID == uuid })
            )
            for relation in parentRelations + childRelations {
                context.delete(relation)
            }
            let payloads = try context.fetch(
                FetchDescriptor<SpecialPayloadEntity>(predicate: #Predicate { $0.sampleUUID == uuid })
            )
            for payload in payloads {
                if let url = try? SafePath.url(base: StoragePaths.payloadsDirectory, relativePath: payload.relativePath) {
                    try? FileManager.default.removeItem(at: url)
                }
                context.delete(payload)
            }
            if let sample = try context.fetch(
                FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.uuid == uuid })
            ).first {
                context.delete(sample)
            }
        }
        try context.save()
        return inserted
    }
}
