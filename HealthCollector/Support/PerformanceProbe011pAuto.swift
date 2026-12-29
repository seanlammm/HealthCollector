import Foundation
import SwiftData

/// 011p：无 XCUITest 的真机计时驱动。仅带 `-UITest011pProbe -UITest011pAuto` 才启用。
/// 通过同一份 `selectedTab` 状态切换（与用户点 tab 走同一 onChange/渲染路径）驱动已加载切页；
/// 热恢复由宿主用 devicectl 先切到其他 App 再激活本 App 触发。
@MainActor
enum PerformanceProbe011pAuto {
    private static var started = false

    static func runIfNeeded(
        container: ModelContainer,
        isDemo: Bool,
        selectTab: @escaping @MainActor (String) -> Void
    ) async {
        guard PerformanceProbe011p.isAutoMeasurementEnabled, !started else { return }
        started = true
        PerformanceProbe011p.event("auto.begin", ["isDemo": isDemo])
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        // Ensure a persisted snapshot exists before timing already-loaded tab switches.
        let snapshotStarted = ProcessInfo.processInfo.systemUptime
        do {
            let stored = try await Task.detached(priority: .userInitiated) {
                try await PhoneStatusSnapshotService.loadOrRecompute(container: container, isDemo: isDemo)
            }.value
            let sampleCount = try? ModelContext(container).fetchCount(
                FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.isDemo == false })
            )
            PerformanceProbe011p.event("auto.snapshot.end", [
                "succeeded": true,
                "ms": PerformanceProbe011p.round1((ProcessInfo.processInfo.systemUptime - snapshotStarted) * 1000),
                "dayKey": stored.dayKey,
                "sampleCount": sampleCount ?? -1
            ])
        } catch {
            PerformanceProbe011p.event("auto.snapshot.end", [
                "succeeded": false,
                "ms": PerformanceProbe011p.round1((ProcessInfo.processInfo.systemUptime - snapshotStarted) * 1000)
            ])
        }
        try? await Task.sleep(nanoseconds: 600_000_000)

        // 011q-6：手机端三栏；3 次预热后做 17 次已加载切换，连同预热共 20 次（与旧四栏同一测量预算）。
        let tabs = ["rating", "status", "settings"]
        for tab in tabs {
            selectTab(tab)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        for index in 0..<17 {
            let tab = tabs[index % tabs.count]
            PerformanceProbe011p.event("auto.tab.select", ["round": index / tabs.count + 1, "sequence": index + 1, "to": tab])
            selectTab(tab)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        PerformanceProbe011p.event("auto.tabs.done", ["rounds": 6, "warmupSwitches": 3, "loadedSwitches": 17, "totalSwitches": 20])
    }
}
