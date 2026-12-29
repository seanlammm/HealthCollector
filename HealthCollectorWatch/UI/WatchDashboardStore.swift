import Foundation
import HealthSyncCore
import Observation
import WidgetKit

/// 011f：Watch 页面的只读展示状态，来自 Watch 采集页，不反向成为采集事实。
struct WatchDashboardReading: Codable, Equatable, Sendable, Identifiable {
    let metric: BaselineMetric
    let value: Double
    let unit: String
    let sampledAt: Date
    let sampleID: String

    var id: String { "\(metric.rawValue)|\(sampleID)" }
}

struct WatchHeartRatePoint: Codable, Equatable, Sendable, Identifiable {
    let sampleID: String
    let sampledAt: Date
    let value: Double

    var id: String { sampleID }
}

struct WatchDashboardState: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var readings: [WatchDashboardReading] = []
    var heartRatePoints: [WatchHeartRatePoint] = []
    var updatedAt: Date?
}

/// 把采集页投影为四页共用的可观察状态。只保存通过 payload/单位/时点筛选的最新读数；
/// 不把展示缓存当作数据质量层（质量判定仍由 011a 负责）。
@MainActor
@Observable
final class WatchDashboardStore {
    static let shared = WatchDashboardStore()
    static let heartRateHistoryLimit = 120
    static let heartRateHistorySeconds: TimeInterval = 3 * 60 * 60
    private static let stateSchemaVersion = 1

    private(set) var state: WatchDashboardState
    private(set) var complicationSnapshot: WatchComplicationSnapshot?
    private(set) var statusRevision: Int64?
    private(set) var lastError: String?

    let stateFileURL: URL
    let complicationFileURL: URL?
    private let now: () -> Date
    private let reloadWidgets: () -> Void

    init(
        stateFileURL: URL? = nil,
        complicationFileURL: URL? = nil,
        now: @escaping () -> Date = { Date() },
        reloadWidgets: (() -> Void)? = nil
    ) {
        self.stateFileURL = stateFileURL ?? Self.defaultStateFileURL()
        self.complicationFileURL = complicationFileURL ?? Self.defaultComplicationFileURL()
        self.now = now
        self.reloadWidgets = reloadWidgets ?? { WidgetCenter.shared.reloadAllTimelines() }
        self.state = WatchDashboardState()
        self.complicationSnapshot = nil
        self.statusRevision = nil
        self.lastError = nil

        if let url = self.complicationFileURL {
            let document = WatchComplicationFileStore.loadDocument(at: url)
            self.complicationSnapshot = document?.snapshot
            self.statusRevision = document?.sourceRevision
        }
        loadStateFromDisk()
        state.heartRatePoints = Self.normalizedHeartRatePoints(state.heartRatePoints, now: now())
    }

