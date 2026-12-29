import Foundation
import HealthSyncCore
import SwiftData

/// 011i 诊断页的应用层聚合：只把已存在的本地状态映射为脱敏摘要，
/// 不创建事件、不调度通知，也不修改 011g 的当前判定。
enum DiagnosticDataBuilder {
    static var experimentFileURL: URL {
        StoragePaths.diagnosticsDirectory.appendingPathComponent("experiment.json")
    }

    static func coverageSummary(
        from data: PhoneStatusScreenData,
        period: PhoneStatusPeriod = .today
    ) -> DiagnosticCoverageSummary {
        let stats = data.statistics(for: period)
        let window = period.interval(asOf: data.asOf, calendar: data.calendar)
        let windowSeconds = max(0, window.end.timeIntervalSince(window.start))
        let gaps = uncoveredGaps(window: window, intervals: data.intervals)
        return DiagnosticCoverageSummary(
            windowSeconds: windowSeconds,
            monitoredSeconds: stats.validMonitoredSeconds,
            abstainedSeconds: stats.abstainedSeconds,
            missingSeconds: stats.missingSeconds,
            coverageFraction: stats.coverageFraction,
            gapCount: gaps.count,
            longestGapSeconds: gaps.map { $0.1.timeIntervalSince($0.0) }.max() ?? 0
        )
    }

    /// 延迟只取最近一次 011-0 能力摸底报告的样本到达延迟；没有报告时保持空，不造数值。
    static func latencySummary(from report: CapabilityProbeReport?) -> DiagnosticLatencySummary {
        guard let report else { return .empty }
        return latencySummary(timing: report.samples.arrivalDelay)
    }

    static func latencySummary(timing: CapabilityProbeTimingSummary) -> DiagnosticLatencySummary {
        DiagnosticLatencySummary(timing: timing)
    }

    static func energySummary(from report: CapabilityProbeReport?) -> DiagnosticEnergySummary {
        guard let battery = report?.battery else { return .empty }
        return energySummary(battery: battery)
    }

    static func energySummary(battery: CapabilityProbeBatterySummary) -> DiagnosticEnergySummary {
        DiagnosticEnergySummary(
            pointCount: battery.pointCount,
            startPercent: battery.startPercent,
            endPercent: battery.endPercent,
            dropPercent: battery.dropPercent,
            percentPointsPerHour: battery.percentPointsPerHour,
            lowPowerModePointCount: battery.lowPowerModePointCount
        )
    }

    static func syncSummary(from snapshot: ExportWatchSyncSnapshot) -> DiagnosticSyncSummary {
        DiagnosticSyncSummary(
            isComplete: snapshot.isComplete,
            pendingBatchCount: snapshot.pendingBatchCount,
            pendingSampleCount: snapshot.pendingSampleCount,
            pendingBytes: snapshot.pendingBytes,
            gapCount: snapshot.gapCount,
            gapSamples: snapshot.gapSamples,
            rejectedBatchCount: snapshot.rejectedBatchCount,
            statusReasons: snapshot.statusReasons
        )
    }

    static func latestCapabilityReport(
        exportsDirectory: URL = StoragePaths.exportsDirectory
    ) -> CapabilityProbeReport? {
        let store = CapabilityProbeStore(
            directory: StoragePaths.capabilityProbeDirectory,
            exportsDirectory: exportsDirectory
        )
        guard let url = store.latestReportURL(),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? HealthSyncJSON.decode(CapabilityProbeReport.self, from: data)
    }

    @MainActor
    static func allHistoryObservations(
        modelContext: ModelContext,
        isDemo: Bool,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> [BaselineObservation] {
        try allHistoryObservations(context: modelContext, isDemo: isDemo, shouldCancel: shouldCancel)
    }

    /// 011o：后台加载自带 ModelContext，调用方只传 Sendable 的 container。
    static func allHistoryObservations(
        container: ModelContainer,
        isDemo: Bool,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> [BaselineObservation] {
        try allHistoryObservations(context: ModelContext(container), isDemo: isDemo, shouldCancel: shouldCancel)
    }

    private static func allHistoryObservations(
        context: ModelContext,
        isDemo: Bool,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> [BaselineObservation] {
        let demo = isDemo
        let descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.isDemo == demo },
            sortBy: [SortDescriptor(\.startDate)]
        )
        let samples = try context.fetch(descriptor)
        if shouldCancel() { throw CancellationError() }
        var observations: [BaselineObservation] = []
        observations.reserveCapacity(samples.count)
        for (index, sample) in samples.enumerated() {
            if index.isMultiple(of: 2048), shouldCancel() { throw CancellationError() }
            if let observation = PhoneStatusDataBuilder.observation(from: sample) {
                observations.append(observation)
            }
        }
        return observations
    }

    static func sanitizedReport(
        generatedAt: Date,
        appVersion: String,
        data: PhoneStatusScreenData,
        replay: DiagnosticReplayResult,
        ledger: DiagnosticExperimentLedger,
        probeReport: CapabilityProbeReport?,
        sync: DiagnosticSyncSummary,
        coverage: DiagnosticCoverageSummary,
        suppressionCounts: [String: Int] = [:],
        replayValidation: DiagnosticReplayValidation? = nil
    ) -> DiagnosticSanitizedReport {
        let scoreReport = data.assessment.scoreReport
        return DiagnosticSanitizedReportBuilder.build(
            generatedAt: generatedAt,
            appVersion: appVersion,
            containsFixtureData: data.isFixture,
            replay: replay,
            baselineVersions: scoreReport == nil ? data.evaluation.versions : [],
            coverage: coverage,
            latency: latencySummary(from: probeReport),
            energy: energySummary(from: probeReport),
            sync: sync,
            experiment: ledger,
            suppressionCounts: suppressionCounts,
            reconciliation: scoreReport == nil ? data.baselineReconciliation() : [],
            replayValidation: replayValidation,
            scoreReport: scoreReport
        )
    }

    /// 独立脱敏 JSON 副本：只包含 DiagnosticSanitizedReport，无浏览原始历史的入口。
    static func writeSanitizedReport(
        _ report: DiagnosticSanitizedReport,
        directory: URL = StoragePaths.exportsDirectory
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = UUID().uuidString.prefix(8)
        let url = directory.appendingPathComponent(
            "011i-diagnostic-summary-\(formatter.string(from: report.generatedAt))-\(suffix).json"
        )
        let data = try HealthSyncJSON.encode(report)
        try data.write(to: url, options: .atomic)
        try StoragePaths.applyProtection(to: url)
        return url
    }

    private static func uncoveredGaps(
        window: DateInterval,
        intervals: [PhoneStatusObservationInterval]
    ) -> [(Date, Date)] {
        guard window.duration > 0 else { return [] }
        let clipped = intervals.compactMap { interval -> (Date, Date)? in
            let start = max(interval.start, window.start)
            let end = min(interval.end, window.end)
            return end > start ? (start, end) : nil
        }.sorted { $0.0 < $1.0 }
        var merged: [(Date, Date)] = []
        for span in clipped {
            if let last = merged.last, span.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, span.1)
            } else {
                merged.append(span)
            }
        }
        var gaps: [(Date, Date)] = []
        var cursor = window.start
        for span in merged {
            if span.0 > cursor { gaps.append((cursor, span.0)) }
            if span.1 > cursor { cursor = span.1 }
        }
        if cursor < window.end { gaps.append((cursor, window.end)) }
        return gaps
    }
}
