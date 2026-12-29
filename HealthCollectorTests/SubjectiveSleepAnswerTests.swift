import XCTest
import SwiftData
@testable import HealthCollector
import HealthSyncCore

@MainActor
final class SubjectiveSleepAnswerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testSleepAnswerIsIdempotentIsolatedAndKeepsOriginalReminderAcrossReopen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SubjectiveSleepAnswer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("sleep.sqlite")
        var firstID: UUID!

        do {
            let container = try makeContainer(url: url)
            let repository = SubjectiveSleepAnswerRepository(context: container.mainContext, isDemo: false)
            let first = try repository.record(
                promptID: "scheduled-morning", context: .scheduledPrompt,
                reminderAt: base, at: base.addingTimeInterval(30)
            )
            firstID = first.id
            let repeated = try repository.record(
                promptID: "scheduled-morning", context: .deviationPrompt,
                reminderAt: base.addingTimeInterval(1_000), at: base.addingTimeInterval(1_200), id: UUID()
            )
            XCTAssertEqual(repeated, first, "同一提醒重复回答返回原记录，不改原提醒或时间")
            let later = try repository.record(
                promptID: "deviation-late", context: .deviationPrompt,
                reminderAt: base.addingTimeInterval(60), at: base.addingTimeInterval(120)
            )
            XCTAssertEqual(try repository.allAnswers().map(\.id), [later.id, first.id], "按回答时间倒序，不按原提醒排序")
            XCTAssertEqual(try repository.answer(for: "scheduled-morning"), first)
            XCTAssertNil(try repository.answer(for: "missing"))
            XCTAssertTrue(try SubjectiveRatingRepository(context: container.mainContext, isDemo: false).allRecords().isEmpty,
                          "睡眠回答不得生成五档压力评分")

            let demo = SubjectiveSleepAnswerRepository(context: container.mainContext, isDemo: true)
            let demoAnswer = try demo.record(
                promptID: "scheduled-morning", context: .scheduledPrompt,
                reminderAt: base, at: base.addingTimeInterval(90)
            )
            XCTAssertNotEqual(demoAnswer.id, first.id)
            XCTAssertEqual(try demo.allAnswers().map(\.id), [demoAnswer.id])
            XCTAssertEqual(try repository.allAnswers().count, 2, "演示回答不得污染真实模式列表")
        }

        let reopenedContainer = try makeContainer(url: url)
        let reopened = SubjectiveSleepAnswerRepository(context: reopenedContainer.mainContext, isDemo: false)
        let answers = try reopened.allAnswers()
        XCTAssertEqual(answers.count, 2)
        let restored = try XCTUnwrap(answers.first { $0.id == firstID })
        XCTAssertEqual(restored.promptID, "scheduled-morning")
        XCTAssertEqual(restored.context, .scheduledPrompt)
        XCTAssertEqual(restored.reminderAt, base, "原提醒时间仍是原定时刻，不是点击/重开时刻")
        XCTAssertEqual(restored.answeredAt, base.addingTimeInterval(30))
    }

    private func makeContainer(url: URL) throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "SubjectiveSleepAnswer-\(UUID().uuidString)",
            schema: AppSchema.schema, url: url, allowsSave: true, cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }
}