    nonisolated static func defaultStateFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("HealthCollectorWatch", isDirectory: true)
            .appendingPathComponent("Dashboard", isDirectory: true)
            .appendingPathComponent("dashboard.json")
    }

    nonisolated static func defaultComplicationFileURL() -> URL? {
        WatchComplicationFileStore.defaultSnapshotURL()
    }

    var latestReadings: [WatchDashboardReading] { state.readings }
    var heartRatePoints: [WatchHeartRatePoint] { state.heartRatePoints }

    func reading(for metric: BaselineMetric) -> WatchDashboardReading? {
        state.readings.first { $0.metric == metric }
    }

    var latestHeartRate: WatchDashboardReading? { reading(for: .heartRate) }

    func complicationContent(at date: Date? = nil) -> WatchComplicationContent {
        WatchComplicationResolver.content(snapshot: complicationSnapshot, now: date ?? now())
    }

    /// 011f-1：只接受手机权威快照。重复、旧 revision 或无效消息一律忽略且不重载表盘。
    /// 返回值表示消息是否被接受（接受但内容相同不重载表盘）。
    @discardableResult
    func receivePhoneWatchStatus(_ message: PhoneWatchStatusMessage) -> Bool {
        guard message.isValid else { return false }
        if let statusRevision, message.revision <= statusRevision { return false }
        if let url = complicationFileURL {
            do {
                try WatchComplicationFileStore.save(
                    message.snapshot,
                    to: url,
                    sourceRevision: message.revision
                )
            } catch {
                lastError = "写入手机状态失败：\(error.localizedDescription)"
                return false
            }
        }
        let changed = complicationSnapshot != message.snapshot
        complicationSnapshot = message.snapshot
        statusRevision = message.revision
        if changed { reloadWidgets() }
        return true
    }

    /// 采集页只更新本地读数；绝不生成本地基线/过期结论，更不能覆盖手机权威状态。
    @discardableResult
    func ingest(_ page: WatchCollectionPage, at date: Date? = nil) -> Bool {
        let time = date ?? now()
        var latest = Dictionary(uniqueKeysWithValues: state.readings.map { ($0.metric, $0) })
        var points = state.heartRatePoints
        let deletedIDs = Set(page.deletions.map(\.id))

        var removedLatestHeartRate = false
        if !deletedIDs.isEmpty {
            for (metric, reading) in latest where deletedIDs.contains(reading.sampleID) {
                if metric == .heartRate { removedLatestHeartRate = true }
                latest.removeValue(forKey: metric)
            }
            points.removeAll { deletedIDs.contains($0.sampleID) }
            // 心率还保留着近 3 小时点：若被删的是最新一条，退回到下一条仍存在的心率点。
            if removedLatestHeartRate,
               let newest = Self.normalizedHeartRatePoints(points, now: time).last {
                latest[.heartRate] = WatchDashboardReading(
                    metric: .heartRate,
                    value: newest.value,
                    unit: BaselineMetric.heartRate.canonicalUnit,
                    sampledAt: newest.sampledAt,
                    sampleID: newest.sampleID
                )
            }
        }

        for sample in page.samples {
            guard !deletedIDs.contains(sample.id),
                  let metric = Self.metricByTypeIdentifier[sample.typeIdentifier],
                  sample.payloadStatus == "complete",
                  sample.startDate <= time,
                  sample.endDate >= sample.startDate,
                  sample.endDate <= time,
                  sample.observedAt <= time,
                  let rawValue = sample.rawValue, rawValue.isFinite,
                  metric.normalizedUnit(sample.rawUnit) != nil
            else { continue }

            if let existing = latest[metric] {
                if sample.startDate < existing.sampledAt { continue }
                if sample.startDate == existing.sampledAt && sample.id < existing.sampleID { continue }
                if sample.startDate == existing.sampledAt && sample.id == existing.sampleID && existing.value == rawValue { continue }
            }

            latest[metric] = WatchDashboardReading(
                metric: metric,
                value: rawValue,
                unit: metric.canonicalUnit,
                sampledAt: sample.startDate,
                sampleID: sample.id
            )
            if metric == .heartRate {
                points.removeAll { $0.sampleID == sample.id }
                points.append(WatchHeartRatePoint(sampleID: sample.id, sampledAt: sample.startDate, value: rawValue))
            }
        }

        let pruned = Self.normalizedHeartRatePoints(points, now: time)
        var next = WatchDashboardState(
            schemaVersion: Self.stateSchemaVersion,
            readings: latest.values.sorted { $0.metric.order < $1.metric.order },
            heartRatePoints: pruned,
            updatedAt: state.updatedAt
        )
        let stateChanged = next != state
        if stateChanged {
            next.updatedAt = time
            state = next
            persistState()
        }

        if stateChanged { reloadWidgets() }
        return stateChanged
    }

    private func loadStateFromDisk() {
        guard FileManager.default.fileExists(atPath: stateFileURL.path) else {
            state = WatchDashboardState()
            return
        }
        do {
            let data = try Data(contentsOf: stateFileURL)
            let decoded = try HealthSyncJSON.decode(WatchDashboardState.self, from: data)
            guard decoded.schemaVersion == Self.stateSchemaVersion else {
                state = WatchDashboardState()
                lastError = "今日概览文件版本不受支持（\(decoded.schemaVersion)），已忽略。"
                return
            }
            state = decoded
        } catch {
            state = WatchDashboardState()
            lastError = "读取今日概览失败：\(error.localizedDescription)"
        }
    }

    private func persistState() {
        do {
            try FileManager.default.createDirectory(at: stateFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try HealthSyncJSON.encode(state)
            try data.write(to: stateFileURL, options: .atomic)
        } catch {
            lastError = "写入今日概览失败：\(error.localizedDescription)"
        }
    }

    private static let metricByTypeIdentifier: [String: BaselineMetric] = {
        var result: [String: BaselineMetric] = [:]
        for metric in BaselineMetric.allCases {
            if let identifier = metric.typeIdentifier { result[identifier] = metric }
        }
        return result
    }()

    private static func normalizedHeartRatePoints(_ points: [WatchHeartRatePoint], now: Date) -> [WatchHeartRatePoint] {
        let cutoff = now.addingTimeInterval(-heartRateHistorySeconds)
        var byID: [String: WatchHeartRatePoint] = [:]
        for point in points where point.sampledAt >= cutoff && point.sampledAt <= now {
            if let existing = byID[point.sampleID], existing.sampledAt >= point.sampledAt { continue }
            byID[point.sampleID] = point
        }
        let sorted = byID.values.sorted {
            if $0.sampledAt != $1.sampledAt { return $0.sampledAt < $1.sampledAt }
            return $0.sampleID < $1.sampleID
        }
        return Array(sorted.suffix(heartRateHistoryLimit))
    }
}
