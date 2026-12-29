import HealthKit
import XCTest
@testable import HealthCollector

final class HealthKitTypeFactoryTests: XCTestCase {
    private var namedEntries: [TypeRegistryEntry] {
        TypeRegistry.entries.filter { $0.family != "special" }
    }

    private func entry(_ key: String) -> TypeRegistryEntry {
        guard let entry = TypeRegistry.entry(forKey: key) else {
            fatalError("missing registry entry \(key)")
        }
        return entry
    }

    private func makeFake(from base: TypeRegistryEntry, key: String) -> TypeRegistryEntry {
        var fake = base
        fake.key = key
        fake.identifier = key
        return fake
    }

    /// 复现旧缺陷：注册表 symbol 名不等于 HKCategoryTypeIdentifier 的真实 rawValue。
    /// 修复后现代常量必须解析到旧别名共享的 runtime identifier，而不是 symbol 字符串。
    func testEnvironmentalAudioExposureUsesOfficialConstantNotSymbolName() throws {
        let modern = entry("HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent")
        let legacy = entry("HKCategoryTypeIdentifierAudioExposureEvent")

        let modernType = try XCTUnwrap(HealthKitTypeFactory.objectType(for: modern))
        let legacyType = try XCTUnwrap(HealthKitTypeFactory.objectType(for: legacy))

        XCTAssertEqual(
            HKCategoryTypeIdentifier.environmentalAudioExposureEvent.rawValue,
            HKCategoryTypeIdentifier.audioExposureEvent.rawValue
        )
        XCTAssertEqual(modernType.identifier, HKCategoryTypeIdentifier.audioExposureEvent.rawValue)
        XCTAssertNotEqual(modern.identifier, modernType.identifier)
        XCTAssertEqual(modernType.identifier, legacyType.identifier)
        XCTAssertEqual(modernType, legacyType)
        XCTAssertEqual(Set([modernType, legacyType]).count, 1)

        let runtimeIdentifier = try XCTUnwrap(HealthKitTypeFactory.runtimeIdentifier(for: modern))
        XCTAssertEqual(runtimeIdentifier, HealthKitTypeFactory.runtimeIdentifier(for: legacy))
        XCTAssertEqual(
            TypeRegistry.canonicalEntry(forRuntimeIdentifier: runtimeIdentifier)?.key,
            modern.key
        )
    }

    /// 遍历当前系统支持的每个具名类型并实际调用 factory，而不只测 metadata 或 GAD7。
    func testEverySupportedNamedEntryConstructsThroughFactory() {
        let supported = namedEntries.filter { $0.isImplemented && $0.isSupportedByCurrentOS }
        XCTAssertFalse(supported.isEmpty)
        for entry in supported {
            XCTAssertNotNil(
                HealthKitTypeFactory.objectType(for: entry),
                "factory did not resolve \(entry.key) (\(entry.family))"
            )
        }

        let standard = TypeRegistry.entries.filter {
            $0.accessGroup == "standard" && $0.isImplemented && $0.isSupportedByCurrentOS
        }
        XCTAssertGreaterThan(standard.count, 190)
        for entry in standard {
            XCTAssertNotNil(HealthKitTypeFactory.objectType(for: entry), entry.key)
        }
    }

    func testSpecialObjectsWithDedicatedRoutesStayUnconstructed() {
        let attachment = entry("special.attachment")
        if case .onDemandOnly = HealthKitTypeFactory.resolve(for: attachment) {
            // expected
        } else {
            XCTFail("attachment should be onDemandOnly")
        }
        XCTAssertNil(HealthKitTypeFactory.objectType(for: attachment))

        let credential = entry("special.verifiableClinicalRecord")
        if case .notRequestable = HealthKitTypeFactory.resolve(for: credential) {
            // expected
        } else {
            XCTFail("verifiable credential should stay on its dedicated path")
        }
        XCTAssertNil(HealthKitTypeFactory.objectType(for: credential))
    }

