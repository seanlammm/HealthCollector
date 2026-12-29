import Foundation
import HealthSyncCore
import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class WatchBatchImporterTests: XCTestCase {
    private let deviceID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "WatchBatchImporterTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
    }

    private func sample(
        id: String = UUID().uuidString,
        type: String = "HKQuantityTypeIdentifierHeartRate",
        value: Double = 72,
        start: Date? = nil
    ) -> WatchSampleDTO {
        let start = start ?? base
        return WatchSampleDTO(
            id: id,
            typeIdentifier: type,
            family: "quantity",
            valueKind: "discrete",
            startDate: start,
            endDate: start.addingTimeInterval(5),
            rawValue: value,
            rawUnit: "count/min",
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            sourceRevisionProductType: "Watch",
            deviceModel: "Watch7,1"
        )
    }

    private func batch(
        sequence: Int = 1,
        samples: [WatchSampleDTO] = [],
        deletions: [WatchDeletionDTO] = []
    ) throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: base,
            rangeStart: base.addingTimeInterval(-3600),
            rangeEnd: base.addingTimeInterval(3600),
            samples: samples,
            deletions: deletions
        )
    }

    private func sampleCount(_ container: ModelContainer) throws -> Int {
        try container.mainContext.fetchCount(FetchDescriptor<SampleEntity>())
    }

    func testImportThenReimportDoesNotDuplicate() throws {
        let container = try makeContainer()
        let importer = WatchBatchImporter(container: container)
        let sampleID = UUID().uuidString
        let value = try batch(samples: [sample(id: sampleID)])

        let first = try importer.importBatch(value)
        XCTAssertEqual(first.inserted, 1)
        XCTAssertEqual(try sampleCount(container), 1)

        let second = try importer.importBatch(value)
        XCTAssertEqual(second.inserted, 0)
        XCTAssertEqual(try sampleCount(container), 1)
        XCTAssertEqual(second.updated, 0, "完全相同的事实重复到达不应产生更新")
    }

    func testSameUUIDDoesNotDuplicateOrOverwriteOriginalFact() throws {
        let container = try makeContainer()
        let importer = WatchBatchImporter(container: container)
        let sampleID = UUID().uuidString

        _ = try importer.importBatch(batch(sequence: 1, samples: [sample(id: sampleID, value: 70)]))
        _ = try importer.importBatch(batch(sequence: 2, samples: [sample(id: sampleID, value: 75)]))

        let entities = try container.mainContext.fetch(FetchDescriptor<SampleEntity>())
        XCTAssertEqual(entities.count, 1)
        XCTAssertEqual(entities.first?.rawValue, 70, "同 UUID 保留首次原始事实，不悄悄覆盖")
    }

    func testDeletionPropagatesAndBlocksLateSample() throws {
        let container = try makeContainer()
        let importer = WatchBatchImporter(container: container)
        let sampleID = UUID().uuidString

        _ = try importer.importBatch(batch(sequence: 1, samples: [sample(id: sampleID)]))
        let deletion = try importer.importBatch(
            batch(sequence: 2, deletions: [WatchDeletionDTO(id: sampleID, typeIdentifier: "HKQuantityTypeIdentifierHeartRate")])
        )
        XCTAssertEqual(deletion.deletionCount, 1)
        XCTAssertEqual(try sampleCount(container), 0)

        let late = try importer.importBatch(batch(sequence: 3, samples: [sample(id: sampleID)]))
        XCTAssertEqual(late.skippedTombstoned, 1)
        XCTAssertEqual(try sampleCount(container), 0)
    }

    func testUnknownTypeFailsMappingWithoutPartialWrite() throws {
        let container = try makeContainer()
        let importer = WatchBatchImporter(container: container)
        let value = try batch(samples: [
            sample(id: UUID().uuidString),
            sample(id: UUID().uuidString, type: "HKQuantityTypeIdentifierNotARegistryType")
        ])

        XCTAssertThrowsError(try importer.importBatch(value)) { error in
            guard case WatchImportError.mappingFailed = error else {
                return XCTFail("应为 mappingFailed，实际 \(error)")
            }
        }
        XCTAssertEqual(try sampleCount(container), 0, "整批映射失败不能留下半批数据")
    }

    func testImportedBatchIsRecordedInLedgerOnce() async throws {
        let container = try makeContainer()
        let importer = WatchBatchImporter(container: container)
        let ledger = try WatchDeviceSyncStore(directory: makeDirectory("ledger"))
        let value = try batch(samples: [sample()])
        let result = try importer.importBatch(value)

        _ = try await ledger.recordImported(batch: value, inserted: result.inserted, updated: result.updated, skippedTombstoned: 0, deletions: 0)
        _ = try await ledger.recordImported(batch: value, inserted: 0, updated: 1, skippedTombstoned: 0, deletions: 0)

        let record = await ledger.record(deviceID: deviceID)
        XCTAssertEqual(record?.importedBatchCount, 1)
        XCTAssertEqual(record?.mergedSamples, 2)
        XCTAssertEqual(record?.processedBatchIDs, [value.batchID])
        let isImported = await ledger.isImported(batchID: value.batchID, deviceID: deviceID)
        XCTAssertTrue(isImported)
    }
}

