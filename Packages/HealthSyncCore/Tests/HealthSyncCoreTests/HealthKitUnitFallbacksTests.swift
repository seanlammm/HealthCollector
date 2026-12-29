import Foundation
import XCTest
@testable import HealthSyncCore

final class HealthKitUnitFallbacksTests: XCTestCase {
    func testTableCoversWatchSubsetQuantityTypes() {
        let watchQuantityIdentifiers = [
            "HKQuantityTypeIdentifierHeartRate",
            "HKQuantityTypeIdentifierRestingHeartRate",
            "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "HKQuantityTypeIdentifierActiveEnergyBurned",
            "HKQuantityTypeIdentifierStepCount",
            "HKQuantityTypeIdentifierRespiratoryRate",
            "HKQuantityTypeIdentifierAppleSleepingWristTemperature",
            "HKQuantityTypeIdentifierOxygenSaturation",
        ]
        for identifier in watchQuantityIdentifiers {
            XCTAssertNotNil(
                HealthKitUnitFallbacks.unitString(for: identifier),
                "手表首批数量类型缺少单位兜底：\(identifier)"
            )
        }
        XCTAssertEqual(HealthKitUnitFallbacks.unitString(for: "HKQuantityTypeIdentifierHeartRate"), "count/min")
        XCTAssertEqual(HealthKitUnitFallbacks.unitString(for: "HKQuantityTypeIdentifierStepCount"), "count")
        XCTAssertEqual(HealthKitUnitFallbacks.unitString(for: "HKQuantityTypeIdentifierOxygenSaturation"), "%")
        XCTAssertEqual(HealthKitUnitFallbacks.unitString(for: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"), "ms")
        XCTAssertEqual(HealthKitUnitFallbacks.unitString(for: "HKQuantityTypeIdentifierAppleSleepingWristTemperature"), "degC")
    }

    func testUnknownTypeHasNoFallbackInsteadOfGuessing() {
        XCTAssertNil(HealthKitUnitFallbacks.unitString(for: "HKQuantityTypeIdentifierNotARealType"))
        XCTAssertNil(HealthKitUnitFallbacks.unitString(for: ""))
    }

    func testIdentifiersAreSortedAndUnique() {
        let identifiers = HealthKitUnitFallbacks.typeIdentifiers
        XCTAssertEqual(identifiers, identifiers.sorted())
        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        XCTAssertGreaterThan(identifiers.count, 30)
    }
}
