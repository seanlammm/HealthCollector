import XCTest
import SwiftData
import HealthSyncCore
@testable import HealthCollector

@MainActor
final class SubjectiveRatingRepositoryTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "SubjectiveRatingRepositoryTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    func testCreateImmediatelyPersistsWithOnlyRequiredStressAndUnknownTime() throws {
        let container = try makeContainer()
        let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)

        let record = try repository.create(
            at: base,
            occurredAt: nil,
            psychologicalStress: .high
        )

        XCTAssertNil(record.occurredAt)
        XCTAssertNil(record.physicalFatigue)
        XCTAssertNil(record.mentalFatigue)
        XCTAssertTrue(record.factors.isEmpty)
        XCTAssertEqual(record.psychologicalStress, .high)
        XCTAssertEqual(record.source, .phone)
        XCTAssertEqual(record.context, .spontaneous)
        XCTAssertEqual(record.revision, 1)
        XCTAssertEqual(try repository.allRecords(), [record])
    }

    func testEditUndoWithdrawRestorePreserveLineageAndUnknownTime() throws {
        let container = try makeContainer()
        let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
        let created = try repository.create(at: base, occurredAt: nil, psychologicalStress: .mild)

        let edited = try repository.applyEdit(id: created.id, at: base.addingTimeInterval(60)) { snapshot in
            snapshot.physicalFatigue = .moderate
            snapshot.mentalFatigue = .extreme
            snapshot.note = "加班后"
            snapshot.factors = [
                SubjectiveFactor(kind: .caffeine, quantity: 2, quantityUnit: "杯"),
                SubjectiveFactor(kind: .unknown)
            ]
        }
        XCTAssertEqual(edited.changes.map(\.kind), [.created, .edited])
        XCTAssertNil(edited.occurredAt)
        XCTAssertEqual(edited.changes[1].before?.physicalFatigue, nil)
        XCTAssertEqual(edited.changes[1].after.physicalFatigue, .moderate)
        XCTAssertNil(edited.factors.first?.occurredAt)
        XCTAssertEqual(edited.factors.first?.quantity, 2)

        let undone = try repository.undoLastEdit(id: created.id, at: base.addingTimeInterval(120))
        XCTAssertEqual(undone.changes.map(\.kind), [.created, .edited, .undone])
        XCTAssertNil(undone.physicalFatigue)
        XCTAssertTrue(undone.factors.isEmpty)
        XCTAssertNil(undone.occurredAt)
        XCTAssertEqual(undone.changes[2].before?.note, "加班后")
        XCTAssertFalse(undone.canUndoLastEdit)

        let withdrawn = try repository.withdraw(id: created.id, at: base.addingTimeInterval(180))
        XCTAssertTrue(withdrawn.isWithdrawn)
        XCTAssertEqual(withdrawn.changes.last?.kind, .withdrawn)
        XCTAssertThrowsError(try repository.applyEdit(id: created.id, at: base.addingTimeInterval(200)) { $0.note = "不应写入" }) {
            XCTAssertEqual($0 as? SubjectiveRatingRepositoryError, .notEditable)
        }
        XCTAssertEqual(try repository.record(id: created.id)?.note, "")

        let restored = try repository.restore(id: created.id, at: base.addingTimeInterval(240))
        XCTAssertEqual(restored.state, .active)
        XCTAssertEqual(restored.changes.map(\.kind), [.created, .edited, .undone, .withdrawn, .restored])
        XCTAssertNil(restored.occurredAt)
        XCTAssertEqual(restored.psychologicalStress, .mild)
    }

    func testExplicitKnownTimeIsEditableAndUndoRestoresPreviousValue() throws {
        let container = try makeContainer()
        let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
        let known = base.addingTimeInterval(-3_600)
        let created = try repository.create(at: base, occurredAt: known, psychologicalStress: .none)
        let edited = try repository.applyEdit(id: created.id, at: base.addingTimeInterval(30)) {
            $0.occurredAt = nil
            $0.occurredAt = known.addingTimeInterval(1_800)
        }
        XCTAssertEqual(edited.occurredAt, known.addingTimeInterval(1_800))
        let undone = try repository.undoLastEdit(id: created.id, at: base.addingTimeInterval(60))
        XCTAssertEqual(undone.occurredAt, known)
    }

    func testDemoAndRealRepositoriesAreIsolated() throws {
        let container = try makeContainer()
        let real = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
        let demo = SubjectiveRatingRepository(context: container.mainContext, isDemo: true)
        let realRecord = try real.create(at: base, occurredAt: nil, psychologicalStress: .moderate)
        XCTAssertEqual(try real.allRecords().map(\.id), [realRecord.id])
        XCTAssertTrue(try demo.allRecords().isEmpty)
        XCTAssertNil(try demo.record(id: realRecord.id))
        let demoRecord = try demo.create(at: base.addingTimeInterval(60), occurredAt: nil, psychologicalStress: .extreme)
        XCTAssertEqual(try demo.allRecords().map(\.id), [demoRecord.id])
        XCTAssertEqual(try real.allRecords().map(\.id), [realRecord.id])
    }

    func testRatingSurvivesClosingAndReopeningDiskBackedContainer() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubjectiveRatingRepository-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ratings.store")
        var savedID: UUID!

        do {
            let configuration = ModelConfiguration(
                "SubjectiveRatingReopen",
                schema: AppSchema.schema,
                url: url,
                allowsSave: true,
                cloudKitDatabase: .none
            )
            let container = try ModelContainer(for: AppSchema.schema, configurations: [configuration])
            let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
            let record = try repository.create(at: base, occurredAt: nil, psychologicalStress: .moderate)
            savedID = record.id
            _ = try repository.applyEdit(id: record.id, at: base.addingTimeInterval(10)) { $0.note = "重启前" }
        }

        let configuration = ModelConfiguration(
            "SubjectiveRatingReopen",
            schema: AppSchema.schema,
            url: url,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let reopened = try ModelContainer(for: AppSchema.schema, configurations: [configuration])
        let repository = SubjectiveRatingRepository(context: reopened.mainContext, isDemo: false)
        let records = try repository.allRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, savedID)
        XCTAssertEqual(records.first?.note, "重启前")
        XCTAssertNil(records.first?.occurredAt)
        XCTAssertEqual(records.first?.changes.map(\.kind), [.created, .edited])
    }

    func testAllRecordsSortsByOccurrenceWithCreationFallback() throws {
        let container = try makeContainer()
        let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
        let older = try repository.create(
            at: base.addingTimeInterval(1), occurredAt: base.addingTimeInterval(-300), psychologicalStress: .none
        )
        let unknown = try repository.create(at: base.addingTimeInterval(5), occurredAt: nil, psychologicalStress: .mild)
        let newer = try repository.create(
            at: base.addingTimeInterval(2), occurredAt: base.addingTimeInterval(-100), psychologicalStress: .high
        )
        XCTAssertEqual(Set(try repository.allRecords().map(\.id)), Set([older.id, unknown.id, newer.id]))
        XCTAssertEqual(try repository.allRecords().first?.id, unknown.id)
        XCTAssertEqual(try repository.allRecords().last?.id, older.id)
    }

    func testBedtimeAndDailyReviewContextsPersistThroughReload() throws {
        let container = try makeContainer()
        let repository = SubjectiveRatingRepository(context: container.mainContext, isDemo: false)
        let bedtime = try repository.create(
            at: base, occurredAt: nil, psychologicalStress: .mild, context: .bedtime
        )
        let review = try repository.create(
            at: base.addingTimeInterval(60), occurredAt: nil, psychologicalStress: .moderate, context: .dailyReview
        )
        XCTAssertEqual(bedtime.context, .bedtime)
        XCTAssertEqual(review.context, .dailyReview)
        XCTAssertEqual(try repository.record(id: bedtime.id)?.context, .bedtime)
        XCTAssertEqual(try repository.record(id: review.id)?.context, .dailyReview)
        XCTAssertEqual(try repository.allRecords().map(\.context), [.dailyReview, .bedtime])
    }
}
