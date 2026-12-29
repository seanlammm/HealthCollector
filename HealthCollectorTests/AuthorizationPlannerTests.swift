import HealthKit
import XCTest
@testable import HealthCollector

final class AuthorizationPlannerTests: XCTestCase {
    private func entry(_ key: String) -> TypeRegistryEntry {
        guard let entry = TypeRegistry.entry(forKey: key) else {
            fatalError("missing registry entry \(key)")
        }
        return entry
    }

    private func plan(
        _ entries: [TypeRegistryEntry],
        os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        healthRecords: Bool = false,
        entitlement: Bool = false
    ) -> AuthorizationPlan {
        AuthorizationPlanner.makePlan(
            entries: entries,
            operatingSystemVersion: os,
            supportsHealthRecords: healthRecords,
            entitlementConfigured: entitlement
        )
    }

    func testAliasAuthorizationIsDedupedWhileBothCatalogOwnersRemain() {
        let modern = entry("HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent")
        let legacy = entry("HKCategoryTypeIdentifierAudioExposureEvent")
        let result = plan([modern, legacy])

        XCTAssertEqual(result.standardTypes.count, 1)
        XCTAssertEqual(
            Set(result.standardDirectOwnerKeys),
            Set([modern.key, legacy.key])
        )
        XCTAssertEqual(
            result.standardTypes.first?.identifier,
            HKCategoryTypeIdentifier.audioExposureEvent.rawValue
        )
    }

    func testCorrelationRequestsOnlyChildrenAndKeepsParentAttribution() {
        let bloodPressure = entry("HKCorrelationTypeIdentifierBloodPressure")
        let result = plan([bloodPressure], os: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))

        let childKeys = Set([
            "HKQuantityTypeIdentifierBloodPressureSystolic",
            "HKQuantityTypeIdentifierBloodPressureDiastolic",
        ])
        XCTAssertEqual(Set(result.standardChildOwnerKeys), childKeys)
        XCTAssertEqual(
            Set(result.standardTypes.map(\.identifier)),
            Set([
                "HKQuantityTypeIdentifierBloodPressureSystolic",
                "HKQuantityTypeIdentifierBloodPressureDiastolic",
            ])
        )
        XCTAssertEqual(result.correlationChildOwners[childKeys.first!], [bloodPressure.key])
        XCTAssertTrue(result.ledger[bloodPressure.key]?.result.hasPrefix("correlationChildrenRequested:") == true)
        XCTAssertFalse(result.standardTypes.contains { $0.identifier == bloodPressure.identifier })
    }

    func testUnknownKeyAndFamilyMismatchAreLedgeredAsMappingMissing() {
        let base = entry("HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent")
        var fake = base
        fake.key = "HKCategoryTypeIdentifierNotARealThing"
        fake.identifier = fake.key
        var wrongFamily = base
        wrongFamily.family = "quantity"

        let result = plan([fake, wrongFamily])
        XCTAssertTrue(result.standardTypes.isEmpty)
        XCTAssertEqual(result.ledger[fake.key]?.result, "mappingMissing（注册表 key 与公开 SDK 常量不匹配）")
        XCTAssertEqual(result.ledger[wrongFamily.key]?.result, "mappingMissing（注册表 key 与公开 SDK 常量不匹配）")
        XCTAssertFalse(result.ledger.values.contains { $0.result.contains("readDenied") })
    }

    func testClinicalAndCredentialGatingStaysSeparateFromStandardGroup() {
        let clinical = entry("HKClinicalTypeIdentifierAllergyRecord")
        let credential = entry("special.verifiableClinicalRecord")

        let missingRecords = plan([clinical, credential])
        XCTAssertTrue(missingRecords.standardTypes.isEmpty)
        XCTAssertEqual(missingRecords.ledger[clinical.key]?.result, "requiresHealthRecordsUnavailable")
        XCTAssertEqual(missingRecords.ledger[credential.key]?.result, "requiresHealthRecordsUnavailable")

        let missingEntitlement = plan([clinical, credential], healthRecords: true)
        XCTAssertEqual(
            missingEntitlement.ledger[clinical.key]?.result,
            "requiresSpecialAccess（未配置 Health Records entitlement）"
        )
        XCTAssertEqual(
            missingEntitlement.ledger[credential.key]?.result,
            "requiresSpecialAccess（未配置 Health Records entitlement）"
        )

        let configured = plan([clinical, credential], healthRecords: true, entitlement: true)
        XCTAssertEqual(configured.clinicalTypes.count, 1)
        XCTAssertEqual(configured.clinicalOwnerKeys, [clinical.key])
        XCTAssertTrue(configured.standardTypes.isEmpty)
        XCTAssertEqual(configured.ledger[credential.key]?.result, "credentialPath（凭证查询单独请求，未混入普通授权）")
    }

    func testAttachmentAndPerObjectRoutesDoNotEnterStandardAuthorization() {
        let attachment = entry("special.attachment")
        let vision = entry("special.visionPrescription")
        let result = plan([attachment, vision])

        XCTAssertEqual(result.ledger[attachment.key]?.result, "onDemandOnly（无全库枚举 API）")
        XCTAssertEqual(result.perObjectRequests.map(\.entry.key), [vision.key])
        XCTAssertFalse(result.standardTypes.contains { $0.identifier == vision.identifier })
    }

    func testOldOSPlanRejectsNewTypesWithoutFakeReadDenied() {
        let gad7 = entry("HKScoredAssessmentTypeIdentifierGAD7")
        let iOS17 = OperatingSystemVersion(majorVersion: 17, minorVersion: 1, patchVersion: 0)
        let result = plan([gad7], os: iOS17)

        XCTAssertTrue(result.standardTypes.isEmpty)
        XCTAssertEqual(result.ledger[gad7.key]?.result, "unsupportedOS（需要 iOS 18.0）")
        XCTAssertFalse(result.ledger.values.contains { $0.result.contains("readDenied") })
    }

    func testFullRegistryPlanHasNoMappingMissingForKnownEntries() {
        let result = plan(
            TypeRegistry.entries,
            os: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0),
            healthRecords: true,
            entitlement: true
        )
        XCTAssertFalse(result.requestedTargetCount == 0)
        let missing = result.ledger.filter { $0.value.result.contains("mappingMissing") }
        XCTAssertTrue(missing.isEmpty, "unexpected mapping missing: \(missing.keys.sorted())")
        XCTAssertEqual(result.ledger[entry("special.attachment").key]?.result, "onDemandOnly（无全库枚举 API）")
        XCTAssertEqual(
            result.ledger[entry("special.verifiableClinicalRecord").key]?.result,
            "credentialPath（凭证查询单独请求，未混入普通授权）"
        )
    }
}
