import XCTest
import HealthSyncCore
import SwiftData
@testable import HealthCollector

private final class Def009LoadCancelGate: @unchecked Sendable {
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

/// DEF-011-009：初始诊断读取把取消旗标交给观测转换和后续基线/日重建；提前取消必须抛错，不能返回半成品。
@MainActor
final class Def009LoadCancellationTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func insertHeartRate(_ context: ModelContext, at time: Date, value: Double, id: String) {
        context.insert(SampleEntity(
            uuid: id,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity", startDate: time, endDate: time, valueKind: "quantity",
            rawValue: value, rawUnit: "count/min",
            sourceName: "def009-test", sourceBundleIdentifier: "com.example.def009.test",
            sourceKey: "def009-test", observedAt: time, isDemo: false
        ))
    }

    func testLiveLoadCancelsDuringObservationConversionBeforeAssemblingBaseline() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = Date()
        for index in 0..<3 {
            insertHeartRate(context, at: now.addingTimeInterval(Double(-280 - index * 60)), value: 64 + Double(index), id: "def009-hr-\(index)")
        }
        try context.save()

        let normal = try PhoneStatusDataBuilder.live(container: container, isDemo: false, now: now)
        XCTAssertEqual(normal.observations.count, 3)

        let gate = Def009LoadCancelGate(cancelAfter: 2)
        XCTAssertThrowsError(
            try PhoneStatusDataBuilder.live(
                container: container, isDemo: false, now: now,
                shouldCancel: { gate.isCancelled() }
            )
        ) { error in
            XCTAssertTrue(error is CancellationError, "取消应抛 CancellationError，而不是返回部分结果")
        }
        XCTAssertGreaterThanOrEqual(gate.checkCount, 2, "应在观测转换阶段被取消，而非只在入口检查一次")

        XCTAssertThrowsError(
            try PhoneStatusDataBuilder.assemble(
                asOf: now, calendar: .current, observations: [], shouldCancel: { true }
            )
        ) { error in XCTAssertTrue(error is CancellationError) }
    }

    func testAllHistoryObservationConversionCancelsAndNormalPathIsUnchanged() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let now = Date()
        for index in 0..<3 {
            insertHeartRate(context, at: now.addingTimeInterval(Double(-280 - index * 60)), value: 64 + Double(index), id: "def009-history-\(index)")
        }
        try context.save()

        let normal = try DiagnosticDataBuilder.allHistoryObservations(container: container, isDemo: false)
        XCTAssertEqual(normal.count, 3)

        let gate = Def009LoadCancelGate(cancelAfter: 2)
        XCTAssertThrowsError(
            try DiagnosticDataBuilder.allHistoryObservations(
                container: container, isDemo: false, shouldCancel: { gate.isCancelled() }
            )
        ) { error in XCTAssertTrue(error is CancellationError) }
        XCTAssertGreaterThanOrEqual(gate.checkCount, 2)
    }
}
