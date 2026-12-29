import Foundation
import XCTest
@testable import HealthCollector

final class BackgroundDeliveryPreferenceTests: XCTestCase {
    private let suiteName = "HealthCollectorTests.backgroundDeliveryPreference"

    private func makeDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func testAbsentPreferenceDefaultsToEnabled() {
        let defaults = makeDefaults()
        XCTAssertNil(defaults.object(forKey: BackgroundDeliveryManager.enabledKey))
        XCTAssertTrue(BackgroundDeliveryManager.enabledPreference(in: defaults))
    }

    func testExplicitOptOutIsPreserved() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: BackgroundDeliveryManager.enabledKey)
        XCTAssertFalse(BackgroundDeliveryManager.enabledPreference(in: defaults))
    }

    func testExplicitOptInIsPreserved() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: BackgroundDeliveryManager.enabledKey)
        XCTAssertTrue(BackgroundDeliveryManager.enabledPreference(in: defaults))
    }
}
