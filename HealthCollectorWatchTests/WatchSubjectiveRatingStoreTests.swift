import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchSubjectiveRatingStoreTests: XCTestCase {
    private func temporaryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchSubjectiveRatingStoreTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("ratings.json")
    }

    private func removeTemporaryFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testCreateSavesImmediatelyAndSurvivesReopen() throws {
        let fileURL = temporaryFileURL()
        defer { removeTemporaryFile(fileURL) }
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let store = WatchSubjectiveRatingStore(fileURL: fileURL)
        let created = try XCTUnwrap(store.create(at: date, psychologicalStress: .high, sourceDeviceID: "watch-test-device"))

        XCTAssertEqual(created.psychologicalStress, .high)
        XCTAssertEqual(created.source, .watch)
        XCTAssertEqual(created.sourceDeviceID, "watch-test-device")
        XCTAssertEqual(created.context, .spontaneous)
        XCTAssertEqual(created.occurredAt, date)
        XCTAssertEqual(created.state, .active)
        XCTAssertEqual(created.changes.map(\.kind), [.created])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        let reopened = WatchSubjectiveRatingStore(fileURL: fileURL)
        XCTAssertNil(reopened.lastError)
        XCTAssertEqual(reopened.records, store.records)
        XCTAssertEqual(reopened.records.first?.id, created.id)
    }

    func testOptionalEditsKeepUnknownTimesAndSurviveReopen() throws {
        let fileURL = temporaryFileURL()
        defer { removeTemporaryFile(fileURL) }
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let store = WatchSubjectiveRatingStore(fileURL: fileURL)
        let created = try XCTUnwrap(store.create(at: date, psychologicalStress: .mild))
        let editDate = date.addingTimeInterval(30)

        let edited = try XCTUnwrap(store.applyEdit(id: created.id, at: editDate) { snapshot in
            snapshot.physicalFatigue = .moderate
            snapshot.mentalFatigue = .extreme
            snapshot.factors = SubjectiveFactor.toggled(.caffeine, in: snapshot.factors, at: editDate)
            snapshot.note = "午饭后"
        })

        XCTAssertEqual(edited.psychologicalStress, .mild)
        XCTAssertEqual(edited.physicalFatigue, .moderate)
        XCTAssertEqual(edited.mentalFatigue, .extreme)
        XCTAssertEqual(edited.note, "午饭后")
        XCTAssertEqual(edited.occurredAt, date)
        XCTAssertEqual(edited.factors.first?.kind, .caffeine)
        XCTAssertNil(edited.factors.first?.occurredAt)
        XCTAssertEqual(edited.changes.count, 2)

        let reopened = WatchSubjectiveRatingStore(fileURL: fileURL)
        XCTAssertEqual(reopened.records.first, edited)
        XCTAssertEqual(reopened.records.first?.occurredAt, date)
        XCTAssertNil(reopened.records.first?.factors.first?.occurredAt)
    }

    func testUndoWithdrawAndRestoreKeepLineageAndBlockEdits() throws {
        let fileURL = temporaryFileURL()
        defer { removeTemporaryFile(fileURL) }
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let store = WatchSubjectiveRatingStore(fileURL: fileURL)
        let created = try XCTUnwrap(store.create(at: date, psychologicalStress: .mild))

        let edited = try XCTUnwrap(store.applyEdit(id: created.id, at: date.addingTimeInterval(1)) {
            $0.psychologicalStress = .extreme
            $0.physicalFatigue = .high
        })
        XCTAssertEqual(edited.psychologicalStress, .extreme)
        XCTAssertTrue(edited.canUndoLastEdit)

        let undone = try XCTUnwrap(store.undoLastEdit(id: created.id, at: date.addingTimeInterval(2)))
        XCTAssertEqual(undone.psychologicalStress, .mild)
        XCTAssertNil(undone.physicalFatigue)
        XCTAssertEqual(undone.changes.last?.kind, .undone)

        let withdrawn = try XCTUnwrap(store.withdraw(id: created.id, at: date.addingTimeInterval(3)))
        XCTAssertEqual(withdrawn.state, .withdrawn)
        XCTAssertNil(store.applyEdit(id: created.id, at: date.addingTimeInterval(4)) { $0.psychologicalStress = .high })
        XCTAssertEqual(store.lastError, "这条自评当前不可修改；请先恢复后再试。")

        let restored = try XCTUnwrap(store.restore(id: created.id, at: date.addingTimeInterval(5)))
        XCTAssertEqual(restored.state, .active)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(restored.changes.map(\.kind), [.created, .edited, .undone, .withdrawn, .restored])

        let reopened = WatchSubjectiveRatingStore(fileURL: fileURL)
        XCTAssertEqual(reopened.records.first, restored)
        XCTAssertEqual(reopened.records.first?.changes.map(\.kind), [.created, .edited, .undone, .withdrawn, .restored])
    }

    func testCorruptFileIsReportedAndNotOverwritten() throws {
        let fileURL = temporaryFileURL()
        defer { removeTemporaryFile(fileURL) }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("not-json".utf8)
        try original.write(to: fileURL)

        let store = WatchSubjectiveRatingStore(fileURL: fileURL)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNotNil(store.lastError)
        XCTAssertNil(store.create(at: Date(), psychologicalStress: .mild))
        XCTAssertEqual(store.lastError, "自评文件无法读取；为避免覆盖原文件，暂不写入。")
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testCollapsedFactorsAreCappedAtSixAndIncludeSelectedAndHistory() throws {
        let fileURL = temporaryFileURL()
        defer { removeTemporaryFile(fileURL) }
        let store = WatchSubjectiveRatingStore(fileURL: fileURL)
        let old = try XCTUnwrap(store.create(psychologicalStress: .mild))
        _ = try XCTUnwrap(store.applyEdit(id: old.id) { snapshot in
            snapshot.factors = SubjectiveFactor.toggled(.caffeine, in: snapshot.factors, at: Date())
        })
        let current = try XCTUnwrap(store.create(psychologicalStress: .moderate))

        let fromHistory = WatchRatingDisplay.collapsedFactorKinds(
            selectedKinds: [.alcohol],
            history: store.records,
            excluding: current.id
        )
        XCTAssertEqual(fromHistory.count, 6)
        XCTAssertEqual(fromHistory.first, .alcohol)
        XCTAssertTrue(fromHistory.contains(.caffeine))
        for (index, kind) in fromHistory.enumerated() where index > 0 {
            XCTAssertFalse(fromHistory[..<index].contains(kind))
        }

        let fresh = WatchRatingDisplay.collapsedFactorKinds(selectedKinds: [], history: [], excluding: current.id)
        XCTAssertEqual(fresh, WatchRatingDisplay.defaultFactorKinds)
    }
}
