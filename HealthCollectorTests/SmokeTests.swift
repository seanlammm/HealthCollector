import XCTest
@testable import HealthCollector

/// 这些测试不依赖真机/真实健康库，验证第一版最容易回归的策略边界。
final class SmokeTests: XCTestCase {
    func test30DayWindowStartDoesNotFollowLastSampleEnd() {
        let firstBoundary = Date(timeIntervalSince1970: 1_800_000_000)
        let firstStart = CollectionStrategy.windowStart(
            scope: .thirtyDays,
            boundary: firstBoundary,
            existing: nil
        )
        XCTAssertEqual(firstStart, firstBoundary.addingTimeInterval(-30 * 86_400))

        // 后续运行即使 boundary 前移，也必须复用首次起点，不能缩到 lastSampleEnd-60。
        let laterBoundary = firstBoundary.addingTimeInterval(10 * 86_400)
        let laterStart = CollectionStrategy.windowStart(
            scope: .thirtyDays,
            boundary: laterBoundary,
            existing: firstStart
        )
        XCTAssertEqual(laterStart, firstStart)
        XCTAssertNotEqual(laterStart, laterBoundary.addingTimeInterval(-30 * 86_400))
    }

    func testDeletionDensePageStillContinues() {
        XCTAssertTrue(CollectionStrategy.shouldContinuePage(sampleCount: 0, deletedCount: 500, limit: 500))
        XCTAssertTrue(CollectionStrategy.shouldContinuePage(sampleCount: 500, deletedCount: 0, limit: 500))
        XCTAssertFalse(CollectionStrategy.shouldContinuePage(sampleCount: 12, deletedCount: 3, limit: 500))
    }

    func testCheckpointSaveFailureRollsBackAndDoesNotAdvance() {
        var checkpoint = "old-anchor"
        var rollbackCalled = false
        XCTAssertThrowsError(
            try CollectionStrategy.commitCheckpoint(
                mutate: { checkpoint = "new-anchor" },
                save: { throw NSError(domain: "test", code: 1) },
                rollback: {
                    rollbackCalled = true
                    checkpoint = "old-anchor"
                }
            )
        )
        XCTAssertTrue(rollbackCalled)
        XCTAssertEqual(checkpoint, "old-anchor")
    }

    func testScopeChangeProducesDifferentFingerprint() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let all = CollectionStrategy.fingerprint(scope: .all, start: nil, end: nil)
        let thirty = CollectionStrategy.fingerprint(scope: .thirtyDays, start: date, end: nil)
        XCTAssertNotEqual(all, thirty)
        XCTAssertEqual(thirty, CollectionStrategy.fingerprint(scope: .thirtyDays, start: date, end: nil))
    }

    func testFractionalSecondsSurviveCanonicalJSON() {
        let date = Date(timeIntervalSince1970: 1_800_000_000.123)
        let encoded = try! CanonicalJSON.encodeLine(["t": date])
        let text = String(data: encoded, encoding: .utf8)!
        XCTAssertTrue(text.contains(".123"), text)
        let decoded = try! CanonicalJSON.decoder.decode([String: Date].self, from: encoded)
        XCTAssertEqual(decoded["t"]?.timeIntervalSince1970 ?? 0, date.timeIntervalSince1970, accuracy: 0.001)
    }
}
