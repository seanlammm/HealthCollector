import XCTest
@testable import HealthSyncCore

final class SubjectiveRatingFileStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SubjectiveRatingFileStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    func testMissingFileLoadsAsEmptyWithoutCreatingIt() throws {
        let url = directory().appendingPathComponent("ratings.json")
        let store = SubjectiveRatingFileStore(fileURL: url)
        XCTAssertEqual(try store.load(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRecordSurvivesNewStoreInstanceIncludingHistoryAndUnknownTime() throws {
        let url = directory().appendingPathComponent("ratings.json")
        let store = SubjectiveRatingFileStore(fileURL: url)
        var record = SubjectiveRatingRecord(
            createdAt: t0, occurredAt: nil, psychologicalStress: .moderate,
            mentalFatigue: .mild, factors: [SubjectiveFactor(kind: .unknown)],
            note: "未知发生时间", context: .backfill, source: .watch
        )
        XCTAssertTrue(record.applyEdit(at: t0.addingTimeInterval(10)) { $0.psychologicalStress = .high })
        try store.save([record])

        let reopened = SubjectiveRatingFileStore(fileURL: url)
        let loaded = try reopened.load()
        XCTAssertEqual(loaded, [record])
        XCTAssertNil(loaded[0].occurredAt)
        XCTAssertEqual(loaded[0].factors.first?.kind, .unknown)
        XCTAssertEqual(loaded[0].changes.map(\.kind), [.created, .edited])
    }

    func testUpsertReplacesExistingRecordAndKeepsOthers() throws {
        let url = directory().appendingPathComponent("ratings.json")
        let store = SubjectiveRatingFileStore(fileURL: url)
        let first = SubjectiveRatingRecord(createdAt: t0, occurredAt: nil, psychologicalStress: .mild)
        let second = SubjectiveRatingRecord(createdAt: t0.addingTimeInterval(10), occurredAt: nil, psychologicalStress: .high)
        try store.save([first, second])

        var edited = first
        XCTAssertTrue(edited.applyEdit(at: t0.addingTimeInterval(20)) { $0.psychologicalStress = .extreme })
        let result = try store.upsert(edited)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first(where: { $0.id == edited.id }), edited)
        XCTAssertEqual(result.first(where: { $0.id == second.id }), second)
        XCTAssertEqual(try store.load().count, 2)
    }

    func testUnsupportedSchemaThrowsRatherThanReturningEmpty() throws {
        let url = directory().appendingPathComponent("ratings.json")
        let directoryURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let future = SubjectiveRatingArchive(schemaVersion: 2, records: [])
        try HealthSyncJSON.encode(future).write(to: url, options: .atomic)
        let store = SubjectiveRatingFileStore(fileURL: url)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? SubjectiveRatingFileStoreError, .unsupportedSchema(2))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
