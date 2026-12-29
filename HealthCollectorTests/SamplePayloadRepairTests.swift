import HealthKit
import HealthSyncCore
import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class SamplePayloadRepairTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var heartRateUnit: HKUnit {
        HKUnit.count().unitDivided(by: HKUnit.minute())
    }

    private func makeContainer(_ name: String = "SamplePayloadRepairTests") throws -> ModelContainer {
        let configuration = ModelConfiguration(
            name,
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func heartRateSample(value: Double) -> HKQuantitySample {
        HKQuantitySample(
            type: HKObjectType.quantityType(forIdentifier: .heartRate)!,
            quantity: HKQuantity(unit: heartRateUnit, doubleValue: value),
            start: start,
            end: start.addingTimeInterval(60)
        )
    }

    private func partialHeartRateEntity(uuid: UUID, typeIdentifier: String) -> SampleEntity {
        SampleEntity(
            uuid: uuid.uuidString,
            typeIdentifier: typeIdentifier,
            family: "quantity",
            startDate: start,
            endDate: start.addingTimeInterval(60),
            valueKind: "quantity",
            rawValue: nil,
            rawUnit: nil,
            valueJSON: #"{"unitSource":"unavailable","unitStatus":"preferredUnitUnavailable"}"#,
            observedAt: start.addingTimeInterval(120),
            payloadStatus: PayloadStatus.partial.rawValue
        )
    }

    func testMapperFallsBackToCanonicalUnitWhenPreferredUnitsMissing() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let entry = try XCTUnwrap(TypeRegistry.entry(forKey: "HKQuantityTypeIdentifierHeartRate"))
        let mapper = SampleMapper(
            service: HealthKitService(),
            payloadStore: PayloadStore(isDemo: true),
            environmentID: "synthetic-test"
        )
        let mapped = await mapper.map(
            heartRateSample(value: 72),
            entry: entry,
            units: [:],
            context: context
        )
        let entity = try XCTUnwrap(mapped.first?.entity)
        XCTAssertEqual(entity.payloadStatus, PayloadStatus.complete.rawValue)
        XCTAssertEqual(entity.rawValue ?? 0, 72, accuracy: 0.0001)
        XCTAssertEqual(entity.rawUnit, "count/min")
        XCTAssertTrue(entity.valueJSON?.contains("fallbackUnit") ?? false)
        XCTAssertTrue(entity.valueJSON?.contains("preferredUnitUnavailable") ?? false)
    }

    func testAllFallbackUnitStringsParseOnIOS() {
        for identifier in HealthKitUnitFallbacks.typeIdentifiers {
            guard let unitString = HealthKitUnitFallbacks.unitString(for: identifier) else { continue }
            XCTAssertNotNil(HKUnit(from: unitString), "无法解析单位 \(unitString)（\(identifier)）")
        }
    }

    func testRepairerFillsMissingValueAndUnitWithFallback() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let uuid = UUID()
        let entity = partialHeartRateEntity(uuid: uuid, typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
        context.insert(entity)
        try context.save()

        let summary = await SamplePayloadRepairer.repair(
            context: context,
            fetch: { _, _ in self.heartRateSample(value: 58) },
            preferredUnits: { _ in [:] }
        )

        XCTAssertEqual(summary.scanned, 1)
        XCTAssertEqual(summary.repaired, 1)
        XCTAssertEqual(summary.missingInHealthKit, 0)
        XCTAssertEqual(summary.unsupported, 0)
        XCTAssertEqual(entity.rawValue ?? 0, 58, accuracy: 0.0001)
        XCTAssertEqual(entity.rawUnit, "count/min")
        XCTAssertEqual(entity.payloadStatus, PayloadStatus.complete.rawValue)
        XCTAssertNil(entity.payloadError)
        XCTAssertTrue(entity.valueJSON?.contains("fallbackUnit") ?? false)
    }

    func testRepairerPrefersSystemUnitWhenAvailable() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let uuid = UUID()
        let entity = partialHeartRateEntity(uuid: uuid, typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
        context.insert(entity)
        try context.save()

        let summary = await SamplePayloadRepairer.repair(
            context: context,
            fetch: { _, _ in self.heartRateSample(value: 61) },
            preferredUnits: { _ in ["HKQuantityTypeIdentifierHeartRate": self.heartRateUnit] }
        )

        XCTAssertEqual(summary.repaired, 1)
        XCTAssertEqual(entity.rawValue ?? 0, 61, accuracy: 0.0001)
        XCTAssertEqual(entity.rawUnit, "count/min")
        XCTAssertEqual(entity.payloadStatus, PayloadStatus.complete.rawValue)
        XCTAssertFalse(entity.valueJSON?.contains("fallbackUnit") ?? true)
        XCTAssertTrue(entity.valueJSON?.contains("preferredUnit") ?? false)
    }

    func testRepairerKeepsPartialWhenSampleMissingFromHealthKit() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let uuid = UUID()
        let entity = partialHeartRateEntity(uuid: uuid, typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
        context.insert(entity)
        try context.save()

        let summary = await SamplePayloadRepairer.repair(
            context: context,
            fetch: { (_: HKSampleType, _: UUID) -> HKQuantitySample? in nil },
            preferredUnits: { _ in [:] }
        )

        XCTAssertEqual(summary.scanned, 1)
        XCTAssertEqual(summary.repaired, 0)
        XCTAssertEqual(summary.missingInHealthKit, 1)
        XCTAssertEqual(entity.payloadStatus, PayloadStatus.partial.rawValue)
        XCTAssertNil(entity.rawValue)
    }

    func testRepairerIgnoresDemoAndNonQuantityPartials() async throws {
        let container = try makeContainer("SamplePayloadRepairFilteringTests")
        let context = container.mainContext
        let quantityUUID = UUID()
        let demoUUID = UUID()
        let demoSample = partialHeartRateEntity(uuid: demoUUID, typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
        demoSample.isDemo = true
        context.insert(demoSample)
        let partialQuantity = partialHeartRateEntity(uuid: quantityUUID, typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
        context.insert(partialQuantity)
        try context.save()

        let candidates = SamplePayloadRepairer.candidates(context: context)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.uuid, quantityUUID.uuidString)
    }

    /// 修复必须从最新的 partial 开始，否则历史积压会挤掉刚产生的待修样本。
    func testRepairerCandidatesNewestFirst() async throws {
        let container = try makeContainer("SamplePayloadRepairOrderTests")
        let context = container.mainContext
        let base = start
        var expected: [String] = []
        for offset in [0, 600, 1_200] {
            let entity = partialHeartRateEntity(uuid: UUID(), typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
            entity.startDate = base.addingTimeInterval(TimeInterval(offset))
            entity.endDate = entity.startDate.addingTimeInterval(60)
            context.insert(entity)
            expected.append(entity.uuid)
        }
        try context.save()

        let candidates = SamplePayloadRepairer.candidates(context: context)
        XCTAssertEqual(candidates.map(\.uuid), Array(expected.reversed()))
    }

    /// 批量入口必须分轮修完所有积压（2026-12-09 决定一次性修完 3.5 万条历史 partial）。
    func testRepairAllRepairsEveryBatchUntilEmpty() async throws {
        let container = try makeContainer("SamplePayloadRepairAllTests")
        let context = container.mainContext
        var entities: [SampleEntity] = []
        for offset in 0..<5 {
            let entity = partialHeartRateEntity(uuid: UUID(), typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
            entity.startDate = start.addingTimeInterval(TimeInterval(offset * 600))
            entity.endDate = entity.startDate.addingTimeInterval(60)
            context.insert(entity)
            entities.append(entity)
        }
        try context.save()

        var fetchCalls = 0
        let summary = await SamplePayloadRepairer.repairAll(
            context: context,
            totalLimit: 100,
            batchSize: 2,
            fetchBatch: { types, uuids in
                fetchCalls += 1
                XCTAssertEqual(types.count, 1)
                let sample = self.heartRateSample(value: 70)
                return Dictionary(uniqueKeysWithValues: uuids.map { ($0, sample) })
            },
            preferredUnits: { _ in [:] }
        )

        XCTAssertEqual(summary.scanned, 5)
        XCTAssertEqual(summary.repaired, 5)
        XCTAssertEqual(summary.missingInHealthKit, 0)
        XCTAssertEqual(summary.remaining, 0)
        XCTAssertEqual(fetchCalls, 2, "第二轮会多取候选一次修完剩余 3 条，避免多一轮查询")
        for entity in entities {
            XCTAssertEqual(entity.payloadStatus, PayloadStatus.complete.rawValue)
            XCTAssertEqual(entity.rawValue ?? 0, 70, accuracy: 0.0001)
            XCTAssertEqual(entity.rawUnit, "count/min")
        }
    }

    /// HealthKit 里已读不到的样本保持 partial，批量入口不得死循环。
    func testRepairAllStopsWhenSamplesMissingFromHealthKit() async throws {
        let container = try makeContainer("SamplePayloadRepairAllMissingTests")
        let context = container.mainContext
        var entities: [SampleEntity] = []
        for offset in 0..<2 {
            let entity = partialHeartRateEntity(uuid: UUID(), typeIdentifier: "HKQuantityTypeIdentifierHeartRate")
            entity.startDate = start.addingTimeInterval(TimeInterval(offset * 600))
            entity.endDate = entity.startDate.addingTimeInterval(60)
            context.insert(entity)
            entities.append(entity)
        }
        try context.save()

        var fetchCalls = 0
        let summary = await SamplePayloadRepairer.repairAll(
            context: context,
            totalLimit: 100,
            batchSize: 2,
            fetchBatch: { _, _ in
                fetchCalls += 1
                return [:]
            },
            preferredUnits: { _ in [:] }
        )

        XCTAssertEqual(summary.scanned, 2)
        XCTAssertEqual(summary.repaired, 0)
        XCTAssertEqual(summary.missingInHealthKit, 2)
        XCTAssertEqual(summary.remaining, 2)
        XCTAssertEqual(fetchCalls, 1, "同一批坏样本只应尝试一次")
        for entity in entities {
            XCTAssertEqual(entity.payloadStatus, PayloadStatus.partial.rawValue)
            XCTAssertNil(entity.rawValue)
        }
    }
}