@MainActor
final class WatchImportCoordinatorTests: XCTestCase {
    private let deviceID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private final class FakeServerSession: WatchSyncServerSession {
        var activationState: WatchServerActivationState = .activated
        var isPaired = true
        var isWatchAppInstalled = true
        var onReceiveFile: ((Data, [String: Any]?) -> Void)?
        var onReceiveState: (([String: Any]) -> Void)?
        var onActivated: (() -> Void)?
        var sentAcks: [SyncAck] = []

        var contextAcks: [SyncAck] = []

        var refreshCount = 0

        func activate() {}
        func sendAck(_ ack: SyncAck) throws { sentAcks.append(ack) }
        func updateAckContext(_ ack: SyncAck) throws { contextAcks.append(ack) }
        func refreshSession() -> Bool { refreshCount += 1; return true }
    }

    private final class ExportGate {
        var busy: Bool
        var waitCount = 0
        init(busy: Bool) { self.busy = busy }
    }

    @MainActor
    private final class EvaluationProbe {
        var results: [WatchImportResult] = []
        var outcomes: [LiveStatusRefreshOutcome] = []
        var nextOutcome: LiveStatusRefreshOutcome = .evaluated
        var beforeFirstReturn: (() async -> Void)?

        func evaluate(_ result: WatchImportResult) async -> LiveStatusRefreshOutcome {
            results.append(result)
            if outcomes.isEmpty { await beforeFirstReturn?() }
            outcomes.append(nextOutcome)
            return nextOutcome
        }
    }

