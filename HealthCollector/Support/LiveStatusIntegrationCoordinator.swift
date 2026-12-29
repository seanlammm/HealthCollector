import Foundation
import HealthSyncCore
import Observation
import SwiftData
import UserNotifications

/// 允许测试替身核对系统通知提交/撤销；应用运行时由 UNUserNotificationCenter 实现。
@MainActor
protocol LiveStatusNotificationCentering: AnyObject {
    func notificationAuthorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

@MainActor
extension UNUserNotificationCenter: LiveStatusNotificationCentering {
    func notificationAuthorizationStatus() async -> UNAuthorizationStatus {
        await notificationSettings().authorizationStatus
    }
}

/// 一次 refresh 的结果；调用方可区分已评估、未启用、正忙跳过与失败。
enum LiveStatusRefreshOutcome: String, Equatable, Sendable {
    case evaluated
    case skippedDisabled
    case skippedBusy
    case failed

    var displayName: String {
        switch self {
        case .evaluated: return "已评估"
        case .skippedDisabled: return "已跳过（未启用或演示模式）"
        case .skippedBusy: return "已跳过（正在刷新）"
        case .failed: return "评估或提交失败"
        }
    }
}

/// 触发一次实时评估的来源，用于诊断/评估历史核对；不改变判定算法。
enum LiveStatusRefreshTrigger: String, Equatable, Sendable {
    case startup
    case foregroundActive
    case modeSwitch
    case foregroundCollection
    case observerBackground
    case catchUp
    case manual
    case backgroundRefresh
    case watchImport
    case unspecified
}

/// 011j 手机端实时偏离提醒的本地协调器。
/// 它把已保存样本的当前判定接入持续事件 -> 待评卡 -> 系统通知；不新增独立判断规则。
/// 默认关闭；仅真实模式运行。固定样例/演示模式永远不会写这里的事件或通知。
@MainActor
@Observable
final class LiveStatusIntegrationCoordinator {
    static let shared = LiveStatusIntegrationCoordinator()
    static let notificationRequestPrefix = "011j-live-"
    static let notificationThreadIdentifier = "011j-live-deviation"

    private(set) var state: StatusIntegrationState
    private(set) var lastError: String?
    private(set) var lastRefreshSummary: String = "尚未评估"
    private(set) var notificationAuthorizationStatus: UNAuthorizationStatus = .notDetermined
    /// 用户点按一条 011j 通知后，RootView 用它弹出当前待评卡。
    private(set) var presentedNotificationEventID: String?
    /// 点开已评分/已关闭的旧通知时的瞬态提示；不持久化，绝不重开已完成待评。
    private(set) var notificationTapNotice: String?
    private(set) var isRefreshing = false
    private(set) var lastRefreshOutcome: LiveStatusRefreshOutcome?
    private(set) var lastAttemptAt: Date?
    private(set) var lastAttemptTrigger: LiveStatusRefreshTrigger?
    private(set) var lastAttemptOutcome: LiveStatusRefreshOutcome?
    private(set) var lastSkippedReason: String?
    /// 011q-10：每次实时评估历史落盘尝试结束后递增的瞬态修订号。
    /// lastEvaluatedAt 由 reducer 在评估时提前推进，历史写入在其后完成；
    /// 首页观察者以本修订号补一次重读，避免首次/重试评估的最新记录漏到下一次刷新。
    private(set) var journalRevision = 0

    // T-011-25：本次启动的提醒链可观察内存快照（不写入持久化 schema，重启后清空）。
    private(set) var lastAssessmentAt: Date?
    /// 本次评估采用的数据截止时点（assessment.asOf），不与墙钟或评估执行时刻混同。
    private(set) var lastAssessmentEvidenceAt: Date?
    private(set) var lastAssessmentPolicyVersion: String?
    private(set) var lastEvaluationStatus: DeviationStatus?
    private(set) var lastEvaluationEventID: String?
    private(set) var lastSuppressionReason: NotificationSuppressionReason?
    private(set) var lastSuppressionCount = 0
    /// 最近一次刷新中实际被系统 add 接受的偏离提醒 intent 数（不代表送达）。
    private(set) var lastSubmittedCount = 0
    /// 最近一次刷新中发往手表通道的提醒条数（请求发出，不宣称送达）。
    private(set) var lastWatchSubmittedCount = 0
    /// 最近一次刷新中系统 add 抛错的偏离提醒 intent 数。
    private(set) var lastSubmitFailedCount = 0
    private(set) var lastSubmissionError: String?
    /// 系统已接受请求不等于送达；当前不观测送达。
    var deliveryUnknown: Bool { true }
    var pendingSubmissionCount: Int { pendingFailedIntents.count }
    var hasPendingSubmissions: Bool { !pendingFailedIntents.isEmpty }
    /// 系统 add 失败、尚未成功重试的偏离提醒 intent；仅内存保存，重启后不宣称仍待重试。
    private var pendingFailedIntents: [NotificationIntent] = []

    /// DEF-011-001：路由依赖的设备状态由运行时绑定（测试默认保持旧行为：只走手机系统通知）。
    /// 未绑定手表通道时视手表不可用，不能因一个不可发送的可用标记丢掉提醒。
    @ObservationIgnored var deviceAvailabilityProvider: () -> DeviceNotificationAvailability = {
        DeviceNotificationAvailability(phoneInForeground: false, watchAvailable: false, watchReachable: false)
    }
    /// 已绑定即表示本端具备向手表转移消息的通道；回调在 MainActor 上同步发出。
    @ObservationIgnored var watchMessageSender: ((DeviceNotificationSyncMessage) -> Void)?
    /// 收到另一端的原始评分后，让 App 把同一 ratingID 的自评记录落库（两个原始提交都保留）。
    @ObservationIgnored var remoteRatingPersister: ((DeviceRatingSubmission) -> Void)?

