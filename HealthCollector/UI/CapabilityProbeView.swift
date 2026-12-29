import Foundation
import HealthSyncCore
import SwiftUI

@MainActor
struct CapabilityProbeView: View {
    @Environment(AppState.self) private var app
    @State private var center = CapabilityProbeCenter.shared
    @State private var isBusy = false
    @State private var showClearConfirmation = false

    var body: some View {
        let session = center.state.session
        let records = center.state.notifications

        List {
            Section("011-0 能力摸底") {
                Text("只测通知链路、样本到达与电量：先开始 8 小时摸底，再做一次快照、调度模拟通知，随后锁屏并按说明离开 App。")
                    .font(.footnote)
                Text("所有模拟通知都明确写着“模拟、不代表健康偏离”。本轮不验证真实偏离检测，也不验证 011e 提醒队列。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("当前运行模式：\(app.mode.label)。演示模式下只走通界面，不能作为真机证据。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let session {
                activeSessionSection(session)
            } else {
                startSection
            }

            permissionSection

            if session != nil {
                simulatedNotificationSection
            }

            resultSection(records)

            if let url = center.lastReportURL {
                Section("最近报告") {
                    Text(url.lastPathComponent)
                        .font(.footnote)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("probe.latestReportName")
                    ShareLink(item: url) {
                        Label("分享 011-0 报告", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("probe.shareReport")
                    Text("也可在“文件 → 我的 iPhone → HealthCollector → HealthExports”取走。报告只有聚合统计，不含健康数值。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("口径限制") {
                Text("模拟通知 ≠ 健康偏离；本轮不评估 011d 偏离检测或 011e 提醒队列。")
                Text("前台 willPresent 只说明 delegate 被调用；是否真的被用户看到无法程序化确认，记为未知。")
                Text("投递列表来自 deliveredNotifications() 快照；通知被点开、清除或系统不保留时可能观察不到。")
                Text("样本到达延迟 = observedAt − endDate；电量只是抽样点，不代表系统级 8 小时耗电。")
                Text("报告含聚合计数、时间、设备型号与来源名称；来源名称可能含设备名等可识别信息，不含 HealthKit 数值或健康明细。")
            }
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .navigationTitle("011-0 能力摸底")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await center.refreshNotificationSettings()
            await center.refreshDeliveredObservations()
        }
        .alert("清除未完成的摸底？", isPresented: $showClearConfirmation) {
            Button("清除", role: .destructive) { center.clearSession() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会丢弃当前未结束的状态与通知记录，不会删除已经生成的报告。")
        }
    }

    private var startSection: some View {
        Section("本轮摸底") {
            Button {
                perform { await center.startSession(appMode: app.mode.rawValue) }
            } label: {
                Label("开始 8 小时摸底", systemImage: "play.circle")
            }
            .disabled(isBusy || center.isWorking)
            .accessibilityIdentifier("probe.start")
            Text("开始后请先看“通知权限”，再调度模拟通知。拿到开始电量快照后锁屏并断开电脑。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func activeSessionSection(_ session: CapabilityProbeSession) -> some View {
        Section("本轮摸底") {
            LabeledContent("开始", value: session.startedAt.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("计划时长", value: "\(Int(session.plannedHours)) 小时")
            LabeledContent("开始电量", value: percentText(session.startBatteryPercent))
            LabeledContent("开始电池状态", value: session.startBatteryState ?? "未知")
            LabeledContent("设备", value: "\(session.deviceModel ?? "未知") · iOS \(session.systemVersion ?? "?")")
            LabeledContent("App 版本", value: session.appVersion ?? "未知")
            LabeledContent("开始前通知权限", value: center.state.permissionAtStart?.authorizationStatus ?? "未读取")
            LabeledContent("电量采样点", value: "\(center.state.batteryPoints.count)")

            Button("记录一次快照") {
                perform { await center.recordSnapshot() }
            }
            .disabled(isBusy || center.isWorking)
            .accessibilityIdentifier("probe.snapshot")

            Button("结束并生成报告") {
                perform { await center.endSession(container: app.container) }
            }
            .disabled(isBusy || center.isWorking)
            .accessibilityIdentifier("probe.end")

            Button("清除未完成摸底", role: .destructive) {
                showClearConfirmation = true
            }
            .font(.caption)

            if isBusy || center.isWorking { ProgressView() }
        }
    }

    private var permissionSection: some View {
        Section("通知权限") {
            if let permission = center.lastPermission {
                LabeledContent("授权状态", value: permission.authorizationStatus)
                LabeledContent("提醒", value: permission.alertSetting)
                LabeledContent("声音", value: permission.soundSetting)
                LabeledContent("通知中心", value: permission.notificationCenterSetting)
                LabeledContent("时效性", value: permission.timeSensitiveSetting)
                LabeledContent("定时摘要", value: permission.scheduledDeliverySetting)
                LabeledContent("锁屏", value: permission.lockScreenSetting ?? "—")
                LabeledContent("紧急提醒", value: permission.criticalAlertSetting ?? "—")
                Text("截图时间：\(permission.capturedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("尚未读取通知权限快照。").foregroundStyle(.secondary)
            }
            Button("请求通知权限（系统弹窗）") {
                perform { _ = await center.requestAuthorization() }
            }
            .accessibilityIdentifier("probe.requestAuthorization")
            Button("刷新权限与投递状态") {
                perform { await center.recordSnapshot() }
            }
            .disabled(isBusy || center.isWorking)
            Text("系统安静时段、专注/勿扰、显示摘要等会影响是否可见；应单独记录实际观察。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var simulatedNotificationSection: some View {
        Section("模拟通知（不是健康偏离）") {
            Button("10 秒后触发（前台试）") {
                perform { _ = await center.scheduleSimulated(delay: 10) }
            }
            .disabled(isBusy)
            Button("30 秒后触发（锁屏试）") {
                perform { _ = await center.scheduleSimulated(delay: 30) }
            }
            .disabled(isBusy)
            .accessibilityIdentifier("probe.schedule30")
            Button("系列：30 秒 / 1 小时 / 3 小时 / 6 小时") {
                perform { _ = await center.scheduleSimulatedSeries() }
            }
            .disabled(isBusy)
            .accessibilityIdentifier("probe.scheduleSeries")
            Text("调度后立刻锁屏，用另一台设备计时。30 秒那条可见/不可见、是否点按都请另行记下（本轮报告不记录人的观察）。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if isBusy { ProgressView() }
        }
    }

    private func resultSection(_ records: [CapabilityProbeNotificationRecord]) -> some View {
        let willPresent = records.filter { $0.willPresentAt != nil }.count
        let delivered = records.filter { $0.systemNotificationDate != nil }.count
        let observed = records.filter { $0.deliveredObservedAt != nil }.count
        let responses = records.filter { $0.responseAt != nil }.count
        let errors = records.filter { $0.addError != nil }.count
        return Section("可观测结果") {
            LabeledContent("已调度", value: "\(records.count)")
            LabeledContent("已成功 add", value: "\(records.filter { $0.addedAt != nil }.count)")
            LabeledContent("add 失败", value: "\(errors)")
            LabeledContent("前台 willPresent", value: "\(willPresent)")
            LabeledContent("投递列表有记录", value: "\(delivered)")
            LabeledContent("有 deliveredObservation", value: "\(observed)")
            LabeledContent("收到响应", value: "\(responses)")
            LabeledContent("结束时尚 pending", value: "\(records.filter { $0.pendingAtEnd == true }.count)")
            if let notice = center.lastNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            if let error = center.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func percentText(_ value: Double?) -> String {
        guard let value else { return "未知（未授权电量或读取失败）" }
        return String(format: "%.1f%%", value)
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            await action()
            isBusy = false
        }
    }
}
