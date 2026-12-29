import Foundation
import HealthKit
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchUnitFallbackTests: XCTestCase {
    private let heartRate = WatchTypeSubset.requirements.first {
        $0.identifier == "HKQuantityTypeIdentifierHeartRate"
    }!
    private let heartRateUnit = HKUnit.count().unitDivided(by: HKUnit.minute())

    private func quantitySample(
        type: HKQuantityType,
        value: Double,
        unit: HKUnit,
        start: Date = Date(timeIntervalSince1970: 1_800_000_000)
    ) -> HKQuantitySample {
        HKQuantitySample(
            type: type,
            quantity: HKQuantity(unit: unit, doubleValue: value),
            start: start,
            end: start.addingTimeInterval(60)
        )
    }

    func testQuantityMapperFallsBackToCanonicalUnitWhenPreferredUnitMissing() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let sample = quantitySample(
            type: HKObjectType.quantityType(forIdentifier: .heartRate)!,
            value: 72,
            unit: heartRateUnit,
            start: start
        )
        let dto = WatchSampleMapper.map(
            sample,
            requirement: heartRate,
            units: [:],
            observedAt: start
        )
        XCTAssertEqual(dto?.payloadStatus, "complete")
        XCTAssertEqual(dto?.rawValue ?? 0, 72, accuracy: 0.0001)
        XCTAssertEqual(dto?.rawUnit, "count/min")
        XCTAssertTrue(dto?.valueJSON?.contains("fallbackUnit") ?? false)
        XCTAssertTrue(dto?.valueJSON?.contains("preferredUnitUnavailable") ?? false)
    }

    func testQuantityMapperWithoutPreferredOrFallbackUnitStaysPartial() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let identifier = HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierDistanceDownhillSnowSports")
        guard let type = HKObjectType.quantityType(forIdentifier: identifier) else {
            return XCTFail("系统缺少 DistanceDownhillSnowSports 类型")
        }
        let requirement = WatchTypeRequirement(
            identifier: type.identifier,
            displayName: "滑雪距离",
            kind: .quantity,
            minimumWatchOS: OperatingSystemVersion(majorVersion: 10, minorVersion: 0, patchVersion: 0)
        )
        let sample = quantitySample(type: type, value: 1_200, unit: .meter(), start: start)
        let dto = WatchSampleMapper.map(
            sample,
            requirement: requirement,
            units: [:],
            observedAt: start
        )
        XCTAssertEqual(dto?.payloadStatus, "partial")
        XCTAssertNil(dto?.rawValue)
        XCTAssertNil(dto?.rawUnit)
        XCTAssertTrue(dto?.valueJSON?.contains("unavailable") ?? false)
    }

    func testAllFallbackUnitStringsParseOnWatchOS() {
        for identifier in HealthKitUnitFallbacks.typeIdentifiers {
            guard let unitString = HealthKitUnitFallbacks.unitString(for: identifier) else { continue }
            XCTAssertNotNil(HKUnit(from: unitString), "无法解析单位 \(unitString)（\(identifier)）")
        }
    }
}