    private struct PendingRefresh {
        let context: ModelContext
        let isDemo: Bool
        var now: Date
        var trigger: LiveStatusRefreshTrigger
        var waiters: [CheckedContinuation<LiveStatusRefreshOutcome, Never>]
    }
    /// 忙时只保留一份待补跑输入；所有等待者共享同一轮真实评估结果。
    private var pendingRefresh: PendingRefresh?

    private let fileURL: URL
    private let notificationCenter: any LiveStatusNotificationCentering

    init(
        fileURL: URL = StoragePaths.statusIntegrationStateURL,
        notificationCenter: any LiveStatusNotificationCentering = UNUserNotificationCenter.current()
    ) {
        self.fileURL = fileURL
        self.notificationCenter = notificationCenter
        if let data = try? Data(contentsOf: fileURL) {
            do {
                let loaded = try HealthSyncJSON.decode(StatusIntegrationState.self, from: data)
                if loaded.schemaVersion == StatusIntegrationState.currentSchemaVersion {
                    self.state = loaded
                } else {
                    self.state = StatusIntegrationState()
                    self.lastError = "011j 状态文件版本 \(loaded.schemaVersion) 高于当前支持的版本 \(StatusIntegrationState.currentSchemaVersion)，暂不修改原文件。"
                }
            } catch {
                self.state = StatusIntegrationState()
                self.lastError = "011j 状态文件无法读取：\(error.localizedDescription)"
            }
        } else {
            self.state = StatusIntegrationState()
        }
        retireScheduledSelfRatingsIfNeeded()
    }

    var isEnabled: Bool { state.enabled }
    var pendingCard: NotificationCard? { state.engine.nextCardToPresent() }

    /// 从通知卡片状态生成 011g 状态页的待评提示；不推断具体情绪或原因。
    func currentPendingPrompt() -> PhonePendingPrompt? {
        guard let card = state.engine.nextCardToPresent() else { return nil }
        return pendingPrompt(for: card)
    }

    /// DEF-011-008：通知入口只解析“所点的那一条”。当前待评的默认顺序
    /// （定时优先、否则最新卡）不能用于通知入口，否则会显示另一条待评而串答。
    func pendingPromptForPresentedNotification() -> PhonePendingPrompt? {
        guard let eventID = presentedNotificationEventID else { return nil }
        guard let card = state.engine.cards.first(where: { $0.id == eventID }),
              card.isOpenForCardQueue else { return nil }
        return pendingPrompt(for: card)
    }

    /// 011q-11：只把实际已生成的提醒（用户点开的那条，否则该卡最新已生成的那条）作为原提醒；
    /// `nextNotificationAt` 是下一次计划催评，不是已经发生或已排定的原提醒，绝不用于展示。
    private func pendingPrompt(for card: NotificationCard) -> PhonePendingPrompt {
        let intent: NotificationIntent?
        if let clickedID = state.presentedNotificationIntentID {
            // 已持久记录所点具体 intent：只匹配它，不因后来新生成的催评而串到新提醒。
            // 旧状态可能残留已关闭事件的 intent；与本卡不匹配时回退到本卡最新已生成提醒，不能吞掉本卡的原提醒。
            intent = state.engine.notifications.first { $0.id == clickedID && $0.eventID == card.id }
                ?? state.engine.notifications.last { $0.eventID == card.id }
        } else {
            intent = state.engine.notifications.last { $0.eventID == card.id }
        }
        let message: String
        if card.status == .historicalPending {
            message = "补记刚才的感觉：当时怎么样？"
        } else {
            message = intent?.promptText ?? card.nextTrigger?.promptText ?? "现在感觉怎么样？"
        }
        return PhonePendingPrompt(
            id: card.id,
            dueAt: intent?.scheduledAt,
            intentID: intent?.id,
            message: message,
            ratingContext: .deviationPrompt
        )
    }

    func setEnabled(_ enabled: Bool) {
        var next = state
        next.enabled = enabled
        if !enabled {
            pendingFailedIntents.removeAll()
            lastSubmissionError = nil
        }
        state = next
        persist()
    }

    func refreshNotificationAuthorizationStatus() async {
        notificationAuthorizationStatus = await notificationCenter.notificationAuthorizationStatus()
    }

