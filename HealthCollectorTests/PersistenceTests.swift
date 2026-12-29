import HealthKit
import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class PersistenceTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "PersistenceTests",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func makeSample(uuid: String, value: Double = 62) -> SampleEntity {
        SampleEntity(
            uuid: uuid,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            startDate: Date(timeIntervalSince1970: 1_800_000_000),
            endDate: Date(timeIntervalSince1970: 1_800_000_060),
            valueKind: "quantity",
            rawValue: value,
            rawUnit: "count/min",
            sourceName: "合成测试",
            sourceBundleIdentifier: "com.example.test",
            deviceName: "Test Device",
            deviceModel: "Synthetic",
            metadataJSON: "{\"fixture\":true}",
            sourceTimeZoneIdentifier: "Asia/Shanghai",
            environmentID: "test-env",
            isDemo: false
        )
    }

    func testUpsertIsIdempotentAndPreservesOriginalFields() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let mapped = MappedSample(entity: makeSample(uuid: "persist-1"), relations: [])
        XCTAssertEqual(try SampleUpserter.persist(mapped: [mapped], context: context).inserted, 1)
        XCTAssertEqual(try SampleUpserter.persist(mapped: [mapped], context: context).inserted, 0)
        let fetched = try context.fetch(FetchDescriptor<SampleEntity>())
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched.first?.rawValue, 62)
        XCTAssertEqual(fetched.first?.rawUnit, "count/min")
        XCTAssertEqual(fetched.first?.sourceTimeZoneIdentifier, "Asia/Shanghai")
        XCTAssertEqual(fetched.first?.metadataJSON, "{\"fixture\":true}")
        XCTAssertEqual(fetched.first?.schemaVersion, DataContract.schemaVersion)
    }

    func testDeletionPropagatesToSampleAndRelations() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let parent = makeSample(uuid: "parent")
        let child = makeSample(uuid: "child")
        let relation = SampleRelationEntity(
            parentUUID: "parent",
            childUUID: "child",
            role: "systolic",
            typeIdentifier: "HKCorrelationTypeIdentifierBloodPressure",
            isDemo: false
        )
        let mapped = [
            MappedSample(entity: parent, relations: []),
            MappedSample(entity: child, relations: [relation]),
        ]
        XCTAssertEqual(try SampleUpserter.persist(mapped: mapped, context: context).inserted, 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<SampleRelationEntity>()).count, 1)

        let parentUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        // 用真实存在的 UUID 验证删除父记录会移除关系与样本。
        let parent2 = makeSample(uuid: parentUUID.uuidString)
        let relation2 = SampleRelationEntity(
            parentUUID: parentUUID.uuidString,
            childUUID: "child-2",
            role: "systolic",
            typeIdentifier: "HKCorrelationTypeIdentifierBloodPressure",
            isDemo: false
        )
        let child2 = makeSample(uuid: "child-2")
        try SampleUpserter.persist(
            mapped: [
                MappedSample(entity: parent2, relations: []),
                MappedSample(entity: child2, relations: [relation2]),
            ],
            context: context
        )
        try SampleUpserter.persistDeletions(
            [(uuid: parentUUID, deletedAt: nil, deletedAtSource: "unknown")],
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            context: context
        )
        XCTAssertEqual(try context.fetch(FetchDescriptor<DeletionEntity>()).count, 1)
        let remaining = try context.fetch(FetchDescriptor<SampleEntity>())
        XCTAssertFalse(remaining.contains { $0.uuid == parentUUID.uuidString })
        let remainingRelations = try context.fetch(FetchDescriptor<SampleRelationEntity>())
        XCTAssertFalse(remainingRelations.contains { $0.parentUUID == parentUUID.uuidString })
    }

    func testPayloadStoreWritesHashAndProtectsStatus() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let store = PayloadStore(isDemo: true)
        let data = Data("{\"kind\":\"test\"}\n".utf8)
        let draft = PayloadDraft(
            payloadID: "payload-test-\(UUID().uuidString)",
            sampleUUID: "payload-sample",
            ownerKey: "special.electrocardiogram",
            kind: "ecg_test",
            fileName: "\(UUID().uuidString).jsonl",
            data: data,
            recordCount: 1
        )
        let entity = try store.write(draft, context: context)
        XCTAssertEqual(entity.status, PayloadStatus.complete.rawValue)
        XCTAssertEqual(entity.byteCount, data.count)
        XCTAssertEqual(entity.sha256, Hashing.sha256Hex(data))
        XCTAssertEqual(store.data(for: entity), data)
    }

    func testCheckpointScopeKeysAreDistinct() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.insert(SyncCheckpointEntity(identifier: "type", scope: HistoryScope.thirtyDays.rawValue, isDemo: false))
        context.insert(SyncCheckpointEntity(identifier: "type", scope: HistoryScope.all.rawValue, isDemo: false))
        try context.save()
        let checkpoints = try context.fetch(FetchDescriptor<SyncCheckpointEntity>())
        XCTAssertEqual(checkpoints.count, 2)
        XCTAssertEqual(Set(checkpoints.map(\.key)).count, 2)
    }

    func testUpsertUpdatesPayloadButKeepsFirstObservedAt() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let first = makeSample(uuid: "update-1", value: 62)
        first.observedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try SampleUpserter.persist(mapped: [MappedSample(entity: first, relations: [])], context: context)

        let incoming = makeSample(uuid: "update-1", value: 62)
        incoming.valueJSON = "{\"payload\":\"retried\"}"
        incoming.payloadStatus = PayloadStatus.complete.rawValue
        let result = try SampleUpserter.persist(mapped: [MappedSample(entity: incoming, relations: [])], context: context)
        XCTAssertEqual(result.inserted, 0)
        XCTAssertEqual(result.updated, 1)
        let fetched = try context.fetch(FetchDescriptor<SampleEntity>()).first
        XCTAssertEqual(fetched?.observedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(fetched?.valueJSON, "{\"payload\":\"retried\"}")
        XCTAssertEqual(fetched?.rawValue, 62)
    }

    func testDeletionReplayIsIdempotentAndUsesUnknownSystemTime() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let uuid = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let sample = makeSample(uuid: uuid.uuidString)
        try SampleUpserter.persist(mapped: [MappedSample(entity: sample, relations: [])], context: context)
        try SampleUpserter.persistDeletions(
            [(uuid: uuid, deletedAt: nil, deletedAtSource: "unknown")],
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            context: context
        )
        let firstObserved = try context.fetch(FetchDescriptor<DeletionEntity>()).first?.observedAt
        try SampleUpserter.persistDeletions(
            [(uuid: uuid, deletedAt: nil, deletedAtSource: "unknown")],
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            context: context
        )
        let deletions = try context.fetch(FetchDescriptor<DeletionEntity>())
        XCTAssertEqual(deletions.count, 1)
        XCTAssertNil(deletions.first?.deletedAt)
        XCTAssertEqual(deletions.first?.deletedAtSource, "unknown")
        XCTAssertEqual(deletions.first?.observedAt, firstObserved)
    }

    func testPayloadWriteFailureIsPersistedAndThrown() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let store = PayloadStore(isDemo: true)
        let draft = PayloadDraft(
            payloadID: "bad-payload",
            sampleUUID: "sample",
            ownerKey: "special.electrocardiogram",
            kind: "../escape",
            fileName: "x.jsonl",
            data: Data("x".utf8),
            recordCount: 1
        )
        XCTAssertThrowsError(try store.write(draft, context: context))
        let payloads = try context.fetch(FetchDescriptor<SpecialPayloadEntity>())
        XCTAssertEqual(payloads.first?.status, PayloadStatus.failed.rawValue)
        XCTAssertEqual(payloads.first?.attemptCount, 1)
    }
    /// 合成 HKQuantitySample 不查询健康库；只验证 mapper 用 sampleType 的运行时
    /// identifier 取 preferred unit，并用注册表 catalog key 归属样本。
    func testQuantityMappingUsesRuntimeIdentifierUnitAndCatalogOwner() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let type = HKQuantityType(HKQuantityTypeIdentifier.heartRate)
        let unit = HKUnit.count().unitDivided(by: HKUnit.minute())
        let start = Date(timeIntervalSince1970: 1_800_100_000)
        let sample = HKQuantitySample(
            type: type,
            quantity: HKQuantity(unit: unit, doubleValue: 72),
            start: start,
            end: start.addingTimeInterval(60)
        )
        let entry = try XCTUnwrap(TypeRegistry.entry(forKey: "HKQuantityTypeIdentifierHeartRate"))
        let mapper = SampleMapper(
            service: HealthKitService(),
            payloadStore: PayloadStore(isDemo: true),
            environmentID: "synthetic-test"
        )

        let mapped = await mapper.map(
            sample,
            entry: entry,
            units: [type.identifier: unit],
            context: context
        )

        XCTAssertEqual(mapped.count, 1)
        XCTAssertEqual(mapped.first?.entity.typeIdentifier, entry.key)
        XCTAssertEqual(mapped.first?.entity.family, entry.family)
        XCTAssertEqual(mapped.first?.entity.rawValue ?? 0, 72, accuracy: 0.001)
        XCTAssertEqual(mapped.first?.entity.rawUnit, unit.unitString)
        XCTAssertEqual(mapped.first?.entity.payloadStatus, PayloadStatus.complete.rawValue)
    }

    /// 活动摘要整批 upsert 的插入/更新计数与最终值必须和逐条写入的语义一致。
    func testActivitySummaryBatchUpsertMatchesPerItemResult() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let base = Date(timeIntervalSince1970: 1_800_200_000)
        func mapped(day: Int, energy: Double) -> MappedSample {
            let start = base.addingTimeInterval(TimeInterval(day) * 86_400)
            let entity = SampleEntity(
                uuid: String(format: "activity-summary-%02d", day),
                typeIdentifier: "special.activitySummary",
                family: "special",
                startDate: start,
                endDate: start.addingTimeInterval(86_399),
                valueKind: "activitySummary",
                valueJSON: JSONValue.string(["activeEnergyBurned": energy]),
                sourceName: "HealthKit 活动摘要",
                observedAt: Date(timeIntervalSince1970: 1_800_200_100),
                payloadStatus: PayloadStatus.complete.rawValue,
                isDemo: false
            )
            return MappedSample(entity: entity, relations: [])
        }
        let first = try SampleUpserter.persist(
            mapped: (0..<25).map { mapped(day: $0, energy: Double($0)) },
            context: context
        )
        XCTAssertEqual(first.inserted, 25)
        XCTAssertEqual(first.updated, 0)
        let updated = try SampleUpserter.persist(
            mapped: (0..<25).map { mapped(day: $0, energy: Double($0) + 100) },
            context: context
        )
        XCTAssertEqual(updated.inserted, 0)
        XCTAssertEqual(updated.updated, 25)
        let fetched = try context.fetch(FetchDescriptor<SampleEntity>())
        XCTAssertEqual(fetched.count, 25)
        XCTAssertEqual(
            fetched.first { $0.uuid == "activity-summary-00" }?.valueJSON as String?,
            JSONValue.string(["activeEnergyBurned": 100.0] as [String: Any])
        )
    }
}
