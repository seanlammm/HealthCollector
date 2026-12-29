import Foundation
import HealthSyncCore
import SwiftData
import XCTest
@testable import HealthCollector

/// W10 端到端：合成手表批次 → 生产导入流水线 → 生产导出服务 → 含 watchSync 的真实导出包。
/// 导出包写在模拟器 App 容器的 Documents/HealthExports，供 Mac 端 validate_export.py 复核；
/// 测试同时保留真实模型事实（UUID 幂等、来源设备字段），不是只拼 manifest。
@MainActor
final class WatchExportEndToEndTests: XCTestCase {
    private let deviceID = "11111111-2222-3333-4444-555555555555"
    private let base = Date(timeIntervalSince1970: 1_800_100_000)

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "WatchExportEndToEndTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func sample(id: String = UUID().uuidString, value: Double = 71) -> WatchSampleDTO {
        WatchSampleDTO(
            id: id,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            valueKind: "discrete",
            startDate: base,
            endDate: base.addingTimeInterval(5),
            rawValue: value,
            rawUnit: "count/min",
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            sourceRevisionProductType: "Watch",
            deviceModel: "Watch7,1"
        )
    }

    private func batch(samples: [WatchSampleDTO]) throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: 1,
            createdAt: base,
            rangeStart: base.addingTimeInterval(-3600),
            rangeEnd: base.addingTimeInterval(3600),
            samples: samples
        )
    }

    private func seedEnabledHeartRate(in container: ModelContainer) throws {
        let state = TypeStateEntity(
            identifier: "HKQuantityTypeIdentifierHeartRate",
            isDemo: false,
            enabled: true
        )
        state.authorizationRequested = true
        state.lastAuthorizationResult = "requested"
        state.checkpointStatus = "complete"
        state.lastSuccessAt = base
        state.payloadStatus = PayloadStatus.complete.rawValue
        container.mainContext.insert(state)
        try container.mainContext.save()
    }

    private func pendingSnapshot() -> ExportWatchSyncSnapshot {
        let device = ExportWatchDeviceSyncRecord(
            deviceID: deviceID,
            deviceModel: "Watch7,1",
            watchOSVersion: "26.6.1",
            status: ExportWatchSyncDeviceStatus.pending,
            pendingBatchCount: 2,
            pendingSampleCount: 12,
            pendingBytes: 4_096,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            mergedSamples: 2,
            mergedDeletions: 0,
            importedBatchCount: 1,
            lastBatchAt: base,
            firstSeenAt: base,
            lastError: nil
        )
        return ExportWatchSyncSnapshot(
            contractVersion: 1,
            status: ExportWatchSyncDeviceStatus.pending,
            pendingBatchCount: 2,
            pendingSampleCount: 12,
            pendingBytes: 4_096,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            devices: [device]
        )
    }

    func testImportedWatchBatchExportsPendingWatchSyncSegment() async throws {
        let container = try makeContainer()
        try seedEnabledHeartRate(in: container)
        let app = AppState(testRealContainer: container)
        let importer = WatchBatchImporter(container: container)
        let imported = try importer.importBatch(try batch(samples: [sample(value: 71), sample(value: 73)]))
        XCTAssertEqual(imported.inserted, 2)

        let storedFacts = try container.mainContext.fetch(FetchDescriptor<SampleEntity>())
        XCTAssertEqual(storedFacts.count, 2)
        XCTAssertTrue(storedFacts.allSatisfy { $0.sourceName == "Apple Watch" })
        XCTAssertTrue(storedFacts.allSatisfy { $0.deviceModel == "Watch7,1" })

        let snapshot = pendingSnapshot()
        let coordinator = CollectionCoordinator(app: app)
        let service = ExportService(
            app: app,
            coordinator: coordinator,
            operations: ExportOperationRegistry(),
            watchSyncSnapshotProvider: { snapshot }
        )
        let result = try await service.export(
            kind: .full,
            boundary: base.addingTimeInterval(60),
            scopeMode: .enabledTypes
        )

        XCTAssertEqual(result.manifest.status, .partial)
        XCTAssertEqual(result.manifest.watchSync, snapshot)
        XCTAssertTrue(result.manifest.statusReasons.contains("手表端仍有未同步批次；本次导出不声称完整。"))
        XCTAssertEqual(result.manifest.counts.samples, 2)
        XCTAssertEqual(result.manifest.counts.typeCatalog, TypeRegistry.entries.count)

        let manifestData = try Data(contentsOf: result.packageURL.appendingPathComponent("manifest.json"))
        let manifest = try ExportJSON.decoder.decode(ExportManifest.self, from: manifestData)
        XCTAssertEqual(manifest.watchSync, snapshot)
        let diagnostics = try String(
            contentsOf: result.packageURL.appendingPathComponent("diagnostics.json"),
            encoding: .utf8
        )
        XCTAssertTrue(diagnostics.contains("watchSyncPendingBatches"), "诊断应记录手表待同步批次")
        XCTAssertFalse(diagnostics.contains("count/min"), "诊断不得写健康数值")

        print("WATCH_EXPORT_E2E_PACKAGE=\(result.packageURL.path)")
        print("WATCH_EXPORT_E2E_ZIP=\(result.zipURL.path)")
    }
}