    @discardableResult
    func requestNotificationAuthorization() async -> Bool {
        do {
            let granted = try await notificationCenter.requestAuthorization(options: [.alert, .sound])
            await refreshNotificationAuthorizationStatus()
            return granted
        } catch {
            lastError = "请求通知权限失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 只把一次固定时点的判定消费进事件/卡片状态并持久化；不触碰系统通知。
    /// refresh() 与测试共用此入口，便于验证状态机与系统提交的边界。
    @discardableResult
    func applyAssessment(_ assessment: DeviationAssessment, at now: Date) -> StatusIntegrationUpdate {
        var next = state
        let update = StatusIntegrationReducer.consume(assessment: assessment, at: now, state: &next)
        state = next
        persist()
        return update
    }

    /// 从真实模式下已保存的样本做一次当前判定并消费 011c/011d/011e 状态机。
    /// 有通知权限才会向系统提交到期 intent；无权限则记录 authorizationDenied 抑制。
    /// 返回本次刷新结果；既有调用方可忽略返回值，仍只读 lastError / lastRefreshSummary。
    /// 这是旧版的直接入口：正忙时立即返回 skippedBusy，不等待、不排队；生产触发改走 refreshOrQueue。
    @discardableResult
    func refresh(context: ModelContext, isDemo: Bool, now: Date = .now) async -> LiveStatusRefreshOutcome {
        let wasBusy = isRefreshing
        let outcome = await refreshNow(context: context, isDemo: isDemo, now: now, trigger: .unspecified)
        // 只有真正持有本轮刷新入口的调用者才能带走排队请求；忙时直接返回者不能抢跑正在进行的轮次。
        if !wasBusy { await finishQueuedRefresh(after: outcome) }
        return outcome
    }

    /// 生产入口：正忙时不丢触发、不返回 skippedBusy，而是合并为一个待补跑请求；
    /// 当前轮完成后用完成前最新输入/触发来源恰好补跑一次。禁用/演示不排队。
    @discardableResult
    func refreshOrQueue(
        context: ModelContext,
        isDemo: Bool,
        now: Date = .now,
        trigger: LiveStatusRefreshTrigger
    ) async -> LiveStatusRefreshOutcome {
        guard !isDemo, state.enabled else {
            return await refreshNow(context: context, isDemo: isDemo, now: now, trigger: trigger)
        }
        if isRefreshing || pendingRefresh != nil {
            return await withCheckedContinuation { continuation in
                if var pending = pendingRefresh {
                    pending.now = now
                    pending.trigger = trigger
                    pending.waiters.append(continuation)
                    pendingRefresh = pending
                } else {
                    pendingRefresh = PendingRefresh(
                        context: context, isDemo: isDemo, now: now,
                        trigger: trigger, waiters: [continuation]
                    )
                }
            }
        }
        let first = await refreshNow(context: context, isDemo: isDemo, now: now, trigger: trigger)
        await finishQueuedRefresh(after: first)
        return first
    }

    /// 首轮结束后处理忙时排入的请求。首轮被取消时不得自动续跑，只把同一失败结果交还等待者。
    private func finishQueuedRefresh(after outcome: LiveStatusRefreshOutcome) async {
        guard pendingRefresh != nil else { return }
        if outcome == .failed, lastSkippedReason == "cancelled" {
            let dropped = pendingRefresh
            pendingRefresh = nil
            dropped?.waiters.forEach { $0.resume(returning: .failed) }
            return
        }
        await drainQueuedRefresh()
    }

    private func drainQueuedRefresh() async {
        while let pending = pendingRefresh {
            pendingRefresh = nil
            let outcome = await refreshNow(
                context: pending.context, isDemo: pending.isDemo, now: pending.now, trigger: pending.trigger
            )
            pending.waiters.forEach { $0.resume(returning: outcome) }
            if outcome == .failed, lastSkippedReason == "cancelled" {
                let dropped = pendingRefresh
                pendingRefresh = nil
                dropped?.waiters.forEach { $0.resume(returning: .failed) }
                return
            }
        }
    }

    private func noteAttempt(
        at now: Date,
        trigger: LiveStatusRefreshTrigger,
        outcome: LiveStatusRefreshOutcome,
        skippedReason: String? = nil,
        attemptID: String? = nil
    ) {
        lastAttemptAt = now
        lastAttemptTrigger = trigger
        lastAttemptOutcome = outcome
        lastSkippedReason = skippedReason
        // 仅记触发/结果/原因/尝试 ID，不写健康数值；与历史行的 trigger/attemptID 对账。
        SyncDiagnostics.append(
            SyncDiagnosticEvent(
                side: "iphone", kind: "liveStatusAttempt",
                detail: "trigger=\(trigger.rawValue) outcome=\(outcome.rawValue) reason=\(skippedReason ?? "none") attempt=\(attemptID ?? "none")"
            ),
            toDirectory: WCSessionServerAdapter.defaultDiagnosticsDirectory()
        )
    }

    private func refreshNow(
        context: ModelContext,
        isDemo: Bool,
        now: Date,
        trigger: LiveStatusRefreshTrigger
    ) async -> LiveStatusRefreshOutcome {
        guard !isDemo else {
            lastRefreshOutcome = .skippedDisabled
            noteAttempt(at: now, trigger: trigger, outcome: .skippedDisabled, skippedReason: "demo")
            return .skippedDisabled
        }
        guard state.enabled else {
            lastRefreshSummary = "未启用 011j 实时偏离提醒（默认关闭）。"
            lastRefreshOutcome = .skippedDisabled
            noteAttempt(at: now, trigger: trigger, outcome: .skippedDisabled, skippedReason: "disabled")
            return .skippedDisabled
        }
        guard !isRefreshing else {
            lastRefreshOutcome = .skippedBusy
            noteAttempt(at: now, trigger: trigger, outcome: .skippedBusy, skippedReason: "busy")
            return .skippedBusy
        }
        isRefreshing = true
        defer { isRefreshing = false }
        let attemptID = UUID().uuidString
        do {
            if Task.isCancelled { throw CancellationError() }
            // 011p：判定计算全部移到后台上下文，主线程不读 90 天、不做全量重算。
            let container = context.container
            // 011r-1：确认运动区间参与本次判定的六条日常基线排除（确认前历史不会穿越）。
            let exclusions = state.tracker.motionExclusions(asOf: now)
            // 011q-9：与首页 computeAndStore 传入同一组时刻输入（当前 episodes / 待确认提示），
            // 让非 fresh 的后台评估复用共享快照服务的在途合并与持久化，不再另起独立全量。
            let episodes = state.tracker.episodes
            let pendingPrompt = currentPendingPrompt()
            let loading = Task.detached(priority: .utility) {
                try await LiveStatusRefreshAssessmentLoader.load(
                    container: container, now: now, confirmedExclusions: exclusions,
                    episodes: episodes, pendingPrompt: pendingPrompt
                )
            }
            let loaded = try await loading.value
            if Task.isCancelled { throw CancellationError() }
            let assessment = loaded.assessment
            let authorization = await notificationCenter.notificationAuthorizationStatus()
            if Task.isCancelled { throw CancellationError() }
            notificationAuthorizationStatus = authorization
            let canDeliver = Self.canDeliverNotifications(authorization)
            var availability = deviceAvailabilityProvider()
            if watchMessageSender == nil {
                availability = DeviceNotificationAvailability(
                    phoneInForeground: availability.phoneInForeground,
                    watchAvailable: false, watchReachable: false
                )
            }
            let route = DeviceNotificationRouter.route(availability)
            let canReachOtherwise = availability.phoneInForeground
                || (watchMessageSender != nil && availability.watchAvailable)
            var next = state
            let suppressionCountBefore = next.engine.suppressions.count
            let update = StatusIntegrationReducer.consume(
                assessment: assessment,
                at: now,
                state: &next,
                suppressDueFor: (canDeliver || canReachOtherwise) ? nil : .authorizationDenied
            )
            let newSuppressions = Array(next.engine.suppressions.dropFirst(suppressionCountBefore))
            // 评分规则版本边界：旧活动事件冻结后立即撤销它已排队的系统提醒，不把新规则的提醒接在旧事件上。
            var closureChanged = false
            for intentID in update.retractedIntentIDs {
                guard let intent = state.engine.notifications.first(where: { $0.id == intentID }),
                      let eventID = intent.eventID else { continue }
                closureChanged = next.deviceRoundLedger.close(
                    roundIDs: [intentID], eventID: eventID, device: .phone,
                    reason: .retracted, at: now
                ) || closureChanged
            }
            if !update.retractedIntentIDs.isEmpty {
                retractPendingRequests(forIntentIDs: update.retractedIntentIDs)
            }
            if let ended = update.endedEpisodeID {
                clearPresentedNotification(forEventID: ended, state: &next)
            }
            // 时限到期/自动归档后，旧轮次不能再由失败重试或重连重新送出。评分后的新追问
            // 尚未生成，是新的 intent；关闭旧轮次不会挡住后续追问。
            var expiredIntentIDs: [String] = []
            for card in next.engine.cards where card.status == .historicalPending || card.status == .archived {
                let prior = state.engine.cards.first(where: { $0.id == card.id })?.status
                guard prior == .awaitingRating || prior == .rated else { continue }
                let ids = next.engine.notifications.filter { $0.eventID == card.id }.map(\.id)
                closureChanged = next.deviceRoundLedger.close(
                    roundIDs: ids, eventID: card.id, device: .phone, reason: .expired, at: now
                ) || closureChanged
                expiredIntentIDs += ids
            }
            if !expiredIntentIDs.isEmpty { retractPendingRequests(forIntentIDs: expiredIntentIDs) }
            // 上次 add 失败且尚未成功的 intent 留在本进程内重试；同一 intent 用同一系统标识再次 add
            // 会替换而非重复提醒。只有实际 add 成功才把 intent.id 记入 lastSystemScheduledIntentIDs。
            var intentsToSubmit: [NotificationIntent] = []
            var seenIntentIDs = Set<String>()
            for intent in pendingFailedIntents + update.dueIntents where seenIntentIDs.insert(intent.id).inserted {
                intentsToSubmit.append(intent)
            }
            var submittedCount = 0
            var watchSubmittedCount = 0
            var failedCount = 0
            var submissionFailure: String?
            var deliveryChanged = false
            for intent in intentsToSubmit {
                if Task.isCancelled { throw CancellationError() }
                if next.deviceRoundLedger.isRoundCompleted(intent.id) { continue }
                let alreadyDeliveredOnce = next.deviceRoundLedger.deliveries.contains {
                    $0.roundID == intent.id
                }
                if route == .phoneCard {
                    // 应用在前台：iPhone 本端以仅应用内卡片提醒，不发系统通知也不弹手表。
                    if !alreadyDeliveredOnce {
                        let result = next.deviceRoundLedger.recordDelivery(intent, on: .phone, at: now)
                        if result == .accepted { deliveryChanged = true }
                    }
                    continue
                }
                // 重连/状态切换只合并账本：一轮已提示过（即使当时另一端不可用）
                // 就不再补发到新可达的一端。仅双方互不可达的 .bothWhileDisconnected
                // 路径允许按两端各自的证据各提示一次。
                if alreadyDeliveredOnce, route != .bothWhileDisconnected { continue }
                let tryPhone = (route == .phoneSystem || route == .bothWhileDisconnected) && canDeliver
                let tryWatch = route == .watch || route == .bothWhileDisconnected
                if tryPhone, !next.deviceRoundLedger.hasDelivered(intent.id, on: .phone) {
                    var phoneAccepted = false
                    do {
                        try await addSystemNotification(for: intent)
                        phoneAccepted = true
                    } catch {
                        // 取消不是通知提交失败：不得吞入 failedCount 后继续记为「已完成」。
                        // 已成功 add 但随后发现取消时也走外层取消路径；同 intent 重试仍用同一标识。
                        if Task.isCancelled || error is CancellationError { throw CancellationError() }
                        failedCount += 1
                        if !pendingFailedIntents.contains(where: { $0.id == intent.id }) {
                            pendingFailedIntents.append(intent)
                        }
                        submissionFailure = "系统通知提交失败：\(error.localizedDescription)（\(intent.id)）"
                    }
                    if Task.isCancelled { throw CancellationError() }
                    if phoneAccepted {
                        submittedCount += 1
                        pendingFailedIntents.removeAll { $0.id == intent.id }
                        if !next.lastSystemScheduledIntentIDs.contains(intent.id) {
                            next.lastSystemScheduledIntentIDs.append(intent.id)
                        }
                        if next.deviceRoundLedger.recordDelivery(intent, on: .phone, at: now) == .accepted {
                            deliveryChanged = true
                        }
                    }
                }
                if tryWatch, !next.deviceRoundLedger.hasDelivered(intent.id, on: .watch),
                   let send = watchMessageSender {
                    send(DeviceNotificationSyncMessage(sender: .phone, sentAt: now, kind: .prompt, intent: intent))
                    if next.deviceRoundLedger.recordDelivery(intent, on: .watch, at: now) == .accepted {
                        deliveryChanged = true
                    }
                    watchSubmittedCount += 1
                    // 手表已可提醒时，清除仅属于手机系统通知的失败重试，避免重复催评。
                    pendingFailedIntents.removeAll { $0.id == intent.id }
                    next.lastSystemScheduledIntentIDs.removeAll { $0 == intent.id }
                }
            }
            if let submissionFailure {
                lastSubmissionError = submissionFailure
            }
            // 只有重试成功、待重试队列清空，才清除上一次提交失败；否则 lastError 持续保留失败。
            if pendingFailedIntents.isEmpty {
                lastSubmissionError = nil
            }
            state = next
            persist()
            if deliveryChanged || closureChanged { broadcastLedgerToWatch(at: now) }
            lastAssessmentAt = now
            lastAssessmentEvidenceAt = assessment.asOf
            lastAssessmentPolicyVersion = assessment.policyVersion
            lastEvaluationStatus = assessment.status
            lastEvaluationEventID = update.startedEpisodeID
                ?? update.continuedEpisodeID
                ?? update.endedEpisodeID
                ?? next.tracker.activeEpisodeID
            lastSuppressionReason = newSuppressions.last?.reason
            lastSuppressionCount = newSuppressions.count
            lastSubmittedCount = submittedCount
            lastWatchSubmittedCount = watchSubmittedCount
            lastSubmitFailedCount = failedCount
            lastRefreshSummary = Self.refreshSummary(
                update: update,
                statusName: assessment.status.displayName,
                newSuppressions: newSuppressions,
                submittedCount: submittedCount,
                watchSubmittedCount: watchSubmittedCount,
                failedCount: failedCount,
                pendingCount: pendingFailedIntents.count,
                canDeliver: canDeliver
            )
            if Task.isCancelled { throw CancellationError() }
            let errorParts = [lastSubmissionError].compactMap { $0 }
            lastError = errorParts.isEmpty ? nil : errorParts.joined(separator: "；")
            var outcome: LiveStatusRefreshOutcome = (failedCount > 0 || lastSubmissionError != nil)
                ? .failed : .evaluated
            // 011q-10：每次实际完成判定都追加可追溯记录。通知提交/调度失败属于通知链观察，
            // 不能把已经完成的判定改写成失败；评估本身的失败与取消只在下方 catch 记录。
            let observationErrors = [lastSubmissionError].compactMap { $0 }
            let observation = PhoneStatusNotificationObservation(
                authorizationStatus: authorization,
                suppressionReasons: newSuppressions.map { $0.reason.rawValue },
                suppressionCount: newSuppressions.count,
                submittedCount: submittedCount,
                failedCount: failedCount,
                pendingRetryCount: pendingFailedIntents.count,
                errorSummary: observationErrors.isEmpty ? nil : observationErrors.joined(separator: "；")
            )
            let record = PhoneStatusRealtimeEvaluationRecord(
                isDemo: false, evaluatedAt: now, assessment: assessment, outcome: .completed,
                policyVersion: assessment.policyVersion, evidenceCutoff: assessment.asOf,
                episodeEventID: lastEvaluationEventID, usedSnapshot: loaded.usedSnapshot,
                notification: observation, trigger: trigger.rawValue, attemptID: attemptID
            )
            do {
                try await PhoneStatusEvaluationJournal.saveRealtimeCompletionInBackground(
                    record, container: container, priority: .utility
                )
            } catch {
                let message = "实时判定已返回，但评估历史写入失败：\(error.localizedDescription)"
                lastError = [lastError, message].compactMap { $0 }.joined(separator: "；")
                lastRefreshSummary += "；实时判定历史写入失败。"
                outcome = .failed
            }
            // 无论写入成功还是失败，评估时的观察已结束；让首页此刻重读一次持久化历史。
            journalRevision &+= 1
            lastRefreshOutcome = outcome
            noteAttempt(at: now, trigger: trigger, outcome: outcome, attemptID: attemptID)
            return outcome
        } catch {
            let evaluationOutcome: PhoneStatusEvaluationOutcome = (Task.isCancelled || error is CancellationError)
                ? .cancelled : PhoneStatusEvaluationJournal.outcome(for: error)
            let message = "011j 评估\(evaluationOutcome == .cancelled ? "已取消" : "失败")：\(error.localizedDescription)"
            lastError = [lastSubmissionError, message].compactMap { $0 }.joined(separator: "；")
            // 失败/取消也保留真实评估时刻与脱敏错误摘要，不写判定点、不冒充已完成。
            let failedRecord = PhoneStatusRealtimeEvaluationRecord(
                isDemo: false, evaluatedAt: now, assessment: nil, outcome: evaluationOutcome,
                errorSummary: PhoneStatusEvaluationJournal.errorSummary(for: error),
                trigger: trigger.rawValue, attemptID: attemptID
            )
            do {
                try await PhoneStatusEvaluationJournal.saveRealtimeCompletionInBackground(
                    failedRecord, container: context.container, priority: .utility
                )
            } catch {
                lastError = [lastError, "未完成评估的历史写入也失败：\(error.localizedDescription)"]
                    .compactMap { $0 }.joined(separator: "；")
            }
            journalRevision &+= 1
            lastRefreshOutcome = .failed
            noteAttempt(
                at: now, trigger: trigger, outcome: .failed,
                skippedReason: evaluationOutcome == .cancelled ? "cancelled" : "evaluationFailed",
                attemptID: attemptID
            )
            return .failed
        }
    }

    /// 摘要只按实际发生的抑制与系统 add 成功/失败计数，不把未授权抑制或 add 失败写成已提交。
    private static func refreshSummary(
        update: StatusIntegrationUpdate,
        statusName: String,
        newSuppressions: [NotificationSuppressionRecord],
        submittedCount: Int,
        watchSubmittedCount: Int = 0,
        failedCount: Int,
        pendingCount: Int,
        canDeliver: Bool
    ) -> String {
        var parts: [String] = []
        if let started = update.startedEpisodeID {
            parts.append("新持续偏离事件 \(started)")
        } else {
            parts.append("本次评估：\(statusName)")
        }
        if !newSuppressions.isEmpty {
            var reasonNames: [String] = []
            for record in newSuppressions where !reasonNames.contains(record.reason.displayName) {
                reasonNames.append(record.reason.displayName)
            }
            parts.append("已抑制 \(newSuppressions.count) 条到期提醒（\(reasonNames.joined(separator: "、"))）")
        }
        if submittedCount > 0 || failedCount > 0 {
            if failedCount > 0 {
                parts.append("偏离提醒系统提交成功 \(submittedCount) 条，失败 \(failedCount) 条，待重试 \(pendingCount) 条")
            } else {
                parts.append("偏离提醒系统提交成功 \(submittedCount) 条")
            }
        } else if !canDeliver && watchSubmittedCount == 0 {
            parts.append("未向系统提交（通知权限未允许）")
        }
        if watchSubmittedCount > 0 { parts.append("手表提醒发送 \(watchSubmittedCount) 条（请求已发出，不宣称送达）") }
        if pendingCount > 0 && submittedCount == 0 && failedCount == 0 {
            parts.append("另有 \(pendingCount) 条历史提交失败待重试")
        }
        if newSuppressions.isEmpty && submittedCount == 0 && failedCount == 0 && pendingCount == 0 && update.dueIntents.isEmpty {
            parts.append(update.startedEpisodeID == nil ? "没有新事件或到期通知" : "本次没有到期通知")
        }
        return parts.joined(separator: "；") + "。"
    }


    private func addSystemNotification(for intent: NotificationIntent) async throws {
        let content = UNMutableNotificationContent()
        content.title = "生理状态提醒"
        content.body = intent.promptText
        content.sound = .default
        content.threadIdentifier = Self.notificationThreadIdentifier
        content.userInfo = [
            "eventID": intent.eventID ?? "",
            "intentID": intent.id,
            "questionTiming": intent.questionTiming.rawValue
        ]
        let identifier = Self.notificationRequestPrefix + intent.id
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try await notificationCenter.add(request)
    }

    /// UNUserNotificationCenterDelegate 的 completion-handler 路径在主线程调用此方法。
    func handleNotificationResponse(identifier: String, actionIdentifier: String, at date: Date) {
        // 011q-15：旧版已提交的定时提醒若仍由系统回调，只静默忽略，绝不重新造待评或写状态。
        if identifier.hasPrefix(ScheduledSelfRatingNotificationContract.reminderPrefix) { return }
        guard identifier.hasPrefix(Self.notificationRequestPrefix) else { return }
        let intentID = String(identifier.dropFirst(Self.notificationRequestPrefix.count))
        guard let intent = state.engine.notifications.first(where: { $0.id == intentID }),
              let eventID = intent.eventID else {
            lastError = "收到无法匹配的 011j 通知响应：\(intentID)"
            return
        }
        var next = state
        let isDefault = actionIdentifier == UNNotificationDefaultActionIdentifier
        let isDismiss = actionIdentifier == UNNotificationDismissActionIdentifier
        if isDefault {
            let recorded = next.engine.recordOpened(eventID: eventID, at: date)
            // 已评分、已跳过或归档的卡不再成为可评分待评；仅记录打开时间不会让它重新出现。
            let stillOpen = next.engine.cards.first(where: { $0.id == eventID })?.isOpenForCardQueue == true
            presentedNotificationEventID = recorded && stillOpen ? eventID : nil
            // 迟到点开已关闭的事件只记录打开历史，不把旧 intent 留在展示态里占用下一条待评的原提醒关联。
            next.presentedNotificationIntentID = recorded && stillOpen ? intent.id : nil
            next.presentedNotificationReminderAt = recorded && stillOpen ? intent.scheduledAt : nil
        }
        next.lastResponseAt = date
        next.lastResponseIntentID = intentID
        next.lastResponseWasDefaultAction = isDefault && !isDismiss
        state = next
        persist()
        notificationTapNotice = nil
        if isDefault, let card = state.engine.cards.first(where: { $0.id == eventID }),
           !card.isOpenForCardQueue {
            notificationTapNotice = "该提醒已完成"
        }
    }

    func clearNotificationTapNotice() {
        notificationTapNotice = nil
    }

    func clearPresentedNotification() {
        presentedNotificationEventID = nil
        var next = state
        next.presentedNotificationIntentID = nil
        next.presentedNotificationReminderAt = nil
        state = next
        persist()
    }

    @discardableResult
    func recordRating(
        eventID: String,
        ratingID: UUID,
        at date: Date = .now,
        ratingLevel: SubjectiveRatingLevel? = nil,
        roundID: String? = nil
    ) -> Bool {
        if ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: eventID) != nil { return false }
        var next = state
        let linkedRoundID = roundID.flatMap { id in
            state.engine.notifications.contains(where: { $0.id == id && $0.eventID == eventID }) ? id : nil
        } ?? { () -> String? in
            if let clicked = state.presentedNotificationIntentID,
               state.engine.notifications.contains(where: { $0.id == clicked && $0.eventID == eventID }) {
                return clicked
            }
            return state.engine.notifications.last(where: { $0.eventID == eventID })?.id
        }()
        let accepted = next.engine.recordRating(eventID: eventID, ratingID: ratingID, at: date)
        if accepted {
            var ledgerChanged = false
            if let ratingLevel, let linkedRoundID {
                ledgerChanged = next.deviceRoundLedger.recordSubmission(
                    eventID: eventID, roundID: linkedRoundID, ratingID: ratingID,
                    ratingLevel: ratingLevel, device: .phone, submittedAt: date, receivedAt: date
                )
            }
            let closedIDs = next.engine.notifications.filter { $0.eventID == eventID }.map(\.id)
            ledgerChanged = next.deviceRoundLedger.close(
                roundIDs: closedIDs, eventID: eventID, device: .phone, reason: .rated, at: date
            ) || ledgerChanged
            let intentIDs = retractEventArtifacts(eventID: eventID, state: &next)
            clearPresentedNotification(forEventID: eventID, state: &next)
            state = next
            retractPendingRequests(forIntentIDs: intentIDs)
            persist()
            if ledgerChanged { broadcastLedgerToWatch(at: date) }
        }
        return accepted
    }

    /// 另一端的提醒轮次、评分提交或账本快照到达。所有入口幂等；同轮按 submittedAt 解析，
    /// 不按到达顺序覆盖，也绝不让迟到点开/重复回传重新打开已完成待评。
    @discardableResult
    func receiveDeviceNotification(_ message: DeviceNotificationSyncMessage, at date: Date = .now) -> Bool {
        guard message.isValid, message.sender == .watch else { return false }
        let priorSubmissionIDs = Set(state.deviceRoundLedger.submissions.map(\.ratingID))
        let priorClosedRoundIDs = Set(state.deviceRoundLedger.closures.map(\.roundID))
        var submissions: [DeviceRatingSubmission] = []
        var next = state
        switch message.kind {
        case .prompt:
            guard let intent = message.intent, intent.eventID != nil,
                  !next.deviceRoundLedger.isRoundCompleted(intent.id) else { return false }
            guard next.deviceRoundLedger.recordDelivery(intent, on: .watch, at: date) == .accepted else { return false }
        case .rating:
            guard let eventID = message.eventID, let roundID = message.roundID,
                  let ratingID = message.ratingID, let ratingLevel = message.ratingLevel,
                  let submittedAt = message.submittedAt else { return false }
            let inserted = next.deviceRoundLedger.recordSubmission(
                eventID: eventID, roundID: roundID, ratingID: ratingID, ratingLevel: ratingLevel,
                device: .watch, submittedAt: submittedAt, receivedAt: date
            )
            guard inserted else { return false }
            submissions = next.deviceRoundLedger.submissions.filter { !priorSubmissionIDs.contains($0.ratingID) }
        case .ledger:
            guard let incoming = message.ledger else { return false }
            guard next.deviceRoundLedger.merge(incoming) else { return false }
            submissions = next.deviceRoundLedger.submissions.filter { !priorSubmissionIDs.contains($0.ratingID) }
        }
        var retracted: [String] = []
        var affectedEvents: [String] = []
        for submission in submissions {
            if next.engine.recordRating(
                eventID: submission.eventID, ratingID: submission.ratingID, at: submission.submittedAt
            ) {
                affectedEvents.append(submission.eventID)
            }
        }
        for eventID in Set(affectedEvents) {
            let ids = next.engine.notifications.filter { $0.eventID == eventID }.map(\.id)
            _ = next.deviceRoundLedger.close(
                roundIDs: ids, eventID: eventID, device: .phone, reason: .rated, at: date
            )
            retracted += retractEventArtifacts(eventID: eventID, state: &next)
            clearPresentedNotification(forEventID: eventID, state: &next)
        }
        let remoteClosureEvents = Set(next.deviceRoundLedger.closures
            .filter { !priorClosedRoundIDs.contains($0.roundID) }.map(\.eventID))
        for eventID in remoteClosureEvents {
            retracted += retractEventArtifacts(eventID: eventID, state: &next)
            clearPresentedNotification(forEventID: eventID, state: &next)
        }
        let changed = next != state
        guard changed else { return false }
        state = next
        retractPendingRequests(forIntentIDs: retracted)
        persist()
        for submission in submissions { remoteRatingPersister?(submission) }
        broadcastLedgerToWatch(at: date)
        return true
    }

    func broadcastLedgerToWatch(at date: Date = .now) {
        guard let send = watchMessageSender else { return }
        send(DeviceNotificationSyncMessage(
            sender: .phone, sentAt: date, kind: .ledger, ledger: state.deviceRoundLedger
        ))
    }

    @discardableResult
    func recordSkip(eventID: String, at date: Date = .now) -> Bool {
        if ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: eventID) != nil { return false }
        var next = state
        let accepted = next.engine.recordSkip(eventID: eventID, at: date)
        if accepted {
            _ = next.deviceRoundLedger.close(
                roundIDs: next.engine.notifications.filter { $0.eventID == eventID }.map(\.id),
                eventID: eventID, device: .phone, reason: .skipped, at: date
            )
            let intentIDs = retractEventArtifacts(eventID: eventID, state: &next)
            clearPresentedNotification(forEventID: eventID, state: &next)
            state = next
            retractPendingRequests(forIntentIDs: intentIDs)
            persist()
            broadcastLedgerToWatch(at: date)
        }
        return accepted
    }

