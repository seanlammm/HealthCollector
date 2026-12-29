import Foundation
import HealthSyncCore
import Observation
import SwiftData
import UIKit
import UserNotifications

/// 011-0 能力摸底的本机状态。这里只放通知/电池/样本到达的聚合元数据，不放健康数值。
struct CapabilityProbeState: Codable, Equatable {
    var schemaVersion: Int = 1
    var session: CapabilityProbeSession?
    var notifications: [CapabilityProbeNotificationRecord] = []
    var batteryPoints: [CapabilityProbeBatteryPoint] = []
    var activations: [CapabilityProbeActivationPoint] = []
    var permissionAtStart: CapabilityProbePermissionSnapshot?
    var permissionAtEnd: CapabilityProbePermissionSnapshot?
}

struct CapabilityProbeNotificationSummary: Codable, Equatable {
    var scheduledCount: Int
    var addedCount: Int
    var addErrorCount: Int
    var simulatedCount: Int
    var deviationCount: Int
    var willPresentCount: Int
    var deliveredListCount: Int
    var deliveredObservedCount: Int
    var responseCount: Int
    var pendingAtEndCount: Int
    var willPresentDelay: CapabilityProbeTimingSummary
    var deliveredDateDelay: CapabilityProbeTimingSummary
    var responseDelay: CapabilityProbeTimingSummary
    var note: String
}

struct CapabilityProbeSampleSummary: Codable, Equatable {
    var endedInWindowCount: Int
    var observedInWindowCount: Int
    var byType: [CapabilityProbeCountBucket]
    var bySource: [CapabilityProbeCountBucket]
    var arrivalDelay: CapabilityProbeTimingSummary
    var note: String
}

struct CapabilityProbeObserverSummary: Codable, Equatable {
    var logCount: Int
    var inWindowCount: Int
    var errorCount: Int
    var outcomeBuckets: [CapabilityProbeCountBucket]
    var note: String
}

struct CapabilityProbeBatterySummary: Codable, Equatable {
    var pointCount: Int
    var startPercent: Double?
    var endPercent: Double?
    var minPercent: Double?
    var maxPercent: Double?
    var dropPercent: Double?
    var durationHours: Double
    var percentPointsPerHour: Double?
    var lowPowerModePointCount: Int
    var note: String
}

struct CapabilityProbeDiagnosticsSummary: Codable, Equatable {
    var eventCount: Int
    var inWindowCount: Int
    var byKind: [CapabilityProbeCountBucket]
    var note: String
}

struct CapabilityProbeReport: Codable, Equatable {
    var schemaVersion: Int
    var generatedAt: Date
    var session: CapabilityProbeSession
    var notifications: [CapabilityProbeNotificationRecord]
    var notificationSummary: CapabilityProbeNotificationSummary
    var permissionAtStart: CapabilityProbePermissionSnapshot?
    var permissionAtEnd: CapabilityProbePermissionSnapshot?
    var samples: CapabilityProbeSampleSummary
    var observer: CapabilityProbeObserverSummary
    var battery: CapabilityProbeBatterySummary
    var activations: [CapabilityProbeActivationPoint]
    var diagnostics: CapabilityProbeDiagnosticsSummary
    var limitations: [String]
}

struct CapabilityProbeStore {
    let directory: URL
    let exportsDirectory: URL

    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var fileManager: FileManager { FileManager.default }

    func load() -> CapabilityProbeState {
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? HealthSyncJSON.decode(CapabilityProbeState.self, from: data) else {
            return CapabilityProbeState()
        }
        return state
    }

