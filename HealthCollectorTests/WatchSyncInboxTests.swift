import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollector

@MainActor
final class WatchSyncInboxStoreTests: XCTestCase {
    private let deviceID = "11111111-2222-3333-4444-555555555555"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBatch(sequence: Int = 1) throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: sequence,
            createdAt: start,
            rangeStart: start,
            rangeEnd: start.addingTimeInterval(60),
            samples: []
        )
    }

    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
    }

    func testIngestIsIdempotentAndPersistsAcrossStoreInstances() async throws {
        let directory = makeDirectory("WatchSyncInboxStoreTests")
        let batch = try makeBatch()
        let store = try WatchSyncInboxStore(directory: directory)

        _ = try await store.ingest(batch)
        _ = try await store.ingest(batch)

        let summaries = await store.summaries()
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(summaries.first?.batchID, batch.batchID)

        let reopened = try WatchSyncInboxStore(directory: directory)
        let reopenedSummaries = await reopened.summaries()
        XCTAssertEqual(reopenedSummaries.count, 1)
        let pending = await reopened.pendingBatches()
        XCTAssertEqual(pending.map(\.batchID), [batch.batchID])
    }

    func testRemoveDeletesOnlyRequestedBatch() async throws {
        let directory = makeDirectory("WatchSyncInboxStoreTests")
        let first = try makeBatch(sequence: 1)
        let second = try makeBatch(sequence: 2)
        let store = try WatchSyncInboxStore(directory: directory)
        _ = try await store.ingest(first)
        _ = try await store.ingest(second)

        let removed = try await store.remove(batchIDs: [first.batchID])

        XCTAssertEqual(removed, 1)
        let pending = await store.pendingBatches()
        XCTAssertEqual(pending.map(\.batchID), [second.batchID])
    }

    func testStatusStoreRoundTripAndOverwrite() async throws {
        let directory = makeDirectory("WatchSyncStatusStoreTests")
        let store = try WatchSyncStatusStore(directory: directory)
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            authorization: ["HKQuantityTypeIdentifierHeartRate": .requested],
            pendingBatchCount: 3
        )

        try await store.save(state)
        let loaded = try await store.load(deviceID: deviceID)
        XCTAssertEqual(loaded, state)

        var updated = state
        updated.pendingBatchCount = 0
        try await store.save(updated)
        let overwritten = try await store.load(deviceID: deviceID)
        XCTAssertEqual(overwritten?.pendingBatchCount, 0)
        let all = await store.allStates()
        XCTAssertEqual(all.count, 1)
    }
}

@MainActor
final class WatchSyncReceiveServiceTests: XCTestCase {
    private let deviceID = "11111111-2222-3333-4444-555555555555"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class FakeServerSession: WatchSyncServerSession {
        var activationState: WatchServerActivationState = .activated
        var isPaired = true
        var isWatchAppInstalled = true
        var onReceiveFile: ((Data, [String: Any]?) -> Void)?
        var onReceiveState: (([String: Any]) -> Void)?
        var onActivated: (() -> Void)?
        var activateCallCount = 0
        var sentAcks: [SyncAck] = []
        var sendError: Error?

        func activate() {
            activateCallCount += 1
        }

        func sendAck(_ ack: SyncAck) throws {
            if let sendError { throw sendError }
            sentAcks.append(ack)
        }

        func updateAckContext(_ ack: SyncAck) throws {
            if let sendError { throw sendError }
            contextAcks.append(ack)
        }

        var contextAcks: [SyncAck] = []

        var refreshCount = 0

        func refreshSession() -> Bool {
            refreshCount += 1
            return true
        }
    }

