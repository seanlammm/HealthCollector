import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollector

/// 2026-12-04 真机：WCSession 的安装态缓存自发失效后，iPhone→手表回执被系统
/// 丢弃。这里覆盖「回执投递失败 → 触发会话自愈 → 重激活后补发累计回执」的策略。
@MainActor
final class WatchSessionRecoveryTests: XCTestCase {
    private let deviceID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private final class FakeSession: WatchSyncServerSession {
        var activationState: WatchServerActivationState = .activated
        var isPaired = true
        var isWatchAppInstalled = true
        var contextError: (any Error)?
        var onReceiveFile: ((Data, [String: Any]?) -> Void)?
        var onReceiveState: (([String: Any]) -> Void)?
        var onActivated: (() -> Void)?
        var sentAcks: [SyncAck] = []
        var contextAcks: [SyncAck] = []
        var refreshCount = 0

        func activate() {}
        func sendAck(_ ack: SyncAck) throws { sentAcks.append(ack) }
        func updateAckContext(_ ack: SyncAck) throws {
            if let contextError { throw contextError }
            contextAcks.append(ack)
        }
        func refreshSession() -> Bool {
            refreshCount += 1
            return true
        }
    }

    private func makeDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
    }

    private func makeService(session: FakeSession) throws -> WatchSyncReceiveService {
        let inbox = try WatchSyncInboxStore(directory: makeDirectory("inbox"))
        let statusStore = try WatchSyncStatusStore(directory: makeDirectory("state"))
        return WatchSyncReceiveService(session: session, inbox: inbox, statusStore: statusStore)
    }

    /// 2026-12-08 真机：isWatchAppInstalled 会自发变 false（系统安装态缓存假象），
    /// 上一次每条回执都因此被判失败并多触发一轮重激活；两条通道仍可能把回执送达，
    /// 不能单凭该标志判失败。真实投递结果由通道抛错反映（见下一个用例）。
    func testStaleInstallStateDoesNotFailAckDelivery() throws {
        let session = FakeSession()
        session.isWatchAppInstalled = false
        let service = try makeService(session: session)
        var failures = 0
        service.onAckDeliveryFailure = { failures += 1 }

        try service.acknowledge(batchIDs: ["sha256:abc"], deviceID: deviceID)

        XCTAssertEqual(failures, 0, "安装态假象本身不是投递失败证据")
        XCTAssertNil(service.lastAckDeliveryError)
        XCTAssertTrue(service.lastDeliveryInstallStateStale)
        XCTAssertEqual(session.sentAcks.count, 1)
        XCTAssertEqual(session.contextAcks.count, 1)
    }

    func testAckContextFailureTriggersRecoveryAndRecordsReason() throws {
        let session = FakeSession()
        session.contextError = NSError(
            domain: "WCErrorDomain",
            code: 7014,
            userInfo: [NSLocalizedDescriptionKey: "Watch app is not installed."]
        )
        let service = try makeService(session: session)
        var failures = 0
        service.onAckDeliveryFailure = { failures += 1 }

        try service.acknowledge(batchIDs: ["sha256:abc"], deviceID: deviceID)

        XCTAssertEqual(failures, 1)
        XCTAssertEqual(try XCTUnwrap(service.lastAckDeliveryError).contains("ackContextFailed"), true)
        XCTAssertEqual(session.sentAcks.count, 1, "transferUserInfo 仍应尝试发送")
    }

    func testSuccessfulAckClearsDeliveryError() throws {
        let session = FakeSession()
        session.contextError = NSError(
            domain: "WCErrorDomain",
            code: 7014,
            userInfo: [NSLocalizedDescriptionKey: "Watch app is not installed."]
        )
        let service = try makeService(session: session)
        try service.acknowledge(batchIDs: ["sha256:abc"], deviceID: deviceID)
        XCTAssertNotNil(service.lastAckDeliveryError)

        session.contextError = nil
        try service.acknowledge(batchIDs: ["sha256:abc"], deviceID: deviceID)

        XCTAssertNil(service.lastAckDeliveryError, "回执恢复后应清掉失败标记")
        XCTAssertEqual(session.contextAcks.count, 1, "只有成功写入的那次记在 contextAcks（第一次抛错）")
    }

    func testRecoveryControllerThrottlesRepeatedRefreshRequests() {
        var now = base
        var refreshes = 0
        let controller = WatchSessionRecoveryController(
            minInterval: 120,
            now: { now },
            refreshSession: { refreshes += 1; return true },
            resendAcknowledgements: {}
        )

        XCTAssertTrue(controller.requestRefresh())
        now = now.addingTimeInterval(30)
        XCTAssertFalse(controller.requestRefresh(), "节流窗口内不应反复重激活")
        now = now.addingTimeInterval(100)
        XCTAssertTrue(controller.requestRefresh())

        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(controller.refreshRequestCount, 2)
        XCTAssertEqual(controller.skippedByThrottleCount, 1)
    }

    func testRecoveryControllerResendsAfterSessionActivation() async {
        var now = base
        var resends = 0
        let controller = WatchSessionRecoveryController(
            minInterval: 120,
            now: { now },
            refreshSession: { true },
            resendAcknowledgements: { resends += 1 }
        )

        _ = controller.requestRefresh()
        now = now.addingTimeInterval(10)
        await controller.sessionDidActivate()
        await controller.sessionDidActivate()

        XCTAssertEqual(controller.resendCount, 2)
        XCTAssertEqual(resends, 2, "每次重激活完成都应补发累计回执")
    }

    func testRecoveryControllerDoesNotCountRejectedRefresh() {
        let controller = WatchSessionRecoveryController(
            minInterval: 120,
            now: { self.base },
            refreshSession: { false },
            resendAcknowledgements: {}
        )

        XCTAssertFalse(controller.requestRefresh())
        XCTAssertEqual(controller.refreshRequestCount, 0)
        XCTAssertNil(controller.lastRefreshAt)
    }
}