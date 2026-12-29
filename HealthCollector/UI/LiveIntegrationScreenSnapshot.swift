import Foundation
import SwiftUI
import SwiftData
import HealthSyncCore

/// DEF-011-005：状态首页 / 根视图不再在自身 body 的观察追踪期间读取共享
/// `LiveStatusIntegrationCoordinator` 的可变属性。大视图只持有由极小观察视图
/// 写回的纯值；协调器读取、派生与 onChange 触发都集中在下面的小视图里。
struct LiveIntegrationScreenSnapshot: Equatable, Sendable {
    /// 当前真实待评（定时自评优先）的 id；用于首页待评卡是否仍有效，以及变化时重读。
    let pendingPromptID: String?
    /// 仅 outcome == .failed 时由 lastError 组合出的可见文案；其他 outcome 必须为 nil。
    let failureMessage: String?
    /// 每次评估都会推进；变化时记一次探针并触发首页 reload。
    let lastEvaluatedAt: Date?
    let enabled: Bool
    /// 通知 sheet 当前呈现的事件 id（仅 Root 的极小宿主 View 使用）。
    let presentedNotificationEventID: String?
    /// 历史写入尝试完成后的瞬态修订号；只触发重读，不重复记 lastEvaluatedAt 探针。
    let journalRevision: Int
    /// DEF-011-001：双端提醒账本变化（收到另一端评分或完成、重连合并）触发首页重读，统计只取有效值。
    let deviceRoundLedger: DeviceNotificationRoundLedger

    init(
        pendingPromptID: String? = nil,
        refreshOutcome: LiveStatusRefreshOutcome? = nil,
        lastError: String? = nil,
        lastEvaluatedAt: Date? = nil,
        enabled: Bool = false,
        presentedNotificationEventID: String? = nil,
        journalRevision: Int = 0,
        deviceRoundLedger: DeviceNotificationRoundLedger = DeviceNotificationRoundLedger()
            ) {
        self.pendingPromptID = pendingPromptID
        self.failureMessage = Self.failureMessage(outcome: refreshOutcome, lastError: lastError)
        self.lastEvaluatedAt = lastEvaluatedAt
        self.enabled = enabled
        self.presentedNotificationEventID = presentedNotificationEventID
        self.journalRevision = journalRevision
        self.deviceRoundLedger = deviceRoundLedger
    }

    /// 原文案与判定保持不变：只有明确失败且 lastError 非 nil 才显示。
    static func failureMessage(outcome: LiveStatusRefreshOutcome?, lastError: String?) -> String? {
        guard outcome == .failed, let lastError else { return nil }
        return "实时评估刷新失败：\(lastError)"
    }
}

/// 首页一次观察需要做的事：只写必要纯值；只有 pending id / lastEvaluatedAt / enabled
/// 改变才 reload；enabled 与 lastEvaluatedAt 本身不写入首页大状态。
struct LiveIntegrationHomeUpdate: Equatable, Sendable {
    let pendingPromptID: String?
    let failureMessage: String?
    let isInitial: Bool
    let updatesPendingPromptID: Bool
    let updatesFailureMessage: Bool
    let reloadForPendingPromptChange: Bool
    let reloadForEvaluationChange: Bool
    let logsLastEvaluatedAtProbe: Bool

    var shouldReload: Bool { reloadForPendingPromptChange || reloadForEvaluationChange }
}

enum LiveIntegrationScreenLogic {
    /// `previous == nil` 表示视图首次出现：只为初始渲染补上纯值镜像，
    /// 不记探针、不 reload（首次读取仍由首页自己的 `.task` 负责，避免重复）。
    static func homeUpdate(
        previous: LiveIntegrationScreenSnapshot?,
        current: LiveIntegrationScreenSnapshot
    ) -> LiveIntegrationHomeUpdate {
        guard let previous else {
            return LiveIntegrationHomeUpdate(
                pendingPromptID: current.pendingPromptID,
                failureMessage: current.failureMessage,
                isInitial: true,
                updatesPendingPromptID: true,
                updatesFailureMessage: true,
                reloadForPendingPromptChange: false,
                reloadForEvaluationChange: false,
                logsLastEvaluatedAtProbe: false
            )
        }
        let pendingChanged = previous.pendingPromptID != current.pendingPromptID
        let evaluatedChanged = previous.lastEvaluatedAt != current.lastEvaluatedAt
        let journalChanged = previous.journalRevision != current.journalRevision
        let ledgerChanged = previous.deviceRoundLedger != current.deviceRoundLedger
        return LiveIntegrationHomeUpdate(
            pendingPromptID: current.pendingPromptID,
            failureMessage: current.failureMessage,
            isInitial: false,
            updatesPendingPromptID: pendingChanged,
            updatesFailureMessage: previous.failureMessage != current.failureMessage,
            reloadForPendingPromptChange: pendingChanged,
            reloadForEvaluationChange: evaluatedChanged || previous.enabled != current.enabled || journalChanged || ledgerChanged,
            logsLastEvaluatedAtProbe: evaluatedChanged
        )
    }
}

/// 极小的观察子 View：只有这里读取共享协调器。它不构建首页的任何内容，
/// body 仅为零尺寸透明占位 + onChange；首页大 body 不会因协调器写入被追踪。
struct LiveIntegrationHomeObserver: View {
    @Binding var pendingPromptID: String?
    @Binding var failureMessage: String?
    let onReload: () -> Void

