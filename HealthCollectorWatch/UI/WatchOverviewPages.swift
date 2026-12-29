import Foundation
import HealthSyncCore
import SwiftUI

/// 011f-4：状态页只解释手机快照。判定、方向、过期与基线不足沿用表盘的
/// WatchComplicationResolver；这里不读本地采集值推断状态，也不提供写入口。
enum WatchStatusPresentation {
    static func freshnessText(
        snapshot: WatchComplicationSnapshot?,
        content: WatchComplicationContent,
        now: Date
    ) -> String {
        guard let snapshot else { return "尚未同步" }
        switch content.state {
        case .similar, .mildDeviation, .obviousDeviation:
            return "4 小时窗口内有效"
        case .dataExpired:
            return "数据过期（超过 4 小时）"
        case .baselineInsufficient:
            return "不判定（基线不足）"
        case .notSynced:
            return "尚未同步"
        case .noValue:
            if let latest = snapshot.freshnessReferenceAt, latest > now {
                return "不判定（样本时间晚于当前）"
            }
            return "不判定（无有效近期证据）"
        }
    }

    static func timeText(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute())
    }

    /// 4 小时到期后第 50 毫秒就不再把旧快照称为有效，不等下一次 30 秒轮询。
    static func freshnessRefreshDate(snapshot: WatchComplicationSnapshot?) -> Date? {
        guard let latest = snapshot?.freshnessReferenceAt else { return nil }
        return latest.addingTimeInterval(
            WatchComplicationResolver.freshnessWindowSeconds + 0.05
        )
    }
}

struct WatchStatusOverviewView: View {
    let dashboard: WatchDashboardStore
    @State private var freshnessRefreshNow = Date.distantPast

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 30)) { context in
            let snapshot = dashboard.complicationSnapshot
            // 定时任务在 4 小时边界单独唤醒；与周期 tick 取较新者，避免等到下个 30 秒。
            let now = max(context.date, freshnessRefreshNow)
            let content = dashboard.complicationContent(at: now)
            NavigationStack {
                List {
                    Section("当前状态") {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: content.symbolName)
                                .font(.title2)
                                .foregroundStyle(content.isThreeTier ? Color.accentColor : .secondary)
                            Text(content.displayText)
                                .font(.headline)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(content.accessibilityText)
                        .accessibilityIdentifier("watch.status.value")

                        if let snapshot {
                            LabeledContent("判定时间", value: WatchStatusPresentation.timeText(snapshot.capturedAt))
                                .accessibilityIdentifier("watch.status.judgedAt")
                            LabeledContent(
                                "新鲜度",
                                value: WatchStatusPresentation.freshnessText(
                                    snapshot: snapshot, content: content, now: now
                                )
                            )
                            .accessibilityIdentifier("watch.status.freshness")
                            if let latest = snapshot.freshnessReferenceAt {
                                LabeledContent("最新证据采样", value: WatchStatusPresentation.timeText(latest))
                                    .accessibilityIdentifier("watch.status.evidenceAt")
                            }
                        } else {
                            Text("尚未收到手机状态；没有快照时不推断为正常。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section {
                        Text("只读显示 iPhone 最新判定，不在手表重新评分或补写；需要时到 Debug 查看采集与同步。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .navigationTitle(WatchPage.statusOverview.displayName)
            }
        }
        .task(id: WatchStatusPresentation.freshnessRefreshDate(snapshot: dashboard.complicationSnapshot)) {
            await waitForFreshnessBoundary()
        }
    }

    private func waitForFreshnessBoundary() async {
        guard let boundary = WatchStatusPresentation.freshnessRefreshDate(
            snapshot: dashboard.complicationSnapshot
        ) else { return }
        let delay = boundary.timeIntervalSinceNow
        guard delay > 0 else {
            freshnessRefreshNow = Date()
            return
        }
        do {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        } catch {
            return
        }
        freshnessRefreshNow = Date()
    }
}
