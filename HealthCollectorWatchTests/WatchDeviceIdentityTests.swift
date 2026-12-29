import XCTest
@testable import HealthCollectorWatch

final class WatchDeviceIdentityTests: XCTestCase {
    final class MemoryStore: WatchDeviceIDStoring {
        var value: String?
        init(_ value: String? = nil) { self.value = value }
        func load() -> String? { value }
        func save(_ value: String) { self.value = value }
    }

    func testCreatesAndPersistsNewIDWhenNothingStored() {
        let keychain = MemoryStore()
        let legacy = MemoryStore()
        let store = WatchDeviceIDStore(keychain: keychain, legacy: legacy)
        let id = store.loadOrCreate()
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(keychain.value, id)
        XCTAssertEqual(legacy.value, id)
        XCTAssertEqual(store.loadOrCreate(), id, "第二次读取必须稳定")
    }

    func testKeychainValueWins() {
        let keychain = MemoryStore("KEYCHAIN-ID")
        let legacy = MemoryStore("LEGACY-ID")
        let store = WatchDeviceIDStore(keychain: keychain, legacy: legacy)
        XCTAssertEqual(store.loadOrCreate(), "KEYCHAIN-ID")
        XCTAssertEqual(legacy.value, "LEGACY-ID", "已有 Keychain 值时不应改写旧值")
    }

    func testLegacyUserDefaultsValueIsMigratedIntoKeychain() {
        // 2026-12-08 之前的版本把 deviceID 存在 UserDefaults；首次升级时必须沿用旧 ID，
        // 否则 iPhone 端台账会立刻再分裂一份。
        let keychain = MemoryStore()
        let legacy = MemoryStore("OLD-DEVICE-ID")
        let store = WatchDeviceIDStore(keychain: keychain, legacy: legacy)
        XCTAssertEqual(store.loadOrCreate(), "OLD-DEVICE-ID")
        XCTAssertEqual(keychain.value, "OLD-DEVICE-ID")
    }

    func testReinstallKeepsIDBecauseKeychainSurvives() {
        // 模拟重装：UserDefaults 清空（legacy=nil），Keychain 保留。
        let keychain = MemoryStore("STABLE-ID")
        let legacy = MemoryStore()
        let store = WatchDeviceIDStore(keychain: keychain, legacy: legacy)
        XCTAssertEqual(store.loadOrCreate(), "STABLE-ID")
        XCTAssertNil(legacy.value)
    }
}
