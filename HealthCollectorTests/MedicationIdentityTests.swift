import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class MedicationIdentityTests: XCTestCase {
    private final class FakeConceptIdentity: MedicationConceptIdentity {
        let key: String
        let domain: String

        init(key: String, domain: String = "medication") {
            self.key = key
            self.domain = domain
        }

        func isSameConcept(as other: MedicationConceptIdentity) -> Bool {
            guard let other = other as? FakeConceptIdentity else { return false }
            return key == other.key
        }
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "MedicationIdentityTests",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    /// 合成 codec：归档字节就是身份 key；可注入解码失败。
    private func makeCodec(failingKeys: Set<String> = []) -> MedicationIdentityCodec {
        MedicationIdentityCodec(
            archive: { identity in
                guard let identity = identity as? FakeConceptIdentity else {
                    throw MedicationIdentityError.encodeFailed("fake 类型不匹配")
                }
                return Data(identity.key.utf8)
            },
            unarchive: { data in
                guard let key = String(data: data, encoding: .utf8) else {
                    throw MedicationIdentityError.storedIdentifierDecodeFailed("非 UTF-8")
                }
                if failingKeys.contains(key) {
                    throw MedicationIdentityError.storedIdentifierDecodeFailed("注入的解码失败：\(key)")
                }
                return FakeConceptIdentity(key: key)
            }
        )
    }

    private func rows(in context: ModelContext) throws -> [MedicationIdentityEntity] {
        try context.fetch(FetchDescriptor<MedicationIdentityEntity>())
            .filter { !$0.isDemo }
            .sorted { $0.appUUID < $1.appUUID }
    }

    func testSameDisplayNameDifferentIdentifierKeepsTwoRows() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let resolver = MedicationIdentityResolver(codec: makeCodec())

        let first = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-a"),
            displayText: "同名药物",
            relatedCodingsJSON: nil,
            isDemo: false,
            context: context
        )
        let second = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-b"),
            displayText: "同名药物",
            relatedCodingsJSON: nil,
            isDemo: false,
            context: context
        )

        XCTAssertNotEqual(first.appUUID, second.appUUID)
        XCTAssertTrue(first.isNew)
        XCTAssertTrue(second.isNew)
        XCTAssertEqual(try rows(in: context).count, 2)
    }

    func testRenameWithSameIdentifierKeepsStableAppUUID() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let resolver = MedicationIdentityResolver(codec: makeCodec())

        let first = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-a"),
            displayText: "阿司匹林",
            relatedCodingsJSON: nil,
            isDemo: false,
            context: context
        )
        let renamed = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-a"),
            displayText: "拜阿司匹灵",
            relatedCodingsJSON: nil,
            isDemo: false,
            context: context
        )

        XCTAssertEqual(first.appUUID, renamed.appUUID)
        XCTAssertFalse(renamed.isNew)
        let stored = try rows(in: context)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.appUUID, first.appUUID)
        XCTAssertEqual(stored.first?.firstDisplayText, "阿司匹林")
        XCTAssertEqual(stored.first?.lastDisplayText, "拜阿司匹灵")
    }

    func testDecodeFailureIsReportedAndDoesNotOverwriteExistingRow() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let resolver = MedicationIdentityResolver(codec: makeCodec())

        _ = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-a"),
            displayText: "阿司匹林",
            relatedCodingsJSON: nil,
            isDemo: false,
            context: context
        )
        let original = try XCTUnwrap(try rows(in: context).first)
        original.identifierArchiveBase64 = Data("corrupt-archive".utf8).base64EncodedString()
        original.lastDisplayText = "保留的显示名"
        try context.save()

        let failing = MedicationIdentityResolver(codec: makeCodec(failingKeys: ["corrupt-archive"]))
        XCTAssertThrowsError(
            try failing.resolve(
                identity: FakeConceptIdentity(key: "medication-a"),
                displayText: "新名字",
                relatedCodingsJSON: nil,
                isDemo: false,
                context: context
            )
        ) { error in
            XCTAssertTrue(error is MedicationIdentityError)
            XCTAssertTrue(error.localizedDescription.contains("未覆盖已有记录"))
        }

        let stored = try rows(in: context)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.appUUID, original.appUUID)
        XCTAssertEqual(stored.first?.identifierArchiveBase64, original.identifierArchiveBase64)
        XCTAssertEqual(stored.first?.lastDisplayText, "保留的显示名")
    }

    func testRelatedCodingsDoNotSubstituteForIdentifier() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let resolver = MedicationIdentityResolver(codec: makeCodec())
        let codings = "{\"code\":\"same\",\"system\":\"rxnorm\"}"

        let first = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-a"),
            displayText: "同名药物",
            relatedCodingsJSON: codings,
            isDemo: false,
            context: context
        )
        let second = try resolver.resolve(
            identity: FakeConceptIdentity(key: "medication-b"),
            displayText: "同名药物",
            relatedCodingsJSON: codings,
            isDemo: false,
            context: context
        )

        XCTAssertNotEqual(first.appUUID, second.appUUID)
        XCTAssertEqual(try rows(in: context).count, 2)
    }
}
