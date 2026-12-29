import HealthSyncCore
import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class ExportSnapshotTests: XCTestCase {
    private let hr = ExportIncludedType(
        identifier: "HKQuantityTypeIdentifierHeartRate",
        family: "quantity"
    )
    private let steps = ExportIncludedType(
        identifier: "HKQuantityTypeIdentifierStepCount",
        family: "quantity"
    )
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Synthetic persistence

    private func makeContainer() throws -> (ModelContainer, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let configuration = ModelConfiguration(
            "ExportSnapshotTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            url: directory.appendingPathComponent("health.sqlite"),
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppSchema.schema, configurations: [configuration])
        return (container, directory)
    }

    private func sample(
        uuid: String,
        type: ExportIncludedType,
        start: Date,
        observed: Date,
        modified: Date? = nil,
        payloadStatus: String = PayloadStatus.complete.rawValue,
        isDemo: Bool = false
    ) -> SampleEntity {
        let entity = SampleEntity(
            uuid: uuid,
            typeIdentifier: type.identifier,
            family: type.family,
            startDate: start,
            endDate: start,
            valueKind: "quantity",
            rawValue: 60,
            rawUnit: "count/min",
            sourceName: "合成测试",
            observedAt: observed,
            payloadStatus: payloadStatus,
            isDemo: isDemo
        )
        entity.modifiedAt = modified ?? observed
        return entity
    }

    private func insert<T: PersistentModel>(_ models: [T], batchSize: Int = 250, into container: ModelContainer) throws {
        for start in stride(from: 0, to: models.count, by: batchSize) {
            // 合成建库也按批 pool，避免 seed 临时对象混入导出峰值测量。
            try autoreleasepool {
                let batch = Array(models[start..<min(start + batchSize, models.count)])
                let context = ModelContext(container)
                for model in batch { context.insert(model) }
                try context.save()
            }
        }
    }

    private func seed(_ type: ExportIncludedType, enabled: Bool = true, checkpoint: String = "complete") -> ExportCatalogSeed {
        ExportCatalogSeed(
            key: type.identifier,
            identifier: type.identifier,
            chineseName: type.identifier,
            family: type.family,
            group: "test",
            iosMin: "17.0",
            watchosMin: nil,
            watchosProhibited: false,
            deprecated: false,
            replacedBy: nil,
            unit: "count/min",
            aggregation: nil,
            readRoute: "sample",
            specialPermission: nil,
            implementationStatus: "implemented",
            evidence: "synthetic-test",
            supportedByOS: true,
            enabled: enabled,
            authorizationRequested: false,
            authorizationResult: nil,
            queryStart: nil,
            queryEnd: nil,
            checkpointStatus: checkpoint,
            fetchedCount: 0,
            storedCount: 0,
            deletedCount: 0,
            lastSampleDate: nil,
            lastError: nil
        )
    }

    private func plan(
        included: [ExportIncludedType],
        seeds: [ExportCatalogSeed],
        kind: ExportKind = .full,
        scopeMode: ExportScopeMode = .enabledTypes,
        previousBoundary: Date? = nil,
        boundary: Date,
        payloadRoot: URL,
        parentExportID: String? = nil,
        sequence: Int = 1,
        batchSize: Int = 37,
        chunkSize: Int = 50,
        baseDiagnostics: [ExportDiagnostic] = []
    ) -> ExportSnapshotPlan {
        ExportSnapshotPlan(
            exportID: "11111111-1111-1111-1111-111111111111",
            datasetID: "22222222-2222-2222-2222-222222222222",
            kind: kind,
            parentExportID: parentExportID,
            sequence: sequence,
            createdAt: boundary.addingTimeInterval(1),
            boundary: boundary,
            previousBoundary: previousBoundary,
            scopeMode: scopeMode,
            appVersion: "test",
            registryVersion: "test",
            registrySHA256: "test",
            includedTypes: included,
            catalogSeeds: seeds,
            environments: [],
            baseDiagnostics: baseDiagnostics,
            collectionComplete: true,
            note: "synthetic",
            payloadRoot: payloadRoot,
            batchSize: batchSize,
            sampleChunkSize: chunkSize
        )
    }

    private func temporaryStaging() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("export-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func sampleRecords(in content: URL) throws -> [ExportSampleRecord] {
        let samplesDirectory = content.appendingPathComponent("samples", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: samplesDirectory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }
        var urls: [URL] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true { urls.append(url) }
        }
        urls.sort { $0.path < $1.path }
        var records: [ExportSampleRecord] = []
        for url in urls {
            let data = try Data(contentsOf: url)
            for line in data.split(separator: 0x0A) where !line.isEmpty {
                records.append(try ExportJSON.decoder.decode(ExportSampleRecord.self, from: Data(line)))
            }
        }
        return records
    }

    private func assertManifestFiles(_ manifest: ExportManifest, content: URL) throws {
        for file in manifest.files {
            let data = try Data(contentsOf: content.appendingPathComponent(file.path))
            XCTAssertEqual(data.count, file.bytes, file.path)
            XCTAssertEqual(Hashing.sha256Hex(data), file.sha256, file.path)
        }
        XCTAssertEqual(manifest.files.count, manifest.counts.files)
        XCTAssertEqual(manifest.files.reduce(0) { $0 + $1.bytes }, manifest.counts.bytes)
    }

    // MARK: - Tests

    func testLargeSyntheticStoreUsesFixedBatchesAndStablePaging() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let configured = Int(ProcessInfo.processInfo.environment["HEALTHCOLLECTOR_EXPORT_STRESS_ROWS"] ?? "") ?? 1_173
        let total = max(137, configured)
        // boundary 必须随 total 增长；固定 base+20000 会让超过 20001 行的
        // observedAt 被排除，manifest.samples 少于 total，与“可调规模”矛盾。
        let boundary = base.addingTimeInterval(Double(total) + 1)

        for start in stride(from: 0, to: total, by: 250) {
            try autoreleasepool {
                let context = ModelContext(container)
                for index in start..<min(start + 250, total) {
                    // 大量相同开始时间，专门验证 (startDate, uuid) 的稳定分页不会重复/遗漏。
                    let date = base.addingTimeInterval(Double(index % 13) * 60)
                    context.insert(sample(
                        uuid: String(format: "hr-%06d", index),
                        type: hr,
                        start: date,
                        observed: base.addingTimeInterval(Double(index))
                    ))
                }
                try context.save()
            }
        }

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        let built = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr],
                seeds: [seed(hr)],
                boundary: boundary,
                payloadRoot: payloadRoot
            ),
            container: container,
            stagingRoot: staging
        )

        XCTAssertEqual(built.manifest.counts.samples, total)
        XCTAssertGreaterThan(built.stats.batchCount, 1)
        XCTAssertLessThanOrEqual(built.stats.maxBatchSize, 37)
        XCTAssertEqual(built.stats.sampleRows, total)

        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        let records = try sampleRecords(in: content)
        XCTAssertEqual(records.count, total)
        XCTAssertEqual(Set(records.map(\.uuid)).count, total)
        for index in 1..<records.count {
            let previous = records[index - 1]
            let current = records[index]
            XCTAssertTrue(
                previous.startDate < current.startDate
                    || (previous.startDate == current.startDate && previous.uuid < current.uuid),
                "样本分页必须按 (startDate, uuid) 稳定递增"
            )
        }
        try assertManifestFiles(built.manifest, content: content)

        let zip = staging.appendingPathComponent("snapshot.zip")
        let package = try ExportSnapshotPackageBuilder.build(stagingRoot: staging, zipURL: zip)
        XCTAssertEqual(package.manifest.counts.samples, total)
        XCTAssertEqual(package.manifest.files.count, built.manifest.files.count)
        let manifestData = try Data(contentsOf: package.packageDirectory.appendingPathComponent("manifest.json"))
        XCTAssertEqual(Hashing.sha256Hex(manifestData), package.manifestSHA256)
        let zipData = try Data(contentsOf: zip)
        XCTAssertEqual(Array(zipData.prefix(4)), [0x50, 0x4B, 0x03, 0x04])
    }

    func testFullIncrementalAndAllLocalScopeSelection() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = base.addingTimeInterval(5_000)
        let boundary = previous.addingTimeInterval(1_000)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)

        var entities: [SampleEntity] = []
        for index in 0..<40 {
            entities.append(sample(
                uuid: "old-\(index)",
                type: hr,
                start: base.addingTimeInterval(Double(index)),
                observed: previous.addingTimeInterval(-100)
            ))
        }
        for index in 0..<5 {
            entities.append(sample(
                uuid: "modified-\(index)",
                type: hr,
                start: base.addingTimeInterval(100 + Double(index)),
                observed: previous.addingTimeInterval(-100),
                modified: previous.addingTimeInterval(10)
            ))
        }
        for index in 0..<10 {
            entities.append(sample(
                uuid: "new-\(index)",
                type: hr,
                start: base.addingTimeInterval(200 + Double(index)),
                observed: previous.addingTimeInterval(10)
            ))
        }
        for index in 0..<20 {
            entities.append(sample(
                uuid: "step-\(index)",
                type: steps,
                start: base.addingTimeInterval(300 + Double(index)),
                observed: previous.addingTimeInterval(-50)
            ))
        }
        for index in 0..<3 {
            entities.append(sample(
                uuid: "future-\(index)",
                type: hr,
                start: base.addingTimeInterval(400 + Double(index)),
                observed: boundary.addingTimeInterval(10)
            ))
        }
        try insert(entities, into: container)

        func build(_ name: String, kind: ExportKind, scope: ExportScopeMode, included: [ExportIncludedType], previousBoundary: Date?, parent: String?) throws -> [String] {
            let staging = try temporaryStaging()
            defer { try? FileManager.default.removeItem(at: staging) }
            let generated = try ExportSnapshotBuilder.build(
                plan: plan(
                    included: included,
                    seeds: included.map { seed($0, enabled: $0.identifier == hr.identifier) },
                    kind: kind,
                    scopeMode: scope,
                    previousBoundary: previousBoundary,
                    boundary: boundary,
                    payloadRoot: payloadRoot,
                    parentExportID: parent,
                    sequence: 2
                ),
                container: container,
                stagingRoot: staging
            )
            XCTAssertEqual(generated.manifest.parentExportID, parent, name)
            XCTAssertEqual(generated.manifest.sequence, 2, name)
            let content = ExportSnapshotLayout.contentDirectory(in: staging)
            return try sampleRecords(in: content).map(\.uuid)
        }

        let full = try build("full", kind: .full, scope: .enabledTypes, included: [hr], previousBoundary: nil, parent: nil)
        XCTAssertEqual(full.count, 55)
        XCTAssertFalse(full.contains(where: { $0.hasPrefix("step-") }))
        XCTAssertFalse(full.contains(where: { $0.hasPrefix("future-") }))

        let incremental = try build(
            "incremental",
            kind: .incremental,
            scope: .enabledTypes,
            included: [hr],
            previousBoundary: previous,
            parent: "parent-export"
        )
        XCTAssertEqual(Set(incremental).count, 15)
        XCTAssertTrue(incremental.allSatisfy { $0.hasPrefix("new-") || $0.hasPrefix("modified-") })

        let allLocal = try build(
            "allLocal",
            kind: .full,
            scope: .allLocalData,
            included: [hr, steps],
            previousBoundary: nil,
            parent: nil
        )
        XCTAssertEqual(allLocal.count, 75)
        XCTAssertTrue(allLocal.contains(where: { $0.hasPrefix("step-") }))
        XCTAssertFalse(allLocal.contains(where: { $0.hasPrefix("future-") }))
    }

    func testWatchSyncPendingSnapshotMarksManifestPartialAndSurvivesEncoding() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(1_000)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        try insert([sample(uuid: "hr-watch-1", type: hr, start: base, observed: base)], into: container)

        let device = ExportWatchDeviceSyncRecord(
            deviceID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE",
            deviceModel: "Watch7,1",
            watchOSVersion: "26.6.1",
            status: ExportWatchSyncDeviceStatus.pending,
            pendingBatchCount: 2,
            pendingSampleCount: 20,
            pendingBytes: 4_096,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            mergedSamples: 5,
            mergedDeletions: 0,
            importedBatchCount: 1,
            lastBatchAt: base,
            firstSeenAt: base,
            lastError: nil
        )
        let watch = ExportWatchSyncSnapshot(
            contractVersion: 1,
            status: ExportWatchSyncDeviceStatus.pending,
            pendingBatchCount: 2,
            pendingSampleCount: 20,
            pendingBytes: 4_096,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            devices: [device]
        )

        var snapshotPlan = plan(
            included: [hr],
            seeds: [seed(hr)],
            boundary: boundary,
            payloadRoot: payloadRoot,
            // 生产路径由 ExportService.makePlan 把 watchSync.diagnostics 并入 baseDiagnostics；
            // 这里直接喂给构建器，验证诊断确实写入 diagnostics.json。
            baseDiagnostics: watch.diagnostics
        )
        snapshotPlan.watchSync = watch
        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(plan: snapshotPlan, container: container, stagingRoot: staging)

        XCTAssertEqual(built.manifest.status, .partial)
        XCTAssertEqual(built.manifest.watchSync, watch)
        XCTAssertTrue(built.manifest.statusReasons.contains(where: { $0.contains("未同步批次") }))
        let zip = staging.appendingPathComponent("snapshot.zip")
        let package = try ExportSnapshotPackageBuilder.build(stagingRoot: staging, zipURL: zip)
        let decoded = try ExportJSON.decoder.decode(
            ExportManifest.self,
            from: Data(contentsOf: package.packageDirectory.appendingPathComponent("manifest.json"))
        )
        XCTAssertEqual(decoded.watchSync, watch)
        let diagnosticsData = try Data(contentsOf: package.packageDirectory.appendingPathComponent("diagnostics.json"))
        let diagnosticsText = String(decoding: diagnosticsData, as: UTF8.self)
        XCTAssertTrue(diagnosticsText.contains("watchSyncPendingBatches"))
    }

    func testRelationsDeletionsAnnotationsAndPayloadsAreFilteredAndStreamed() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = base.addingTimeInterval(5_000)
        let boundary = previous.addingTimeInterval(1_000)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        let payloadStore = PayloadStore(baseDirectory: payloadRoot, isDemo: false)

        let parent = sample(
            uuid: "parent",
            type: hr,
            start: base.addingTimeInterval(1),
            observed: previous.addingTimeInterval(10)
        )
        let child = sample(
            uuid: "child",
            type: hr,
            start: base.addingTimeInterval(2),
            observed: previous.addingTimeInterval(10)
        )
        let stepSample = sample(
            uuid: "step-sample",
            type: steps,
            start: base.addingTimeInterval(3),
            observed: previous.addingTimeInterval(-10)
        )
        try insert([parent, child, stepSample], into: container)

        let context = ModelContext(container)
        context.insert(SampleRelationEntity(
            parentUUID: "parent",
            childUUID: "child",
            role: "test",
            typeIdentifier: "relation.test",
            isDemo: false
        ))
        context.insert(SampleRelationEntity(
            parentUUID: "parent",
            childUUID: "step-sample",
            role: "test",
            typeIdentifier: "relation.test",
            isDemo: false
        ))
        context.insert(DeletionEntity(
            uuid: "deleted-1",
            typeIdentifier: hr.identifier,
            observedAt: previous.addingTimeInterval(10),
            sequence: 1,
            isDemo: false
        ))
        context.insert(DeletionEntity(
            uuid: "deleted-step",
            typeIdentifier: steps.identifier,
            observedAt: previous.addingTimeInterval(10),
            sequence: 2,
            isDemo: false
        ))
        context.insert(DeletionEntity(
            uuid: "deleted-future",
            typeIdentifier: hr.identifier,
            observedAt: boundary.addingTimeInterval(10),
            sequence: 3,
            isDemo: false
        ))
        context.insert(AnnotationEntity(
            annotationID: "ann-1",
            createdAt: previous.addingTimeInterval(10),
            occurredAt: previous,
            kind: "stress",
            title: "合成标注",
            isDemo: false
        ))
        context.insert(AnnotationEntity(
            annotationID: "ann-future",
            createdAt: boundary.addingTimeInterval(10),
            occurredAt: boundary,
            kind: "stress",
            title: "未来标注",
            isDemo: false
        ))
        try context.save()

        let selectedPayloadPath = "ecg/selected.json"
        let selectedPayloadURL = payloadRoot.appendingPathComponent(selectedPayloadPath)
        try FileManager.default.createDirectory(
            at: selectedPayloadURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("selected-payload".utf8).write(to: selectedPayloadURL)
        let selectedData = try Data(contentsOf: selectedPayloadURL)
        let selectedPayload = SpecialPayloadEntity(
            payloadID: "payload-selected",
            sampleUUID: "parent",
            ownerKey: hr.identifier,
            kind: "ecg",
            relativePath: selectedPayloadPath,
            byteCount: selectedData.count,
            sha256: Hashing.sha256Hex(selectedData),
            recordCount: 1,
            status: PayloadStatus.complete.rawValue,
            isDemo: false
        )
        let failedPayload = SpecialPayloadEntity(
            payloadID: "payload-failed",
            sampleUUID: "child",
            ownerKey: hr.identifier,
            kind: "ecg",
            relativePath: "ecg/failed.json",
            status: PayloadStatus.failed.rawValue,
            isDemo: false
        )
        let orphanPath = "ecg/orphan.json"
        let orphanURL = payloadRoot.appendingPathComponent(orphanPath)
        try Data("orphan".utf8).write(to: orphanURL)
        let orphan = SpecialPayloadEntity(
            payloadID: "payload-orphan",
            sampleUUID: "missing-sample",
            ownerKey: hr.identifier,
            kind: "ecg",
            relativePath: orphanPath,
            status: PayloadStatus.complete.rawValue,
            isDemo: false
        )
        let mismatchPath = "ecg/mismatch.json"
        let mismatchURL = payloadRoot.appendingPathComponent(mismatchPath)
        try Data("actual".utf8).write(to: mismatchURL)
        let mismatch = SpecialPayloadEntity(
            payloadID: "payload-mismatch",
            sampleUUID: "parent",
            ownerKey: hr.identifier,
            kind: "ecg",
            relativePath: mismatchPath,
            byteCount: 6,
            sha256: String(repeating: "0", count: 64),
            recordCount: 1,
            status: PayloadStatus.complete.rawValue,
            isDemo: false
        )
        try insert([selectedPayload, failedPayload, orphan, mismatch], into: container)

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr],
                seeds: [seed(hr), seed(steps, enabled: false)],
                kind: .incremental,
                scopeMode: .enabledTypes,
                previousBoundary: previous,
                boundary: boundary,
                payloadRoot: payloadRoot,
                parentExportID: "parent-export",
                sequence: 2
            ),
            container: container,
            stagingRoot: staging
        )
        let content = ExportSnapshotLayout.contentDirectory(in: staging)

        let relations = try String(contentsOf: content.appendingPathComponent("relationships.jsonl"), encoding: .utf8)
        XCTAssertTrue(relations.contains("\"parent\""))
        XCTAssertTrue(relations.contains("\"child\""))
        XCTAssertFalse(relations.contains("step-sample"))

        let deletions = try String(contentsOf: content.appendingPathComponent("deletions.jsonl"), encoding: .utf8)
        XCTAssertTrue(deletions.contains("deleted-1"))
        XCTAssertFalse(deletions.contains("deleted-step"))
        XCTAssertFalse(deletions.contains("deleted-future"))

        let annotations = try String(contentsOf: content.appendingPathComponent("annotations.jsonl"), encoding: .utf8)
        XCTAssertTrue(annotations.contains("ann-1"))
        XCTAssertFalse(annotations.contains("ann-future"))

        XCTAssertEqual(built.manifest.counts.samples, 2)
        XCTAssertEqual(built.manifest.counts.relations, 1)
        XCTAssertEqual(built.manifest.counts.deletions, 1)
        XCTAssertEqual(built.manifest.counts.annotations, 1)
        XCTAssertEqual(built.manifest.counts.payloads, 3)
        XCTAssertEqual(built.manifest.counts.payloadFiles, 2)
        XCTAssertEqual(built.manifest.status, .partial)
        let diagnostics = try String(contentsOf: content.appendingPathComponent("diagnostics.json"), encoding: .utf8)
        XCTAssertTrue(diagnostics.contains("payloadNotComplete"))
        XCTAssertTrue(diagnostics.contains("payloadHashMismatch"))
        XCTAssertTrue(diagnostics.contains("orphanPayloadRemoved"))

        // 孤儿行与文件被清理；仍有样本的载荷（即使未选中）不被误删。
        let verify = ModelContext(container)
        let payloadIDs = try verify.fetch(FetchDescriptor<SpecialPayloadEntity>()).map(\.payloadID)
        XCTAssertFalse(payloadIDs.contains("payload-orphan"))
        XCTAssertTrue(payloadIDs.contains("payload-selected"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadStore.url(for: selectedPayload)?.path ?? ""))

        let mismatchRecord = try String(contentsOf: content.appendingPathComponent("payload_index.json"), encoding: .utf8)
        XCTAssertTrue(mismatchRecord.contains("payloadHashMismatch") == false)
        XCTAssertTrue(mismatchRecord.contains("\"status\":\"partial\""))

        try assertManifestFiles(built.manifest, content: content)
    }


    func testPreCancelledSnapshotDoesNotWriteMetadataAndStagingCanBeRemoved() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = try temporaryStaging()
        let zip = staging.appendingPathComponent("cancelled.zip")
        let final = staging.appendingPathComponent("HealthExport_cancelled", isDirectory: true)
        try Data("partial".utf8).write(to: staging.appendingPathComponent("partial.bin"))
        try Data("zip".utf8).write(to: zip)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: true)

        XCTAssertThrowsError(try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr],
                seeds: [seed(hr)],
                boundary: base.addingTimeInterval(100),
                payloadRoot: root.appendingPathComponent("payloads", isDirectory: true)
            ),
            container: container,
            stagingRoot: staging,
            cancellationCheck: { true }
        )) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: ExportSnapshotLayout.metadataURL(in: staging).path
        ))

        ExportStaging.remove(staging: staging, zip: zip, finalPackage: final)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: zip.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
    }

    func testMidRunCancellationLeavesNoMetadataAndOnlyRemovesOwnStaging() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let total = 400
        var entities: [SampleEntity] = []
        for index in 0..<total {
            entities.append(sample(
                uuid: String(format: "cancel-%06d", index),
                type: hr,
                start: base.addingTimeInterval(Double(index % 13) * 60),
                observed: base.addingTimeInterval(Double(index))
            ))
        }
        try insert(entities, batchSize: 100, into: container)

        let staging = try temporaryStaging()
        let sibling = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: sibling) }
        try Data("other-task".utf8).write(to: sibling.appendingPathComponent("keep.bin"))
        let zip = staging.appendingPathComponent("cancelled.zip")
        let final = staging.appendingPathComponent("HealthExport_cancelled", isDirectory: true)

        var checks = 0
        XCTAssertThrowsError(try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr],
                seeds: [seed(hr)],
                boundary: base.addingTimeInterval(Double(total) + 1),
                payloadRoot: root.appendingPathComponent("payloads", isDirectory: true),
                batchSize: 37
            ),
            container: container,
            stagingRoot: staging,
            cancellationCheck: {
                checks += 1
                return checks >= 5
            }
        )) { error in
            XCTAssertTrue(error is CancellationError)
        }

        // 中途取消不能留下“看似成功”的 metadata；staging 由调用方统一清理。
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: ExportSnapshotLayout.metadataURL(in: staging).path
        ))
        ExportStaging.remove(staging: staging, zip: zip, finalPackage: final)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: sibling.appendingPathComponent("keep.bin").path),
            "清理只允许针对自身 staging，不能误删其他任务目录"
        )
    }

    func testSummaryUsesCountsLatestAndBoundedHistory() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        var entities: [SampleEntity] = []
        for index in 0..<50 {
            entities.append(sample(
                uuid: "hr-summary-\(index)",
                type: hr,
                start: base.addingTimeInterval(Double(index)),
                observed: base.addingTimeInterval(Double(index))
            ))
        }
        for index in 0..<25 {
            entities.append(sample(
                uuid: "step-summary-\(index)",
                type: steps,
                start: base.addingTimeInterval(100 + Double(index)),
                observed: base.addingTimeInterval(100 + Double(index))
            ))
        }
        try insert(entities, into: container)

        XCTAssertEqual(try DataSummary.sampleCount(container: container, isDemo: false), 75)
        let latest = try XCTUnwrap(DataSummary.latestSample(container: container, isDemo: false))
        XCTAssertEqual(latest.uuid, "step-summary-24")
        let counts = try DataSummary.typeCounts(
            container: container,
            isDemo: false,
            identifiers: [hr.identifier, steps.identifier]
        )
        XCTAssertEqual(counts[hr.identifier], 50)
        XCTAssertEqual(counts[steps.identifier], 25)
        XCTAssertEqual(try DataSummary.sampleCount(container: container, isDemo: true), 0)

        let context = ModelContext(container)
        for index in 0..<4 {
            context.insert(ExportHistoryEntity(
                exportID: "history-\(index)",
                datasetID: "dataset",
                kind: "full",
                parentExportID: nil,
                sequence: index,
                boundary: base,
                status: "partial",
                packageRelativePath: ""
            ))
        }
        try context.save()
        XCTAssertEqual(try DataSummary.recentHistory(container: container, isDemo: false, limit: 2).count, 2)
    }

    /// 真机回归：同 startDate 的样本若按随机 UUID/随机插入顺序落库，
    /// SwiftData 不保证同日期内按 UUID 返回；生产分页必须仍按 (startDate, uuid)
    /// 稳定输出，不能重复、逆序或遗漏。
    func testTiedStartDatesWithRandomizedUUIDInsertionOrderRemainStable() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        var entities: [SampleEntity] = []
        let dates = (0..<3).map { base.addingTimeInterval(Double($0) * 60) }
        for index in 0..<300 {
            entities.append(sample(
                uuid: UUID().uuidString,
                type: hr,
                start: dates[index % dates.count],
                observed: base.addingTimeInterval(Double(index))
            ))
        }
        // 随机插入顺序：rowid 顺序与 UUID 顺序无关，模拟真机历史数据。
        entities.shuffle()
        try insert(entities, batchSize: 100, into: container)

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr],
                seeds: [seed(hr)],
                boundary: base.addingTimeInterval(10_000),
                payloadRoot: root.appendingPathComponent("payloads", isDirectory: true),
                batchSize: 37
            ),
            container: container,
            stagingRoot: staging
        )
        let records = try sampleRecords(in: ExportSnapshotLayout.contentDirectory(in: staging))
        XCTAssertEqual(built.manifest.counts.samples, 300)
        XCTAssertEqual(records.count, 300)
        XCTAssertEqual(Set(records.map(\.uuid)).count, 300, "同 startDate 的分页不得重复或遗漏")
        for index in 1..<records.count {
            XCTAssertTrue(
                records[index - 1].startDate < records[index].startDate
                    || (records[index - 1].startDate == records[index].startDate
                        && records[index - 1].uuid < records[index].uuid),
                "导出顺序必须在 (startDate, uuid) 上严格递增"
            )
        }
    }


    /// 关系/删除/标注的字符串键不能用 keyset（SwiftData 的排序比较器与 SQL 谓词
    /// 不一致，真机会重复/漏行）。用 offset 后必须在多页下保持每行恰好一次。
    func testOffsetPagedRelationsDeletionsAnnotationsKeepEveryRow() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(10_000)

        var samples: [SampleEntity] = []
        for index in 0..<120 {
            samples.append(sample(
                uuid: "node-\(index)",
                type: hr,
                start: base.addingTimeInterval(Double(index) * 3),
                observed: base.addingTimeInterval(Double(index))
            ))
        }
        try insert(samples, into: container)

        let context = ModelContext(container)
        var pairs = Set<String>()
        for index in 0..<120 {
            let parent = "node-\(index)"
            let child = "node-\((index * 7 + 11) % 120)"
            pairs.insert("\(parent)|\(child)")
            context.insert(SampleRelationEntity(
                parentUUID: parent,
                childUUID: child,
                role: "r\(index)",
                typeIdentifier: "relation.test",
                isDemo: false
            ))
        }
        for index in 0..<120 {
            context.insert(DeletionEntity(
                uuid: "del-\(index)",
                typeIdentifier: hr.identifier,
                observedAt: base.addingTimeInterval(Double(index)),
                sequence: index % 4,
                isDemo: false
            ))
        }
        for index in 0..<120 {
            let created = base.addingTimeInterval(Double(index % 40) * 60)
            context.insert(AnnotationEntity(
                annotationID: UUID().uuidString,
                createdAt: created,
                occurredAt: created,
                kind: "event",
                title: "a\(index)",
                isDemo: false
            ))
        }
        try context.save()

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        _ = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr],
                seeds: [seed(hr)],
                boundary: boundary,
                payloadRoot: root.appendingPathComponent("payloads", isDirectory: true),
                batchSize: 37
            ),
            container: container,
            stagingRoot: staging
        )

        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        func decodeLines<T: Decodable>(_ type: T.Type, _ name: String) throws -> [T] {
            let data = try Data(contentsOf: content.appendingPathComponent(name))
            return try data.split(separator: 0x0A).filter { !$0.isEmpty }.map {
                try ExportJSON.decoder.decode(T.self, from: Data($0))
            }
        }

        let relations = try decodeLines(ExportRelationRecord.self, "relationships.jsonl")
        XCTAssertEqual(relations.count, pairs.count)
        XCTAssertEqual(
            Set(relations.map { "\($0.parentUUID)|\($0.childUUID)" }).count,
            pairs.count,
            "关系分页不得重复或漏行"
        )

        let deletions = try decodeLines(ExportDeletionRecord.self, "deletions.jsonl")
        XCTAssertEqual(deletions.count, 120)
        XCTAssertEqual(Set(deletions.map(\.uuid)).count, 120, "删除分页不得重复或漏行")

        let annotations = try decodeLines(ExportAnnotationRecord.self, "annotations.jsonl")
        XCTAssertEqual(annotations.count, 120)
        XCTAssertEqual(Set(annotations.map(\.annotationID)).count, 120, "标注分页不得重复或漏行")
    }

    func testSelfRatingsAndStatusJudgmentsExportSeparateFromSensorFactsAndRespectBoundary() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(3_600)
        let previous = base.addingTimeInterval(550)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)

        let factor = SubjectiveFactor(
            kind: .exerciseAndRecovery, note: "用户事后自行选择", occurredAt: base.addingTimeInterval(20)
        )
        var linked = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(10), occurredAt: base.addingTimeInterval(15),
            psychologicalStress: .moderate, physicalFatigue: .mild,
            factors: [factor], note: "用户自评备注，不是传感器事实", context: .backfill
        )
        let link = SubjectiveRatingJudgmentLink(
            recordKey: "j-1", asOf: base.addingTimeInterval(200),
            recordedAt: base.addingTimeInterval(300), status: .mildDeviation,
            policyVersion: "011s-joint-hr-hrv-v1", ruleFingerprint: "fp-1"
        )
        XCTAssertTrue(linked.applyEdit(at: base.addingTimeInterval(500)) { $0.judgmentLink = link })
        XCTAssertEqual(linked.updatedAt, base.addingTimeInterval(500))
        let unlinked = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(600), occurredAt: nil,
            psychologicalStress: .high, mentalFatigue: .extreme,
            factors: [SubjectiveFactor(kind: .unknown)], context: .spontaneous
        )
        let future = SubjectiveRatingRecord(
            createdAt: boundary.addingTimeInterval(10), occurredAt: nil,
            psychologicalStress: .mild
        )
        let demo = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(700), occurredAt: nil,
            psychologicalStress: .extreme, context: .dailyReview
        )
        try insert([
            SubjectiveRatingEntity(record: linked, isDemo: false),
            SubjectiveRatingEntity(record: unlinked, isDemo: false),
            SubjectiveRatingEntity(record: future, isDemo: false),
            SubjectiveRatingEntity(record: demo, isDemo: true),
        ], into: container)

        let j1 = PhoneStatusHistoryEntity(
            recordKey: "j-1", isDemo: false, asOf: base.addingTimeInterval(200),
            recordedAt: base.addingTimeInterval(300), statusRaw: "mildDeviation",
            policyVersion: "011s-joint-hr-hrv-v1", ruleFingerprint: "fp-1"
        )
        let j2 = PhoneStatusHistoryEntity(
            recordKey: "j-2", isDemo: false, asOf: base.addingTimeInterval(800),
            recordedAt: base.addingTimeInterval(900), statusRaw: "obviousDeviation",
            policyVersion: "011s-joint-hr-hrv-v1", ruleFingerprint: "fp-2"
        )
        let jFuture = PhoneStatusHistoryEntity(
            recordKey: "j-future", isDemo: false, asOf: boundary.addingTimeInterval(20),
            recordedAt: base.addingTimeInterval(100), statusRaw: "similar",
            policyVersion: "p", ruleFingerprint: "fp"
        )
        let jLate = PhoneStatusHistoryEntity(
            recordKey: "j-late", isDemo: false, asOf: base.addingTimeInterval(100),
            recordedAt: boundary.addingTimeInterval(20), statusRaw: "similar",
            policyVersion: "p", ruleFingerprint: "fp"
        )
        let jDemo = PhoneStatusHistoryEntity(
            recordKey: "j-demo", isDemo: true, asOf: base.addingTimeInterval(100),
            recordedAt: base.addingTimeInterval(100), statusRaw: "similar",
            policyVersion: "p", ruleFingerprint: "fp"
        )
        try insert([j1, j2, jFuture, jLate, jDemo], into: container)

        let raw = sample(uuid: "hr-original", type: hr, start: base, observed: base.addingTimeInterval(10))
        try insert([raw], into: container)

        func decode<T: Decodable>(_ type: T.Type, _ content: URL, _ name: String) throws -> [T] {
            let data = try Data(contentsOf: content.appendingPathComponent(name))
            return try data.split(separator: 0x0A).filter { !$0.isEmpty }.map {
                try ExportJSON.decoder.decode(T.self, from: Data($0))
            }
        }

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr], seeds: [seed(hr)], boundary: boundary,
                payloadRoot: payloadRoot
            ), container: container, stagingRoot: staging
        )
        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        let ratings = try decode(ExportSelfRatingRecord.self, content, "self_ratings.jsonl")
        XCTAssertEqual(ratings.count, 2)
        XCTAssertEqual(built.manifest.counts.selfRatings, 2)
        XCTAssertEqual(ratings.map(\.recordClass), ["userSelfRating", "userSelfRating"])
        XCTAssertEqual(ratings.map(\.record.id), [linked.id, unlinked.id])
        let exportedLinked = try XCTUnwrap(ratings.first?.record)
        XCTAssertEqual(exportedLinked.judgmentLink, link)
        XCTAssertEqual(exportedLinked.factors.map(\.kind), [.exerciseAndRecovery])
        XCTAssertEqual(exportedLinked.factors.first?.note, "用户事后自行选择")
        XCTAssertEqual(exportedLinked.note, "用户自评备注，不是传感器事实")
        XCTAssertEqual(exportedLinked.changes.map(\.kind), [.created, .edited])
        XCTAssertEqual(exportedLinked.changes.first?.after.judgmentLink, nil)
        XCTAssertEqual(exportedLinked.changes.last?.after.judgmentLink, link)
        XCTAssertNil(ratings.last?.record.judgmentLink)
        XCTAssertNil(ratings.last?.record.occurredAt, "未知时间必须保留为未知")
        XCTAssertEqual(ratings.last?.record.factors.map(\.kind), [.unknown])

        let judgments = try decode(ExportStatusJudgmentRecord.self, content, "status_judgments.jsonl")
        XCTAssertEqual(judgments.map(\.recordKey), ["j-1", "j-2"])
        XCTAssertEqual(judgments.map(\.recordClass), ["recordedStatusJudgment", "recordedStatusJudgment"])
        XCTAssertEqual(judgments.map(\.status), ["mildDeviation", "obviousDeviation"])
        XCTAssertEqual(judgments.map(\.statusDisplayName), ["轻微偏离", "明显偏离"])
        XCTAssertEqual(judgments.first?.asOf, j1.asOf)
        XCTAssertEqual(judgments.first?.recordedAt, j1.recordedAt)
        XCTAssertEqual(judgments.first?.policyVersion, "011s-joint-hr-hrv-v1")
        XCTAssertEqual(judgments.first?.ruleFingerprint, "fp-1")
        XCTAssertEqual(built.manifest.counts.statusJudgments, 2)
        try assertManifestFiles(built.manifest, content: content)

        // 同一包中原始事实仍是独立文件，且导出不改写任何传感器行或判断行。
        XCTAssertEqual(try sampleRecords(in: content).map(\.uuid), ["hr-original"])
        XCTAssertEqual(built.manifest.counts.samples, 1)
        let ratingText = try String(contentsOf: content.appendingPathComponent("self_ratings.jsonl"), encoding: .utf8)
        XCTAssertFalse(ratingText.contains("typeIdentifier"))
        let diagnostics = try String(contentsOf: content.appendingPathComponent("diagnostics.json"), encoding: .utf8)
        XCTAssertFalse(diagnostics.contains("selfRatingsUnavailable"))
        XCTAssertFalse(diagnostics.contains("statusJudgmentsUnavailable"))
        let check = ModelContext(container)
        let storedSample = try XCTUnwrap(try check.fetch(FetchDescriptor<SampleEntity>()).first)
        XCTAssertEqual(storedSample.rawValue, 60)
        XCTAssertEqual(storedSample.observedAt, base.addingTimeInterval(10))
        let storedJudgment = try XCTUnwrap(try check.fetch(FetchDescriptor<PhoneStatusHistoryEntity>()).first { $0.recordKey == "j-1" })
        XCTAssertEqual(storedJudgment.statusRaw, "mildDeviation")
        XCTAssertEqual(storedJudgment.policyVersion, "011s-joint-hr-hrv-v1")
        XCTAssertEqual(storedJudgment.ruleFingerprint, "fp-1")

        // 增量包只补上次边界后的用户自评编辑/新自评与新增判断，不重新推算或改写原始事实。
        let incrementalStaging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: incrementalStaging) }
        let incremental = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr], seeds: [seed(hr)], kind: .incremental,
                previousBoundary: previous, boundary: boundary, payloadRoot: payloadRoot,
                parentExportID: "parent-export", sequence: 2
            ), container: container, stagingRoot: incrementalStaging
        )
        let incrementalContent = ExportSnapshotLayout.contentDirectory(in: incrementalStaging)
        let incrementalRatings = try decode(ExportSelfRatingRecord.self, incrementalContent, "self_ratings.jsonl")
        let incrementalJudgments = try decode(ExportStatusJudgmentRecord.self, incrementalContent, "status_judgments.jsonl")
        XCTAssertEqual(incrementalRatings.map(\.record.id), [unlinked.id])
        XCTAssertEqual(incrementalJudgments.map(\.recordKey), ["j-2"])
        XCTAssertEqual(incremental.manifest.counts.selfRatings, 1)
        XCTAssertEqual(incremental.manifest.counts.statusJudgments, 1)
    }


    func testSleepAnswersExportSeparatelyFromRatingsWithoutBoundaryLeak() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(3_600)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        let first = SubjectiveSleepAnswer(
            promptID: "scheduled-1", context: .scheduledPrompt,
            reminderAt: base.addingTimeInterval(100), answeredAt: base.addingTimeInterval(200)
        )
        let second = SubjectiveSleepAnswer(
            promptID: "deviation-1", context: .deviationPrompt,
            reminderAt: base.addingTimeInterval(300), answeredAt: base.addingTimeInterval(400)
        )
        let future = SubjectiveSleepAnswer(
            promptID: "scheduled-future", context: .scheduledPrompt,
            reminderAt: boundary.addingTimeInterval(-30), answeredAt: boundary.addingTimeInterval(5)
        )
        let later = SubjectiveSleepAnswer(
            promptID: "scheduled-later", context: .scheduledPrompt,
            reminderAt: boundary.addingTimeInterval(250), answeredAt: boundary.addingTimeInterval(300)
        )
        let demo = SubjectiveSleepAnswer(
            promptID: "scheduled-demo", context: .scheduledPrompt,
            reminderAt: base.addingTimeInterval(100), answeredAt: base.addingTimeInterval(200)
        )
        try insert([
            SubjectiveSleepAnswerEntity(answer: first, isDemo: false),
            SubjectiveSleepAnswerEntity(answer: second, isDemo: false),
            SubjectiveSleepAnswerEntity(answer: future, isDemo: false),
            SubjectiveSleepAnswerEntity(answer: later, isDemo: false),
            SubjectiveSleepAnswerEntity(answer: demo, isDemo: true),
        ], into: container)

        func decode<T: Decodable>(_ type: T.Type, _ content: URL, _ name: String) throws -> [T] {
            let data = try Data(contentsOf: content.appendingPathComponent(name))
            return try data.split(separator: 0x0A).filter { !$0.isEmpty }.map {
                try ExportJSON.decoder.decode(T.self, from: Data($0))
            }
        }

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(included: [hr], seeds: [seed(hr)], boundary: boundary, payloadRoot: payloadRoot),
            container: container, stagingRoot: staging
        )
        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        let answers = try decode(ExportSleepAnswerRecord.self, content, "sleep_answers.jsonl")
        XCTAssertEqual(answers.map(\.record.id), [first.id, second.id])
        XCTAssertEqual(answers.map(\.recordClass), ["userSleepAtReminder", "userSleepAtReminder"])
        XCTAssertEqual(answers.first?.record.reminderAt, first.reminderAt)
        XCTAssertEqual(answers.first?.record.answeredAt, first.answeredAt)
        XCTAssertEqual(answers.first?.record.context, .scheduledPrompt)
        XCTAssertEqual(answers.last?.record.context, .deviationPrompt)
        XCTAssertEqual(built.manifest.counts.sleepAnswers, 2)
        XCTAssertEqual(built.manifest.counts.selfRatings, 0, "睡眠回答不得计入五档自评")
        XCTAssertTrue(built.manifest.files.contains { $0.path == "sleep_answers.jsonl" })
        XCTAssertEqual(try decode(ExportSelfRatingRecord.self, content, "self_ratings.jsonl").count, 0)
        try assertManifestFiles(built.manifest, content: content)

        let incrementalStaging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: incrementalStaging) }
        let incremental = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr], seeds: [seed(hr)], kind: .incremental,
                previousBoundary: boundary, boundary: boundary.addingTimeInterval(600),
                payloadRoot: payloadRoot, parentExportID: "parent-export", sequence: 2
            ), container: container, stagingRoot: incrementalStaging
        )
        let incrementalContent = ExportSnapshotLayout.contentDirectory(in: incrementalStaging)
        let laterAnswers = try decode(ExportSleepAnswerRecord.self, incrementalContent, "sleep_answers.jsonl")
        XCTAssertEqual(laterAnswers.map(\.record.id), [future.id, later.id], "增量含上次边界后新回答的 future 与 later，绝不含已导出的两条")
        XCTAssertEqual(incremental.manifest.counts.sleepAnswers, 2)
        try assertManifestFiles(incremental.manifest, content: incrementalContent)
    }

    func testSelfRatingReadFailureMarksPartialAndKeepsManifestCountsAndHashesMatched() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(3_600)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        let good = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(10), occurredAt: nil,
            psychologicalStress: .mild, note: "完整可读取的一行"
        )
        let bad = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(20), occurredAt: nil,
            psychologicalStress: .high, note: "损坏载荷"
        )
        try insert([
            SubjectiveRatingEntity(record: good, isDemo: false),
            SubjectiveRatingEntity(record: bad, isDemo: false),
        ], into: container)
        let context = ModelContext(container)
        let badEntity = try XCTUnwrap(try context.fetch(FetchDescriptor<SubjectiveRatingEntity>())
            .first { $0.ratingID == bad.id.uuidString })
        badEntity.payloadJSON = Data("{not-valid-json".utf8)
        try context.save()

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr], seeds: [seed(hr)], boundary: boundary, payloadRoot: payloadRoot
            ), container: container, stagingRoot: staging
        )
        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        XCTAssertEqual(built.manifest.status, .partial)
        XCTAssertTrue(built.manifest.statusReasons.contains { $0.contains("用户自评未能完整读取") })
        XCTAssertEqual(built.manifest.counts.selfRatings, 1)
        let ratingData = try Data(contentsOf: content.appendingPathComponent("self_ratings.jsonl"))
        let rows = String(decoding: ratingData, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(rows.count, 1, "中断前已写完的行可以保留，但必须与 manifest 计数一致")
        let exported = try ExportJSON.decoder.decode(ExportSelfRatingRecord.self, from: Data(rows[0].utf8))
        XCTAssertEqual(exported.record.id, good.id)
        let ratingFile = try XCTUnwrap(built.manifest.files.first { $0.path == "self_ratings.jsonl" })
        XCTAssertEqual(ratingFile.recordCount, 1)
        XCTAssertEqual(ratingFile.bytes, ratingData.count)
        let diagnostics = try String(contentsOf: content.appendingPathComponent("diagnostics.json"), encoding: .utf8)
        XCTAssertTrue(diagnostics.contains("selfRatingsUnavailable"))
        try assertManifestFiles(built.manifest, content: content)
    }

    func testLegacyManifestWithoutSelfRatingCountKeysDecodesAsUnknownZeroCompatibleNil() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(3_600)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr], seeds: [seed(hr)], boundary: boundary, payloadRoot: payloadRoot
            ), container: container, stagingRoot: staging
        )
        let encoded = try ExportJSON.makeEncoder(pretty: true).encode(built.manifest)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var counts = try XCTUnwrap(object["counts"] as? [String: Any])
        XCTAssertNotNil(counts["selfRatings"])
        XCTAssertNotNil(counts["statusJudgments"])
        counts.removeValue(forKey: "selfRatings")
        counts.removeValue(forKey: "statusJudgments")
        object["counts"] = counts
        let legacyData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let legacy = try ExportJSON.decoder.decode(ExportManifest.self, from: legacyData)
        XCTAssertNil(legacy.counts.selfRatings, "旧 manifest 缺计数不能冒充已知的 0")
        XCTAssertNil(legacy.counts.statusJudgments)
        XCTAssertEqual(legacy.exportID, built.manifest.exportID)
        XCTAssertEqual(legacy.counts.samples, built.manifest.counts.samples)
    }

    /// 011q-11：导出从持久化记录写出具体提醒关联；未知/旧记录保持 nil，不拿作答时间或催评时间填空。
    func testReminderTraceExportKeepsRecordedTraceAndDoesNotBackfillUnknownOrLegacy() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(3_600)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)
        let reminderAt = base.addingTimeInterval(100)
        let answeredAt = base.addingTimeInterval(200)
        let tracedRating = SubjectiveRatingRecord(
            createdAt: answeredAt, occurredAt: nil, psychologicalStress: .mild,
            note: "traced-rating", context: .deviationPrompt,
            promptEventID: "evt-traced", promptIntentID: "intent-traced",
            originalReminderAt: reminderAt
        )
        let legacyRating = SubjectiveRatingRecord(
            createdAt: base.addingTimeInterval(300), occurredAt: nil, psychologicalStress: .moderate,
            note: "legacy-rating", context: .spontaneous
        )
        let tracedSleep = SubjectiveSleepAnswer(
            promptID: "sleep-traced", context: .deviationPrompt,
            reminderAt: reminderAt, answeredAt: answeredAt,
            promptEventID: "evt-traced", promptIntentID: "intent-traced"
        )
        let unknownSleep = SubjectiveSleepAnswer(
            id: UUID(), promptID: "sleep-unknown", context: .deviationPrompt,
            reminderAt: nil, answeredAt: base.addingTimeInterval(400)
        )
        try insert([
            SubjectiveRatingEntity(record: tracedRating, isDemo: false),
            SubjectiveRatingEntity(record: legacyRating, isDemo: false)
        ], into: container)
        try insert([
            SubjectiveSleepAnswerEntity(answer: tracedSleep, isDemo: false),
            SubjectiveSleepAnswerEntity(answer: unknownSleep, isDemo: false)
        ], into: container)
        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        _ = try ExportSnapshotBuilder.build(
            plan: plan(included: [hr], seeds: [seed(hr)], boundary: boundary, payloadRoot: payloadRoot),
            container: container, stagingRoot: staging
        )
        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        func objects(_ name: String) throws -> [[String: Any]] {
            let data = try Data(contentsOf: content.appendingPathComponent(name))
            return try data.split(separator: 0x0A).filter { !$0.isEmpty }.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            }
        }
        let ratingObjects = try objects("self_ratings.jsonl")
        let tracedRatingJSON = try XCTUnwrap(ratingObjects.first {
            ($0["record"] as? [String: Any])?["promptEventID"] as? String == "evt-traced"
        }?["record"] as? [String: Any])
        XCTAssertEqual(tracedRatingJSON["promptEventID"] as? String, "evt-traced")
        XCTAssertEqual(tracedRatingJSON["promptIntentID"] as? String, "intent-traced")
        XCTAssertNotNil(tracedRatingJSON["originalReminderAt"])
        let legacyJSON = try XCTUnwrap(ratingObjects.first {
            ($0["record"] as? [String: Any])?["note"] as? String == "legacy-rating"
        }?["record"] as? [String: Any])
        for key in ["promptEventID", "promptIntentID", "originalReminderAt"] {
            XCTAssertTrue(legacyJSON[key] == nil || legacyJSON[key] is NSNull, "旧记录 \(key) 不得补造")
        }
        let sleepObjects = try objects("sleep_answers.jsonl")
        let unknownSleepJSON = try XCTUnwrap(sleepObjects.first {
            ($0["record"] as? [String: Any])?["promptID"] as? String == "sleep-unknown"
        }?["record"] as? [String: Any])
        for key in ["reminderAt", "originalReminderAt", "promptEventID", "promptIntentID"] {
            XCTAssertTrue(unknownSleepJSON[key] == nil || unknownSleepJSON[key] is NSNull, "未知睡眠原提醒 \(key) 不得用作答时间或催评时间填空")
        }
        let sleepLines = try String(contentsOf: content.appendingPathComponent("sleep_answers.jsonl"), encoding: .utf8).split(separator: "\n").map(String.init)
        func sleepRecord(_ needle: String) throws -> ExportSleepAnswerRecord {
            let line = try XCTUnwrap(sleepLines.first { $0.contains(needle) })
            return try ExportJSON.decoder.decode(ExportSleepAnswerRecord.self, from: Data(line.utf8))
        }
        let exportedSleep = try sleepRecord("sleep-traced")
        XCTAssertEqual(exportedSleep.record.originalReminderAt, reminderAt)
        XCTAssertEqual(exportedSleep.record.reminderAt, reminderAt)
        XCTAssertEqual(exportedSleep.record.promptEventID, "evt-traced")
        XCTAssertEqual(exportedSleep.record.promptIntentID, "intent-traced")
        XCTAssertEqual(exportedSleep.record.answeredAt, answeredAt)
        let exportedUnknown = try sleepRecord("sleep-unknown")
        XCTAssertNil(exportedUnknown.record.originalReminderAt)
        XCTAssertNil(exportedUnknown.record.reminderAt)
        XCTAssertNil(exportedUnknown.record.promptEventID)
        XCTAssertNil(exportedUnknown.record.promptIntentID)
        XCTAssertEqual(exportedUnknown.record.answeredAt, base.addingTimeInterval(400))
        let exportedRatings = try ExportJSON.decoder.decode([ExportSelfRatingRecord].self, from: {
            let data = try Data(contentsOf: content.appendingPathComponent("self_ratings.jsonl"))
            return try Data(("[" + String(decoding: data, as: UTF8.self).split(separator: "\n").joined(separator: ",") + "]").utf8)
        }())
        let decodedTraced = try XCTUnwrap(exportedRatings.first { $0.record.id == tracedRating.id })
        XCTAssertEqual(decodedTraced.record.promptEventID, "evt-traced")
        XCTAssertEqual(decodedTraced.record.promptIntentID, "intent-traced")
        XCTAssertEqual(decodedTraced.record.originalReminderAt, reminderAt)
        XCTAssertEqual(decodedTraced.record.createdAt, answeredAt)
        let decodedLegacy = try XCTUnwrap(exportedRatings.first { $0.record.id == legacyRating.id })
        XCTAssertNil(decodedLegacy.record.promptEventID)
        XCTAssertNil(decodedLegacy.record.promptIntentID)
        XCTAssertNil(decodedLegacy.record.originalReminderAt)
    }

    /// 011q-10：导出透传持久化的评估来源与日志字段；旧行不补造来源，失败/取消/超时行不被丢弃，计数与增量边界保持。
    func testStatusJudgmentExportCarriesJournalProvenanceForRealtimeAndNonCompletedOutcomes() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }
        let boundary = base.addingTimeInterval(3_600)
        let previous = base.addingTimeInterval(350)
        let payloadRoot = root.appendingPathComponent("payloads", isDirectory: true)

        let evalCompleted = base.addingTimeInterval(100)
        let doneCompleted = base.addingTimeInterval(130)
        let cutoffCompleted = base.addingTimeInterval(90)
        let observation = PhoneStatusNotificationObservation(
            authorization: "authorized",
            suppressionReasons: [],
            suppressionCount: 0,
            submittedCount: 1,
            failedCount: 0,
            pendingRetryCount: 0,
            errorSummary: nil,
            systemExecutionState: "unknown",
            deliveryState: "unknown"
        )
        let completedPayload = PhoneStatusEvaluationJournalPayload(
            outcome: .completed,
            evaluatedAt: evalCompleted,
            completedAt: doneCompleted,
            evidenceCutoff: cutoffCompleted,
            evidenceCount: 12,
            episodeEventID: "episode-completed",
            basisFingerprint: "basis-completed",
            usedSnapshot: false,
            notification: observation,
            errorSummary: nil
        )
        let completed = PhoneStatusHistoryEntity(
            recordKey: "realtime-completed", isDemo: false,
            asOf: cutoffCompleted, recordedAt: doneCompleted,
            statusRaw: DeviationStatus.mildDeviation.rawValue,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.realtimeAssessment.rawValue,
            journalPayload: try HealthSyncJSON.encode(completedPayload)
        )

        let evalFailed = base.addingTimeInterval(200)
        let failed = PhoneStatusHistoryEntity(
            recordKey: "realtime-failed", isDemo: false,
            asOf: evalFailed, recordedAt: evalFailed.addingTimeInterval(10),
            statusRaw: PhoneStatusEvaluationJournal.unavailableStatusRaw,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.realtimeAssessment.rawValue,
            journalPayload: try HealthSyncJSON.encode(PhoneStatusEvaluationJournalPayload(
                outcome: .failed,
                evaluatedAt: evalFailed,
                completedAt: evalFailed.addingTimeInterval(10),
                errorSummary: "evaluation failed"
            ))
        )

        let evalCancelled = base.addingTimeInterval(300)
        let cancelled = PhoneStatusHistoryEntity(
            recordKey: "realtime-cancelled", isDemo: false,
            asOf: evalCancelled, recordedAt: evalCancelled.addingTimeInterval(5),
            statusRaw: PhoneStatusEvaluationJournal.unavailableStatusRaw,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.realtimeAssessment.rawValue,
            journalPayload: try HealthSyncJSON.encode(PhoneStatusEvaluationJournalPayload(
                outcome: .cancelled,
                evaluatedAt: evalCancelled,
                errorSummary: "evaluation cancelled"
            ))
        )

        let evalTimedOut = base.addingTimeInterval(400)
        let timedOut = PhoneStatusHistoryEntity(
            recordKey: "realtime-timed-out", isDemo: false,
            asOf: evalTimedOut, recordedAt: evalTimedOut.addingTimeInterval(30),
            statusRaw: PhoneStatusEvaluationJournal.unavailableStatusRaw,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.realtimeAssessment.rawValue,
            journalPayload: try HealthSyncJSON.encode(PhoneStatusEvaluationJournalPayload(
                outcome: .timedOut,
                evaluatedAt: evalTimedOut,
                completedAt: evalTimedOut.addingTimeInterval(30),
                errorSummary: "evaluation timed out"
            ))
        )

        let evalSnapshot = base.addingTimeInterval(500)
        let snapshot = PhoneStatusHistoryEntity(
            recordKey: "snapshot-recompute", isDemo: false,
            asOf: evalSnapshot, recordedAt: evalSnapshot.addingTimeInterval(10),
            statusRaw: DeviationStatus.similar.rawValue,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.snapshotRecompute.rawValue,
            journalPayload: try HealthSyncJSON.encode(PhoneStatusEvaluationJournalPayload(
                outcome: .completed,
                evaluatedAt: evalSnapshot,
                completedAt: evalSnapshot.addingTimeInterval(10),
                evidenceCutoff: evalSnapshot,
                evidenceCount: 3,
                basisFingerprint: "basis-recompute",
                usedSnapshot: true
            ))
        )

        let legacyAsOf = base.addingTimeInterval(600)
        let legacyRecordedAt = base.addingTimeInterval(620)
        let legacy = PhoneStatusHistoryEntity(
            recordKey: "legacy-time-only", isDemo: false,
            asOf: legacyAsOf, recordedAt: legacyRecordedAt,
            statusRaw: "obviousDeviation",
            policyVersion: "legacy-policy", ruleFingerprint: "legacy-rule"
        )

        // 边界之后与演示数据都不应进入导出计数。
        let future = PhoneStatusHistoryEntity(
            recordKey: "future-failed", isDemo: false,
            asOf: boundary.addingTimeInterval(5), recordedAt: boundary.addingTimeInterval(10),
            statusRaw: PhoneStatusEvaluationJournal.unavailableStatusRaw,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.realtimeAssessment.rawValue,
            journalPayload: try HealthSyncJSON.encode(PhoneStatusEvaluationJournalPayload(
                outcome: .failed, evaluatedAt: boundary.addingTimeInterval(5)
            ))
        )
        let demo = PhoneStatusHistoryEntity(
            recordKey: "demo-failed", isDemo: true,
            asOf: base.addingTimeInterval(10), recordedAt: base.addingTimeInterval(20),
            statusRaw: PhoneStatusEvaluationJournal.unavailableStatusRaw,
            policyVersion: "policy-v2", ruleFingerprint: "rule-v2",
            sourceRaw: PhoneStatusHistorySource.realtimeAssessment.rawValue,
            journalPayload: try HealthSyncJSON.encode(PhoneStatusEvaluationJournalPayload(
                outcome: .failed, evaluatedAt: base.addingTimeInterval(10)
            ))
        )
        try insert([completed, failed, cancelled, timedOut, snapshot, legacy, future, demo], into: container)

        func statusRecords(in content: URL) throws -> [ExportStatusJudgmentRecord] {
            let data = try Data(contentsOf: content.appendingPathComponent("status_judgments.jsonl"))
            return try data.split(separator: 0x0A).filter { !$0.isEmpty }.map {
                try ExportJSON.decoder.decode(ExportStatusJudgmentRecord.self, from: Data($0))
            }
        }
        func statusJSONObjects(in content: URL) throws -> [[String: Any]] {
            let data = try Data(contentsOf: content.appendingPathComponent("status_judgments.jsonl"))
            return try data.split(separator: 0x0A).filter { !$0.isEmpty }.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            }
        }

        let staging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        let built = try ExportSnapshotBuilder.build(
            plan: plan(included: [hr], seeds: [seed(hr)], boundary: boundary, payloadRoot: payloadRoot),
            container: container, stagingRoot: staging
        )
        let content = ExportSnapshotLayout.contentDirectory(in: staging)
        let records = try statusRecords(in: content)
        XCTAssertEqual(records.map(\.recordKey), [
            "realtime-completed", "realtime-failed", "realtime-cancelled",
            "realtime-timed-out", "snapshot-recompute", "legacy-time-only"
        ])
        XCTAssertEqual(records.count, 6)
        XCTAssertEqual(built.manifest.counts.statusJudgments, 6)
        try assertManifestFiles(built.manifest, content: content)

        // 1) 实时完成：全部日志字段往返，通知未观测的送达状态不被改写成已送达。
        let exportedCompleted = try XCTUnwrap(records.first { $0.recordKey == "realtime-completed" })
        XCTAssertEqual(exportedCompleted.source, "realtime_assessment")
        XCTAssertEqual(exportedCompleted.outcome, "completed")
        XCTAssertEqual(exportedCompleted.status, DeviationStatus.mildDeviation.rawValue)
        XCTAssertEqual(exportedCompleted.statusDisplayName, DeviationStatus.mildDeviation.displayName)
        XCTAssertEqual(exportedCompleted.asOf, cutoffCompleted)
        XCTAssertEqual(exportedCompleted.recordedAt, doneCompleted)
        XCTAssertEqual(exportedCompleted.evaluatedAt, evalCompleted)
        XCTAssertEqual(exportedCompleted.completedAt, doneCompleted)
        XCTAssertEqual(exportedCompleted.evidenceCutoff, cutoffCompleted)
        XCTAssertEqual(exportedCompleted.evidenceCount, 12)
        XCTAssertEqual(exportedCompleted.episodeEventID, "episode-completed")
        XCTAssertEqual(exportedCompleted.basisFingerprint, "basis-completed")
        XCTAssertEqual(exportedCompleted.usedSnapshot, false)
        XCTAssertNil(exportedCompleted.errorSummary)
        XCTAssertEqual(exportedCompleted.notification, observation)
        XCTAssertEqual(exportedCompleted.notification?.deliveryState, "unknown")
        XCTAssertEqual(exportedCompleted.notification?.submittedCount, 1)
        XCTAssertEqual(exportedCompleted.notification?.suppressionCount, 0)
        let completedRaw = try XCTUnwrap(try statusJSONObjects(in: content).first { ($0["recordKey"] as? String) == "realtime-completed" })
        XCTAssertEqual(completedRaw["usedSnapshot"] as? Bool, false, "已记录的 false 不能被当成 nil 省略")
        XCTAssertNotNil(completedRaw["notification"], "通知观察必须随记录导出")

        // 2) 实时失败/取消/超时：没有有效判定状态但仍是已记录的处理结果，带日志字段导出。
        let exportedFailed = try XCTUnwrap(records.first { $0.recordKey == "realtime-failed" })
        XCTAssertEqual(exportedFailed.source, "realtime_assessment")
        XCTAssertEqual(exportedFailed.outcome, "failed")
        XCTAssertEqual(exportedFailed.status, "unavailable")
        XCTAssertEqual(exportedFailed.statusDisplayName, "无判定（失败）")
        XCTAssertEqual(exportedFailed.evaluatedAt, evalFailed)
        XCTAssertEqual(exportedFailed.completedAt, evalFailed.addingTimeInterval(10))
        XCTAssertEqual(exportedFailed.errorSummary, "evaluation failed")
        XCTAssertNil(exportedFailed.evidenceCutoff)
        XCTAssertNil(exportedFailed.evidenceCount)
        XCTAssertNil(exportedFailed.basisFingerprint)
        XCTAssertNil(exportedFailed.usedSnapshot)
        XCTAssertNil(exportedFailed.notification)

        let exportedCancelled = try XCTUnwrap(records.first { $0.recordKey == "realtime-cancelled" })
        XCTAssertEqual(exportedCancelled.source, "realtime_assessment")
        XCTAssertEqual(exportedCancelled.outcome, "cancelled")
        XCTAssertEqual(exportedCancelled.status, "unavailable")
        XCTAssertEqual(exportedCancelled.statusDisplayName, "无判定（已取消）")
        XCTAssertEqual(exportedCancelled.evaluatedAt, evalCancelled)
        XCTAssertNil(exportedCancelled.completedAt)
        XCTAssertEqual(exportedCancelled.errorSummary, "evaluation cancelled")

        let exportedTimedOut = try XCTUnwrap(records.first { $0.recordKey == "realtime-timed-out" })
        XCTAssertEqual(exportedTimedOut.source, "realtime_assessment")
        XCTAssertEqual(exportedTimedOut.outcome, "timed_out")
        XCTAssertEqual(exportedTimedOut.status, "unavailable")
        XCTAssertEqual(exportedTimedOut.statusDisplayName, "无判定（超时）")
        XCTAssertEqual(exportedTimedOut.evaluatedAt, evalTimedOut)
        XCTAssertEqual(exportedTimedOut.completedAt, evalTimedOut.addingTimeInterval(30))
        XCTAssertEqual(exportedTimedOut.errorSummary, "evaluation timed out")

        // 3) 事后快照复算带来源与日志，但来源不是 realtime_assessment。
        let exportedSnapshot = try XCTUnwrap(records.first { $0.recordKey == "snapshot-recompute" })
        XCTAssertEqual(exportedSnapshot.source, "snapshot_recompute")
        XCTAssertNotEqual(exportedSnapshot.source, "realtime_assessment")
        XCTAssertEqual(exportedSnapshot.outcome, "completed")
        XCTAssertEqual(exportedSnapshot.status, DeviationStatus.similar.rawValue)
        XCTAssertEqual(exportedSnapshot.statusDisplayName, DeviationStatus.similar.displayName)
        XCTAssertEqual(exportedSnapshot.usedSnapshot, true)
        XCTAssertEqual(exportedSnapshot.evidenceCount, 3)
        XCTAssertEqual(exportedSnapshot.basisFingerprint, "basis-recompute")
        XCTAssertEqual(exportedSnapshot.evaluatedAt, evalSnapshot)
        XCTAssertEqual(exportedSnapshot.completedAt, evalSnapshot.addingTimeInterval(10))

        // 4) 旧行（无日志载荷）：不伪造 source/outcome 或其他日志字段，旧字段与显示名保持原样。
        let exportedLegacy = try XCTUnwrap(records.first { $0.recordKey == "legacy-time-only" })
        XCTAssertEqual(exportedLegacy, ExportStatusJudgmentRecord(
            recordKey: "legacy-time-only", asOf: legacyAsOf, recordedAt: legacyRecordedAt,
            status: "obviousDeviation", statusDisplayName: DeviationStatus.obviousDeviation.displayName,
            policyVersion: "legacy-policy", ruleFingerprint: "legacy-rule"
        ))
        let legacyRaw = try XCTUnwrap(try statusJSONObjects(in: content).first { ($0["recordKey"] as? String) == "legacy-time-only" })
        for key in [
            "source", "outcome", "evaluatedAt", "completedAt", "evidenceCutoff", "evidenceCount",
            "episodeEventID", "basisFingerprint", "usedSnapshot", "errorSummary", "notification"
        ] {
            XCTAssertTrue(legacyRaw[key] == nil || legacyRaw[key] is NSNull, "旧行不得补造或写空值字段 \(key)")
        }

        // 5) 增量按 recordedAt 边界仍包含失败/超时/复算与旧行，计数一致。
        let incrementalStaging = try temporaryStaging()
        defer { try? FileManager.default.removeItem(at: incrementalStaging) }
        let incremental = try ExportSnapshotBuilder.build(
            plan: plan(
                included: [hr], seeds: [seed(hr)], kind: .incremental,
                previousBoundary: previous, boundary: boundary, payloadRoot: payloadRoot,
                parentExportID: "parent-export", sequence: 2
            ), container: container, stagingRoot: incrementalStaging
        )
        let incrementalContent = ExportSnapshotLayout.contentDirectory(in: incrementalStaging)
        let incrementalRecords = try statusRecords(in: incrementalContent)
        XCTAssertEqual(incrementalRecords.map(\.recordKey), [
            "realtime-timed-out", "snapshot-recompute", "legacy-time-only"
        ])
        XCTAssertEqual(incremental.manifest.counts.statusJudgments, 3)
        XCTAssertEqual(incrementalRecords.count, 3)
        XCTAssertEqual(incrementalRecords.first?.outcome, "timed_out")
        XCTAssertEqual(incrementalRecords.first?.status, "unavailable")
        try assertManifestFiles(incremental.manifest, content: incrementalContent)
    }
}
