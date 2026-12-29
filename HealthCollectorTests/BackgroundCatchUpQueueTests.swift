import SwiftData
import XCTest
@testable import HealthCollector

/// 启动注册 observer 时，系统会立刻回调大量类型；首个回调占住 job 槽位后，
/// 其余回调和启动补拉都会拿到 busy。这里验证：busy 不再表示“永久跳过”，
/// 补拉意图会排队，并在槽位释放后真正开始。
@MainActor
final class BackgroundCatchUpQueueTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "BackgroundCatchUpQueueTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    func testCatchUpBlockedByExportIsQueuedAndDrained() async throws {
        let container = try makeContainer()
        let app = AppState(testRealContainer: container)
        let coordinator = CollectionCoordinator(app: app)

        XCTAssertTrue(coordinator.beginExportSnapshot())
        let ran = await coordinator.catchUpInBackground()
        XCTAssertFalse(ran, "导出快照占用槽位时不能启动补拉")
        XCTAssertTrue(coordinator.isCatchUpPending, "被挡掉的补拉必须排队，而不是丢弃")

        coordinator.endExportSnapshot()
        // drain 在 Task 中启动补拉；给它一个执行窗口。
        for _ in 0..<20 where coordinator.isCatchUpPending {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(coordinator.isCatchUpPending, "槽位释放后必须取走排队补拉")
    }
}