    /// 011j-1：对原提醒回答「我正在睡觉」。只是结束该条待评并保留原时刻，
    /// 不生成数值评分、不进入评分完成时间，也不改动其他提醒或机器监测。
    @discardableResult
    func recordSleepingAtReminder(eventID: String, answerID: UUID, at date: Date = .now) -> Bool {
        if ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: eventID) != nil { return false }
        var next = state
        let accepted = next.engine.recordSleepingAtReminder(eventID: eventID, answerID: answerID, at: date)
        if accepted {
            _ = next.deviceRoundLedger.close(
                roundIDs: next.engine.notifications.filter { $0.eventID == eventID }.map(\.id),
                eventID: eventID, device: .phone, reason: .sleepingAtReminder, at: date
            )
            let intentIDs = retractEventArtifacts(eventID: eventID, state: &next)
            clearPresentedNotification(forEventID: eventID, state: &next)
            state = next
            retractPendingRequests(forIntentIDs: intentIDs)
            persist()
            broadcastLedgerToWatch(at: date)
        }
        return accepted
    }

    /// 011r-1：把一次偏离确认为运动。保留原事件编号/原判定/峰值/结束时间，只另存确认时间；
    /// 不自动填写压力等级，也不影响独立的定时自评。确认后立即撤销该事件已排队但未送达的系统提醒。
    @discardableResult
    func confirmMotion(eventID: String, at date: Date = .now) -> Bool {
        var next = state
        let intentIDs = StatusIntegrationReducer.confirmMotion(eventID: eventID, at: date, state: &next)
        guard next.tracker.episodes.first(where: { $0.id == eventID })?.motionConfirmedAt != nil,
              next != state else { return false }
        _ = next.deviceRoundLedger.close(
            roundIDs: next.engine.notifications.filter { $0.eventID == eventID }.map(\.id),
            eventID: eventID, device: .phone, reason: .motionConfirmed, at: date
        )
        state = next
        retractPendingRequests(forIntentIDs: intentIDs)
        clearPresentedNotification(forEventID: eventID, state: &next)
        state = next
        persist()
        broadcastLedgerToWatch(at: date)
        return true
    }

