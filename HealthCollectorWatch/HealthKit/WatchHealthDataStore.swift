import Foundation
import HealthKit

/// 一个删除事件。HKDeletedObject 不公开构造器，测试与引擎之间用这个值类型，
/// 由 HealthKit 适配器负责转换。
struct WatchDeletedSample: Equatable {
    let uuid: UUID
    let typeIdentifier: String
}

/// HKAnchoredObjectQuery 的一页结果。anchorData 是 HKQueryAnchor 的归档字节，
/// 引擎只保存字节，不直接依赖不可构造的 HKQueryAnchor。
struct WatchAnchoredPage {
    let samples: [HKSample]
    let deleted: [WatchDeletedSample]
    let anchorData: Data?
}

/// 手表采集引擎依赖的最小 HealthKit 能力；测试注入假实现。
@MainActor
protocol WatchHealthDataStore: AnyObject {
    func anchoredBatch(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchorData: Data?,
        limit: Int
    ) async throws -> WatchAnchoredPage

    func preferredUnits(for types: [HKQuantityType]) async -> [String: HKUnit]
}

/// 生产适配器：把回调式 HKAnchoredObjectQuery 包成 async。
@MainActor
final class WatchHealthKitStore: WatchHealthDataStore {
    private let store: HKHealthStore
    private var preferredUnitCache: [String: HKUnit] = [:]
    /// 上一次 preferredUnits 查询的错误；成功时清空。仅用于诊断，不阻断映射。
    private(set) var preferredUnitsLastError: String?

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    func anchoredBatch(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchorData: Data?,
        limit: Int
    ) async throws -> WatchAnchoredPage {
        let anchor = anchorData.flatMap { data in
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: predicate,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let archived = newAnchor.flatMap {
                    try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true)
                }
                continuation.resume(returning: WatchAnchoredPage(
                    samples: samples ?? [],
                    deleted: (deleted ?? []).map {
                        WatchDeletedSample(uuid: $0.uuid, typeIdentifier: type.identifier)
                    },
                    anchorData: archived
                ))
            }
            store.execute(query)
        }
    }

    func preferredUnits(for types: [HKQuantityType]) async -> [String: HKUnit] {
        let missing = types.filter { preferredUnitCache[$0.identifier] == nil }
        guard !missing.isEmpty else { return preferredUnitCache }
        // 冷启动/刚被后台拉起时系统可能暂时不返回单位。旧实现吞掉 error 并把空结果
        // 当作已解析，导致整轮数量样本只能标 partial（2026-12-09 真机 47 条）。
        // 这里重试一次、不缓存空结果；仍失败时由 WatchSampleMapper 用固定单位兜底。
        for attempt in 0..<2 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let (units, error): ([HKQuantityType: HKUnit], Error?) = await withCheckedContinuation { continuation in
                store.preferredUnits(for: Set(missing)) { units, error in
                    continuation.resume(returning: (units, error))
                }
            }
            if let error {
                preferredUnitsLastError = error.localizedDescription
                continue
            }
            guard !units.isEmpty else { continue }
            preferredUnitsLastError = nil
            for (type, unit) in units {
                preferredUnitCache[type.identifier] = unit
            }
            break
        }
        return preferredUnitCache
    }
}
