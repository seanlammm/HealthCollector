import Foundation
import HealthKit
import HealthSyncCore
import SwiftData

/// 修复历史上因 preferredUnits 不可用而被整体标成 partial 的数量样本。
///
/// 背景：2026-12-09 排查真机导出时发现，手表/iPhone 冷启动后的第一轮映射里，
/// `preferredUnits(for:)` 可能暂时不返回单位；旧实现吞掉错误并把空结果写进缓存，
/// 导致该轮所有数量样本 `payloadStatus=partial`、`rawValue/rawUnit` 为空。
/// 原始样本仍在 HealthKit，因此可以按 UUID 回读后补回数值与单位。
///
/// 边界：
/// - 只回填当时缺失的数值/单位与载荷状态；UUID、类型、起止、来源等原始事实不动；
/// - 仍优先使用系统 preferred unit，失败时用 `SampleMapper.fallbackUnit` 的规范单位；
/// - 回读不到的样本保持 partial 并计数，不伪造数值。
///
/// 两种入口：
/// - `repair` 单批修复（App 启动时修最新 200 条，逐条回读）；
/// - `repairAll` 批量修复历史积压（按类型批量回读 UUID，3.5 万条约 90 轮）。
@MainActor
enum SamplePayloadRepairer {
    struct Summary: Equatable {
        var scanned = 0
        var repaired = 0
        var missingInHealthKit = 0
        var unsupported = 0
        var failed = 0
        var remaining = 0
        var repairedByType: [String: Int] = [:]

        var detail: String {
            var parts = [
                "scanned=\(scanned)",
                "repaired=\(repaired)",
                "missingInHealthKit=\(missingInHealthKit)",
                "unsupported=\(unsupported)",
                "failed=\(failed)",
                "remaining=\(remaining)",
            ]
            if !repairedByType.isEmpty {
                parts.append("repairedByType=" + repairedByType
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key):\($0.value)" }
                    .joined(separator: ","))
            }
            return parts.joined(separator: " ")
        }

