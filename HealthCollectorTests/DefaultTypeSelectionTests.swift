import SwiftData
import XCTest
@testable import HealthCollector

/// 当前默认采集范围（集合版本 2）：iPhone 与 watchOS 共用 11 类（v2 新增 HRV RMSSD）。
/// 这里固定：默认集合本身有效、新库只启用 11 类、v1→v2 只补开并保留手动启停。
@MainActor
final class DefaultTypeSelectionTests: XCTestCase {
    private let suiteName = "HealthCollector.DefaultTypeSelectionTests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try await super.tearDown()
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "DefaultTypeSelectionTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func enabledKeys(in container: ModelContainer) throws -> Set<String> {
        let states = try container.mainContext.fetch(FetchDescriptor<TypeStateEntity>())
        return Set(states.filter { $0.isDemo == false && $0.enabled }.compactMap { state in
            TypeRegistry.entry(forIdentifier: state.identifier)?.key
        })
    }

    func testDefaultSelectionIsValidAndNarrow() {
        let selection = DefaultTypeSelection.shared
        XCTAssertEqual(selection.keys.count, 11, "当前默认集合应为 11 类")
        XCTAssertGreaterThan(selection.version, 0)
        XCTAssertTrue(selection.keys.contains("HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"), "v2 默认应有 HRV RMSSD")

        for key in selection.keys {
            guard let entry = TypeRegistry.entry(forKey: key) else {
                XCTFail("默认集合里的 key 不在注册表中：\(key)")
                continue
            }
            XCTAssertFalse(entry.watchosProhibited, "\(entry.chineseName) 在 watchOS 上禁止读取，不能进默认集合")
            XCTAssertEqual(entry.implementationStatus, "implemented", "\(entry.chineseName) 应已实现")
        }
    }

    func testFreshLibraryOnlyEnablesDefaultSelection() throws {
        let container = try makeContainer()
        let app = AppState(testRealContainer: container)
        let coordinator = CollectionCoordinator(app: app)
        coordinator.ensureTypeStates()
        coordinator.applyDefaultTypeSelectionIfNeeded(defaults: defaults)

        let enabled = try enabledKeys(in: container)
        XCTAssertEqual(enabled, Set(DefaultTypeSelection.keys), "新库默认只启用 11 类")
        XCTAssertEqual(defaults.integer(forKey: CollectionCoordinator.defaultSelectionVersionKey), DefaultTypeSelection.version)
    }

    func testUpgradeFromAllEnabledMigratesToDefaultSelectionOnce() throws {
        let container = try makeContainer()
        let app = AppState(testRealContainer: container)
        let coordinator = CollectionCoordinator(app: app)
        coordinator.ensureTypeStates()
        // 模拟旧版本：全部真实类型都被启用。
        let states = try container.mainContext.fetch(
            FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.isDemo == false })
        )
        for state in states { state.enabled = true }
        try container.mainContext.save()

        let changed = coordinator.applyDefaultTypeSelectionIfNeeded(defaults: defaults)
        XCTAssertGreaterThan(changed, 0, "旧库迁移应调整启用状态")
        XCTAssertEqual(try enabledKeys(in: container), Set(DefaultTypeSelection.keys))

        // 用户手动关闭默认集合中的一项后，版本未提升不得再次覆盖。
        let heartRate = try XCTUnwrap(TypeRegistry.entry(forKey: "HKQuantityTypeIdentifierHeartRate"))
        coordinator.setEnabled(heartRate, enabled: false)
        coordinator.applyDefaultTypeSelectionIfNeeded(defaults: defaults)
        XCTAssertEqual(try enabledKeys(in: container), Set(DefaultTypeSelection.keys).subtracting([heartRate.key]))
    }

    func testVersionOneUpgradeAddsOnlyRMSSDAndPreservesManualSelections() throws {
        let container = try makeContainer()
        let app = AppState(testRealContainer: container)
        let coordinator = CollectionCoordinator(app: app)
        coordinator.ensureTypeStates()
        defaults.set(1, forKey: CollectionCoordinator.defaultSelectionVersionKey)

        let rmssdKey = "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"
        let activitySummaryKey = "special.activitySummary"
        let respiratoryKey = "HKQuantityTypeIdentifierRespiratoryRate"
        let states = try container.mainContext.fetch(
            FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.isDemo == false })
        )
        for state in states {
            if state.identifier == rmssdKey { state.enabled = false }
            if state.identifier == activitySummaryKey { state.enabled = true }
            if state.identifier == respiratoryKey { state.enabled = false }
        }
        try container.mainContext.save()

        let before = try enabledKeys(in: container)
        let changed = coordinator.applyDefaultTypeSelectionIfNeeded(defaults: defaults)
        let after = try enabledKeys(in: container)

        XCTAssertEqual(changed, 1, "v1→v2 只应补开 RMSSD")
        XCTAssertEqual(after, before.union([rmssdKey]))
        XCTAssertTrue(after.contains(activitySummaryKey), "不得清掉 v1 后手动启用的类型")
        XCTAssertFalse(after.contains(respiratoryKey), "不得重新打开 v1 后手动停用的类型")
        XCTAssertEqual(defaults.integer(forKey: CollectionCoordinator.defaultSelectionVersionKey), 2)
        XCTAssertEqual(coordinator.lastMessage?.contains("HRV RMSSD"), true)

        // 版本已应用，再次调用不应改动任何状态。
        XCTAssertEqual(coordinator.applyDefaultTypeSelectionIfNeeded(defaults: defaults), 0)
    }

    func testInventoryDocumentMatchesDefaultSelection() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repositoryRoot = testFile.deletingLastPathComponent().deletingLastPathComponent()
        let documentURL = repositoryRoot.appendingPathComponent("docs/healthkit-type-inventory.md")
        let document = try String(contentsOf: documentURL, encoding: .utf8)
        let lines = document.split(separator: "\n").map(String.init)

        let typeRows = lines.filter { $0.contains("| 否 |") || $0.contains("| 是 |") }
        XCTAssertEqual(typeRows.count, TypeRegistry.entries.count, "清单应覆盖注册表全部类型")
        let defaultRows = lines.filter { $0.contains("| ✓ |") }
        XCTAssertEqual(defaultRows.count, DefaultTypeSelection.keys.count, "清单应标出 11 个默认启用类型")
        for key in DefaultTypeSelection.keys {
            XCTAssertTrue(
                lines.contains { $0.contains(key) && $0.contains("| ✓ |") },
                "清单中的 \(key) 应标为默认启用"
            )
        }
    }
}