    private func makeBatch() throws -> WatchSyncBatch {
        try WatchSyncBatch(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            sequence: 1,
            createdAt: start,
            rangeStart: start,
            rangeEnd: start.addingTimeInterval(60),
            samples: []
        )
    }

    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
    }

    private func makeService() throws -> (WatchSyncReceiveService, FakeServerSession, WatchSyncInboxStore, WatchSyncStatusStore) {
        let session = FakeServerSession()
        let inbox = try WatchSyncInboxStore(directory: makeDirectory("WatchSyncInboxTests"))
        let statusStore = try WatchSyncStatusStore(directory: makeDirectory("WatchSyncStatusTests"))
        let service = WatchSyncReceiveService(session: session, inbox: inbox, statusStore: statusStore)
        return (service, session, inbox, statusStore)
    }

    func testValidBatchIsStoredWithoutSuccessAck() async throws {
        let (service, session, inbox, _) = try makeService()
        let batch = try makeBatch()
        var received: WatchSyncBatch?
        service.onBatchReceived = { received = $0 }

        await service.handleReceivedFileData(try HealthSyncCodec.encodeBatch(batch), metadata: nil)

        let pending = await inbox.pendingBatches()
        XCTAssertEqual(pending.map(\.batchID), [batch.batchID])
        XCTAssertEqual(received?.batchID, batch.batchID)
        XCTAssertTrue(session.sentAcks.isEmpty)
        XCTAssertNil(service.lastError)
    }

    func testMalformedBatchWithMetadataGetsRejectedAck() async throws {
        let (service, session, _, _) = try makeService()
        let batch = try makeBatch()
        let metadata: [String: Any] = [
            HealthSyncWire.batchIDKey: batch.batchID,
            HealthSyncWire.deviceIDKey: deviceID
        ]

        await service.handleReceivedFileData(Data("{not-json".utf8), metadata: metadata)

        XCTAssertEqual(session.sentAcks.count, 1)
        XCTAssertEqual(session.sentAcks.first?.rejected.first?.batchID, batch.batchID)
        XCTAssertEqual(session.sentAcks.first?.rejected.first?.reason, .invalidPayload)
        XCTAssertNotNil(service.lastError)
    }

    func testUnsupportedVersionIsRejectedAsVersionMismatch() async throws {
        let (service, session, _, _) = try makeService()
        let batch = try makeBatch()
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: HealthSyncCodec.encodeBatch(batch)) as? [String: Any]
        )
        object["contractVersion"] = HealthSyncContract.version + 1
        let data = try JSONSerialization.data(withJSONObject: object)
        let metadata: [String: Any] = [
            HealthSyncWire.batchIDKey: batch.batchID,
            HealthSyncWire.deviceIDKey: deviceID
        ]

        await service.handleReceivedFileData(data, metadata: metadata)

        XCTAssertEqual(session.sentAcks.first?.rejected.first?.reason, .unsupportedContractVersion)
    }

    func testAcknowledgeSendsAckForThisDevice() async throws {
        let (service, session, _, _) = try makeService()
        let batch = try makeBatch()

        try service.acknowledge(batchIDs: [batch.batchID], deviceID: deviceID)

        XCTAssertEqual(session.sentAcks.count, 1)
        XCTAssertEqual(session.sentAcks.first?.deviceID, deviceID)
        XCTAssertEqual(session.sentAcks.first?.ackedBatchIDs, [batch.batchID])
    }

    func testStateContextIsPersistedAndMalformedContextIsRejected() async throws {
        let (service, _, _, statusStore) = try makeService()
        let state = WatchSyncState(
            deviceID: deviceID,
            watchOSVersion: "26.6.1",
            appVersion: "0.1.0",
            pendingBatchCount: 2
        )

        await service.handleStateContext(try HealthSyncWire.stateContext(for: state))

        let loaded = try await statusStore.load(deviceID: deviceID)
        XCTAssertEqual(loaded, state)
        XCTAssertEqual(service.lastState, state)

        await service.handleStateContext(["type": "state", "payload": "broken"])
        XCTAssertEqual(service.lastError, "invalidStateContext")
    }
}