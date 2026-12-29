import Foundation
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchDeviceNotificationServiceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func stateURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchDeviceNotificationServiceTests-" + UUID().uuidString, isDirectory: true)
            .appendingPathComponent("state.json")
    }
    private func intent(_ id: String = "round-1") -> NotificationIntent {
        NotificationIntent(
            id: id, eventID: "deviation-episode-1", trigger: .deviationInitial,
            questionTiming: .current, scheduledAt: start, deliveredAt: start,
            promptText: "现在感觉怎么样？", policyVersion: "policy-test"
        )
    }

    func testPromptRemainsPendingWithoutPopupAndEveryOpenRoutesToStatus() async throws {
        let url = stateURL()
        let service = WatchDeviceNotificationService(fileURL: url, center: nil)
        service.setApplicationActive(true)
        var sent: [DeviceNotificationSyncMessage] = []
        service.onSend = { sent.append($0); return true }
        let prompt = intent()
        let message = DeviceNotificationSyncMessage(sender: .phone, sentAt: start, kind: .prompt, intent: prompt)
        await service.receive(message)
        XCTAssertEqual(service.pendingPrompts.map(\.id), [prompt.id])
        XCTAssertEqual(service.statusOpenRequest, 0)
        let foreground = service.willPresent(identifier: WatchDeviceNotificationService.requestPrefix + prompt.id)
        XCTAssertTrue(foreground.contains(.banner))
        XCTAssertTrue(foreground.contains(.sound))
        service.setApplicationActive(true)
        XCTAssertEqual(service.statusOpenRequest, 0, "前台活跃也不自动弹出自评入口")
        await service.receive(message)
        XCTAssertEqual(service.pendingPrompts.count, 1, "同轮重放不重复排队")
        XCTAssertTrue(sent.isEmpty)

        service.handleOpen(identifier: WatchDeviceNotificationService.requestPrefix + prompt.id, userInfo: ["roundID": prompt.id])
        XCTAssertEqual(service.statusOpenRequest, 1)
        XCTAssertNil(service.notice, "入口只回状态页，不再呈现旧提醒提示")
        service.handleOpen(identifier: "dsh-old-unprefixed", userInfo: [:])
        XCTAssertEqual(service.statusOpenRequest, 2)

        let restarted = WatchDeviceNotificationService(fileURL: url, center: nil)
        restarted.setApplicationActive(true)
        XCTAssertEqual(restarted.statusOpenRequest, 0, "重启不自动打开任何弹层")
        XCTAssertEqual(restarted.pendingPrompts.map(\.id), [prompt.id], "待发提醒和去重记录跨重启保留")
        restarted.handleOpen(identifier: WatchDeviceNotificationService.requestPrefix + prompt.id, userInfo: [:])
        XCTAssertEqual(restarted.statusOpenRequest, 1)
    }

    func testPhoneRatingClosesRoundAndDeduplicatesWithoutLocalRatingAction() async throws {
        let url = stateURL()
        let service = WatchDeviceNotificationService(fileURL: url, center: nil)
        service.setApplicationActive(true)
        var sent: [DeviceNotificationSyncMessage] = []
        service.onSend = { sent.append($0); return true }
        let prompt = intent()
        await service.receive(DeviceNotificationSyncMessage(sender: .phone, sentAt: start, kind: .prompt, intent: prompt))
        let ratingID = UUID()
        let rating = DeviceNotificationSyncMessage(
            sender: .phone, sentAt: start.addingTimeInterval(10), kind: .rating,
            eventID: "deviation-episode-1", roundID: prompt.id, ratingID: ratingID,
            ratingLevel: .high, submittedAt: start.addingTimeInterval(9)
        )
        await service.receive(rating)
        XCTAssertTrue(service.ledger.isRoundClosed(prompt.id))
        XCTAssertTrue(service.pendingPrompts.isEmpty)
        XCTAssertTrue(sent.contains { $0.kind == .ledger })
        XCTAssertEqual(service.statusOpenRequest, 0, "手机完成评分本身不触发弹层或入口切换")
        await service.receive(rating)
        XCTAssertEqual(service.ledger.submissions.filter { $0.ratingID == ratingID }.count, 1,
                       "重复回传不新增记录或动作")
        service.handleOpen(identifier: WatchDeviceNotificationService.requestPrefix + prompt.id, userInfo: [:])
        XCTAssertEqual(service.statusOpenRequest, 1, "已完成轮次的旧通知仍回只读状态页")
        XCTAssertNil(service.notice)
    }

    func testPhoneLedgerMergeClosesPromptAndPersistsOnce() async throws {
        let url = stateURL()
        let service = WatchDeviceNotificationService(fileURL: url, center: nil)
        service.setApplicationActive(true)
        service.onSend = { _ in true }
        let prompt = intent()
        await service.receive(DeviceNotificationSyncMessage(sender: .phone, sentAt: start, kind: .prompt, intent: prompt))
        let phoneID = UUID()
        var ledger = DeviceNotificationRoundLedger()
        _ = ledger.recordSubmission(
            eventID: "deviation-episode-1", roundID: prompt.id, ratingID: phoneID,
            ratingLevel: .moderate, device: .phone, submittedAt: start.addingTimeInterval(20), receivedAt: start.addingTimeInterval(21)
        )
        let ledgerMessage = DeviceNotificationSyncMessage(sender: .phone, sentAt: start.addingTimeInterval(22), kind: .ledger, ledger: ledger)
        await service.receive(ledgerMessage)
        XCTAssertTrue(service.ledger.isRoundCompleted(prompt.id))
        XCTAssertTrue(service.pendingPrompts.isEmpty)
        XCTAssertEqual(service.statusOpenRequest, 0)
        await service.receive(ledgerMessage)
        XCTAssertEqual(service.ledger.submissions.filter { $0.ratingID == phoneID }.count, 1)
        XCTAssertEqual(service.statusOpenRequest, 0)
    }
}