    @State private var integration = LiveStatusIntegrationCoordinator.shared
    /// 已被本观察者处理的快照；作为下一次比较的前值，避免 onAppear 与首次 onChange 重复消费。
    @State private var observedSnapshot: LiveIntegrationScreenSnapshot?

    private var snapshot: LiveIntegrationScreenSnapshot {
        LiveIntegrationScreenSnapshot(
            pendingPromptID: integration.currentPendingPrompt()?.id,
            refreshOutcome: integration.lastRefreshOutcome,
            lastError: integration.lastError,
            lastEvaluatedAt: integration.state.lastEvaluatedAt,
            enabled: integration.state.enabled,
            journalRevision: integration.journalRevision,
            deviceRoundLedger: integration.state.deviceRoundLedger
        )
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // 不用 onChange(initial: true)：它的首次回调 old 与 current 相同，无法与“真实无变化”区分。
            // 首次出现由 onAppear 以 previous == nil 同步纯值（不 reload、不记探针）；之后 onChange 处理真实变化。
            .onAppear { apply(previous: observedSnapshot, current: snapshot) }
            .onChange(of: snapshot) { previous, current in
                // observedSnapshot 是已处理的前值，可防范 onAppear 已消费而首次 onChange 重复回调。
                apply(previous: observedSnapshot ?? previous, current: current)
            }
    }

    private func apply(previous: LiveIntegrationScreenSnapshot?, current: LiveIntegrationScreenSnapshot) {
        guard previous != current else { return }
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        if update.updatesPendingPromptID { pendingPromptID = update.pendingPromptID }
        if update.updatesFailureMessage { failureMessage = update.failureMessage }
        if update.logsLastEvaluatedAtProbe {
            PerformanceProbe011p.event("def005.onChange.lastEvaluatedAt")
        }
        observedSnapshot = current
        if update.shouldReload { onReload() }
    }
}

extension View {
    /// 在首页大视图的外层挂一个零尺寸观察者；协调器的可变属性只在观察者内部读取。
    func observeLiveIntegrationForHome(
        pendingPromptID: Binding<String?>,
        failureMessage: Binding<String?>,
        onReload: @escaping () -> Void
    ) -> some View {
        background(
            LiveIntegrationHomeObserver(
                pendingPromptID: pendingPromptID,
                failureMessage: failureMessage,
                onReload: onReload
            )
        )
    }
}

/// 极小的通知 sheet 宿主：只在自身 body 读取共享协调器的通知呈现状态，
/// 把解析后的纯值 prompt 传给 sheet 内容。Root 自己的 body 不再接触这些属性。
struct LiveIntegrationNotificationSheetHost<Content: View>: View {
    let app: AppState
    let coordinator: CollectionCoordinator
    let background: BackgroundDeliveryManager
    let container: ModelContainer
    private let content: () -> Content

    @State private var integration = LiveStatusIntegrationCoordinator.shared
    @State private var uiTestNotificationPrompt: PhonePendingPrompt?

    init(
        app: AppState,
        coordinator: CollectionCoordinator,
        background: BackgroundDeliveryManager,
        container: ModelContainer,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.app = app
        self.coordinator = coordinator
        self.background = background
        self.container = container
        self.content = content
        // 011j-2 UI 烟测专用：仅由启动参数注入一条偏离通知待评，不写判定或提醒状态。
        _uiTestNotificationPrompt = State(initialValue: ProcessInfo.processInfo.arguments.contains("-UITestNotificationRatingFixture")
            ? PhonePendingPrompt(id: "ui-test-notification-011j2", dueAt: Date().addingTimeInterval(-120), message: "这是一条用于验证通知自评页的提醒。", ratingContext: .deviationPrompt)
            : nil)
    }

    var body: some View {
        let isSheetPresented = integration.presentedNotificationEventID != nil || uiTestNotificationPrompt != nil
        let prompt = integration.pendingPromptForPresentedNotification() ?? uiTestNotificationPrompt
        content()
            .sheet(isPresented: Binding(
                get: { isSheetPresented },
                set: { isPresented in
                    guard !isPresented else { return }
                    integration.clearPresentedNotification()
                    uiTestNotificationPrompt = nil
                }
            )) {
                // DEF-011-008：只按所点事件展示独立待评入口，
                // 不再用 PhoneStatusHomeView 作为通知 sheet 的承载页。
                NavigationStack {
                    NotificationPendingRatingView(prompt: prompt)
                }
                .environment(app)
                .environment(coordinator)
                .environment(background)
                .environment(ExportOperationRegistry.shared)
                .modelContainer(container)
            }
            .alert("已完成", isPresented: Binding(
                get: { integration.notificationTapNotice != nil },
                set: { isPresented in
                    guard !isPresented else { return }
                    integration.clearNotificationTapNotice()
                }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(integration.notificationTapNotice ?? "该提醒已完成")
            }
    }
}

/// Root 用的小 ViewModifier：自身不读取协调器属性，仅把 content 交给上面的小宿主 View。
struct LiveIntegrationNotificationSheetModifier: ViewModifier {
    let app: AppState
    let coordinator: CollectionCoordinator
    let background: BackgroundDeliveryManager
    let container: ModelContainer

    func body(content: Content) -> some View {
        LiveIntegrationNotificationSheetHost(
            app: app, coordinator: coordinator, background: background, container: container
        ) {
            content
        }
    }
}
