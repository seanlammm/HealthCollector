import SwiftUI
import Foundation
import HealthSyncCore
import SwiftData

private struct ReconciliationRowItem: Identifiable {
    let id: Int
    let row: BaselineReconciliationRow
}

/// DEF-011-007：后台回放可观察的取消旗标；切换范围或离开页面时置位，逐时点循环会尽快停止旧回放。
private final class DiagnosticReplayCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private struct ReconciliationRowView: View {
    let row: BaselineReconciliationRow
    let calendar: Calendar

    private var exclusionText: String {
        if row.exclusionReasons.isEmpty { return "排除原因：无" }
        return row.exclusionReasons.map { "排除·\($0.reason.displayName)：\($0.count)" }.joined(separator: " · ")
    }

    private var windowText: String {
        let start = PhoneStatusFormat.dateTime(row.windowStart, calendar: calendar)
        let end = PhoneStatusFormat.dateTime(row.windowEnd, calendar: calendar)
        return "窗口（左闭右开）\(start) – \(end)"
    }

    private var utilizationText: String {
        guard let utilization = row.sampleUtilization else {
            return "样本利用率 —（原始有效 0，不计算）"
        }
        return "样本利用率 \(PhoneStatusFormat.percent(utilization))（实际参与 \(row.includedCount) / 原始有效 \(row.rawValidCount)）"
    }

    private var coverageText: String {
        guard let coverage = row.coverage,
              let effectiveDays = row.effectiveDayCount,
              let spanDays = row.observedDaySpan else {
            return "基线覆盖率 —（无可用基线版本，不计算）"
        }
        return "基线覆盖率 \(PhoneStatusFormat.percent(coverage))（有效天 \(effectiveDays) / 观测跨度 \(spanDays) 天）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(row.metric.displayName) · \(row.referenceDisplayName) · \(row.context?.displayName ?? "无情境")")
                .font(.caption.weight(.medium))
            Text(windowText)
                .font(.caption2).foregroundStyle(.secondary)
            Text("原始有效 \(row.rawValidCount) = 纳入 \(row.includedCount) + 排除 \(row.excludedCount) · \(row.reconciles ? "已对平" : "未对平")")
                .font(.caption2).foregroundStyle(row.reconciles ? Color.secondary : Color.red)
            Text(utilizationText)
                .font(.caption2)
            Text(coverageText)
                .font(.caption2)
            Text(exclusionText)
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("diagnostics.reconciliation.row.\(row.metric.rawValue).\(row.reference.rawValue)")
    }
}

private struct ScoreReconciliationRowView: View {
    let metric: BaselineMetric
    let result: DeviationScoreMetricResult
    let period: DeviationScorePeriod
    let calendar: Calendar

    private var lookbackName: String { PhoneStatusFormat.scoreLookbackName(period.lookback) }

    private func attemptLine(_ window: DeviationScoreWindow) -> String {
        let coverage = PhoneStatusFormat.percent(window.coverage)
        let dispersion = window.relativeDispersion.map { String(format: "%.3f", $0) } ?? "—"
        let reasons = window.failures.isEmpty
            ? "通过"
            : window.failures.map(\.displayName).joined(separator: "、")
        return "\(window.bandMinutes) 分钟候选：有效日 \(window.effectiveDayCount)/\(window.coverageDaySpan) · \(window.cellCount) 格 · 覆盖率 \(coverage) · 相对离散度 \(dispersion) · \(reasons)"
    }