        mutating func merge(_ other: Summary) {
            scanned += other.scanned
            repaired += other.repaired
            missingInHealthKit += other.missingInHealthKit
            unsupported += other.unsupported
            failed += other.failed
            for (type, count) in other.repairedByType {
                repairedByType[type, default: 0] += count
            }
        }
    }

    typealias SampleFetcher = (HKSampleType, UUID) async throws -> HKQuantitySample?
    /// 一次按类型回读一批 UUID；返回 UUID → 原始数量样本。批量入口必须提供。
    typealias BatchSampleFetcher = ([HKSampleType], [UUID]) async throws -> [UUID: HKQuantitySample]
    typealias PreferredUnitsProvider = ([String]) async -> [String: HKUnit]

    /// 只挑选「数量型、partial、且当时没有写进 rawValue」的样本；
    /// 数量序列写失败等其它 partial 不在本修复范围内。
    static func candidates(context: ModelContext) -> [SampleEntity] {
        let descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate {
                $0.isDemo == false
                    && $0.payloadStatus == "partial"
                    && $0.rawValue == nil
                    && ($0.valueKind == "quantity" || $0.valueKind == "cumulative")
            },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    /// 同上但只取前 limit 条，避免批量入口每轮都把全部积压读进内存。
    static func candidates(context: ModelContext, limit: Int) -> [SampleEntity] {
        var descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate {
                $0.isDemo == false
                    && $0.payloadStatus == "partial"
                    && $0.rawValue == nil
                    && ($0.valueKind == "quantity" || $0.valueKind == "cumulative")
            },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        descriptor.fetchLimit = max(0, limit)
        return (try? context.fetch(descriptor)) ?? []
    }

    static func candidateCount(context: ModelContext) -> Int {
        let descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate {
                $0.isDemo == false
                    && $0.payloadStatus == "partial"
                    && $0.rawValue == nil
                    && ($0.valueKind == "quantity" || $0.valueKind == "cumulative")
            }
        )
        return (try? context.fetchCount(descriptor)) ?? 0
    }

    @discardableResult
    static func repair(
        context: ModelContext,
        limit: Int = 200,
        fetch: SampleFetcher,
        preferredUnits: PreferredUnitsProvider
    ) async -> Summary {
        var summary = Summary()
        let batch = candidates(context: context, limit: max(0, limit))
        guard !batch.isEmpty else { return summary }
        summary.scanned = batch.count
        summary.remaining = candidateCount(context: context) - batch.count

        // 单批入口保持逐条查询语义（调用方已在 200 条以内）。
        let fetchBatch: BatchSampleFetcher = { types, uuids in
            guard types.count == 1, let type = types.first else { return [:] }
            var samples: [UUID: HKQuantitySample] = [:]
            for uuid in uuids {
                if let sample = try await fetch(type, uuid) {
                    samples[uuid] = sample
                }
            }
            return samples
        }
        await runBatch(
            context: context,
            batch: batch,
            fetchBatch: fetchBatch,
            preferredUnits: preferredUnits,
            summary: &summary,
            saveEvery: 50
        )
        summary.remaining = candidateCount(context: context)
        return summary
    }

    /// 批量修完历史积压：每轮取 batchSize 条、按样本类型一次回读一批 UUID。
    /// 连续两轮没有任何修复进展时停止（剩余样本在 HealthKit 中已读不到，继续空转无意义）。
    @discardableResult
    static func repairAll(
        context: ModelContext,
        totalLimit: Int = 100_000,
        batchSize: Int = 400,
        fetchBatch: BatchSampleFetcher,
        preferredUnits: PreferredUnitsProvider
    ) async -> Summary {
        var summary = Summary()
        // 回读不到的样本会一直留在 partial 集合里；记录已尝试过的 UUID，
        // 多取一些候选把它们跳过后继续处理更早的积压，避免在一批坏样本上空转。
        var attempted = Set<UUID>()
        while summary.scanned < totalLimit {
            if Task.isCancelled { break }
            let remainingBefore = candidateCount(context: context)
            guard remainingBefore > 0 else { break }
            let wanted = min(max(1, batchSize), totalLimit - summary.scanned)
            let fetched = candidates(context: context, limit: wanted + attempted.count)
            let batch = fetched.filter { entity in
                guard let uuid = UUID(uuidString: entity.uuid) else { return true }
                return !attempted.contains(uuid)
            }
            guard !batch.isEmpty else { break }
            for entity in batch {
                if let uuid = UUID(uuidString: entity.uuid) {
                    attempted.insert(uuid)
                }
            }
            var round = Summary()
            round.scanned = batch.count
            await runBatch(
                context: context,
                batch: batch,
                fetchBatch: fetchBatch,
                preferredUnits: preferredUnits,
                summary: &round,
                saveEvery: 100
            )
            summary.merge(round)
        }
        summary.remaining = candidateCount(context: context)
        return summary
    }

    private static func runBatch(
        context: ModelContext,
        batch: [SampleEntity],
        fetchBatch: BatchSampleFetcher,
        preferredUnits: PreferredUnitsProvider,
        summary: inout Summary,
        saveEvery: Int
    ) async {
        var resolved: [ResolvedCandidate] = []
        var runtimeIdentifiers = Set<String>()
        for entity in batch {
            guard let entry = TypeRegistry.entry(forIdentifier: entity.typeIdentifier),
                  let sampleType = HealthKitTypeFactory.objectType(for: entry) as? HKSampleType,
                  let runtimeIdentifier = HealthKitTypeFactory.runtimeIdentifier(for: entry)
            else {
                summary.unsupported += 1
                continue
            }
            resolved.append(ResolvedCandidate(
                entity: entity,
                entry: entry,
                sampleType: sampleType,
                runtimeIdentifier: runtimeIdentifier
            ))
            runtimeIdentifiers.insert(runtimeIdentifier)
        }
        guard !resolved.isEmpty else { return }

        let preferred = await preferredUnits(Array(runtimeIdentifiers).sorted())

        // 按样本类型分组，一次查询回读一批 UUID；3.5 万条历史积压逐条查询不可行。
        var samplesByUUID: [UUID: HKQuantitySample] = [:]
        let byType = Dictionary(grouping: resolved) { $0.sampleType.identifier }
        for (_, items) in byType {
            guard let sampleType = items.first?.sampleType else { continue }
            let uuids = items.compactMap { UUID(uuidString: $0.entity.uuid) }
            guard !uuids.isEmpty else { continue }
            do {
                let fetched = try await fetchBatch([sampleType], uuids)
                samplesByUUID.merge(fetched) { current, _ in current }
            } catch is CancellationError {
                return
            } catch {
                summary.failed += items.count
            }
        }

        for item in resolved {
            if Task.isCancelled { break }
            let unit: HKUnit
            let source: String
            if let preferredUnit = preferred[item.runtimeIdentifier] {
                unit = preferredUnit
                source = "preferredUnit"
            } else if let fallback = SampleMapper.fallbackUnit(for: item.runtimeIdentifier) {
                unit = fallback
                source = "fallbackUnit"
            } else {
                summary.unsupported += 1
                continue
            }
            guard let uuid = UUID(uuidString: item.entity.uuid) else {
                summary.unsupported += 1
                continue
            }
            guard let sample = samplesByUUID[uuid] else {
                summary.missingInHealthKit += 1
                continue
            }
            item.entity.rawValue = sample.quantity.doubleValue(for: unit)
            item.entity.rawUnit = unit.unitString
            var unitJSON: [String: Any] = ["unitSource": source]
            if source == "fallbackUnit" {
                unitJSON["unitStatus"] = "preferredUnitUnavailable"
            }
            item.entity.valueJSON = JSONValue.string(unitJSON)
            item.entity.payloadStatus = PayloadStatus.complete.rawValue
            item.entity.payloadError = nil
            item.entity.modifiedAt = .now
            summary.repaired += 1
            summary.repairedByType[item.entry.key, default: 0] += 1
            if summary.repaired % max(1, saveEvery) == 0 {
                try? context.save()
            }
        }
        if summary.repaired > 0 {
            try? context.save()
        }
    }

    private struct ResolvedCandidate {
        let entity: SampleEntity
        let entry: TypeRegistryEntry
        let sampleType: HKSampleType
        let runtimeIdentifier: String
    }
}
