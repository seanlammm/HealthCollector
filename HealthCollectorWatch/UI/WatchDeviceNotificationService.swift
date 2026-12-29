import Foundation
import HealthSyncCore
import Observation
import UserNotifications

/// DEF-011-001 / 011f-4：手表端只保留设备提醒账本、待发提醒与回执传输。
/// 提醒仅通知和去重，不展示自评入口；旧待发记录和回执不因升级清空。
struct WatchDeviceNotificationStorage: Codable, Equatable {
    var ledger: DeviceNotificationRoundLedger = .init()
    var pendingPrompts: [NotificationIntent] = []
}

private final class WatchDeviceNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    weak var service: WatchDeviceNotificationService?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let service = service
        Task { @MainActor in
            completionHandler(service?.willPresent(identifier: notification.request.identifier) ?? [.banner, .sound, .list])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let service = service
        let identifier = response.notification.request.identifier
        let userInfo = response.notification.request.content.userInfo
        Task { @MainActor in
            service?.handleOpen(identifier: identifier, userInfo: userInfo)
            completionHandler()
        }
    }
}

@MainActor
@Observable
final class WatchDeviceNotificationService {
    static let shared = WatchDeviceNotificationService()
    static let requestPrefix = "011j-watch-"

    private(set) var ledger = DeviceNotificationRoundLedger()
    private(set) var pendingPrompts: [NotificationIntent] = []
    private(set) var notice: String?
    private(set) var lastError: String?
    private(set) var isApplicationActive = false
    /// 每次打开任意提醒都把单一 App 内导航拉回只读状态页；不打开评分弹层。
    private(set) var statusOpenRequest = 0

    @ObservationIgnored var onSend: ((DeviceNotificationSyncMessage) -> Bool)?
    @ObservationIgnored private var needsLedgerSend = false

    private let fileURL: URL
    private var center: UNUserNotificationCenter?
    @ObservationIgnored private let delegate = WatchDeviceNotificationDelegate()