    @MainActor
    private final class EvaluationGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "WatchImportCoordinatorTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
    }

    private func makeBatch(sequence: Int = 1, samples: [WatchSampleDTO]) throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: base,
            rangeStart: base.addingTimeInterval(-3600),
            rangeEnd: base.addingTimeInterval(3600),
            samples: samples
        )
    }

    private func makeSample(type: String = "HKQuantityTypeIdentifierHeartRate") -> WatchSampleDTO {
        WatchSampleDTO(
            id: UUID().uuidString,
            typeIdentifier: type,
            family: "quantity",
            valueKind: "discrete",
            startDate: base,
            endDate: base.addingTimeInterval(5),
            rawValue: 72,
            rawUnit: "count/min"
        )
    }

    private func makeCoordinator(
        container: ModelContainer,
        session: FakeServerSession,
        gate: ExportGate,
        acknowledgePendingMinimumInterval: TimeInterval = 0,
        now: @escaping () -> Date = Date.init,
        onEffectiveImport: WatchImportCoordinator.EffectiveImportEvaluator? = nil
    ) throws -> (WatchImportCoordinator, WatchSyncInboxStore, WatchDeviceSyncStore) {
        let inbox = try WatchSyncInboxStore(directory: makeDirectory("inbox"))
        let status = try WatchSyncStatusStore(directory: makeDirectory("state"))
        let ledger = try WatchDeviceSyncStore(directory: makeDirectory("ledger"))
        let events = try WatchSyncEventLog(directory: makeDirectory("events"))
        let service = WatchSyncReceiveService(session: session, inbox: inbox, statusStore: status)
        let coordinator = WatchImportCoordinator(
            inbox: inbox,
            receiveService: service,
            importer: WatchBatchImporter(container: container),
            ledger: ledger,
            eventLog: events,
            exportBusyProvider: { gate.busy },
            sleep: { _ in gate.waitCount += 1; gate.busy = false },
            exportWaitAttempts: 5,
            exportWaitIntervalNanoseconds: 0,
            acknowledgePendingMinimumInterval: acknowledgePendingMinimumInterval,
            now: now,
            onEffectiveImport: onEffectiveImport
        )
        return (coordinator, inbox, ledger)
    }

    func testImportsBatchAcknowledgesAndRemovesInbox() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let (coordinator, inbox, ledger) = try makeCoordinator(container: container, session: session, gate: gate)
        let batch = try makeBatch(samples: [makeSample()])
        _ = try await inbox.ingest(batch)

        await coordinator.processPendingInbox()

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<SampleEntity>()), 1)
        XCTAssertEqual(session.sentAcks.count, 1)
        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs, [batch.batchID])
        let pending = await inbox.pendingBatches()
        XCTAssertTrue(pending.isEmpty)
        let record = await ledger.record(deviceID: deviceID)
        XCTAssertEqual(record?.mergedSamples, 1)
    }

    /// 真机丢失 transferUserInfo 回执后的自愈路径：手表状态仍报 pending 时，
    /// iPhone 用台账已处理批次补发一次累计回执（同时写入 applicationContext）。
    func testAcknowledgePendingResendsLedgerBatchIDs() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let (coordinator, inbox, _) = try makeCoordinator(container: container, session: session, gate: gate)
        let batch = try makeBatch(samples: [makeSample()])
        _ = try await inbox.ingest(batch)
        await coordinator.processPendingInbox()

        session.sentAcks.removeAll()
        session.contextAcks.removeAll()
        await coordinator.acknowledgePending(deviceID: deviceID)

        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs, [batch.batchID])
        XCTAssertEqual(session.contextAcks.first?.ackedBatchIDs, [batch.batchID], "回执还应写入 applicationContext")
    }

    func testAcknowledgePendingIncludesReportedIDsBeyondRecentWindow() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let (coordinator, _, ledger) = try makeCoordinator(container: container, session: session, gate: gate)

        // 最早的批次已超出「最近 200 个已处理批次」窗口；手表状态仍上报它，
        // 回执被整段丢弃后应据此对账补发。
        let oldID = "sha256:" + String(repeating: "0", count: 64)
        let filler = (0..<204).map { "sha256:" + String(format: "%064d", $0 + 1) }
        try await ledger.save(WatchDeviceSyncRecord(
            deviceID: deviceID,
            deviceModel: nil,
            watchOSVersion: nil,
            lastBatchID: nil,
            lastSequence: 205,
            lastBatchAt: nil,
            firstSeenAt: base,
            mergedSamples: 205,
            mergedDeletions: 0,
            skippedTombstoned: 0,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            importedBatchCount: 205,
            lastError: nil,
            processedBatchIDs: [oldID] + filler
        ))

        await coordinator.acknowledgePending(deviceID: deviceID, reportedBatchIDs: [oldID])

        let acked = try XCTUnwrap(session.sentAcks.first?.ackedBatchIDs)
        XCTAssertTrue(acked.contains(oldID), "超出最近窗口但已导入的批次也要回执")
        XCTAssertEqual(acked.count, 201)
        XCTAssertEqual(session.contextAcks.first?.ackedBatchIDs, acked)
    }

    /// 2026-12-08 真机：手表每次唤醒都会发一份状态快照，之前每份快照都补发一整轮
    /// 累计回执（夜间一次上百条重复 ack）。同一份回执在窗口内只发一次。
    func testAcknowledgePendingDeduplicatesIdenticalAckWithinWindow() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        var clock = base
        let (coordinator, inbox, _) = try makeCoordinator(
            container: container,
            session: session,
            gate: gate,
            acknowledgePendingMinimumInterval: 300,
            now: { clock }
        )
        _ = try await inbox.ingest(try makeBatch(samples: [makeSample()]))
        await coordinator.processPendingInbox()
        session.sentAcks.removeAll()
        session.contextAcks.removeAll()

        await coordinator.acknowledgePending(deviceID: deviceID)
        XCTAssertEqual(session.sentAcks.count, 1)

        await coordinator.acknowledgePending(deviceID: deviceID)
        XCTAssertEqual(session.sentAcks.count, 1, "相同回执在窗口内不重复发送")

        clock = clock.addingTimeInterval(301)
        await coordinator.acknowledgePending(deviceID: deviceID)
        XCTAssertEqual(session.sentAcks.count, 2, "超过窗口后仍会补发，避免回执丢失卡死")
    }

    func testAcknowledgePendingIgnoresReportedIDsNotImported() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let (coordinator, _, ledger) = try makeCoordinator(container: container, session: session, gate: gate)
        let importedID = "sha256:" + String(repeating: "1", count: 64)
        let unknownID = "sha256:" + String(repeating: "2", count: 64)
        try await ledger.save(WatchDeviceSyncRecord(
            deviceID: deviceID,
            deviceModel: nil,
            watchOSVersion: nil,
            lastBatchID: nil,
            lastSequence: 1,
            lastBatchAt: nil,
            firstSeenAt: base,
            mergedSamples: 1,
            mergedDeletions: 0,
            skippedTombstoned: 0,
            gapCount: 0,
            gapSamples: 0,
            rejectedBatchCount: 0,
            importedBatchCount: 1,
            lastError: nil,
            processedBatchIDs: [importedID]
        ))

        await coordinator.acknowledgePending(deviceID: deviceID, reportedBatchIDs: [importedID, unknownID])

        let acked = try XCTUnwrap(session.sentAcks.first?.ackedBatchIDs)
        XCTAssertEqual(acked, [importedID], "未导入的批次不能假装已确认")
    }

    func testExportBusyQueuesThenImports() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: true)
        let (coordinator, inbox, _) = try makeCoordinator(container: container, session: session, gate: gate)
        _ = try await inbox.ingest(try makeBatch(samples: [makeSample()]))

        await coordinator.processPendingInbox()

        XCTAssertEqual(gate.waitCount, 1, "导出期间应等待而不是丢批次")
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<SampleEntity>()), 1)
        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs.count, 1)
    }

    func testMappingFailureRejectsAndRemovesPoisonBatch() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let (coordinator, inbox, ledger) = try makeCoordinator(container: container, session: session, gate: gate)
        _ = try await inbox.ingest(try makeBatch(samples: [makeSample(type: "HKQuantityTypeIdentifierUnknown")]))

        await coordinator.processPendingInbox()

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<SampleEntity>()), 0)
        XCTAssertEqual(session.sentAcks.count, 1)
        XCTAssertEqual(session.sentAcks.first?.rejected.first?.reason, .mappingFailed)
        let pending = await inbox.pendingBatches()
        XCTAssertTrue(pending.isEmpty, "不可重试的毒批必须移出收件箱")
        let record = await ledger.record(deviceID: deviceID)
        XCTAssertEqual(record?.rejectedBatchCount, 1)
    }

    func testAlreadyImportedBatchOnlyReAcknowledges() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let (coordinator, inbox, ledger) = try makeCoordinator(container: container, session: session, gate: gate)
        let batch = try makeBatch(samples: [makeSample()])
        _ = try await inbox.ingest(batch)
        let importer = WatchBatchImporter(container: container)
        let result = try importer.importBatch(batch)
        _ = try await ledger.recordImported(batch: batch, inserted: result.inserted, updated: result.updated, skippedTombstoned: 0, deletions: 0)

        await coordinator.processPendingInbox()

        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<SampleEntity>()), 1)
        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs, [batch.batchID])
        let pending = await inbox.pendingBatches()
        XCTAssertTrue(pending.isEmpty)
    }

    func testEventLogRecordsWithoutHealthValues() async throws {
        let directory = makeDirectory("events")
        let log = try WatchSyncEventLog(directory: directory)
        try await log.append(WatchSyncEvent(at: base, kind: "batchImported", deviceID: deviceID, batchID: "sha256:abc", detail: nil, sampleCount: 3, deletionCount: 1))

        let events = await log.recent(limit: 10)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, "batchImported")
        XCTAssertEqual(events.first?.sampleCount, 3)
    }

    // MARK: - 011q-10 Watch 增量入库后自动评估

    func testEffectiveWatchImportEvaluatesOnceAfterAckAndNoOpDoesNotRepeat() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let probe = EvaluationProbe()
        let (coordinator, inbox, ledger) = try makeCoordinator(
            container: container, session: session, gate: gate,
            onEffectiveImport: { result in await probe.evaluate(result) }
        )
        let sample = makeSample()
        let batch = try makeBatch(samples: [sample])
        _ = try await inbox.ingest(batch)

        await coordinator.processPendingInbox()

        XCTAssertEqual(probe.results.count, 1)
        XCTAssertEqual(probe.results.first?.inserted, 1)
        XCTAssertEqual(coordinator.effectiveImportCount, 1)
        XCTAssertEqual(coordinator.effectiveEvaluationSuccessCount, 1)
        XCTAssertEqual(coordinator.lastEffectiveImportEvaluation, .evaluated)
        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs, [batch.batchID])
        let pendingAfterFirst = await inbox.pendingBatches()
        XCTAssertTrue(pendingAfterFirst.isEmpty)
        let record = await ledger.record(deviceID: deviceID)
        XCTAssertEqual(record?.processedBatchIDs, [batch.batchID])

        // 新批次重复同一事实：已确认/已记账，但无有效写入不得再触发实时评估。
        _ = try await inbox.ingest(try makeBatch(sequence: 2, samples: [sample]))
        await coordinator.processPendingInbox()
        XCTAssertEqual(probe.results.count, 1)
        XCTAssertEqual(coordinator.effectiveImportCount, 1)
        XCTAssertEqual(coordinator.effectiveEvaluationSuccessCount, 1)

        // 同批次重放只按台账补回执，不重新评估。
        _ = try await inbox.ingest(batch)
        await coordinator.processPendingInbox()
        XCTAssertEqual(probe.results.count, 1)
        XCTAssertEqual(coordinator.effectiveImportCount, 1)
    }

    func testImportEvaluationFailureKeepsImportAckAndLedgerAndIsObservable() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let probe = EvaluationProbe()
        probe.nextOutcome = .failed
        let (coordinator, inbox, ledger) = try makeCoordinator(
            container: container, session: session, gate: gate,
            onEffectiveImport: { result in await probe.evaluate(result) }
        )
        let batch = try makeBatch(samples: [makeSample()])
        _ = try await inbox.ingest(batch)

        await coordinator.processPendingInbox()

        XCTAssertEqual(probe.results.count, 1)
        XCTAssertEqual(coordinator.effectiveImportCount, 1)
        XCTAssertEqual(coordinator.effectiveEvaluationSuccessCount, 0)
        XCTAssertEqual(coordinator.lastEffectiveImportEvaluation, .failed)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<SampleEntity>()), 1)
        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs, [batch.batchID])
        let pendingAfter = await inbox.pendingBatches()
        XCTAssertTrue(pendingAfter.isEmpty)
        let record = await ledger.record(deviceID: deviceID)
        XCTAssertEqual(record?.processedBatchIDs, [batch.batchID])
    }

    func testBusyWatchImportWaitsAndCoalescesNewBatchIntoOneRerun() async throws {
        let container = try makeContainer()
        let session = FakeServerSession()
        let gate = ExportGate(busy: false)
        let evaluationGate = EvaluationGate()
        let probe = EvaluationProbe()
        probe.beforeFirstReturn = { await evaluationGate.wait() }
        let (coordinator, inbox, _) = try makeCoordinator(
            container: container, session: session, gate: gate,
            onEffectiveImport: { result in await probe.evaluate(result) }
        )
        _ = try await inbox.ingest(try makeBatch(sequence: 1, samples: [makeSample()]))
        let first = Task { @MainActor in await coordinator.processPendingInbox() }
        let deadline = Date().addingTimeInterval(10)
        while probe.results.isEmpty && Date() < deadline { await Task.yield() }
        XCTAssertEqual(probe.results.count, 1, "首轮应已入库并进入评估")
        XCTAssertTrue(coordinator.isProcessing)

        _ = try await inbox.ingest(try makeBatch(sequence: 2, samples: [makeSample()]))
        let queuedOne = Task { @MainActor in await coordinator.processPendingInbox() }
        let queuedTwo = Task { @MainActor in await coordinator.processPendingInbox() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(probe.results.count, 1, "评估尚未完成时不得并行再入库评估")
        evaluationGate.open()
        await first.value
        await queuedOne.value
        await queuedTwo.value

        XCTAssertEqual(probe.results.count, 2, "排队触发合并为首轮后的恰好一次补跑")
        XCTAssertEqual(coordinator.effectiveImportCount, 2)
        XCTAssertEqual(coordinator.effectiveEvaluationSuccessCount, 2)
        XCTAssertEqual(session.sentAcks.count, 2)
        let pendingAfter = await inbox.pendingBatches()
        XCTAssertTrue(pendingAfter.isEmpty)
    }
}
