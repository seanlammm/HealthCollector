import Foundation
import Security

/// 稳定 deviceID 的存储抽象，便于单测注入。
protocol WatchDeviceIDStoring {
    func load() -> String?
    func save(_ value: String)
}

/// Keychain 存储：重装 App 后 UserDefaults 会被清掉，Keychain 不会，
/// 因此把 deviceID 放到 Keychain 可以避免重装/换签名后台账再分裂一份。
struct KeychainWatchDeviceIDStore: WatchDeviceIDStoring {
    private let service = "com.example.HealthCollector.watch"
    private let account = "deviceID"

    func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else { return nil }
        return value
    }

    func save(_ value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }
}

/// UserDefaults 存储；用于旧版本 deviceID 的一次性迁移。
struct UserDefaultsWatchDeviceIDStore: WatchDeviceIDStoring {
    let key: String

    func load() -> String? {
        UserDefaults.standard.string(forKey: key)
    }

    func save(_ value: String) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/// deviceID 解析：Keychain → 旧 UserDefaults 值（迁移进 Keychain）→ 新建。
///
/// 2026-12-08 真机：免费签名到期后 watchOS 移除了手表 App，重装后 UserDefaults
/// 被清空，deviceID 从 2C3FA21E 变成 28914F66，iPhone 端台账分裂成多份。
/// 之后每次重装都会再分裂一次，因此改为 Keychain 持久化并迁移旧值。
struct WatchDeviceIDStore {
    static let legacyUserDefaultsKey = "HealthCollectorWatch.deviceID"

    private let keychain: WatchDeviceIDStoring
    private let legacy: WatchDeviceIDStoring

    init(
        keychain: WatchDeviceIDStoring = KeychainWatchDeviceIDStore(),
        legacy: WatchDeviceIDStoring = UserDefaultsWatchDeviceIDStore(
            key: WatchDeviceIDStore.legacyUserDefaultsKey
        )
    ) {
        self.keychain = keychain
        self.legacy = legacy
    }

    /// 读取稳定 deviceID；不存在时新建并写回 Keychain（同时写 UserDefaults 兼容旧版本）。
    func loadOrCreate() -> String {
        if let existing = keychain.load() ?? legacy.load() {
            keychain.save(existing)
            return existing
        }
        let created = UUID().uuidString
        keychain.save(created)
        legacy.save(created)
        return created
    }
}
