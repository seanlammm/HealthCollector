import XCTest
@testable import HealthCollector

final class RegistryTests: XCTestCase {
    func testBaselineCountsAndSpecialObjects() {
        let registry = TypeRegistry.shared
        XCTAssertEqual(registry.counts.namedTotal, 213)
        XCTAssertEqual(registry.counts.special, 12)
        XCTAssertEqual(registry.counts.total, 225)
        XCTAssertEqual(registry.counts.quantity, 121)
        XCTAssertEqual(registry.counts.category, 72)
        XCTAssertEqual(registry.counts.characteristic, 6)
        XCTAssertEqual(registry.counts.correlation, 2)
        XCTAssertEqual(registry.counts.document, 1)
        XCTAssertEqual(registry.counts.scoredAssessment, 2)
        XCTAssertEqual(registry.counts.clinical, 9)
        XCTAssertEqual(registry.counts.deprecated, 1)
        XCTAssertFalse(registry.contentSHA256.isEmpty)
        XCTAssertEqual(registry.schemaVersion, 1)
    }

    func testIdentifiersUniqueAndAvailabilityPresent() {
        let entries = TypeRegistry.entries
        XCTAssertEqual(Set(entries.map(\.key)).count, entries.count)
        for entry in entries {
            XCTAssertFalse(entry.chineseName.isEmpty, entry.key)
            XCTAssertFalse(entry.evidence.isEmpty, entry.key)
            XCTAssertNotNil(entry.iosMin, entry.key)
            if !entry.watchosProhibited {
                XCTAssertNotNil(entry.watchosMin, entry.key)
            }
        }
    }

    func testDeprecatedAudioExposureHasReplacement() {
        let entry = TypeRegistry.entry(forIdentifier: "HKCategoryTypeIdentifierAudioExposureEvent")
        XCTAssertNotNil(entry)
        XCTAssertEqual(entry?.deprecated, true)
        XCTAssertEqual(entry?.replacedBy, "HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent")
        XCTAssertEqual(entry?.deprecatedAtIOS, "14.0")
    }

    func testClinicalAndCredentialRequireSpecialPermission() {
        let clinical = TypeRegistry.entry(forIdentifier: "HKClinicalTypeIdentifierAllergyRecord")
        XCTAssertEqual(clinical?.specialPermission, "healthRecordsEntitlement")
        XCTAssertEqual(clinical?.implementationStatus, "implementedRequiresSpecialAccess")
        let attachment = TypeRegistry.entry(forIdentifier: "special.attachment")
        XCTAssertEqual(attachment?.readRoute, "attachmentOnDemand")
    }

    func testSDKAvailabilityExamples() {
        XCTAssertEqual(TypeRegistry.entry(forIdentifier: "HKQuantityTypeIdentifierHeartRate")?.iosMin, "8.0")
        XCTAssertEqual(TypeRegistry.entry(forIdentifier: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD")?.iosMin, "27.0")
        XCTAssertEqual(TypeRegistry.entry(forIdentifier: "HKCategoryTypeIdentifierHypertensionEvent")?.iosMin, "26.2")
        XCTAssertEqual(TypeRegistry.entry(forIdentifier: "HKScoredAssessmentTypeIdentifierGAD7")?.iosMin, "18.0")
    }

    func testIntegerVersionComparisonSupports17_1AndNewer() {
        let entry = TypeRegistryEntry(
            key: "t", identifier: "t", chineseName: "t", family: "quantity", group: "t",
            iosMin: "17.1", watchosMin: "10.1", macCatalystMin: nil, macosMin: nil,
            visionosMin: nil, watchosProhibited: false, deprecated: false,
            deprecatedAtIOS: nil, deprecatedAtWatchOS: nil, replacedBy: nil,
            unit: nil, aggregation: nil, valueClass: nil, readRoute: "quantityAnchored",
            specialPermission: nil, implementationStatus: "implemented", evidence: "test",
            researchIOS: nil, note: nil
        )
        XCTAssertFalse(entry.supports(operatingSystemVersion: OperatingSystemVersion(majorVersion: 17, minorVersion: 0, patchVersion: 5)))
        XCTAssertTrue(entry.supports(operatingSystemVersion: OperatingSystemVersion(majorVersion: 17, minorVersion: 1, patchVersion: 0)))
        XCTAssertTrue(entry.supports(operatingSystemVersion: OperatingSystemVersion(majorVersion: 17, minorVersion: 2, patchVersion: 0)))
        XCTAssertTrue(entry.supports(operatingSystemVersion: OperatingSystemVersion(majorVersion: 18, minorVersion: 1, patchVersion: 0)))
        XCTAssertTrue(entry.supports(operatingSystemVersion: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)))
        XCTAssertTrue(entry.supports(operatingSystemVersion: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
    }

    func testObjectTypeFactoryFiltersByOSGate() {
        let gad7 = TypeRegistry.entry(forIdentifier: "HKScoredAssessmentTypeIdentifierGAD7")
        XCTAssertNotNil(gad7)
        XCTAssertNil(HealthKitTypeFactory.objectType(for: gad7!, operatingSystemVersion: OperatingSystemVersion(majorVersion: 17, minorVersion: 1, patchVersion: 0)))
        XCTAssertNotNil(HealthKitTypeFactory.objectType(for: gad7!, operatingSystemVersion: OperatingSystemVersion(majorVersion: 18, minorVersion: 0, patchVersion: 0)))
    }

    func testRoutingSpecificImplementationStatuses() {
        XCTAssertEqual(
            TypeRegistry.entry(forIdentifier: "special.visionPrescription")?.implementationStatus,
            "implementedRequiresPerObjectAuthorization"
        )
        XCTAssertEqual(
            TypeRegistry.entry(forIdentifier: "HKCorrelationTypeIdentifierBloodPressure")?.implementationStatus,
            "implementedRequiresChildAuthorization"
        )
        XCTAssertEqual(
            TypeRegistry.entry(forIdentifier: "special.attachment")?.implementationStatus,
            "implementedOnDemand"
        )
        XCTAssertEqual(
            TypeRegistry.entry(forIdentifier: "HKClinicalTypeIdentifierAllergyRecord")?.implementationStatus,
            "implementedRequiresSpecialAccess"
        )
    }

    func testCorrelationAuthorizationExpandsToChildTypes() {
        let bloodPressure = TypeRegistry.entry(forIdentifier: "HKCorrelationTypeIdentifierBloodPressure")!
        let children = Set(HealthKitTypeFactory.authorizationChildren(for: bloodPressure))
        XCTAssertEqual(children, Set([
            "HKQuantityTypeIdentifierBloodPressureSystolic",
            "HKQuantityTypeIdentifierBloodPressureDiastolic",
        ]))
        XCTAssertFalse(children.contains(bloodPressure.identifier))
    }
}
