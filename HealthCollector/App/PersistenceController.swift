import Foundation
import SwiftData

/// 统一创建并共享 SwiftData 容器。
///
/// DEF-011-005：首次打开真实库与演示库不再在 App 初始化或 didFinishLaunching 同步执行。
/// `shared` 先返回空的占位对象，由启动任务在后台完成建库，主线程先呈现加载占位；
/// 后台刷新入口在取容器前同样等待这次加载。测试仍通过 `AppState(testRealContainer:)`
/// 注入内存容器，不触碰磁盘。
@MainActor
final class PersistenceController {
    static let shared = PersistenceController()

    private(set) var realContainer: ModelContainer?
    private(set) var demoContainer: ModelContainer?
    private(set) var startupError: String?
    private(set) var storageWarning: String?

    private var loaded = false
    private var loadTask: Task<LoadedContainers, Never>?

    /// 放在 detached 任务里创建；只携带已建好的容器与错误文本回主线程。
    private struct LoadedContainers: @unchecked Sendable {
        let real: ModelContainer?
        let demo: ModelContainer?
        let startupError: String?
        let storageWarning: String?
    }

    private init() {}

    /// 幂等；多个启动/后台入口可以同时等待同一份建库结果。
    func loadIfNeeded() async {
        guard !loaded else { return }
        let task: Task<LoadedContainers, Never>
        if let loadTask {
            task = loadTask
        } else {
            task = Task.detached(priority: .userInitiated) {
                Self.buildContainers()
            }
            loadTask = task
        }
        let result = await task.value
        loadTask = nil
        guard !loaded else { return }
        realContainer = result.real
        demoContainer = result.demo
        startupError = result.startupError
        storageWarning = result.storageWarning
        loaded = true
    }

    /// 纯建库步骤：不访问 UI、不触碰主线程状态；演示库仍按原顺序写入内置种子。
    private nonisolated static func buildContainers() -> LoadedContainers {
        var realContainer: ModelContainer?
        var demoContainer: ModelContainer?
        var startupError: String?
        var storageWarning: String?

        do {
            try StoragePaths.prepare()
        } catch {
            let message = "无法准备或保护本地目录：\(error.localizedDescription)。真实采集已阻止。"
            storageWarning = message
            startupError = message
        }
        if startupError == nil {
            do {
                let configuration = ModelConfiguration(
                    "HealthCollector",
                    schema: AppSchema.schema,
                    url: StoragePaths.storeURL,
                    allowsSave: true,
                    cloudKitDatabase: .none
                )
                let container = try ModelContainer(for: AppSchema.schema, configurations: [configuration])
                try StoragePaths.applyProtection(to: StoragePaths.storeDirectory)
                try StoragePaths.excludeFromBackup(StoragePaths.storeDirectory)
                if FileManager.default.fileExists(atPath: StoragePaths.storeURL.path) {
                    try StoragePaths.applyProtection(to: StoragePaths.storeURL)
                    try StoragePaths.excludeFromBackup(StoragePaths.storeURL)
                }
                realContainer = container
            } catch {
                startupError = "真实模式数据库创建或保护失败：\(error.localizedDescription)。已阻止真实采集并切回演示模式。"
                realContainer = nil
            }
        }

        do {
            let configuration = ModelConfiguration(
                "HealthCollectorDemo",
                schema: AppSchema.schema,
                isStoredInMemoryOnly: true,
                allowsSave: true,
                cloudKitDatabase: .none
            )
            let container = try ModelContainer(for: AppSchema.schema, configurations: [configuration])
            DemoSeeder.seedIfNeeded(ModelContext(container))
            demoContainer = container
        } catch {
            startupError = (startupError ?? "") + "\n演示模式数据库创建失败：\(error.localizedDescription)"
        }
        return LoadedContainers(real: realContainer, demo: demoContainer, startupError: startupError, storageWarning: storageWarning)
    }
}