    private var detailLines: [String] {
        var lines: [String] = []
        if let window = period.selectedWindow {
            let coverage = PhoneStatusFormat.percent(window.coverage)
            let dispersion = window.relativeDispersion.map { String(format: "%.3f", $0) } ?? "—"
            lines.append("选中 ±\(window.bandMinutes) 分钟（第 \(window.candidateIndex + 1) 个候选）· \(PhoneStatusFormat.dateTime(window.windowStart, calendar: calendar))–\(PhoneStatusFormat.dateTime(window.windowEnd, calendar: calendar))")
            lines.append("有效日 \(window.effectiveDayCount)/\(window.coverageDaySpan) · \(window.cellCount) 格 · 覆盖率 \(coverage) · 相对离散度 \(dispersion)")
            lines.append("中位 M \(PhoneStatusFormat.scoreNumber(window.median)) · MAD \(PhoneStatusFormat.scoreNumber(window.mad)) · Z \(PhoneStatusFormat.scoreNumber(window.zScore)) · 分数 \(PhoneStatusFormat.scoreNumber(window.score))")
            lines.append("周期权重 \(PhoneStatusFormat.percent(period.weight)) · 可用周期归一 \(period.normalizedWeight.map(PhoneStatusFormat.percent) ?? "—") · 贡献 \(PhoneStatusFormat.scoreNumber(period.contribution)) 分")
        } else {
            let reasons = period.failures.isEmpty ? "未选出可用候选窗" : period.failures.map(\.displayName).joined(separator: "、")
            lines.append("数据不足，不填 0：\(reasons)")
        }
        lines.append(contentsOf: period.attempts.map(attemptLine))
        return lines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(metric.displayName) · \(lookbackName)动态基线 · \(PhoneStatusFormat.scoreBandText(period.band, direction: period.direction))")
                .font(.caption.weight(.medium))
            ForEach(Array(detailLines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("diagnostics.reconciliation.row.\(metric.rawValue).\(period.lookback.rawValue)")
    }
}

private struct DiagnosticReplayLoadResult: Sendable {
    let data: PhoneStatusScreenData
    let observations: [BaselineObservation]
    let ledger: DiagnosticExperimentLedger
    let probeReport: CapabilityProbeReport?
    /// DEF-011-007：对账要遍历全部观测；在加载的 detached 上下文算好，避免 SwiftUI body 重算时同步扫大库。
    let reconciliation: [BaselineReconciliationRow]
}

private enum DiagnosticReplayLoadError: LocalizedError {
    case noContainer

    var errorDescription: String? { "尚未配置本地数据库。" }
}

// 011i 诊断与回放：只读当前状态、聚合摘要与离线回放。
// 回放不调度通知、不生成待办、不覆盖原判，也不写主观评分。
struct DiagnosticReplayView: View {
    @Environment(AppState.self) private var app
    @Environment(\.modelContext) private var modelContext

    @State private var screenData: PhoneStatusScreenData?
    @State private var observations: [BaselineObservation] = []
    @State private var ledger = DiagnosticExperimentLedger()
    @State private var draft = DiagnosticExperimentParameters.candidateDefaults
    @State private var replay: DiagnosticReplayResult?
    @State private var replayValidation: DiagnosticReplayValidation?
    @State private var scope: DiagnosticReplayHistoryScope = .recent90Days
    @State private var probeReport: CapabilityProbeReport?
    @State private var sync = DiagnosticSyncSummary(isComplete: false)
    @State private var coveragePeriod: PhoneStatusPeriod = .today
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var notice: String?
    @State private var exportURL: URL?
    @State private var isWorking = false
    @State private var loadGeneration = 0
    @State private var loadCancellation: DiagnosticReplayCancellation?
    @State private var replayTask: Task<Void, Never>?
    @State private var replayGeneration = 0
    @State private var isReplaying = false
    @State private var reconciliationRows: [BaselineReconciliationRow] = []
    @State private var reportTask: Task<Void, Never>?
    @State private var reportGeneration = 0
    @State private var isReporting = false
    @State private var firstScreenSeconds: Double?
    @State private var replayElapsedSeconds: Double?
    @State private var loadToCompletionSeconds: Double?
    @State private var loadStartedAt: Date?

    private let outcomeStatuses: [DeviationStatus] = [.similar, .mildDeviation, .obviousDeviation, .abstained]

    var body: some View {
        Group {
            if let screenData {
                mainContent(screenData)
            } else if let loadError {
                ContentUnavailableView("暂时无法读取诊断数据", systemImage: "exclamationmark.triangle", description: Text(loadError))
                    .accessibilityIdentifier("diagnostics.loadError")
            } else {
                ProgressView("正在加载本地诊断摘要…")
            }
        }
        .navigationTitle("诊断与回放")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onChange(of: app.isDemo) { _, _ in Task { await load() } }
        .onChange(of: scope) { _, _ in
            if let screenData { startReplay(screenData) }
        }
        .onDisappear {
            // DEF-011-009：离开页面后尽快停止初始读取；否则旧 load 的 detached 工作会和新一次进入叠加。
            loadGeneration += 1
            loadCancellation?.cancel()
            loadCancellation = nil
            isWorking = false
            screenData = nil
            observations = []
            replay = nil
            replayValidation = nil
            reconciliationRows = []
            probeReport = nil
            replayGeneration += 1
            replayTask?.cancel()
            replayTask = nil
            isReplaying = false
            reportGeneration += 1
            reportTask?.cancel()
            reportTask = nil
            isReporting = false
        }
    }

    private func mainContent(_ data: PhoneStatusScreenData) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if data.isFixture {
                    Text("固定样例 · 合成数据 · 仅用于界面验收，不代表真实用户")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                        .accessibilityIdentifier("diagnostics.fixtureBanner")
                }
                Text("这里只读展示诊断摘要并做隔离的历史回放。不改变当前判定，不调度通知、不生成待办或自评，也不显示原始健康明细。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(.teal)
                        .accessibilityIdentifier("diagnostics.notice")
                }
                if let actionError {
                    Text(actionError).font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("diagnostics.error")
                }
                coverageCard(data)
                latencyCard()
                energyCard()
                baselineCard(data)
                reconciliationCard(data, rows: reconciliationRows)
                judgmentCard(data)
                syncCard()
                experimentCard(data)
                replayCard(data)
                exportCard()
                Text("诊断规则是候选参数，不是医学标准。候选阈值尚未经真实 90 天历史回放冻结；回放没有产生任何通知或用户可见待办。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 30)
        }
        .accessibilityIdentifier("diagnostics.home")
        .refreshable { await load() }
    }

    private func card<Content: View>(_ title: String, id: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityIdentifier(id)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func coverageCard(_ data: PhoneStatusScreenData) -> some View {
        let coverage = DiagnosticDataBuilder.coverageSummary(from: data, period: coveragePeriod)
        return card("覆盖与间隔", id: "diagnostics.coverage") {
            Picker("诊断周期", selection: $coveragePeriod) {
                ForEach(PhoneStatusPeriod.allCases) { period in
                    Text(period.displayName).tag(period)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("diagnostics.coverage.period")
            Text("覆盖 \(PhoneStatusFormat.percent(coverage.coverageFraction)) · 有效 \(PhoneStatusFormat.duration(coverage.monitoredSeconds)) · 缺测 \(PhoneStatusFormat.duration(coverage.missingSeconds))")
                .font(.callout.weight(.medium))
                .accessibilityIdentifier("diagnostics.coverage.summary")
            Text("证据不足 \(PhoneStatusFormat.duration(coverage.abstainedSeconds))（独立单列，不进覆盖率分子）")
                .font(.caption).foregroundStyle(.secondary)
            Text("无覆盖间隔 \(coverage.gapCount) 个 · 最长 \(PhoneStatusFormat.duration(coverage.longestGapSeconds)) · 窗口 \(PhoneStatusFormat.duration(coverage.windowSeconds))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func latencyCard() -> some View {
        let latency = DiagnosticDataBuilder.latencySummary(from: probeReport)
        return card("通知链路延迟分位", id: "diagnostics.latency") {
            if latency.sampleCount == 0 {
                Text("暂无 011-0 能力摸底的到达延迟数据；不填造分位。").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("可用样本 \(latency.sampleCount) · p50 \(latencyText(latency.p50Seconds)) · p90 \(latencyText(latency.p90Seconds)) · 最大 \(latencyText(latency.maxSeconds))")
                    .font(.callout)
                Text("来自最近一次 011-0 能力摸底；是样本到达延迟，不是系统通知送达或点按延迟。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func energyCard() -> some View {
        let energy = DiagnosticDataBuilder.energySummary(from: probeReport)
        return card("耗电样本（011-0）", id: "diagnostics.energy") {
            if energy.pointCount == 0 {
                Text("暂无 011-0 电量样本；不做耗电推断。").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("电量点 \(energy.pointCount) · 开始 \(percentText(energy.startPercent)) → 结束 \(percentText(energy.endPercent)) · 下降 \(percentText(energy.dropPercent))")
                    .font(.callout)
                Text("约 \(numberText(energy.percentPointsPerHour)) 百分点/小时 · 低电量模式点 \(energy.lowPowerModePointCount) · 仅为 011-0 抽样，不能归因为单一功能耗电。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func baselineCard(_ data: PhoneStatusScreenData) -> some View {
        Group {
            if let report = data.assessment.scoreReport {
                scoreBaselineCard(report)
            } else {
                legacyBaselineCard(data)
            }
        }
    }

    private func scoreBaselineCard(_ report: DeviationScoreAssessment) -> some View {
        card("基线详情", id: "diagnostics.baselines") {
            Text(baselineSummary(report.policy))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("diagnostics.baselines.summary")
            Text("规则版本 \(report.policyVersion) · 结果版本 \(report.resultVersion)")
                .font(.caption2).foregroundStyle(.secondary)
            let scoringLookbacks = Set(report.policy.effectiveScoringLookbacks)
            ForEach(DeviationScoreMetric.judgmentMetrics, id: \.self) { metric in
                if let result = report.metricResult(for: metric) {
                    let entries = result.periods.filter { scoringLookbacks.contains($0.lookback) }.map { period in
                        "\(PhoneStatusFormat.scoreLookbackName(period.lookback))：\(PhoneStatusFormat.scoreBandText(period.band, direction: period.direction)) \(PhoneStatusFormat.scoreNumber(period.score)) 分"
                    }.joined(separator: " · ")
                    Text(baselineMetricLine(metric: metric, result: result, entries: entries, policy: report.policy))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("diagnostics.baselines.metric.\(metric.rawValue)")
                }
            }
            Text(baselineFooter(report.policy))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func baselineSummary(_ policy: DeviationScorePolicy) -> String {
        if policy.usesShortTermChangeScoring {
            let rule = policy.shortTermRule ?? .init()
            let hrvWindow = PhoneStatusFormat.duration(TimeInterval(rule.hrvWindowMinutes * 60))
            let maximumBonus = PhoneStatusFormat.number(rule.maximumBonusPoints)
            return "\(policy.policyVersion) 双基线 + 短期变化：心率与 SDNN × 7/30 天。基础分按 7 天 \(PhoneStatusFormat.percent(policy.recentWeight))、30 天 \(PhoneStatusFormat.percent(policy.primaryWeight)) 计权，单个周期有效时按 100% 计；只有效周期参与，没有可用基础分不出分。短期变化按固定回看窗独立计算（心率 \(rule.heartRateWindowMinutes) 分钟内至少 \(rule.minimumHeartRateCells) 个有效 \(policy.cellMinutes) 分钟格，SDNN \(hrvWindow)内至少 \(rule.minimumHRVSamples) 条独立样本），最高加 \(maximumBonus) 分，已含在单指标最终分，不在综合层重复加。"
        }
        return "011r-1 六条动态基线：心率与 SDNN × 7/30/90 天；每个周期按候选窗逐级扩大，取首个所有门槛均通过的窗口。"
    }

    private func baselineMetricLine(metric: BaselineMetric, result: DeviationScoreMetricResult, entries: String, policy: DeviationScorePolicy) -> String {
        if policy.usesShortTermChangeScoring {
            let short = PhoneStatusScorePresentation.shortTermResultText(metricResult: result)
            let final = result.effectiveScore.map { PhoneStatusFormat.scoreNumber($0) } ?? "—"
            return "\(metric.displayName) · \(entries) · 短期变化：\(short) · 最终分 \(final) 分"
        }
        return "\(metric.displayName) · \(entries)"
    }

    private func baselineFooter(_ policy: DeviationScorePolicy) -> String {
        if policy.usesShortTermChangeScoring {
            return "详细窗口、覆盖率、离散度与失败原因见下方“双基线及短期变化对账”。"
        }
        return "详细窗口、覆盖率、离散度与失败原因见下方“六条动态基线对账”。"
    }

    private func legacyBaselineCard(_ data: PhoneStatusScreenData) -> some View {
        card("基线详情", id: "diagnostics.baselines") {
            Text("候选基线版本 \(data.evaluation.versions.count) 个。以下只列聚合与版本信息，不含样本来源或原始值。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(Array(data.evaluation.versions.sorted {
                if $0.metric.order != $1.metric.order { return $0.metric.order < $1.metric.order }
                if $0.lookback.rawValue != $1.lookback.rawValue { return $0.lookback.rawValue < $1.lookback.rawValue }
                return $0.context.displayName < $1.context.displayName
            }.prefix(8)), id: \.id) { version in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(version.metric.displayName) · \(version.context.displayName) · \(version.effectiveMaturityPhase.displayName)（\(version.maturitySource.rawValue)）")
                        .font(.caption.weight(.medium))
                    Text("中位 \(PhoneStatusFormat.number(version.distribution.median)) · P10 \(PhoneStatusFormat.number(version.distribution.p10)) · P90 \(PhoneStatusFormat.number(version.distribution.p90)) · 样本 \(version.sampleCount) · 有效天 \(version.maturity.effectiveDayCount)")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text("版本 \(String(version.id.prefix(16)))… · \(version.policy.policyVersion)")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func reconciliationCard(_ data: PhoneStatusScreenData, rows: [BaselineReconciliationRow]) -> some View {
        if let report = data.assessment.scoreReport {
            scoreReconciliationCard(data, report: report)
        } else {
            legacyReconciliationCard(data, rows: rows)
        }
    }

    private func scoreReconciliationCard(_ data: PhoneStatusScreenData, report: DeviationScoreAssessment) -> some View {
        let isShortTerm = report.policy.usesShortTermChangeScoring
        return card(isShortTerm ? "双基线及短期变化对账" : "六条动态基线对账", id: "diagnostics.reconciliation") {
            Text(reconciliationSummary(report.policy))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("diagnostics.reconciliation.summary")
            Text("规则版本 \(report.policyVersion) · 结果版本 \(report.resultVersion)")
                .font(.caption2).foregroundStyle(.secondary)
            if let reason = report.unavailableReason {
                Text("当前综合评分不可用：\(reason.displayName)")
                    .font(.callout).foregroundStyle(.orange)
            }
            ForEach(DeviationScoreMetric.judgmentMetrics, id: \.self) { metric in
                if let result = report.metricResult(for: metric) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(metricFreshLine(metric: metric, result: result, policy: report.policy))
                            .font(.caption.weight(.medium))
                            .accessibilityIdentifier("diagnostics.reconciliation.metric.\(metric.rawValue)")
                        ForEach(Array(result.periods.enumerated()), id: \.offset) { _, period in
                            ScoreReconciliationRowView(metric: metric, result: result, period: period, calendar: data.calendar)
                        }
                    }
                }
            }
            Text("本次已确认排除（运动、睡眠、生病）共命中 \(report.excludedObservationCount) 条观察；本快照的已确认排除区间 \(data.confirmedExclusions.count) 条。排除不追溯改变确认前的历史判定，也不用于当前状态读数。")
                .font(.caption2).foregroundStyle(.secondary)
            Text(reconciliationScoringNote(report.policy))
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("diagnostics.reconciliation.weights")
        }
    }

    private func reconciliationSummary(_ policy: DeviationScorePolicy) -> String {
        if policy.usesShortTermChangeScoring {
            let rule = policy.shortTermRule ?? .init()
            let hrvWindow = PhoneStatusFormat.duration(TimeInterval(rule.hrvWindowMinutes * 60))
            return "\(policy.policyVersion)：心率与 SDNN × 7/30 天双基线，基础分权重 7 天 \(PhoneStatusFormat.percent(policy.recentWeight))、30 天 \(PhoneStatusFormat.percent(policy.primaryWeight))，仅一个周期有效时按 100% 计。短期变化不是基线：心率看此前 \(rule.heartRateWindowMinutes) 分钟内至少 \(rule.minimumHeartRateCells) 个有效 \(policy.cellMinutes) 分钟格，SDNN 看此前 \(hrvWindow)内至少 \(rule.minimumHRVSamples) 条独立样本，跨午夜连续且不含当前样本。每个周期由小到大尝试候选窗，首个所有门槛均通过的窗口入选；未通过就保留失败原因，不填 0。"
        }
        return "六条动态基线：心率与 SDNN × 7/30/90 天。每个周期由小到大尝试候选窗，首个所有门槛均通过的窗口入选；未通过就保留失败原因，不填 0。"
    }

    private func reconciliationScoringNote(_ policy: DeviationScorePolicy) -> String {
        if policy.usesShortTermChangeScoring {
            let rule = policy.shortTermRule ?? .init()
            let maximumBonus = PhoneStatusFormat.number(rule.maximumBonusPoints)
            return "本卡按 \(policy.policyVersion) 的原始质量过滤、统一去重、动态窗口门槛与 HRV 实际采样龄平滑权重计分；短期变化取同组 30 天优先、整对回退 7 天的 B/MAD，最多加 \(maximumBonus) 分且已含在单指标最终分。综合层只用单指标最终分，不重复加短期变化；不以未通过候选凑出 0 分。"
        }
        return "本卡按当前 011r-4 的原始质量过滤、统一去重、动态窗口门槛与 HRV 采样龄平滑权重计分；不沿用 011o 三基线的样本利用率/置信度口径，也不以未通过候选凑出 0 分。"
    }

    private func metricFreshLine(metric: BaselineMetric, result: DeviationScoreMetricResult, policy: DeviationScorePolicy) -> String {
        let freshness: String
        if policy.usesSmoothHRVWeight, result.isFresh {
            freshness = "新鲜 · 按实际采样龄平滑计权（超过 4 小时仍参与）"
        } else if policy.usesSmoothHRVWeight, metric == .hrvSDNN, result.periodScore != nil, result.effectiveWeight != nil {
            freshness = "过期但按实际采样龄继续参与"
        } else {
            freshness = result.isFresh ? "新鲜" : "未参与（\(result.unavailableReason?.displayName ?? "无新鲜读数")）"
        }
        let age = result.ageSeconds.map { PhoneStatusFormat.duration($0) } ?? "—"
        let effective = result.effectiveWeight.map { PhoneStatusFormat.percent($0) } ?? "—"
        let normalized = result.normalizedWeight.map { PhoneStatusFormat.percent($0) } ?? "—"
        if policy.usesSmoothHRVWeight {
            let base = "\(metric.displayName) · \(freshness) · \(result.freshSampleCount) 个新鲜样本 · 采样龄 \(age) · 周期分 \(PhoneStatusFormat.scoreNumber(result.periodScore)) · 平滑权重 \(PhoneStatusFormat.percent(result.baseWeight)) · 有效权重 \(effective) · 归一 \(normalized) · 贡献 \(PhoneStatusFormat.scoreNumber(result.contribution)) 分"
            if policy.usesShortTermChangeScoring {
                let short = PhoneStatusScorePresentation.shortTermResultText(metricResult: result)
                let final = result.effectiveScore.map { PhoneStatusFormat.scoreNumber($0) } ?? "—"
                return base + " · 短期变化 \(short) · 最终分 \(final) 分"
            }
            return base
        }
        let decay = result.decayFactor.map { String(format: "%.3f", $0) } ?? "—"
        return "\(metric.displayName) · \(freshness) · \(result.freshSampleCount) 个新鲜样本 · 采样龄 \(age) · 衰减 \(decay) · 周期分 \(PhoneStatusFormat.scoreNumber(result.periodScore)) · 权重 \(PhoneStatusFormat.percent(result.baseWeight)) · 有效权重 \(effective) · 归一 \(normalized) · 贡献 \(PhoneStatusFormat.scoreNumber(result.contribution)) 分"
    }

    private func legacyReconciliationCard(_ data: PhoneStatusScreenData, rows: [BaselineReconciliationRow]) -> some View {
        let allReconcile = !rows.isEmpty && rows.allSatisfy(\.reconciles)
        let rowItems = rows.indices.map { ReconciliationRowItem(id: $0, row: rows[$0]) }
        return card("样本对账：原始有效 = 纳入 + 排除", id: "diagnostics.reconciliation") {
            Text("按指标 × 参考窗口 × 基线列出。原始有效使用与基线计算相同的质量过滤和统一去重；每一条被排除只记一个主因。")
                .font(.caption).foregroundStyle(.secondary)
            if rows.isEmpty {
                Text("当前没有可用的判定情境，无法生成对账行；不虚报 0 凑平。")
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("diagnostics.reconciliation.empty")
            } else {
                Text(allReconcile ? "\(rows.count) 行全部对平：原始有效 = 纳入 + 排除。" : "存在未对平的行，请按原因核查，不能据此下结论。")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(allReconcile ? .teal : .red)
                    .accessibilityIdentifier("diagnostics.reconciliation.summary")
                ForEach<[ReconciliationRowItem], Int, ReconciliationRowView>(rowItems, id: \.id) { item in
                    ReconciliationRowView(row: item.row, calendar: data.calendar)
                }
            }
            Text("样本利用率 = 实际参与 ÷ 原始有效；分母为 0 时显示 —，不当作 0%。覆盖率 = 该基线版本成熟度评估的有效天 ÷ 观测跨度天（最早有效日至窗口结束），无基线版本时显示 —；与上方时间覆盖卡口径不同。")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("diagnostics.reconciliation.definitions")
            Text("范围：7/30/90 天三个周期 × 心率与 SDNN 两条指标共六条动态基线。已确认运动区间从六条日常基线全部排除（确认前的历史判定不追溯使用后来的确认；该排除不用于当前状态读数）；已确认睡眠与生病仍按各自原范围排除；未知活动如实保留。")
                .font(.caption2).foregroundStyle(.secondary)
            Text("本快照的已确认排除区间：\(data.confirmedExclusions.count) 条。没有确认记录时不猜测、不补造排除原因。")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("diagnostics.reconciliation.exclusions")
        }
    }

    private func judgmentCard(_ data: PhoneStatusScreenData) -> some View {
        card("判定与抑制", id: "diagnostics.judgment") {
            Text("当前方向性判定：\(data.assessment.directionalDisplayName)")
                .font(.callout.weight(.medium))
            if let replay {
                Text("回放点 \(replay.points.count) · 偏离事件 \(replay.episodeCount) · 达触发门槛 \(replay.triggerEligibleCount)")
                    .font(.callout)
                ForEach(outcomeStatuses, id: \.self) { status in
                    Text("\(status.displayName) \(replay.count(for: status))")
                        .font(.caption)
                }
                Text("已观测通知抑制流水：本版没有持久化的调度/抑制账本，因此不虚报具体抑制原因计数。回放本身没有调度通知或生成待办。")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("还没有回放结果。点下方“开始回放”。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func syncCard() -> some View {
        card("同步状态", id: "diagnostics.sync") {
            Text(sync.isComplete ? "手表同步状态：完整（没有待发、缺口或拒绝批次）。" : "手表同步状态：不完整。下列项会随脱敏摘要一起导出。")
                .font(.callout)
            Text("待发批次 \(sync.pendingBatchCount) · 待发样本 \(sync.pendingSampleCount) · 待发字节 \(sync.pendingBytes) · 缺口 \(sync.gapCount)（\(sync.gapSamples) 样本）· 被拒批次 \(sync.rejectedBatchCount)")
                .font(.caption)
            ForEach(Array(sync.statusReasons.enumerated()), id: \.offset) { _, reason in
                Text("未同步：\(reason)").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func experimentCard(_ data: PhoneStatusScreenData) -> some View {
        card("实验调参（另存，不改原判）", id: "diagnostics.experiment") {
            Text("账本 revision \(ledger.revision) · \(ledger.isExperiment ? "实验参数仅用于回放" : "候选默认值")")
                .font(.callout.weight(.medium))
                .accessibilityIdentifier("diagnostics.experiment.revision")
            Text("参数只影响这次离线回放；保存为独立实验版本，不改写当前判定或已发布的候选政策。")
                .font(.caption).foregroundStyle(.secondary)
            Stepper(value: $draft.immediateWindowSeconds, in: 300...86_400, step: 300) {
                Text("急性统一有效期（含边界，实验）· \(Int(draft.immediateWindowSeconds)) 秒")
            }.accessibilityIdentifier("diagnostics.param.immediateWindow")
            Text("011s 起已取消多点或持续确认：样本数、跨度、最大连续间隔等旧字段仅保留历史解码兼容，不参与回放。")
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Button("保存实验参数") { saveExperiment(data) }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking)
                    .accessibilityIdentifier("diagnostics.experiment.save")
                Button("恢复候选默认值") { restoreDefaults(data) }
                    .buttonStyle(.bordered)
                    .disabled(isWorking)
                    .accessibilityIdentifier("diagnostics.experiment.reset")
            }
            Text(draft.isCandidateDefault ? "当前草稿等于候选默认。" : "当前草稿不等于候选默认；保存后回放结果会标记为实验。")
                .font(.caption2).foregroundStyle(.secondary)
            if !ledger.history.isEmpty {
                Text("参数修改历史（最近 \(min(3, ledger.history.count)) / 共 \(ledger.history.count) 条）").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(ledger.history.suffix(3).enumerated()), id: \.offset) { _, entry in
                    Text("rev \(entry.revision) · \(entry.action.displayName) · \(PhoneStatusFormat.dateTime(entry.changedAt, calendar: data.calendar))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func replayCard(_ data: PhoneStatusScreenData) -> some View {
        card("历史回放", id: "diagnostics.replay") {
            Picker("回放范围", selection: $scope) {
                ForEach(DiagnosticReplayHistoryScope.allCases) { scope in
                    Text(scope.displayName).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            if let firstScreenSeconds {
                Text("首屏数据就绪 \(latencyText(firstScreenSeconds))")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("diagnostics.replay.firstScreen")
            }
            if isReplaying {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在后台回放 \(scope.displayName)… 可继续浏览或切换范围。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("diagnostics.replay.progress")
            }
            Button("开始回放") { startReplay(data) }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
                .accessibilityIdentifier("diagnostics.replay.run")
            if let replay {
                if let firstScreenSeconds {
                    Text("首屏数据就绪 \(latencyText(firstScreenSeconds)) · 本次回放完成 \(latencyText(replayElapsedSeconds)) · 自打开至完成 \(latencyText(loadToCompletionSeconds)) · 结果范围 \(replay.scope.displayName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("diagnostics.replay.timing")
                }
                Text("范围 \(replay.scope.displayName) · 回放点 \(replay.points.count) · 偏离事件 \(replay.episodeCount) · 达触发门槛 \(replay.triggerEligibleCount)")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("diagnostics.replay.result")
                Text("\(PhoneStatusFormat.dateTime(replay.windowStart, calendar: data.calendar)) 至 \(PhoneStatusFormat.dateTime(replay.windowEnd, calendar: data.calendar)) · 下采样 \(replay.wasDownsampled ? "是" : "否") · 模拟到达时间 \(replay.imputedArrivalTimeCount) 点 · 实验 \(replay.isExperiment ? "是" : "否")")
                    .font(.caption).foregroundStyle(.secondary)
                Text("偏离策略 \(replay.deviationPolicyVersion) · 基线政策 \(replay.baselinePolicyVersion)")
                    .font(.caption2).foregroundStyle(.secondary)
                if let validation = replayValidation {
                    Text(replayValidationCoverageText(validation))
                        .font(.caption)
                        .accessibilityIdentifier("diagnostics.replay.validation.coverage")
                    Text(replayValidationStaleText(validation))
                        .font(.caption)
                        .accessibilityIdentifier("diagnostics.replay.validation.stale")
                    Text(replayValidationRulesText(validation))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("diagnostics.replay.validation.rules")
                    Text(replayValidationVersionsText(validation))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("diagnostics.replay.validation.versions")
                    if let manifest = validation.input {
                        Text(replayValidationManifestText(manifest))
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityIdentifier("diagnostics.replay.validation.input")
                    }
                    ForEach(Array(DiagnosticReplayValidation.definitions.enumerated()), id: \.offset) { _, definition in
                        Text("· \(definition)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("副作用：通知 \(replay.sideEffects.notificationsScheduled) · 待办 \(replay.sideEffects.pendingItemsCreated) · 覆盖原判 \(replay.sideEffects.originalJudgmentsOverwritten) · 新增自评 \(replay.sideEffects.subjectiveRatingsCreated)")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(outcomeStatuses, id: \.self) { status in
                    Text("\(status.displayName) \(replay.count(for: status))")
                        .font(.caption)
                }
                Text("回放只能使用每个时点当时已经到达的信息；缺失到达时间的记录按采样时刻模拟，并计数为“模拟到达时间”。")
                    .font(.caption2).foregroundStyle(.secondary)
                ForEach(Array(replay.limitations.enumerated()), id: \.offset) { _, limitation in
                    Text("· \(limitation)").font(.caption2).foregroundStyle(.secondary)
                }
                let latest = Array(replay.points.suffix(3))
                if !latest.isEmpty {
                    Text("最近回放点").font(.caption.weight(.medium))
                    ForEach(Array(latest.enumerated()), id: \.offset) { _, point in
                        Text(replayPointSummary(point, calendar: data.calendar))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("还没有回放结果。点“开始回放”。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func replayPointSummary(_ point: DiagnosticReplayPoint, calendar: Calendar) -> String {
        let base = "\(PhoneStatusFormat.time(point.at, calendar: calendar)) · \(point.status.displayName) · 达门槛 \(point.isTriggerEligible ? "是" : "否")"
        if let report = point.scoreReport {
            let score = report.score.map { "\(PhoneStatusFormat.scoreNumber($0)) 分" } ?? report.unavailableReason?.displayName ?? "数据不足"
            return "\(base) · 综合 \(score) · \(report.directionalDisplayName) · \(report.policyVersion)"
        }
        return "\(base) · \(point.maturityPhase?.displayName ?? "旧规则快照")"
    }

    private func exportCard() -> some View {
        card("脱敏诊断摘要", id: "diagnostics.export") {
            Text("默认只导出聚合计数、数值、版本与时间窗口；不含姓名、设备名、来源名、样本/事件/评分 ID、自由文本或逐条健康历史。")
                .font(.caption).foregroundStyle(.secondary)
            Button("生成脱敏诊断摘要") { generateReport() }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking || isReporting || screenData == nil || replay == nil)
                .accessibilityIdentifier("diagnostics.export.generate")
            if isReporting {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在后台生成脱敏摘要… 可继续浏览或切换范围。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("diagnostics.export.progress")
            }
            if let exportURL {
                Text("已生成脱敏摘要：\(exportURL.lastPathComponent)").font(.footnote)
                    .accessibilityIdentifier("diagnostics.export.status")
                ShareLink(item: exportURL) {
                    Label("分享脱敏摘要文件", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("diagnostics.export.share")
                Text("文件在 App 的 Documents/HealthExports 下，可被“文件”App 读取；没有原始历史副本。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Actions

    @MainActor
    private func load() async {
        let startedAt = Date()
        loadGeneration += 1
        let generation = loadGeneration
        loadCancellation?.cancel()
        let cancellation = DiagnosticReplayCancellation()
        loadCancellation = cancellation
        replayGeneration += 1
        replayTask?.cancel()
        replayTask = nil
        isReplaying = false
        replay = nil
        replayValidation = nil
        firstScreenSeconds = nil
        replayElapsedSeconds = nil
        loadToCompletionSeconds = nil
        loadStartedAt = startedAt
        reportGeneration += 1
        reportTask?.cancel()
        reportTask = nil
        isReporting = false
        reconciliationRows = []
        let demo = app.isDemo
        let container = app.container
        isWorking = true
        loadError = nil
        actionError = nil
        notice = nil
        exportURL = nil
        defer {
            if generation == loadGeneration {
                isWorking = false
                if loadCancellation === cancellation { loadCancellation = nil }
            }
        }
        do {
            let now = Date()
            let exclusions: [BaselineExcludedInterval] = demo
                ? []
                : LiveStatusIntegrationCoordinator.shared.state.tracker.motionExclusions(asOf: now)
            let shouldCancel: @Sendable () -> Bool = { cancellation.isCancelled }
            let work = Task.detached(priority: .userInitiated) { () throws -> DiagnosticReplayLoadResult in
                if shouldCancel() { throw CancellationError() }
                if demo {
                    let data = PhoneStatusDataBuilder.fixture(asOf: now)
                    if shouldCancel() { throw CancellationError() }
                    let loadedLedger = try DiagnosticExperimentStore(fileURL: DiagnosticDataBuilder.experimentFileURL).currentLedger(at: now)
                    if shouldCancel() { throw CancellationError() }
                    let reconciliation = data.baselineReconciliation(shouldCancel: shouldCancel)
                    if shouldCancel() { throw CancellationError() }
                    return DiagnosticReplayLoadResult(
                        data: data, observations: data.observations, ledger: loadedLedger,
                        probeReport: DiagnosticDataBuilder.latestCapabilityReport(),
                        reconciliation: reconciliation
                    )
                }
                guard let container else { throw DiagnosticReplayLoadError.noContainer }
                // DEF-011-009：初始读取的基线、全天重建与 330k 观测转换都检查同一取消旗标；
                // 离开页面或新一代加载开始后，旧 detached 工作不得继续占用内存。
                let data = try PhoneStatusDataBuilder.live(
                    container: container, isDemo: false, now: now,
                    confirmedExclusions: exclusions, shouldCancel: shouldCancel
                )
                if shouldCancel() { throw CancellationError() }
                let observations = try DiagnosticDataBuilder.allHistoryObservations(
                    container: container, isDemo: false, shouldCancel: shouldCancel
                )
                if shouldCancel() { throw CancellationError() }
                let loadedLedger = try DiagnosticExperimentStore(fileURL: DiagnosticDataBuilder.experimentFileURL).currentLedger(at: now)
                if shouldCancel() { throw CancellationError() }
                let reconciliation = data.baselineReconciliation(shouldCancel: shouldCancel)
                if shouldCancel() { throw CancellationError() }
                return DiagnosticReplayLoadResult(
                    data: data, observations: observations, ledger: loadedLedger,
                    probeReport: DiagnosticDataBuilder.latestCapabilityReport(),
                    reconciliation: reconciliation
                )
            }
            let loaded = try await withTaskCancellationHandler(
                operation: { try await work.value },
                onCancel: {
                    cancellation.cancel()
                    work.cancel()
                }
            )
            guard !Task.isCancelled, !cancellation.isCancelled,
                  generation == loadGeneration, app.isDemo == demo else { return }
            screenData = loaded.data
            observations = loaded.observations
            ledger = loaded.ledger
            draft = loaded.ledger.parameters
            probeReport = loaded.probeReport
            reconciliationRows = loaded.reconciliation
            firstScreenSeconds = Date().timeIntervalSince(startedAt)
            sync = DiagnosticDataBuilder.syncSummary(from: await WatchSyncRuntime.shared.exportSnapshot())
            guard !Task.isCancelled, !cancellation.isCancelled, generation == loadGeneration else { return }
            startReplay(loaded.data)
        } catch is CancellationError {
            return
        } catch {
            guard !cancellation.isCancelled, generation == loadGeneration else { return }
            screenData = nil
            loadError = "读取本机诊断数据失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func startReplay(_ data: PhoneStatusScreenData) {
        replayGeneration += 1
        let generation = replayGeneration
        replayTask?.cancel()
        reportGeneration += 1
        reportTask?.cancel()
        reportTask = nil
        isReporting = false
        replay = nil
        replayValidation = nil
        exportURL = nil
        actionError = nil
        isReplaying = true
        replayElapsedSeconds = nil
        loadToCompletionSeconds = nil
        let startedAt = Date()
        let input = observations
        let scopeForRun = scope
        let policy = draft.effectivePolicy()
        let calendar = data.calendar
        let now = data.asOf
        let wakeAnchors = data.wakeAnchorDate.map {
            [BaselineWakeAnchor(id: "diagnostic-replay-current-wake", wakeAt: $0, confirmedAt: data.asOf)]
        } ?? []
        let cancellation = DiagnosticReplayCancellation()
        replayTask = Task { @MainActor in
            let work = Task.detached(priority: .userInitiated) {
                let replayObservations = input.map { DiagnosticReplayObservation(observation: $0) }
                return DiagnosticReplayEngine.replay(
                    observations: replayObservations,
                    scope: scopeForRun,
                    now: now,
                    calendar: calendar,
                    deviationPolicy: policy,
                    wakeAnchors: wakeAnchors,
                    confirmedExclusions: data.confirmedExclusions,
                    maximumEvaluationCount: 240,
                    shouldCancel: { cancellation.isCancelled }
                )
            }
            let result = await withTaskCancellationHandler(
                operation: { await work.value },
                onCancel: {
                    cancellation.cancel()
                    work.cancel()
                }
            )
            guard !Task.isCancelled, generation == replayGeneration else { return }
            replay = result
            replayValidation = DiagnosticReplayValidation(replay: result, calendar: calendar)
            isReplaying = false
            let completedAt = Date()
            replayElapsedSeconds = completedAt.timeIntervalSince(startedAt)
            loadToCompletionSeconds = completedAt.timeIntervalSince(loadStartedAt ?? startedAt)
            replayTask = nil
        }
    }

    private func saveExperiment(_ data: PhoneStatusScreenData) {
        do {
            let updated = try DiagnosticExperimentStore(fileURL: DiagnosticDataBuilder.experimentFileURL).update(parameters: draft, at: Date())
            ledger = updated
            draft = updated.parameters
            actionError = nil
            notice = "已保存实验参数（修订 \(updated.revision)）；仅用于回放，不覆盖当前判定。"
            startReplay(data)
        } catch {
            actionError = "保存实验参数失败：\(error.localizedDescription)"
        }
    }

    private func restoreDefaults(_ data: PhoneStatusScreenData) {
        do {
            let restored = try DiagnosticExperimentStore(fileURL: DiagnosticDataBuilder.experimentFileURL).restoreDefaults(at: Date())
            ledger = restored
            draft = restored.parameters
            actionError = nil
            notice = "已恢复候选默认值（修订 \(restored.revision)）。"
            startReplay(data)
        } catch {
            actionError = "恢复候选默认值失败：\(error.localizedDescription)"
        }
    }

    /// DEF-011-007：摘要聚合、对账与写盘都在后台；切换范围或离开页面后旧结果不得写入当前状态。
    private func generateReport() {
        guard let screenData, let currentReplay = replay else { return }
        reportGeneration += 1
        let generation = reportGeneration
        reportTask?.cancel()
        reportTask = nil
        isReporting = true
        exportURL = nil
        actionError = nil
        notice = nil
        let capturedValidation = replayValidation
        let capturedLedger = ledger
        let capturedProbe = probeReport
        let capturedSync = sync
        let capturedPeriod = coveragePeriod
        let appVersion = DataContract.appVersion
        let isFixture = screenData.isFixture
        reportTask = Task { @MainActor in
            let work = Task.detached(priority: .userInitiated) { () throws -> URL in
                let coverage = DiagnosticDataBuilder.coverageSummary(from: screenData, period: capturedPeriod)
                let report = DiagnosticDataBuilder.sanitizedReport(
                    generatedAt: Date(),
                    appVersion: appVersion,
                    data: screenData,
                    replay: currentReplay,
                    ledger: capturedLedger,
                    probeReport: capturedProbe,
                    sync: capturedSync,
                    coverage: coverage,
                    replayValidation: capturedValidation
                )
                return try DiagnosticDataBuilder.writeSanitizedReport(report)
            }
            do {
                let url = try await work.value
                guard !Task.isCancelled, generation == reportGeneration else { return }
                exportURL = url
                isReporting = false
                reportTask = nil
                notice = isFixture
                    ? "已生成脱敏摘要（固定样例；containsFixtureData=true）。"
                    : "已生成脱敏摘要。"
            } catch {
                guard generation == reportGeneration else { return }
                isReporting = false
                reportTask = nil
                actionError = "生成脱敏诊断摘要失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Formatting

    private func latencyText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.2f 秒", value)
    }

    private func percentText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f%%", value)
    }

    private func replayRateText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "不判定（分母 0）" }
        return String(format: "%.1f%%", value * 100)
    }

    private func replayValidationCoverageText(_ value: DiagnosticReplayValidation) -> String {
        var text = "事件覆盖 \(value.judgedPointCount) / \(value.evaluatedPointCount)（\(replayRateText(value.pointCoverage))） · 分钟覆盖 \(value.judgedMinuteCount) / \(value.evaluatedMinuteCount)（\(replayRateText(value.minuteCoverage))）"
        if value.input != nil {
            text += " · 时点留存 \(value.evaluatedPointCount) / \(value.input?.candidateEvaluationTimeCount ?? 0)（\(replayRateText(value.timePointCoverage))）"
        }
        return text
    }

    private func replayValidationStaleText(_ value: DiagnosticReplayValidation) -> String {
        guard let window = value.freshnessWindowSeconds else {
            return "陈旧误判 不判定（缺少有效期版本） · 有证据判定 \(value.judgedPointWithEvidenceCount) 点"
        }
        return "陈旧误判 \(value.staleJudgedPointCount) / \(value.judgedPointWithEvidenceCount)（\(replayRateText(value.staleJudgedRate))） · 边界值 \(value.boundaryJudgedPointCount) 点 · 有效期 \(String(format: "%.0f", window)) 秒 · 最大证据年龄 \(String(format: "%.0f", value.maximumJudgedEvidenceAgeSeconds ?? 0)) 秒"
    }

    private func replayValidationRulesText(_ value: DiagnosticReplayValidation) -> String {
        "规则冻结 \(value.isRuleFrozen ? "是" : "否") · 策略版本不一致 \(value.policyMismatchPointCount) 点 · 有效期不一致 \(value.freshnessMismatchPointCount) 点 · 规则指纹 \(value.ruleFingerprint ?? "缺失")"
    }

    private func replayValidationVersionsText(_ value: DiagnosticReplayValidation) -> String {
        "输入版本 \(value.inputVersion ?? "缺失") · 结果版本 \(value.resultVersion)"
    }

    private func replayValidationManifestText(_ manifest: DiagnosticReplayInputManifest) -> String {
        let metrics = manifest.metricCounts.keys.sorted().map { key in
            "\(key) \(manifest.metricCounts[key] ?? 0)"
        }.joined(separator: "，")
        return "输入清单：观测 \(manifest.observationCount) 条（\(metrics)） · 到达时间记录 \(manifest.recordedArrivalTimeCount) / 模拟 \(manifest.simulatedArrivalTimeCount) · 质量接受 \(manifest.acceptedQualityCount) / 拒绝 \(manifest.rejectedQualityCount) · 忽略未来采样 \(manifest.ignoredFutureSampledCount) · 唤醒锚点 \(manifest.wakeAnchorCount) · 候选时点 \(manifest.candidateEvaluationTimeCount) · 已评估 \(manifest.evaluatedTimeCount) · 下采样 \(manifest.wasDownsampled ? "是" : "否") · 基线历史输入 \(manifest.baselineHistoryObservationCount) 条"
    }

    private func numberText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.2f", value)
    }
}
