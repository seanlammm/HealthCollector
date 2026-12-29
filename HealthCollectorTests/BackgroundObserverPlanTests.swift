import XCTest
import SwiftData
@testable import HealthCollector

/// DEF-011-005：observer 类型目录选择与状态落盘不再经过主线程 mainContext。
@MainActor
final class BackgroundObserverPlanTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: AppSchema.schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }

    private func state(_ identifier: String, real: Bool = true, in context: ModelContext) throws -> TypeStateEntity? {
        let all = try context.fetch(FetchDescriptor<TypeStateEntity>())
        return all.first { $0.identifier == identifier && $0.isDemo == !real }
    }

    func testPlanSelectsEligibleRealEnabledTypesAndClassifiesRestInBatch() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let hr = "HKQuantityTypeIdentifierHeartRate"
        let activity = "special.activitySummary"
        let allergy = "HKClinicalTypeIdentifierAllergyRecord"
        let medication = "special.medicationDoseEvent"
        context.insert(TypeStateEntity(identifier: hr, isDemo: false, enabled: true))
        context.insert(TypeStateEntity(identifier: "HKQuantityTypeIdentifierStepCount", isDemo: false, enabled: false))
        context.insert(TypeStateEntity(identifier: hr, isDemo: true, enabled: true))
        context.insert(TypeStateEntity(identifier: activity, isDemo: false, enabled: true))
        context.insert(TypeStateEntity(identifier: allergy, isDemo: false, enabled: true))
        context.insert(TypeStateEntity(identifier: medication, isDemo: false, enabled: true))
        context.insert(TypeStateEntity(identifier: "unknown.registry.entry", isDemo: false, enabled: true))
        try context.save()

        let plan = BackgroundDeliveryManager.loadObserverSelectionPlan(
            container: container, supportsHealthRecords: false,
            healthRecordsEntitlementConfigured: false,
            operatingSystemVersion: OperatingSystemVersion(majorVersion: 18, minorVersion: 0, patchVersion: 0)
        )
        XCTAssertEqual(plan.desiredIdentifiers, [hr])

        let fresh = ModelContext(container)
        XCTAssertNil(try state(hr, in: fresh)?.backgroundDeliveryStatus)
        XCTAssertNil(try state(hr, real: false, in: fresh)?.backgroundDeliveryStatus, "演示类型不得改写")
        XCTAssertNil(try state("HKQuantityTypeIdentifierStepCount", in: fresh)?.backgroundDeliveryStatus, "停用类型不改写")
        XCTAssertTrue(try XCTUnwrap(state(activity, in: fresh)).backgroundDeliveryStatus?.hasPrefix("unsupported:") == true)
        XCTAssertEqual(try state(allergy, in: fresh)?.backgroundDeliveryStatus, "requiresSpecialAccess")
        XCTAssertEqual(try state(medication, in: fresh)?.backgroundDeliveryStatus, "unsupportedOSOrType")
        XCTAssertNil(try state("unknown.registry.entry", in: fresh)?.backgroundDeliveryStatus)
    }

    func testObserverStatusesWriteRealRowsWithoutTouchingDemoOrDisabled() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let hr = "HKQuantityTypeIdentifierHeartRate"
        let hrv = "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"
        let step = "HKQuantityTypeIdentifierStepCount"
        let old = Date(timeIntervalSince1970: 1_000)
        context.insert(TypeStateEntity(identifier: hr, isDemo: false, enabled: true, updatedAt: old))
        context.insert(TypeStateEntity(identifier: hrv, isDemo: false, enabled: true, updatedAt: old))
        context.insert(TypeStateEntity(identifier: step, isDemo: false, enabled: true, updatedAt: old))
        context.insert(TypeStateEntity(identifier: hr, isDemo: true, enabled: true, updatedAt: old))
        try context.save()

        BackgroundDeliveryManager.writeObserverStatuses([
            BackgroundObserverStatusUpdate(identifier: hr, status: "observerDelivered"),
            BackgroundObserverStatusUpdate(identifier: hrv, status: "disabled"),
            BackgroundObserverStatusUpdate(identifier: "missing", status: "ignored")
        ], container: container)

        let fresh = ModelContext(container)
        let heartbeat = try XCTUnwrap(state(hr, in: fresh))
        XCTAssertEqual(heartbeat.backgroundDeliveryStatus, "observerDelivered")
        XCTAssertGreaterThan(heartbeat.updatedAt, old)
        XCTAssertEqual(try state(hrv, in: fresh)?.backgroundDeliveryStatus, "disabled")
        XCTAssertNil(try state(step, in: fresh)?.backgroundDeliveryStatus)
        XCTAssertNil(try state(hr, real: false, in: fresh)?.backgroundDeliveryStatus)

        // 空批次不应改写任何行。
        BackgroundDeliveryManager.writeObserverStatuses([], container: container)
        XCTAssertEqual(try state(hr, in: ModelContext(container))?.backgroundDeliveryStatus, "observerDelivered")
    }
}
