import SwiftUI
import SwiftData
import UserNotifications
import HealthSyncCore

/// 011j 实时偏离提醒的开关、通知权限入口和可见的当前状态。
/// 不新增另一个 tab；默认关闭，开启后仅真实模式的已保存样本会触发 011d/011e 状态机。
struct LiveStatusIntegrationView: View {
    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var modelContext
    @Environment(CollectionCoordinator.self) private var coordinator
    @State private var integration = LiveStatusIntegrationCoordinator.shared
    @State private var isBusy = false
    @State private var notice: String?

    var body: some View {
        List {
             Section("011j 实时偏离提醒") {
                Toggle("启用本机实时偏离提醒", isOn: Binding(
                    get: { integration.isEnabled },
                    set: { integration.setEnabled($0) }
                ))
                .accessibilityIdentifier("live.integration.enabled")
                .disabled(app.isDemo || isBusy)
                 Text(app.isDemo ? demoModeDescription : "默认关闭。启用并授权通知后，真实模式的已保存心率样本会进入 011d/011e 判定，仅在符合规则的偏离事件发生时提醒；每日定时自评已暂停。不是自动心理压力评分，也不推断原因。")
                    .font(.caption2).foregroundStyle(.secondary)
                if let notice { Text(notice).font(.caption).foregroundStyle(.teal) }
            }
            Section("当前状态") {
                LabeledContent("通知权限", value: authorizationText)
                    .accessibilityIdentifier("live.integration.authorization")
                LabeledContent("最近刷新结果", value: refreshOutcomeText)
                    .accessibilityIdentifier("live.integration.refreshOutcome")
                LabeledContent("最近评估时点", value: lastAssessmentAtText)
                    .accessibilityIdentifier("live.integration.lastAssessmentAt")
                LabeledContent("输入截止（assessment.asOf）", value: lastEvidenceAtText)
                    .accessibilityIdentifier("live.integration.evidenceAt")
                LabeledContent("评估规则版本", value: integration.lastAssessmentPolicyVersion ?? "本次启动尚未评估")
                    .accessibilityIdentifier("live.integration.policyVersion")
                LabeledContent("提醒策略版本", value: integration.state.engine.policy.policyVersion)
                    .accessibilityIdentifier("live.integration.notificationPolicyVersion")
                LabeledContent("本次启动最近判定", value: integration.lastEvaluationStatus?.displayName ?? "本次启动尚未评估")
                    .accessibilityIdentifier("live.integration.lastStatus")
                LabeledContent("最近评估事件", value: lastEventText)
                    .accessibilityIdentifier("live.integration.lastEvent")
                LabeledContent("最近抑制原因", value: lastSuppressionText)
                    .accessibilityIdentifier("live.integration.lastSuppression")
                LabeledContent("偏离提醒提交成功", value: submittedCountText)
                    .accessibilityIdentifier("live.integration.submittedCount")
                LabeledContent("偏离提醒提交失败", value: submitFailedCountText)
                    .accessibilityIdentifier("live.integration.submitFailedCount")
                LabeledContent("待重试提交", value: pendingSubmissionsText)
                    .accessibilityIdentifier("live.integration.pendingSubmissions")
                LabeledContent("系统送达", value: integration.deliveryUnknown ? "未知（未观测）" : "未知")
                    .accessibilityIdentifier("live.integration.deliveryUnknown")
                Text("以上评估时点、数据截止、抑制原因与提交计数是本次启动的内存记录，重启后清空；已保存的上次评估与当前判定仍单独显示，不代表本次启动已重新评估。系统接受请求不等于送达，送达当前未观测。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("live.integration.memoryOnlyNote")
                LabeledContent("当前判定（已保存）", value: integration.state.lastAssessmentStatus?.displayName ?? "尚未评估")
                LabeledContent("上次保存的评估时点", value: integration.state.lastEvaluatedAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "尚未评估")
                    .accessibilityIdentifier("live.integration.persistedLastEvaluatedAt")
                LabeledContent("待评卡", value: integration.pendingCard == nil ? "没有" : (integration.pendingCard?.id ?? "有"))
                if let card = integration.pendingCard {
                    Text("待评提示：\(card.nextTrigger?.promptText ?? "现在感觉怎么样？")")
                        .font(.callout)
                        .accessibilityIdentifier("live.integration.pendingPrompt")
                }
                Text(integration.lastRefreshSummary).font(.caption).foregroundStyle(.secondary)
                if let error = integration.lastError {
                    Text(error).font(.caption).foregroundStyle(.orange).accessibilityIdentifier("live.integration.error")
                }
            }
            Section("操作") {
                Button("请求通知权限（系统弹窗）") {
                    Task {
                        isBusy = true
                        let granted = await integration.requestNotificationAuthorization()
                        if granted {
                            notice = integration.isEnabled
                                ? "已获得通知授权；符合规则的偏离事件可提醒，每日定时自评已暂停。"
                                : "已获得通知授权；启用上方开关后，符合规则的偏离事件才会提醒；每日定时自评已暂停。"
                        } else {
                            notice = "通知权限未授予；符合规则的偏离提醒会被记作 authorizationDenied 抑制。"
                        }
                        isBusy = false
                    }
                }
                .accessibilityIdentifier("live.integration.requestPermission")
                .disabled(app.isDemo || isBusy)
                Button("刷新通知权限与当前评估") {
                    Task {
                        isBusy = true
                        await integration.refreshNotificationAuthorizationStatus()
                        await integration.refreshOrQueue(context: modelContext, isDemo: app.isDemo, trigger: .manual)
                        notice = integration.lastRefreshSummary
                        isBusy = false
                    }
                }
                .accessibilityIdentifier("live.integration.refresh")
                .disabled(isBusy || app.isDemo)
                if !integration.isEnabled {
                    Text("开关关闭时，「刷新」只提示未启用，不会读样本或创建通知。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Section("每日定时自评（已暂停）") {
                Text("每日五窗定时自评已暂停，包括积累期和睡前提醒；不会因到点创建待评卡、弹出页面或催评。历史评分、主动自评和每日回顾入口仍保留。后台采集与判定照常，只有符合现行双向偏离规则的事件才会提醒，并沿用原有时效、去重、催评与追问规则。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("live.schedule.paused")
                Text("暂停期间不提供定时时间设置，也不显示下一次定时提醒。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Section("查看与边界") {
                NavigationLink("打开手机状态页（含待评卡）") {
                    PhoneStatusHomeView(isFixture: false)
                }
                Text("通知只含标题「生理状态提醒」与四选一/自评问题；不含健康数值或原因。点按通知会打开 App 的当前待评卡，默认完成评分后卡片记为 rated；可跳过、撤回或恢复。通知的送达时间、专注模式、重启后的生存与双端一致性仍需真机验收。")
                    .font(.caption2).foregroundStyle(.secondary)
                 Text("当前是 011j 实时偏离提醒：阈值来自 011c/011d/011e 策略，尚未真机或历史回放验收。长期观察候选版与检查表见 011j 报告。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("实时偏离提醒")
        .navigationBarTitleDisplayMode(.inline)
        .task { await integration.refreshNotificationAuthorizationStatus() }
    }

    private var lastAssessmentAtText: String {
        integration.lastAssessmentAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "本次启动尚未评估"
    }

    private var lastEvidenceAtText: String {
        integration.lastAssessmentEvidenceAt.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "本次启动尚未评估"
    }

    private var lastEventText: String {
        if let id = integration.lastEvaluationEventID { return id }
        return integration.lastAssessmentAt == nil ? "本次启动尚未评估" : "无活动事件"
    }

    private var lastSuppressionText: String {
        guard integration.lastAssessmentAt != nil else { return "本次启动尚未评估" }
        guard let reason = integration.lastSuppressionReason else { return "无" }
        return "\(reason.displayName)（\(integration.lastSuppressionCount) 条）"
    }

    private var submittedCountText: String {
        integration.lastAssessmentAt == nil ? "本次启动尚未评估" : "\(integration.lastSubmittedCount) 条"
    }

    private var submitFailedCountText: String {
        integration.lastAssessmentAt == nil ? "本次启动尚未评估" : "\(integration.lastSubmitFailedCount) 条"
    }

    private var pendingSubmissionsText: String {
        integration.pendingSubmissionCount == 0 ? "无" : "\(integration.pendingSubmissionCount) 条待重试"
    }

    private var authorizationText: String {
        switch integration.notificationAuthorizationStatus {
        case .notDetermined: return "未决定"
        case .denied: return "已拒绝"
        case .authorized: return "已授权"
        case .provisional: return "临时授权"
        case .ephemeral: return "短期授权"
        @unknown default: return "未知"
        }
    }

    private var demoModeDescription: String {
        if integration.isEnabled {
            return "当前是演示模式。此开关显示真实模式已启用的设置，但演示模式不能修改；固定样例不会写事件、待评卡或系统通知。"
        }
        return "当前是演示模式。固定样例不会写事件、待评卡或系统通知；请切回真实模式再启用。"
    }

    /// 区分禁用/演示、取消与库不可读/失败；不能用同一个 skipped 文案掩盖原因。
    private var refreshOutcomeText: String {
        guard let outcome = integration.lastRefreshOutcome else { return "本次启动尚未刷新" }
        if outcome == .skippedDisabled {
            if app.isDemo { return "已跳过（演示模式）" }
            if !integration.isEnabled { return "已跳过（未启用）" }
        }
        if outcome == .failed {
            if integration.lastSkippedReason == "cancelled" { return "未完成（已取消）" }
            return integration.lastError.map { "失败：\($0)" } ?? "评估或提交失败"
        }
        return outcome.displayName
    }
}
