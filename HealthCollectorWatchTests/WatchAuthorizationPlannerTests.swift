import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

final class WatchAuthorizationPlannerTests: XCTestCase {
    private let allIdentifiers = Set(WatchTypeSubset.identifiers)
    private let watchOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 1)
    private let watchOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)

    private func plan(
        systemVersion: OperatingSystemVersion? = nil,
        healthDataAvailable: Bool = true,
        available: Set<String>? = nil,
        model: String? = "Watch6,18",
        previous: [String: WatchAuthorizationStatus] = [:],
        requestCompleted: Bool = false
    ) -> WatchAuthorizationPlan {
        WatchAuthorizationPlanner.makePlan(
            systemVersion: systemVersion ?? watchOS27,
            healthDataAvailable: healthDataAvailable,
            availableIdentifiers: available ?? allIdentifiers,
            capabilities: WatchDeviceCapabilities(modelIdentifier: model),
            previous: previous,
            authorizationRequestCompleted: requestCompleted
        )
    }

    func testHealthDataUnavailableMarksEveryTypeUnsupported() {
        let plan = plan(healthDataAvailable: false)
        XCTAssertEqual(plan.statuses.count, WatchTypeSubset.requirements.count)
        XCTAssertTrue(plan.statuses.allSatisfy { $0.status == .unsupported })
        XCTAssertTrue(plan.requestIdentifiers.isEmpty)
    }

    func testLegacySystemMarksTypesBelowMinimumUnsupported() {
        let plan = plan(systemVersion: OperatingSystemVersion(majorVersion: 1, minorVersion: 0, patchVersion: 0))
        XCTAssertTrue(plan.statuses.allSatisfy { $0.status == .unsupported })
    }

    func testMissingRuntimeTypeIsUnsupported() {
        let heartRate = "HKQuantityTypeIdentifierHeartRate"
        let available = allIdentifiers.subtracting([heartRate])
        let plan = plan(available: available)
        XCTAssertEqual(plan.status(for: heartRate)?.status, .unsupported)
        XCTAssertEqual(plan.requestIdentifiers.count, WatchTypeSubset.requirements.count - 1)
    }

    func testWristTemperatureRequiresSeries8OrLater() {
        let wrist = "HKQuantityTypeIdentifierAppleSleepingWristTemperature"

        let series7 = plan(model: "Watch6,1")
        XCTAssertEqual(series7.status(for: wrist)?.status, .unsupported)

        let series8 = plan(model: "Watch6,18")
        XCTAssertNotEqual(series8.status(for: wrist)?.status, .unsupported)

        let series9Plus = plan(model: "Watch7,1")
        XCTAssertNotEqual(series9Plus.status(for: wrist)?.status, .unsupported)

        let unknownModel = plan(model: nil)
        XCTAssertNotEqual(unknownModel.status(for: wrist)?.status, .unsupported)
    }

    func testFirstRunRequestsAllSupportedTypes() {
        let plan = plan()
        XCTAssertEqual(Set(plan.requestIdentifiers), allIdentifiers)
        XCTAssertTrue(plan.statuses.allSatisfy { $0.status == .notDetermined })
        XCTAssertTrue(plan.pendingRequestStatuses.isEmpty || plan.pendingRequestStatuses.count == plan.requestIdentifiers.count)
    }

    func testRMSSDRequiresWatchOS27OrLater() {
        let rmssd = "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"
        let old = plan(systemVersion: watchOS26)
        XCTAssertEqual(old.status(for: rmssd)?.status, .unsupported)
        XCTAssertFalse(old.requestIdentifiers.contains(rmssd))

        let current = plan(systemVersion: watchOS27)
        XCTAssertEqual(current.status(for: rmssd)?.status, .notDetermined)
        XCTAssertTrue(current.requestIdentifiers.contains(rmssd), "watchOS 27 首次应请求 RMSSD")
    }

    func testExistingStatusesAreRespected() {
        let heartRate = "HKQuantityTypeIdentifierHeartRate"
        let resting = "HKQuantityTypeIdentifierRestingHeartRate"
        let hrv = "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"
        let plan = plan(previous: [
            heartRate: .granted,
            resting: .denied,
            hrv: .requested,
        ])

        XCTAssertEqual(plan.status(for: heartRate)?.status, .granted)
        XCTAssertEqual(plan.status(for: resting)?.status, .denied)
        XCTAssertEqual(plan.status(for: hrv)?.status, .requested)
        XCTAssertFalse(plan.requestIdentifiers.contains(heartRate))
        XCTAssertFalse(plan.requestIdentifiers.contains(resting))
        XCTAssertFalse(plan.requestIdentifiers.contains(hrv))
    }

    func testCompletedRequestNeverReasksNotDeterminedTypes() {
        let plan = plan(requestCompleted: true)
        XCTAssertTrue(plan.requestIdentifiers.isEmpty)
        XCTAssertTrue(plan.statuses.allSatisfy { $0.status == .requested })
    }

    func testSubsetMatchesFrozenElevenIdentifiers() {
        XCTAssertEqual(
            Set(WatchTypeSubset.identifiers),
            Set([
                "HKQuantityTypeIdentifierHeartRate",
                "HKQuantityTypeIdentifierRestingHeartRate",
                "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
                "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD",
                "HKWorkoutTypeIdentifier",
                "HKQuantityTypeIdentifierActiveEnergyBurned",
                "HKQuantityTypeIdentifierStepCount",
                "HKCategoryTypeIdentifierSleepAnalysis",
                "HKQuantityTypeIdentifierRespiratoryRate",
                "HKQuantityTypeIdentifierAppleSleepingWristTemperature",
                "HKQuantityTypeIdentifierOxygenSaturation",
            ])
        )
    }
}
