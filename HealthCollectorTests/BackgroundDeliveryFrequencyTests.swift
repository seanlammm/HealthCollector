import XCTest
import HealthKit
@testable import HealthCollector

final class BackgroundDeliveryFrequencyTests: XCTestCase {
    func testHeartRateRequestsImmediate() {
        XCTAssertEqual(
            BackgroundDeliveryFrequency.frequency(for: "HKQuantityTypeIdentifierHeartRate"),
            .immediate
        )
        XCTAssertEqual(
            BackgroundDeliveryFrequency.label(for: "HKQuantityTypeIdentifierHeartRate"),
            "immediate"
        )
    }

    func testOtherTypesStayHourly() {
        XCTAssertEqual(
            BackgroundDeliveryFrequency.frequency(for: "HKQuantityTypeIdentifierStepCount"),
            .hourly
        )
        XCTAssertEqual(
            BackgroundDeliveryFrequency.label(for: "HKQuantityTypeIdentifierStepCount"),
            "hourly"
        )
    }
}
