import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class AppState {
    private(set) var realContainer: ModelContainer?
    private(set) var demoContainer: ModelContainer?
    private(set) var startupError: String?
    private(set) var storageWarning: String?

    var mode: AppMode {
        didSet {
            AppPreferences.defaults.set(mode.rawValue, forKey: Self.modeKey)
        }
    }

    var container: ModelContainer? {
        mode == .demo ? demoContainer : realContainer
    }

    var isDemo: Bool { mode == .demo }

    var registry: TypeRegistryFile { TypeRegistry.shared }

    private static let modeKey = "HealthCollector.mode"

    /// 首次真实/演示数据库是否仍在后台准备；测试注入容器时为 false。
    /// DEF-011-005：生产启动先出加载占位，不在 App 初始化同步打开数据库。
    private(set) var isLoadingStorage = false

    /// 仅供测试注入合成容器：不读取 Application Support、不打开真实 store，
    /// 也不改变真实 UI 的数据来源。
    init(testRealContainer: ModelContainer, mode: AppMode = .real, demoContainer: ModelContainer? = nil) {
        self.realContainer = testRealContainer
        self.demoContainer = demoContainer
        self.mode = mode
    }

    /// 生产入口：只读轻量偏好并显示加载态，由 RootView 的启动任务调用 `loadStorageIfNeeded()`。
    init() {
        let stored = AppPreferences.defaults.string(forKey: Self.modeKey)
        mode = AppMode(rawValue: stored ?? "") ?? .demo
        isLoadingStorage = true
    }

    func loadStorageIfNeeded() async {
        guard isLoadingStorage else { return }
        await PersistenceController.shared.loadIfNeeded()
        let persistence = PersistenceController.shared
        realContainer = persistence.realContainer
        demoContainer = persistence.demoContainer
        startupError = persistence.startupError
        storageWarning = persistence.storageWarning
        if AppPreferences.isForcedDemo || persistence.realContainer == nil {
            mode = .demo
        }
        isLoadingStorage = false
    }

    func switchMode(_ newMode: AppMode) {
        guard newMode != mode else { return }
        guard let container = newMode == .demo ? demoContainer : realContainer else {
            startupError = "目标模式数据库不可用。"
            return
        }
        if newMode == .real {
            let descriptor = FetchDescriptor<CollectionEnvironmentEntity>(
                predicate: #Predicate { $0.isDemo == false }
            )
            let count = (try? container.mainContext.fetchCount(descriptor)) ?? 0
            if count == 0 {
                // 允许进入真实模式，但界面会提示先登记采集环境。
                AppPreferences.defaults.set(true, forKey: "HealthCollector.needsEnvironment")
            }
        }
        mode = newMode
    }

    func currentEnvironment(in context: ModelContext) -> CollectionEnvironmentEntity? {
        var descriptor = FetchDescriptor<CollectionEnvironmentEntity>(
            predicate: #Predicate { environment in environment.isDemo == false }
        )
        if mode == .demo {
            descriptor = FetchDescriptor<CollectionEnvironmentEntity>(
                predicate: #Predicate { environment in environment.isDemo == true }
            )
        }
        descriptor.sortBy = [SortDescriptor(\.effectiveFrom, order: .reverse)]
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
