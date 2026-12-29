import XCTest
@testable import HealthSyncCore
import Foundation

/// DEF-011-009：取消旗标必须在重计算内部生效，返回的空占位必须被调用方丢弃。
private final class Def009CancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let cancelAfter: Int

    init(cancelAfter: Int) { self.cancelAfter = cancelAfter }

    func isCancelled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return calls >= cancelAfter
    }

    var checkCount: Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }
}

final class Def009CancellationTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func observation(_ id: String, value: Double, at when: Date) -> BaselineObservation {
        BaselineObservation(
            id: id, metric: .heartRate, value: value, sampledAt: when,
            activity: BaselineActivityContext(level: .typical)
        )
    }

    private func history(_ asOf: Date) -> [BaselineObservation] {
        var result: [BaselineObservation] = []
        let start = calendar.startOfDay(for: asOf)
        for day in 1...30 {
            let dayStart = calendar.date(byAdding: .day, value: -day, to: start)!
            for band in [6, 9] {
                let first = calendar.date(byAdding: .minute, value: band * 60 + 30, to: dayStart)!
                for slot in 0..<3 {
                    result.append(observation(
                        "def009-history-\(day)-\(band)-\(slot)",
                        value: 60 + Double((day + slot) % 9),
                        at: first.addingTimeInterval(Double(slot) * 900)
                    ))
                }
            }
        }
        return result
    }

    func testBaselineBuildStopsInsideItsOwnWorkAndReturnsOnlyPlaceholder() throws {
        let asOf = date(2026, 12, 16, 10, 30)
        let observations = history(asOf)
        let normal = BaselineEngine.build(observations: observations, asOf: asOf, calendar: calendar)
        XCTAssertFalse(normal.versions.isEmpty, "对照组必须有可构建的基线版本")
        let unflagged = BaselineEngine.build(
            observations: observations, asOf: asOf, calendar: calendar, shouldCancel: { false }
        )
        XCTAssertEqual(normal.versions.map(\.id), unflagged.versions.map(\.id))

        let immediate = Def009CancelGate(cancelAfter: 1)
        let stopped = BaselineEngine.build(
            observations: observations, asOf: asOf, calendar: calendar,
            shouldCancel: { immediate.isCancelled() }
        )
        XCTAssertEqual(immediate.checkCount, 1)
        XCTAssertTrue(stopped.versions.isEmpty)
        XCTAssertEqual(stopped.asOf, asOf)
        XCTAssertEqual(stopped.policy, .candidateV1)

        let midFilter = Def009CancelGate(cancelAfter: 2)
        let stoppedMid = BaselineEngine.build(
            observations: observations, asOf: asOf, calendar: calendar,
            shouldCancel: { midFilter.isCancelled() }
        )
        XCTAssertEqual(midFilter.checkCount, 2)
        XCTAssertTrue(stoppedMid.versions.isEmpty)
        XCTAssertEqual(stoppedMid.exclusions.acceptedCount, 0)
    }

    func testDayReconstructionReturnsExplicitIncompleteResultWhenCancelled() {
        let asOf = date(2026, 12, 16, 10, 30)
        let observations = history(asOf) + [
            observation("def009-morning", value: 63, at: date(2026, 12, 16, 8, 0)),
            observation("def009-late", value: 140, at: date(2026, 12, 16, 10, 29)),
        ]
        let normal = PhoneStatusDayReconstructionBuilder.build(
            observations: observations, asOf: asOf, calendar: calendar
        )
        XCTAssertTrue(normal.isComplete)
        XCTAssertFalse(normal.intervals.isEmpty)

        let gate = Def009CancelGate(cancelAfter: 1)
        let stopped = PhoneStatusDayReconstructionBuilder.build(
            observations: observations, asOf: asOf, calendar: calendar,
            shouldCancel: { gate.isCancelled() }
        )
        XCTAssertGreaterThan(gate.checkCount, 0)
        XCTAssertFalse(stopped.isComplete)
        XCTAssertEqual(stopped.windowStart, calendar.startOfDay(for: asOf))
        XCTAssertEqual(stopped.windowEnd, asOf)
        XCTAssertEqual(
            stopped.uncomputedSeconds,
            asOf.timeIntervalSince(calendar.startOfDay(for: asOf)), accuracy: 0.5
        )
        XCTAssertTrue(stopped.intervals.isEmpty)
        XCTAssertTrue(stopped.episodes.isEmpty)
        XCTAssertTrue(stopped.deviationEvents.isEmpty)
        XCTAssertEqual(stopped.evaluatedSegmentCount, 0)
        XCTAssertTrue(stopped.metricSummaries.allSatisfy { $0.sampleCount == 0 })
    }
}