    /// 011r-1：用户手动结束当前活动偏离事件，停止后续提醒；新独立偏离才可重新提醒。
    @discardableResult
    func endActiveEpisode(at date: Date = .now) -> Bool {
        guard let eventID = state.tracker.activeEpisodeID else { return false }
        var next = state
        let intentIDs = StatusIntegrationReducer.endActiveEpisode(at: date, state: &next)
        guard next.tracker.activeEpisodeID == nil, next != state else { return false }
        _ = next.deviceRoundLedger.close(
            roundIDs: next.engine.notifications.filter { $0.eventID == eventID }.map(\.id),
            eventID: eventID, device: .phone, reason: .ended, at: date
        )
        state = next
        retractPendingRequests(forIntentIDs: intentIDs)
        clearPresentedNotification(forEventID: eventID, state: &next)
        state = next
        persist()
        broadcastLedgerToWatch(at: date)
        return true
    }

    private func retractPendingRequests(forIntentIDs intentIDs: [String]) {
        guard !intentIDs.isEmpty else { return }
        let before = pendingFailedIntents.count
        pendingFailedIntents.removeAll { intentIDs.contains($0.id) }
        if pendingFailedIntents.count != before, pendingFailedIntents.isEmpty {
            lastSubmissionError = nil
            if lastError?.contains("系统通知提交失败") == true { lastError = nil }
        }
        notificationCenter.removePendingNotificationRequests(
            withIdentifiers: intentIDs.map { Self.notificationRequestPrefix + $0 }
        )
    }

