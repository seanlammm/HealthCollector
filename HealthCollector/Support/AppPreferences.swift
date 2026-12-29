import Foundation

/// 统一偏好存储。UI 烟测会传入独立 suite，避免清除或覆盖用户真实的
/// 模式/历史范围/后台开关；普通启动仍使用 standard。
enum AppPreferences {
    static let forceDemoArgument = "-UITestForceDemo"
    static let isolatedDefaultsArgument = "-UITestIsolatedDefaults"

    static var isForcedDemo: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains(forceDemoArgument)
        #else
        return false
        #endif
    }

    static let defaults: UserDefaults = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(isolatedDefaultsArgument) {
            let suiteName = "HealthCollector.UITests"
            if let suite = UserDefaults(suiteName: suiteName) {
                // 每次 UI 测试进程启动都从空偏好开始；真实 standard 域不受影响。
                suite.removePersistentDomain(forName: suiteName)
                return suite
            }
        }
        #endif
        return UserDefaults.standard
    }()
}
