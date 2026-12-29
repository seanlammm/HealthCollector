import SwiftData
import XCTest
@testable import HealthCollector

/// 017 并发/生命周期回归：直接验证 production gate、ExportService 编排、
/// coordinator 的 jobGate 与清空数据拒绝路径，不使用真实 HealthKit 查询。
@MainActor
final class ExportConcurrencyTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "ExportConcurrencyTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func makeApp(_ container: ModelContainer) -> AppState {
        AppState(testRealContainer: container)
    }

    private func assertBusy(
        _ error: Error,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let exportError = error as? ExportError else {
            return XCTFail("期望 ExportError.busy，实际 \(error)", file: file, line: line)
        }
        guard case .busy = exportError else {
            return XCTFail("期望 ExportError.busy，实际 \(exportError)", file: file, line: line)
        }
    }

    // MARK: - Global export ownership

    func testSecondExportIsBusyInEveryPhaseIncludingPackaging() async throws {
        let container = try makeContainer()
        let app = makeApp(container)
        let coordinator = CollectionCoordinator(app: app)
        let operations = ExportOperationRegistry()
        let service = ExportService(app: app, coordinator: coordinator, operations: operations)

        for phase in [ExportOperationPhase.snapshot, .packaging, .finalizing, .cleaning] {
            let first = try XCTUnwrap(operations.begin())
            operations.update(first, phase: phase)
            do {
                _ = try await service.export(
                    kind: .full,
                    boundary: Date(),
                    scopeMode: .enabledTypes
                )
                XCTFail("\(phase.rawValue) 阶段第二次导出必须被拒绝")
            } catch {
                assertBusy(error)
            }
            XCTAssertTrue(operations.isActive(first), "第二次导出失败不得碰掉第一次的所有权")
            XCTAssertEqual(operations.activePhase, phase)
            XCTAssertTrue(operations.finish(first))
            XCTAssertFalse(operations.isActive)
        }
    }

    func testCancelOnlyRequestsAndStaleFinishCannotReleaseNewToken() throws {
        let operations = ExportOperationRegistry()
        let first = try XCTUnwrap(operations.begin())
        operations.update(first, phase: .packaging)

        XCTAssertTrue(operations.requestCancel())
        XCTAssertTrue(operations.cancelRequested)
        XCTAssertTrue(operations.isActive(first), "取消只请求，不提前释放所有权")
        XCTAssertNil(operations.begin(), "旧任务真正退出前不能新开第二导出")
        XCTAssertNotNil(SnapshotWritePolicy.clearDataBlockedReason(
            exportOperationActive: operations.isActive,
            isExportingSnapshot: false
        ))

        XCTAssertTrue(operations.finish(first))
        let second = try XCTUnwrap(operations.begin())
        XCTAssertFalse(operations.isActive(first))
        XCTAssertFalse(operations.finish(first), "stale token 的迟到释放不得清掉新 token")
        XCTAssertTrue(operations.isActive(second))
        XCTAssertEqual(operations.activePhase, .preparing)
        XCTAssertTrue(operations.finish(second))
    }

    func testFailedPrepareReleasesOwnershipAndSnapshotLock() async throws {
        let container = try makeContainer()
        let app = makeApp(container)
        let coordinator = CollectionCoordinator(app: app)
        let operations = ExportOperationRegistry()
        let service = ExportService(app: app, coordinator: coordinator, operations: operations)

        do {
            _ = try await service.export(kind: .full, boundary: Date(), scopeMode: .enabledTypes)
            XCTFail("空合成库应因没有启用类型失败")
        } catch let error as ExportError {
            guard case .noData = error else {
                return XCTFail("期望 noData，实际 \(error)")
            }
        }
        XCTAssertFalse(operations.isActive, "失败退出必须释放全局所有权")
        XCTAssertFalse(coordinator.isExportingSnapshot, "失败退出必须释放快照槽位")
    }

    func testExportWithoutCoordinatorIsRejectedInsteadOfSkippingSnapshotLock() async throws {
        let container = try makeContainer()
        let app = makeApp(container)
        let operations = ExportOperationRegistry()
        let service = ExportService(app: app, coordinator: nil, operations: operations)

        do {
            _ = try await service.export(kind: .full, boundary: Date(), scopeMode: .enabledTypes)
            XCTFail("缺少 coordinator 时必须拒绝，不能绕过快照一致性")
        } catch let error as ExportError {
            guard case .incomplete = error else {
                return XCTFail("期望 incomplete，实际 \(error)")
            }
        }
        XCTAssertFalse(operations.isActive)
    }

    // MARK: - Snapshot vs attachment

    func testAttachmentAndSnapshotShareOneJobSlotForWholeAsyncLifetime() throws {
        let container = try makeContainer()
        let coordinator = CollectionCoordinator(app: makeApp(container))

        // 附件先开始：导出快照必须拒绝，而不是等附件 await 返回后才冻结。
        XCTAssertNil(coordinator.beginAttachmentLoad())
        XCTAssertFalse(coordinator.beginExportSnapshot())
        coordinator.endAttachmentLoad()

        // 附件释放后才允许快照；快照期间附件同样被拒绝。
        XCTAssertTrue(coordinator.beginExportSnapshot())
        XCTAssertNotNil(coordinator.beginAttachmentLoad())
        coordinator.endExportSnapshot()
        XCTAssertNil(coordinator.beginAttachmentLoad(), "快照结束后附件槽位应恢复")
        coordinator.endAttachmentLoad()

        // 正常退出后 job 槽位为空，可再次快照。
        XCTAssertTrue(coordinator.beginExportSnapshot())
        coordinator.endExportSnapshot()
    }

    // MARK: - Synchronous write guards

    func testSnapshotWritePolicyBlocksAnnotationEnvironmentAndClearData() {
        XCTAssertNil(SnapshotWritePolicy.annotationSaveBlockedReason(isExportingSnapshot: false))
        XCTAssertEqual(
            SnapshotWritePolicy.annotationSaveBlockedReason(isExportingSnapshot: true),
            SnapshotWritePolicy.annotationSaveBlocked
        )
        XCTAssertNil(SnapshotWritePolicy.annotationDeleteBlockedReason(isExportingSnapshot: false))
        XCTAssertEqual(
            SnapshotWritePolicy.annotationDeleteBlockedReason(isExportingSnapshot: true),
            SnapshotWritePolicy.annotationDeleteBlocked
        )
        XCTAssertNil(SnapshotWritePolicy.environmentSaveBlockedReason(isExportingSnapshot: false))
        XCTAssertEqual(
            SnapshotWritePolicy.environmentSaveBlockedReason(isExportingSnapshot: true),
            SnapshotWritePolicy.environmentSaveBlocked
        )

        XCTAssertNil(SnapshotWritePolicy.clearDataBlockedReason(
            exportOperationActive: false,
            isExportingSnapshot: false
        ))
        XCTAssertEqual(
            SnapshotWritePolicy.clearDataBlockedReason(
                exportOperationActive: true,
                isExportingSnapshot: false
            ),
            SnapshotWritePolicy.clearDataBlocked
        )
        XCTAssertEqual(
            SnapshotWritePolicy.clearDataBlockedReason(
                exportOperationActive: false,
                isExportingSnapshot: true
            ),
            SnapshotWritePolicy.clearDataSnapshotBlocked
        )
    }

    func testClearRealDataIsRejectedWhileExportOwnsStagingAndKeepsSamples() throws {
        let container = try makeContainer()
        let app = makeApp(container)
        let context = container.mainContext
        context.insert(SampleEntity(
            uuid: "clear-guard-sample",
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            startDate: Date(timeIntervalSince1970: 1_800_000_000),
            endDate: Date(timeIntervalSince1970: 1_800_000_000),
            valueKind: "quantity",
            rawValue: 60,
            rawUnit: "count/min",
            sourceName: "合成测试",
            isDemo: false
        ))
        try context.save()

        let operations = ExportOperationRegistry()
        let operation = try XCTUnwrap(operations.begin())
        operations.update(operation, phase: .packaging)

        XCTAssertThrowsError(try DataMaintenance.clearRealData(app: app, operations: operations)) { error in
            guard let exportError = error as? ExportError,
                  case .incomplete(let reason) = exportError
            else {
                return XCTFail("期望 incomplete 拒绝清空，实际 \(error)")
            }
            XCTAssertEqual(reason, SnapshotWritePolicy.clearDataBlocked)
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SampleEntity>()), 1)
        XCTAssertTrue(operations.isActive(operation))

        XCTAssertTrue(operations.finish(operation))
    }
}