    /// 011q-11：完成/跳过一个事件后，该事件所有已生成 intent 的系统请求都不应再出现。
    /// 只按本事件编号收集，不触碰其他独立事件，也不把失败或未成功提交的 intent 留作待重试。
    private func retractEventArtifacts(eventID: String, state: inout StatusIntegrationState) -> [String] {
        var ids = Set(state.engine.notifications.filter { $0.eventID == eventID }.map(\.id))
        for intent in pendingFailedIntents where intent.eventID == eventID { ids.insert(intent.id) }
        state.lastSystemScheduledIntentIDs.removeAll { ids.contains($0) }
        return Array(ids)
    }

    private func clearPresentedNotification(forEventID eventID: String, state: inout StatusIntegrationState) {
        let clickedBelongsToEvent = state.presentedNotificationIntentID.map { clickedID in
            state.engine.notifications.contains { $0.id == clickedID && $0.eventID == eventID }
        } ?? false
        guard presentedNotificationEventID == eventID || clickedBelongsToEvent else { return }
        presentedNotificationEventID = nil
        state.presentedNotificationIntentID = nil
        state.presentedNotificationReminderAt = nil
    }

    private static func canDeliverNotifications(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional || status == .ephemeral
    }

    /// 011q-15：停止每日五窗定时自评。旧版已提交的系统请求必须撤销，旧计划/待评不能再被恢复，
    /// 且本迁移不能依赖开关、通知授权或刷新是否成功；即使新装后默认关闭也要清掉遗留请求。
    /// 仅移除 011j 定时提醒，不碰偏离提醒、历史评分、主动自评、每日回顾或后台采集。
    private func retireScheduledSelfRatingsIfNeeded() {
        guard let schedule = state.scheduledSelfRating else { return }
        if !schedule.submittedNotificationIdentifiers.isEmpty {
            notificationCenter.removePendingNotificationRequests(withIdentifiers: schedule.submittedNotificationIdentifiers)
        }
        state.scheduledSelfRating = nil
        if let eventID = presentedNotificationEventID,
           ScheduledSelfRatingNotificationContract.planID(fromPromptEventID: eventID) != nil {
            presentedNotificationEventID = nil
        }
        if let clickedID = state.presentedNotificationIntentID,
           clickedID.hasPrefix(ScheduledSelfRatingNotificationContract.reminderPrefix) {
            state.presentedNotificationIntentID = nil
            state.presentedNotificationReminderAt = nil
        }
        persist()
    }

    private func persist() {
        do {
            let data = try HealthSyncJSON.encode(state)
            try ProtectedFileWriter.write(data, to: fileURL, excludeFromBackup: true)
        } catch {
            lastError = "011j 状态保存失败：\(error.localizedDescription)"
        }
    }
}
