import XCTest
@testable import HealthCollector

final class ExportBuilderTests: XCTestCase {
    private func sample(uuid: String, value: Double = 62) -> ExportSampleRecord {
        ExportSampleRecord(
            uuid: uuid,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            startDate: Date(timeIntervalSince1970: 1_800_000_000),
            endDate: Date(timeIntervalSince1970: 1_800_000_000),
            valueKind: "quantity",
            rawValue: value,
            rawUnit: "count/min",
            rawCategoryCode: nil,
            rawStringValue: nil,
            value: .object(["unitSource": .string("preferredUnit")]),
            sourceName: "合成测试",
            sourceBundleIdentifier: "com.example.test",
            sourceRevision: ExportSourceRevisionRecord(
                version: "17.1",
                productType: "iPhone15,2",
                operatingSystemVersion: "17.1.0"
            ),
            device: ExportDeviceRecord(
                name: "Test",
                manufacturer: "Apple",
                model: "Synthetic",
                hardwareVersion: "H1",
                firmwareVersion: "F1",
                softwareVersion: "S1"
            ),
            metadata: .object(["fixture": .bool(true)]),
            sourceTimeZoneIdentifier: "Asia/Shanghai",
            observedAt: Date(timeIntervalSince1970: 1_800_000_000),
            environmentID: "env",
            payloadStatus: "complete",
            schemaVersion: 1
        )
    }

    private func input(payloads: [ExportPayloadInput] = []) -> ExportInput {
        ExportInput(
            exportID: "00000000-0000-0000-0000-0000000000AA",
            datasetID: "00000000-0000-0000-0000-0000000000BB",
            kind: .full,
            parentExportID: nil,
            sequence: 1,
            createdAt: Date(timeIntervalSince1970: 1_800_001_000),
            boundary: Date(timeIntervalSince1970: 1_800_001_000),
            appVersion: "test",
            registryVersion: TypeRegistry.shared.registryVersion,
            registrySHA256: TypeRegistry.shared.contentSHA256,
            environments: [],
            samples: [sample(uuid: "a"), sample(uuid: "b", value: 70)],
            characteristics: [],
            relations: [],
            deletions: [],
            annotations: [],
            payloads: payloads,
            catalog: [],
            diagnostics: [],
            collectionComplete: true,
            statusOverride: nil,
            note: "test"
        )
    }

    func testBuildManifestAndZip() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appendingPathComponent("package.zip")
        let result = try ExportBuilder.build(input: input(), stagingRoot: root, zipURL: zip)
        XCTAssertEqual(result.manifest.counts.samples, 2)
        XCTAssertEqual(result.manifest.status, .completeForSelectedScope)
        XCTAssertEqual(result.manifest.files.count, result.manifest.counts.files)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.packageDirectory.appendingPathComponent("manifest.json").path))
        let zipData = try Data(contentsOf: zip)
        XCTAssertEqual(Array(zipData.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
        let manifestData = try Data(contentsOf: result.packageDirectory.appendingPathComponent("manifest.json"))
        XCTAssertEqual(Hashing.sha256Hex(manifestData), result.manifestSHA256)
        for file in result.manifest.files {
            let url = result.packageDirectory.appendingPathComponent(file.path)
            let data = try Data(contentsOf: url)
            XCTAssertEqual(data.count, file.bytes, file.path)
            XCTAssertEqual(Hashing.sha256Hex(data), file.sha256, file.path)
        }
    }

    func testEmptySleepNightsFileIsAlwaysRegistered() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try ExportBuilder.build(input: input(), stagingRoot: root, zipURL: root.appendingPathComponent("package.zip"))

        // 010b 起新包始终写 sleep_nights.jsonl，即使 0 行也要登记，Mac 端才能区分
        // “旧包没有派生表”和“新包确实没有可导出夜晚”。
        XCTAssertEqual(result.manifest.counts.sleepNights, 0)
        let file = try XCTUnwrap(result.manifest.files.first { $0.path == "sleep_nights.jsonl" })
        XCTAssertEqual(file.kind, "sleep_nights")
        XCTAssertEqual(file.recordCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.packageDirectory.appendingPathComponent("sleep_nights.jsonl").path))

        let readme = try String(
            contentsOf: result.packageDirectory.appendingPathComponent("README.txt"),
            encoding: .utf8
        )
        XCTAssertTrue(readme.contains("sleep_nights.jsonl"), "README 未说明睡眠派生表")
    }

    func testMissingPayloadMarksPartialAndDoesNotSilentlyOmit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = ExportPayloadInput(
            record: ExportPayloadRecord(
                payloadID: "missing-payload",
                sampleUUID: "a",
                ownerKey: "special.electrocardiogram",
                kind: "ecg",
                status: "complete",
                byteCount: 10,
                sha256: String(repeating: "0", count: 64),
                recordCount: 1,
                relativePath: "ecg/missing.jsonl",
                errorMessage: nil
            ),
            sourceURL: nil
        )
        let result = try ExportBuilder.build(
            input: input(payloads: [missing]),
            stagingRoot: root,
            zipURL: root.appendingPathComponent("partial.zip")
        )
        XCTAssertEqual(result.manifest.status, .partial)
        XCTAssertFalse(result.manifest.statusReasons.isEmpty)
        let diagnostics = try String(
            contentsOf: result.packageDirectory.appendingPathComponent("diagnostics.json"),
            encoding: .utf8
        )
        XCTAssertTrue(diagnostics.contains("payloadFileMissing"))
    }

    func testPartialCollectionIsNeverComplete() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var value = input()
        value = ExportInput(
            exportID: value.exportID,
            datasetID: value.datasetID,
            kind: value.kind,
            parentExportID: value.parentExportID,
            sequence: value.sequence,
            createdAt: value.createdAt,
            boundary: value.boundary,
            appVersion: value.appVersion,
            registryVersion: value.registryVersion,
            registrySHA256: value.registrySHA256,
            environments: value.environments,
            samples: value.samples,
            characteristics: value.characteristics,
            relations: value.relations,
            deletions: value.deletions,
            annotations: value.annotations,
            payloads: value.payloads,
            catalog: value.catalog,
            diagnostics: value.diagnostics,
            collectionComplete: false,
            statusOverride: nil,
            note: value.note
        )
        let result = try ExportBuilder.build(input: value, stagingRoot: root, zipURL: root.appendingPathComponent("partial.zip"))
        XCTAssertEqual(result.manifest.status, .partial)
    }

    func testUnsafePayloadKindCannotEscapePackage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try SafePath.url(base: root, relativePath: "../../etc/passwd"))
    }
}