    func testUnknownKeyAndFamilyMismatchAreRejectedBeforeConstruction() {
        let base = entry("HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent")
        let fake = makeFake(from: base, key: "HKCategoryTypeIdentifierNotARealThing")
        XCTAssertNil(HealthKitTypeFactory.objectType(for: fake))
        if case .mappingMissing = HealthKitTypeFactory.resolve(for: fake) {
            // expected
        } else {
            XCTFail("unknown key should be mappingMissing")
        }

        var wrongFamily = base
        wrongFamily.family = "quantity"
        XCTAssertNil(HealthKitTypeFactory.objectType(for: wrongFamily))
        if case .mappingMissing = HealthKitTypeFactory.resolve(for: wrongFamily) {
            // expected
        } else {
            XCTFail("family mismatch should be mappingMissing")
        }

        var fakeSpecial = entry("special.workout")
        fakeSpecial.key = "special.notARealObject"
        XCTAssertNil(HealthKitTypeFactory.objectType(for: fakeSpecial))
        if case .mappingMissing = HealthKitTypeFactory.resolve(for: fakeSpecial) {
            // expected
        } else {
            XCTFail("unknown special key should be mappingMissing")
        }
    }

    func testRegistryVersionGateAndAvailabilityGuardPreventOldOSTypeConstruction() {
        let gad7 = entry("HKScoredAssessmentTypeIdentifierGAD7")
        let old = OperatingSystemVersion(majorVersion: 17, minorVersion: 1, patchVersion: 0)
        if case .unsupportedOS(let required) = HealthKitTypeFactory.resolve(for: gad7, operatingSystemVersion: old) {
            XCTAssertEqual(required, "18.0")
        } else {
            XCTFail("GAD7 must be gated by registry iosMin")
        }
        XCTAssertNil(HealthKitTypeFactory.objectType(for: gad7, operatingSystemVersion: old))

        let modernAudio = entry("HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent")
        let iOS13 = OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0)
        if case .unsupportedOS(let required) = HealthKitTypeFactory.resolve(
            for: modernAudio,
            operatingSystemVersion: iOS13
        ) {
            XCTAssertEqual(required, "14.0")
        } else {
            XCTFail("modern environmental event must be gated at iOS 14")
        }
        XCTAssertNil(HealthKitTypeFactory.objectType(for: modernAudio, operatingSystemVersion: iOS13))

        if #available(iOS 18.0, *) {
            XCTAssertNotNil(HealthKitTypeFactory.objectType(for: gad7))
        }
    }

    /// 213 个 symbol 不等于 213 个 distinct 运行时类型；当前 SDK 只有一组别名。
    func testSupportedRuntimeIdentifierCountAccountsForOneAliasPair() {
        let supported = namedEntries.filter { $0.isImplemented && $0.isSupportedByCurrentOS }
        var byRuntime: [String: [String]] = [:]
        for entry in supported {
            guard let runtimeIdentifier = HealthKitTypeFactory.runtimeIdentifier(for: entry) else {
                XCTFail("missing runtime identifier for \(entry.key)")
                continue
            }
            byRuntime[runtimeIdentifier, default: []].append(entry.key)
        }
        XCTAssertEqual(byRuntime.count, supported.count - 1)
        let aliasOwners = byRuntime["HKCategoryTypeIdentifierAudioExposureEvent"] ?? []
        XCTAssertEqual(
            Set(aliasOwners),
            Set([
                "HKCategoryTypeIdentifierAudioExposureEvent",
                "HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent",
            ])
        )
    }

    func testGeneratedCatalogMatchesLoadedRegistryVersion() {
        XCTAssertEqual(
            HealthKitTypeCatalog.generatedForRegistryVersion,
            TypeRegistry.shared.registryVersion
        )
        XCTAssertEqual(HealthKitTypeCatalog.generatedNamedEntryCount, namedEntries.count)
    }
}
