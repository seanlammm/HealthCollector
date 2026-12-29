import SwiftUI
import SwiftData
import HealthSyncCore

/// DEF-011-008：通知点击后的独立待评入口。
/// 不挂载状态首页、不读取快照或曲线；只按所点事件展示这一条可评分待评。
/// 011j-3：定时提醒与偏离通知都使用同一份留页自评（五档 + 同页选填明细 + 底部确认退出）。
@MainActor
struct NotificationPendingRatingView: View {
    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var modelContext
    @Environment(CollectionCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @State private var integration = LiveStatusIntegrationCoordinator.shared
    @State private var prompt: PhonePendingPrompt?
    @State private var notice: String?
    @State private var isWorking = false

    /// 由 RootView 在 sheet 打开时按所点事件取值；随后保存为本视图的稳定快照，
    /// 评分完成导致 integration 解析为 nil 时也不会把画面换成另一条待评。
    init(prompt: PhonePendingPrompt?) {
        _prompt = State(initialValue: prompt)
    }

    var body: some View {
        Group {
            if let prompt {
                SelfRatingEditorView(
                    prompt: prompt,
                    idPrefix: "status.notification",
                    navigationTitleText: "待评提醒",
                    allowsCancel: false,
                    externalBusy: isWorking,
                    externalNotice: notice,
                    isPromptCurrent: {
                        integration.pendingPromptForPresentedNotification()?.id == prompt.id
                    },
                    onSleep: { answerSleep(prompt) },
                    onSkip: { skip(prompt) },
                    onClose: { closeSheet() },
                    onMotion: { confirmMotion(prompt) },
                    onManualEnd: { endActiveEpisode(prompt) }
                )
            } else {
                invalidScreen
            }
        }
        .navigationTitle("待评提醒")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var invalidScreen: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle").font(.largeTitle).foregroundStyle(.secondary)
            Text("此提醒已处理或已失效").font(.headline)
            Text("不会为它再次生成待评，也不会显示其他提醒的内容。")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("关闭") { closeSheet() }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("status.notification.close")
        }
        .padding(24)
        .accessibilityIdentifier("status.notification.expired")
    }

    private func closeSheet() {
        integration.clearPresentedNotification()
        dismiss()
    }

    private func skip(_ prompt: PhonePendingPrompt) {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        guard !app.isDemo else { closeSheet(); return }
        guard integration.recordSkip(eventID: prompt.id, at: Date()) else {
            notice = "此提醒已处理或已失效。"
            return
        }
        closeSheet()
    }

    /// 011r-1：点通知进来的待评也可把这次偏离确认为运动；保留原判定，不填压力等级。
    private func confirmMotion(_ prompt: PhonePendingPrompt) {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        guard !app.isDemo else { closeSheet(); return }
        guard prompt.ratingContext == .deviationPrompt,
              integration.confirmMotion(eventID: prompt.id, at: Date()) else {
            notice = "此提醒已确认过运动或已失效。"
            return
        }
        closeSheet()
    }

    /// 011r-1：点通知进来的待评也可手动结束当前活动偏离事件，停止其后续提醒。
    private func endActiveEpisode(_ prompt: PhonePendingPrompt) {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        guard !app.isDemo else { closeSheet(); return }
        guard prompt.ratingContext == .deviationPrompt,
              integration.state.tracker.activeEpisodeID == prompt.id,
              integration.endActiveEpisode(at: Date()) else {
            notice = "当前没有可手动结束的活动偏离事件。"
            return
        }
        closeSheet()
    }

    /// 011j-1：独立睡眠回答。原提醒时间来自 prompt.dueAt，不替换成点击时间；
    /// 五档评分完全没有写入。
    private func answerSleep(_ prompt: PhonePendingPrompt) {
        guard !isWorking else { return }
        if let blocked = SnapshotWritePolicy.subjectiveRatingSaveBlockedReason(isExportingSnapshot: coordinator.isExportingSnapshot) {
            notice = blocked; return
        }
        isWorking = true
        defer { isWorking = false }
        if !app.isDemo, integration.pendingPromptForPresentedNotification()?.id != prompt.id {
            notice = "此提醒已处理或已失效。"; return
        }
        let now = Date()
        do {
            let answer = try SubjectiveSleepAnswerRepository(context: modelContext, isDemo: app.isDemo).record(
                promptID: prompt.id, context: prompt.ratingContext, reminderAt: prompt.dueAt, at: now,
                promptEventID: prompt.id, promptIntentID: prompt.intentID
            )
            if !app.isDemo {
                guard integration.recordSleepingAtReminder(eventID: prompt.id, answerID: answer.id, at: now) else {
                    notice = "此提醒已处理或已失效。"; return
                }
            }
            closeSheet()
        } catch {
            notice = "保存失败：\\(error.localizedDescription)"
        }
    }
}