    func save(_ state: CapabilityProbeState) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try HealthSyncJSON.encode(state)
        try data.write(to: stateURL, options: .atomic)
        try? StoragePaths.applyProtection(to: stateURL)
    }

    /// 文件名含 UTC 时间戳，便于按时间在“文件”中查找。
    @discardableResult
    func writeReport(_ report: CapabilityProbeReport) throws -> URL {
        try fileManager.createDirectory(at: exportsDirectory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "0110-capability-\(formatter.string(from: report.generatedAt)).json"
        let url = exportsDirectory.appendingPathComponent(filename)
        let data = try HealthSyncJSON.encode(report)
        try data.write(to: url, options: .atomic)
        try? StoragePaths.applyProtection(to: url)
        return url
    }

    func latestReportURL() -> URL? {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: exportsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return urls
            .filter { $0.lastPathComponent.hasPrefix("0110-capability-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .first
    }
}

/// UNUserNotificationCenter delegate 必须尽早安装（didFinishLaunching 返回前）。
/// 只记时间与标识符，不记录通知里的健康值；本 App 的通知包括 011-0 模拟探针与 011j 实时偏离提醒。
// UNUserNotificationCenter 可从非主线程回调 delegate；所有 CapabilityProbeCenter
// 访问都同步跳到 @MainActor，故该引用本身可安全跨队列传递。
final class CapabilityProbeNotificationDelegate: NSObject, @unchecked Sendable, UNUserNotificationCenterDelegate {
    weak var center: CapabilityProbeCenter?

    func userNotificationCenter(
        _ notificationCenter: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        processWillPresent(identifier: notification.request.identifier, completionHandler: completionHandler)
    }

    func userNotificationCenter(
        _ notificationCenter: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        processResponse(
            identifier: response.notification.request.identifier,
            actionIdentifier: response.actionIdentifier,
            completionHandler: completionHandler
        )
    }

    // 不能用 async 版本：其续体可能回到 cooperative executor，UIKit 在 delegate
    // 返回后要做后台通知的 state restoration/snapshot，并断言必须在主线程。
    // 这里显式在主线程写状态并调用 completionHandler，避免再次出现
    // “Call must be made on main thread” 的 SIGABRT。
    func processWillPresent(
        identifier: String,
        completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let center = center
        Task { @MainActor in
            center?.noteWillPresent(identifier: identifier, at: Date())
            completionHandler([.banner, .sound])
        }
    }

    func processResponse(
        identifier: String,
        actionIdentifier rawAction: String,
        completionHandler: @escaping () -> Void
    ) {
        let isDefault = rawAction == UNNotificationDefaultActionIdentifier
        let isDismiss = rawAction == UNNotificationDismissActionIdentifier
        let action: String
        if isDefault {
            action = "default"
        } else if isDismiss {
            action = "dismiss"
        } else {
            action = String(rawAction.prefix(80))
        }
        let center = center
        Task { @MainActor in
            center?.noteResponse(
                identifier: identifier,
                action: action,
                isDefaultAction: isDefault,
                at: Date()
            )
            LiveStatusIntegrationCoordinator.shared.handleNotificationResponse(
                identifier: identifier,
                actionIdentifier: rawAction,
                at: Date()
            )
            completionHandler()
        }
    }
}

/// 011-0：iPhone 端通知链路、样本到达与电量的能力摸底。
/// 这里只调度“模拟”通知（trigger=simulated），不把任何通知说成真实偏离。
@MainActor
@Observable
final class CapabilityProbeCenter {
    static let shared = CapabilityProbeCenter()
    static let notificationIdentifierPrefix = "0110-probe-"
    static let defaultPlannedHours: Double = 8

    private let store: CapabilityProbeStore
    private let notificationCenter: UNUserNotificationCenter
    private let notificationDelegate = CapabilityProbeNotificationDelegate()

    private(set) var state: CapabilityProbeState
    private(set) var lastPermission: CapabilityProbePermissionSnapshot?
    private(set) var lastReportURL: URL?
    var lastNotice: String?
    var lastError: String?
    var isWorking = false

    init(
        store: CapabilityProbeStore = CapabilityProbeStore(
            directory: StoragePaths.capabilityProbeDirectory,
            exportsDirectory: StoragePaths.exportsDirectory
        ),
        notificationCenter: UNUserNotificationCenter = .current()
    ) {
        self.store = store
        self.notificationCenter = notificationCenter
        self.state = store.load()
        self.lastPermission = self.state.permissionAtStart
        self.lastReportURL = store.latestReportURL()
        self.notificationDelegate.center = self
    }

    var hasActiveSession: Bool { state.session != nil }
    var plannedDurationSeconds: Double { state.session?.plannedDurationSeconds ?? 0 }

    func installNotificationDelegate() {
        notificationDelegate.center = self
        notificationCenter.delegate = notificationDelegate
    }

    func handleAppLaunch() async {
        recordActivation(reason: "appLaunch")
        await refreshNotificationSettings()
        await refreshDeliveredObservations()
    }

    func handleAppBecameActive() async {
        recordActivation(reason: "becameActive")
        await refreshNotificationSettings()
        await refreshDeliveredObservations()
    }

    func requestAuthorization() async -> Bool {
        do {
            let granted = try await notificationCenter.requestAuthorization(options: [.alert, .sound])
            await refreshNotificationSettings()
            lastNotice = granted ? "通知权限已授予。请继续进行模拟通知调度。" : "系统没有授予通知权限；模拟通知不会显示。"
            return granted
        } catch {
            lastError = "请求通知权限失败：\(error.localizedDescription)"
            return false
        }
    }

    func refreshNotificationSettings() async {
        let settings = await notificationCenter.notificationSettings()
        let snapshot = CapabilityProbePermissionSnapshot(
            capturedAt: Date(),
            authorizationStatus: Self.authorizationStatusLabel(settings.authorizationStatus),
            alertSetting: Self.notificationSettingLabel(settings.alertSetting),
            soundSetting: Self.notificationSettingLabel(settings.soundSetting),
            notificationCenterSetting: Self.notificationSettingLabel(settings.notificationCenterSetting),
            timeSensitiveSetting: Self.notificationSettingLabel(settings.timeSensitiveSetting),
            scheduledDeliverySetting: Self.notificationSettingLabel(settings.scheduledDeliverySetting),
            lockScreenSetting: Self.notificationSettingLabel(settings.lockScreenSetting),
            criticalAlertSetting: Self.notificationSettingLabel(settings.criticalAlertSetting)
        )
        lastPermission = snapshot
        if state.session != nil && state.permissionAtStart == nil {
            state.permissionAtStart = snapshot
        }
    }

    func refreshDeliveredObservations() async {
        let delivered = await notificationCenter.deliveredNotifications()
        var changed = false
        let now = Date()
        for item in delivered {
            let identifier = item.request.identifier
            guard let index = state.notifications.firstIndex(where: { $0.id == identifier }) else { continue }
            if state.notifications[index].systemNotificationDate == nil {
                state.notifications[index].systemNotificationDate = item.date
                state.notifications[index].deliveredObservedAt = now
                changed = true
            }
        }
        if changed { persist() }
    }

    func startSession(appMode: String, plannedHours: Double? = nil) async {
        guard !isWorking else { return }
        guard state.session == nil else {
            lastError = "已有进行中的 011-0 摸底；先结束它再开始新的。"
            return
        }
        isWorking = true
        defer { isWorking = false }

        await refreshNotificationSettings()

        let now = Date()
        let read = readBattery()
        let session = CapabilityProbeSession(
            id: UUID().uuidString.lowercased(),
            side: "iPhone",
            startedAt: now,
            plannedHours: plannedHours ?? Self.defaultPlannedHours,
            startBatteryPercent: read.percent,
            startBatteryState: read.state,
            appMode: appMode,
            deviceModel: Self.hardwareModelIdentifier(),
            systemVersion: UIDevice.current.systemVersion,
            appVersion: Self.appVersionString()
        )
        state = CapabilityProbeState(
            session: session,
            batteryPoints: [CapabilityProbeBatteryPoint(
                at: now,
                percent: read.percent,
                state: read.state,
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                context: "start"
            )],
            activations: [CapabilityProbeActivationPoint(
                at: now,
                reason: "sessionStart",
                applicationState: applicationStateLabel(),
                lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
            )],
            permissionAtStart: lastPermission
        )
        persist()
        lastError = nil
        lastNotice = "已开始 \(Int(plannedHours ?? Self.defaultPlannedHours)) 小时 011-0 摸底。请先做一次快照、调度模拟通知，再锁屏并断开电脑。"
    }

    /// 调度一条“模拟”本地通知。默认 30 秒后触发，便于锁屏观察。
    @discardableResult
    func scheduleSimulated(delay: TimeInterval = 30) async -> String? {
        guard let session = state.session else {
            lastError = "请先开始 011-0 摸底。"
            return nil
        }
        let seconds = max(1, delay)
        let now = Date()
        let identifier = Self.notificationIdentifierPrefix + UUID().uuidString.lowercased()
        let content = UNMutableNotificationContent()
        content.title = "011-0 能力摸底（模拟）"
        content.body = "这是链路测试通知，不代表健康偏离。点按可记录响应。"
        content.sound = .default
        content.threadIdentifier = "capability-probe"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

        state.notifications.append(CapabilityProbeNotificationRecord(
            id: identifier,
            sessionID: session.id,
            trigger: .simulated,
            scheduledAt: now,
            fireAt: now.addingTimeInterval(seconds)
        ))
        persist()

        do {
            try await notificationCenter.add(request)
            if let index = state.notifications.firstIndex(where: { $0.id == identifier }) {
                state.notifications[index].addedAt = Date()
            }
            persist()
            lastError = nil
            lastNotice = "已调度 1 条模拟通知：约 \(Int(seconds)) 秒后触发。"
            return identifier
        } catch {
            if let index = state.notifications.firstIndex(where: { $0.id == identifier }) {
                state.notifications[index].addError = error.localizedDescription
            }
            persist()
            lastError = "模拟通知调度失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 一次调度四条分散在 8 小时窗口内的模拟通知：30 秒、1h、3h、6h。
    @discardableResult
    func scheduleSimulatedSeries() async -> Int {
        let delays: [TimeInterval] = [30, 3600, 10800, 21600]
        var succeeded = 0
        for delay in delays {
            if await scheduleSimulated(delay: delay) != nil { succeeded += 1 }
        }
        lastNotice = "已调度 \(succeeded)/\(delays.count) 条系列模拟通知：30 秒、1 小时、3 小时、6 小时。均为模拟，不代表健康偏离。"
        return succeeded
    }

    /// 手动记一条快照：会更新电量点、激活点和通知投递/权限状态。
    func recordSnapshot() async {
        recordActivation(reason: "manualSnapshot")
        await refreshNotificationSettings()
        await refreshDeliveredObservations()
        lastNotice = state.session == nil
            ? "已刷新通知权限；当前没有进行中的摸底。"
            : "已记录一次快照并刷新通知权限与投递状态。"
    }

    /// 结束并生成 JSON 报告。报告只含聚合统计、时间和标识符，不含健康数值。
    func endSession(container: ModelContainer?) async {
        guard !isWorking else { return }
        guard let session = state.session else {
            lastError = "当前没有进行中的 011-0 摸底。"
            return
        }
        isWorking = true
        defer { isWorking = false }

        let now = Date()
        await refreshNotificationSettings()
        await refreshDeliveredObservations()
        let permissionEnd = lastPermission
        let pending = await notificationCenter.pendingNotificationRequests()
        let pendingIDs = Set(pending.map(\.identifier))
        for index in state.notifications.indices {
            state.notifications[index].pendingAtEnd = pendingIDs.contains(state.notifications[index].id)
        }
        state.permissionAtEnd = permissionEnd

        let read = readBattery()
        var endedSession = session
        endedSession.endedAt = now
        endedSession.endBatteryPercent = read.percent
        endedSession.endBatteryState = read.state
        state.session = endedSession
        state.batteryPoints.append(CapabilityProbeBatteryPoint(
            at: now,
            percent: read.percent,
            state: read.state,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            context: "end"
        ))
        persist()

        let sampleSummary = Self.collectSampleSummary(container: container, session: endedSession, generatedAt: now)
        let observerSummary = Self.collectObserverSummary(events: BackgroundObserverEventLog().load(), session: endedSession, generatedAt: now)
        let batterySummary = Self.collectBatterySummary(session: endedSession, points: state.batteryPoints)
        let diagnosticsSummary = Self.collectDiagnosticsSummary(
            events: SyncDiagnostics.events(atDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()),
            session: endedSession,
            generatedAt: now
        )
        let notificationSummary = Self.collectNotificationSummary(records: state.notifications)
        let report = CapabilityProbeReport(
            schemaVersion: 1,
            generatedAt: now,
            session: endedSession,
            notifications: state.notifications,
            notificationSummary: notificationSummary,
            permissionAtStart: state.permissionAtStart,
            permissionAtEnd: permissionEnd,
            samples: sampleSummary,
            observer: observerSummary,
            battery: batterySummary,
            activations: state.activations,
            diagnostics: diagnosticsSummary,
            limitations: Self.limitations()
        )

        do {
            let url = try store.writeReport(report)
            lastReportURL = url
            state = CapabilityProbeState()
            try? store.save(state)
            lastError = nil
            lastNotice = "已结束摸底并生成报告：\(url.lastPathComponent)。可在“文件 → HealthExports”取走，也可点上方分享。"
        } catch {
            lastError = "报告写入失败：\(error.localizedDescription)。可再点一次“结束并生成报告”重试。"
        }
    }

    func clearSession() {
        state = CapabilityProbeState()
        try? store.save(state)
        lastNotice = "已清除未完成的 011-0 摸底状态（已生成的报告文件仍在 HealthExports）。"
    }

    // MARK: - Delegate callbacks

    func noteWillPresent(identifier: String, at date: Date) {
        guard let index = state.notifications.firstIndex(where: { $0.id == identifier }) else { return }
        if state.notifications[index].willPresentAt == nil {
            state.notifications[index].willPresentAt = date
            persist()
        }
    }

    func noteResponse(identifier: String, action: String, isDefaultAction: Bool, at date: Date) {
        guard let index = state.notifications.firstIndex(where: { $0.id == identifier }) else { return }
        state.notifications[index].responseAt = date
        state.notifications[index].responseAction = action
        state.notifications[index].responseDefaultAction = isDefaultAction
        persist()
        lastNotice = "已记录通知响应（\(action)）。"
    }

    // MARK: - Private

    private func persist() {
        do {
            try store.save(state)
        } catch {
            lastError = "011-0 状态保存失败：\(error.localizedDescription)"
        }
    }

    private func recordActivation(reason: String) {
        guard state.session != nil else { return }
        let now = Date()
        let read = readBattery()
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        state.activations.append(CapabilityProbeActivationPoint(
            at: now,
            reason: reason,
            applicationState: applicationStateLabel(),
            lowPowerMode: lowPower
        ))
        state.batteryPoints.append(CapabilityProbeBatteryPoint(
            at: now,
            percent: read.percent,
            state: read.state,
            lowPowerMode: lowPower,
            context: reason
        ))
        persist()
    }

    private func readBattery() -> (percent: Double?, state: String) {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let percent = level >= 0 ? Double(level) * 100 : nil
        let state: String
        switch device.batteryState {
        case .unknown: state = "unknown"
        case .unplugged: state = "unplugged"
        case .charging: state = "charging"
        case .full: state = "full"
        @unknown default: state = "unknown"
        }
        return (percent, state)
    }

    private func applicationStateLabel() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    private static func hardwareModelIdentifier() -> String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        var identifier = ""
        for child in mirror.children {
            guard let value = child.value as? Int8, value != 0 else { continue }
            identifier.append(Character(UnicodeScalar(UInt8(bitPattern: value))))
        }
        return identifier.isEmpty ? "unknown" : identifier
    }

    private static func authorizationStatusLabel(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }

    private static func notificationSettingLabel(_ setting: UNNotificationSetting) -> String {
        switch setting {
        case .notSupported: return "notSupported"
        case .disabled: return "disabled"
        case .enabled: return "enabled"
        @unknown default: return "unknown"
        }
    }

    private static func appVersionString() -> String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "unknown"
    }

    // MARK: - Report assembly

    static func collectNotificationSummary(records: [CapabilityProbeNotificationRecord]) -> CapabilityProbeNotificationSummary {
        var willPresent: [Double] = []
        var deliveredDate: [Double] = []
        var response: [Double] = []
        for record in records {
            if let value = record.willPresentAt { willPresent.append(value.timeIntervalSince(record.fireAt)) }
            if let value = record.systemNotificationDate { deliveredDate.append(value.timeIntervalSince(record.fireAt)) }
            if let value = record.responseAt { response.append(value.timeIntervalSince(record.fireAt)) }
        }
        return CapabilityProbeNotificationSummary(
            scheduledCount: records.count,
            addedCount: records.filter { $0.addedAt != nil }.count,
            addErrorCount: records.filter { $0.addError != nil }.count,
            simulatedCount: records.filter { $0.trigger == .simulated }.count,
            deviationCount: records.filter { $0.trigger == .deviation }.count,
            willPresentCount: records.filter { $0.willPresentAt != nil }.count,
            deliveredListCount: records.filter { $0.systemNotificationDate != nil }.count,
            deliveredObservedCount: records.filter { $0.deliveredObservedAt != nil }.count,
            responseCount: records.filter { $0.responseAt != nil }.count,
            pendingAtEndCount: records.filter { $0.pendingAtEnd == true }.count,
            willPresentDelay: CapabilityProbeTimingSummary(offsetsSeconds: willPresent),
            deliveredDateDelay: CapabilityProbeTimingSummary(offsetsSeconds: deliveredDate),
            responseDelay: CapabilityProbeTimingSummary(offsetsSeconds: response),
            note: "延迟均以 fireAt 为零点（秒），来自应用内可观测的回调/系统投递列表，不是系统实际显示时间。本轮所有记录都是 simulated；deviationCount 应为 0，真实偏离链路未测。"
        )
    }

    private static func collectSampleSummary(
        container: ModelContainer?,
        session: CapabilityProbeSession,
        generatedAt: Date
    ) -> CapabilityProbeSampleSummary {
        guard let container else {
            return CapabilityProbeSampleSummary(
                endedInWindowCount: 0,
                observedInWindowCount: 0,
                byType: [],
                bySource: [],
                arrivalDelay: CapabilityProbeTimingSummary(),
                note: "SwiftData 容器不可用（可能处于演示模式或尚未初始化），未统计样本。"
            )
        }
        let start = session.startedAt
        let context = container.mainContext
        do {
            let endedPredicate = #Predicate<SampleEntity> { sample in
                sample.endDate >= start && sample.endDate <= generatedAt && sample.observedAt <= generatedAt
            }
            let ended = try context.fetch(FetchDescriptor<SampleEntity>(predicate: endedPredicate))
            let observedPredicate = #Predicate<SampleEntity> { sample in
                sample.observedAt >= start && sample.observedAt <= generatedAt
            }
            let observedCount = try context.fetchCount(FetchDescriptor<SampleEntity>(predicate: observedPredicate))
            let delays = ended.map { $0.observedAt.timeIntervalSince($0.endDate) }
            return CapabilityProbeSampleSummary(
                endedInWindowCount: ended.count,
                observedInWindowCount: observedCount,
                byType: CapabilityProbeAggregation.buckets(ended.map(\.typeIdentifier)),
                bySource: CapabilityProbeAggregation.buckets(ended.map { $0.sourceName ?? "unknown" }),
                arrivalDelay: CapabilityProbeTimingSummary(offsetsSeconds: delays),
                note: "endedInWindow=endDate∈[开始,生成时刻] 且 observedAt≤生成时刻；observedInWindow=observedAt 在窗口内。arrivalDelay=observedAt−endDate（HealthKit 样本结束→本地入库），不是系统送达时间；不含健康值。"
            )
        } catch {
            return CapabilityProbeSampleSummary(
                endedInWindowCount: 0,
                observedInWindowCount: 0,
                byType: [],
                bySource: [],
                arrivalDelay: CapabilityProbeTimingSummary(),
                note: "样本统计失败：\(error.localizedDescription)"
            )
        }
    }

    private static func collectObserverSummary(
        events: [BackgroundObserverEvent],
        session: CapabilityProbeSession,
        generatedAt: Date
    ) -> CapabilityProbeObserverSummary {
        let inWindow = events.filter { $0.at >= session.startedAt && $0.at <= generatedAt }
        return CapabilityProbeObserverSummary(
            logCount: events.count,
            inWindowCount: inWindow.count,
            errorCount: inWindow.filter(\.isError).count,
            outcomeBuckets: CapabilityProbeAggregation.buckets(inWindow.map { $0.isError ? "error" : "ok" }),
            note: "BackgroundObserverEventLog 最多保留 50 条（最新在前），超限时计数是下限。事件只由后台回调写入。"
        )
    }

    private static func collectBatterySummary(
        session: CapabilityProbeSession,
        points: [CapabilityProbeBatteryPoint]
    ) -> CapabilityProbeBatterySummary {
        let percents = points.compactMap(\.percent)
        let durationHours = max(0, (session.endedAt ?? session.startedAt).timeIntervalSince(session.startedAt)) / 3600
        let drop: Double?
        if let start = session.startBatteryPercent, let end = session.endBatteryPercent {
            drop = start - end
        } else {
            drop = nil
        }
        var perHour: Double?
        if let drop, durationHours > 0 { perHour = drop / durationHours }
        return CapabilityProbeBatterySummary(
            pointCount: points.count,
            startPercent: session.startBatteryPercent,
            endPercent: session.endBatteryPercent,
            minPercent: percents.min(),
            maxPercent: percents.max(),
            dropPercent: drop,
            durationHours: durationHours,
            percentPointsPerHour: perHour,
            lowPowerModePointCount: points.filter(\.lowPowerMode).count,
            note: "电量为 UIDevice.batteryLevel×100 的抽样点（开始、结束、前台激活、手动快照）；dropPercent=开始−结束；仅量级参考，不能归因系统功耗，也未测 8h 总耗电。"
        )
    }

    private static func collectDiagnosticsSummary(
        events: [SyncDiagnosticEvent],
        session: CapabilityProbeSession,
        generatedAt: Date
    ) -> CapabilityProbeDiagnosticsSummary {
        let inWindow = events.filter { $0.at >= session.startedAt && $0.at <= generatedAt }
        return CapabilityProbeDiagnosticsSummary(
            eventCount: events.count,
            inWindowCount: inWindow.count,
            byKind: CapabilityProbeAggregation.buckets(inWindow.map(\.kind)),
            note: "SyncDiagnostics 每端最多 400 条（超限裁半），这里只统计 iPhone 当前文件在本轮时间窗内的事件。"
        )
    }

    private static func limitations() -> [String] {
        [
            "本轮只调度模拟通知（trigger=simulated），没有让真实生理偏离触发任何提醒；模拟链路通过不代表 011d 偏离检测或 011e 提醒队列已实现。",
            "通知是否真的被人看见无法程序化观察：前台 willPresent 只说明 delegate 被调用；systemNotificationDate/deliveredObservedAt 来自系统 deliveredNotifications() 快照；是否在锁屏可见仍须人工记录，记为未知。",
            "前台 willPresent、投递列表的时间与响应延迟以 fireAt 为零点，可能因系统时钟精度出现负值；负值单独计 negativeCount，不进入分位。",
            "样本到达延迟为 observedAt−endDate，不是 HealthKit 系统送达时间；只统计 endDate 在窗口内、且 observedAt≤生成时刻的样本。",
            "BackgroundObserverEventLog 最多 50 条、SyncDiagnostics 每端最多 400 条；超过时可能截断，相应计数为下限。",
            "电池只有抽样点位和 UIDevice 接口，没有系统级 8h 总耗电、后台策略或长期耗电测量；耗电目标需要独立实测。",
            "报告是结束时刻快照，结束之后才到达的样本、投递或点击不会进入本次报告。",
            "报告含聚合计数、时间、标识符、设备型号与来源名称；来源名称可能含设备名等可识别信息，不含 HealthKit 数值或健康明细，对外分享前须脱敏。"
        ]
    }
}