    init(
        fileURL: URL? = nil,
        center: UNUserNotificationCenter? = nil
    ) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.center = center
        delegate.service = self
        load()
    }

    nonisolated static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HealthCollectorWatch", isDirectory: true)
            .appendingPathComponent("DeviceNotifications", isDirectory: true)
            .appendingPathComponent("state.json")
    }

    /// 在 App 生命周期一开始就设置 delegate；不能只依赖 SwiftUI .task 的前台回调。
    func install(center: UNUserNotificationCenter = .current()) {
        self.center = center
        center.delegate = delegate
    }

    // MARK: - 状态读写

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let stored = try HealthSyncJSON.decode(WatchDeviceNotificationStorage.self, from: data)
            ledger = stored.ledger
            pendingPrompts = stored.pendingPrompts
            clearCompletedPrompts()
        } catch {
            lastError = "提醒状态读取失败：" + error.localizedDescription
        }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try HealthSyncJSON.encode(WatchDeviceNotificationStorage(ledger: ledger, pendingPrompts: pendingPrompts))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            lastError = "提醒状态保存失败：" + error.localizedDescription
        }
    }

    private func clearCompletedPrompts() {
        // 只按轮次结束：同一事件评分后仍可有新的变化追问轮次，不能因为
        // 该事件曾经有过提交就把新轮次一并清掉。
        for prompt in pendingPrompts where ledger.isRoundCompleted(prompt.id) {
            cancelNotification(for: prompt.id)
        }
        pendingPrompts.removeAll { ledger.isRoundCompleted($0.id) }
    }

    // MARK: - 接收手机消息

    func receive(_ message: DeviceNotificationSyncMessage) async {
        guard message.isValid else {
            lastError = "提醒消息无效"
            return
        }
        switch message.kind {
        case .prompt:
            guard let intent = message.intent, intent.eventID != nil else { return }
            guard !ledger.isRoundCompleted(intent.id) else { return }
            // 事件已完成仍可能收到同事件新的变化追问轮次；是否可提示只看本轮。
            // 只有首次记为手表该轮投递的提醒才弹出；重连重放或之后的账本回声
            // 不能重开已提示/已完成的这一轮。
            guard ledger.recordDelivery(intent, on: .watch, at: .now) == .accepted else { return }
            if !pendingPrompts.contains(where: { $0.id == intent.id }) {
                pendingPrompts.append(intent)
            }
            persist()
            await deliverNotification(for: intent)
        case .rating:
            guard message.sender == .phone,
                  let eventID = message.eventID, let roundID = message.roundID,
                  let ratingID = message.ratingID, let level = message.ratingLevel,
                  let submittedAt = message.submittedAt
            else { return }
            let submission = DeviceRatingSubmission(
                eventID: eventID,
                roundID: roundID,
                ratingID: ratingID,
                ratingLevel: level,
                device: .phone,
                submittedAt: submittedAt,
                receivedAt: .now
            )
            apply(submission: submission)
            persist()
            _ = broadcastLedger()
        case .ledger:
            guard let remote = message.ledger else { return }
            let changed = ledger.merge(remote)
            // 账本快照仍按 ratingID 合并去重，只关闭已完成轮次，不写本机自评。
            clearCompletedPrompts()
            if changed { persist() }
        }
    }

    private func apply(submission: DeviceRatingSubmission) {
        let inserted = ledger.recordSubmission(
            eventID: submission.eventID,
            roundID: submission.roundID,
            ratingID: submission.ratingID,
            ratingLevel: submission.ratingLevel,
            device: submission.device,
            submittedAt: submission.submittedAt,
            receivedAt: submission.receivedAt
        )
        let sameEventRounds = pendingPrompts
            .filter { $0.eventID == submission.eventID }
            .map(\.id)
        let nextRound = pendingPrompts.contains(where: { $0.id == submission.roundID }) ? [submission.roundID] : []
        let allRounds = Array(Set(sameEventRounds + nextRound))
        if !allRounds.isEmpty {
            _ = ledger.close(
                roundIDs: allRounds,
                eventID: submission.eventID,
                device: submission.device,
                reason: .rated,
                at: submission.submittedAt
            )
        }
        clearCompletedPrompts()
    }

    // MARK: - 提醒呈现

    private func deliverNotification(for intent: NotificationIntent) async {
        await requestAuthorizationIfNeeded()
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = "生理状态提醒"
        content.body = intent.promptText
        content.sound = .default
        content.userInfo = [
            "eventID": intent.eventID ?? "",
            "roundID": intent.id,
            "questionTiming": intent.questionTiming.rawValue
        ]
        let request = UNNotificationRequest(
            identifier: Self.requestPrefix + intent.id,
            content: content,
            trigger: nil
        )
        do {
            try await center.add(request)
        } catch {
            lastError = "提醒通知提交失败：" + error.localizedDescription
        }
    }

    private func requestAuthorizationIfNeeded() async {
        guard let center else { return }
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                if !granted {
                    notice = "通知权限已关闭，仍可在手表查看当前状态。"
                }
            } catch {
                lastError = "提醒权限请求失败：" + error.localizedDescription
            }
        } else if settings.authorizationStatus == .denied {
            notice = "通知权限已关闭，仍可在手表查看当前状态。"
        }
    }

    func willPresent(identifier: String) -> UNNotificationPresentationOptions {
        // 前台仍只显示系统提醒横幅，不再拦截成评分弹层。
        return [.banner, .sound, .list]
    }

    func setApplicationActive(_ active: Bool) {
        isApplicationActive = active
        if active {
            notice = nil
        }
        if active { syncLedgerIfNeeded() }
    }

    func handleOpen(identifier: String, userInfo: [AnyHashable: Any]) {
        // 所有入口（新、旧、已过期、表盘、未知/已完成轮次）一律回只读状态页。
        _ = identifier
        _ = userInfo
        notice = nil
        statusOpenRequest &+= 1
    }

    // MARK: - 传输

    @discardableResult
    private func broadcastLedger() -> Bool {
        let message = DeviceNotificationSyncMessage(sender: .watch, sentAt: .now, kind: .ledger, ledger: ledger)
        let sent = onSend?(message) ?? false
        needsLedgerSend = !sent
        return sent
    }

    /// WCSession 重新激活或可达时重复发送完整账本；接收端按 ratingID 合并，重复不会新增。
    func syncLedgerIfNeeded() {
        guard needsLedgerSend || !ledger.submissions.isEmpty else { return }
        _ = broadcastLedger()
        if !needsLedgerSend { needsLedgerSend = false }
    }

    func syncLedgerOnConnectivityChange() {
        guard !ledger.deliveries.isEmpty || !ledger.submissions.isEmpty || !ledger.closures.isEmpty else { return }
        _ = broadcastLedger()
    }

    // MARK: - 清理

    private func cancelNotification(for roundID: String) {
        center?.removePendingNotificationRequests(withIdentifiers: [Self.requestPrefix + roundID])
        center?.removeDeliveredNotifications(withIdentifiers: [Self.requestPrefix + roundID])
    }
}
