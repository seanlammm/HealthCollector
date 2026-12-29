import SwiftUI
import HealthSyncCore

// 011o v1.2：判定过程只读固定的“现在”快照，不跟随趋势图滑块改变。
// 这里展示实际用到的阈值、数值、三项独立基线与置信度，不给任何未验证的融合权重。
struct PhoneStatusDecisionProcessView: View {
    let data: PhoneStatusScreenData
    @State private var isExpanded = false

    private var assessment: DeviationAssessment { data.assessment }
    private var evaluation: BaselineEvaluation { data.evaluation }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                if let report = assessment.scoreReport {
                    scoreSnapshotBlock(report)
                    Divider()
                    scoreRuleBlock(report)
                    Divider()
                    scoreDecisionBlock(report)
                } else {
                    snapshotBlock
                    Divider()
                    ruleBlock
                    Divider()
                    baselineBlock
                    Divider()
                    decisionBlock
                }
            }
            .padding(.top, 6)
        } label: {
            Text("查看判定过程")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityIdentifier("status.judgmentProcess")
    }

    /// 011r-1：新评分快照走独立分支；旧快照继续只读它当时保存的 011s 字段。
    private func scoreSnapshotBlock(_ report: DeviationScoreAssessment) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("判定快照 · 固定在顶部时点").font(.caption.weight(.semibold))
            Text("判定时点 \(PhoneStatusFormat.dateTime(report.asOf, calendar: data.calendar)) · 基线评估时点 \(PhoneStatusFormat.dateTime(evaluation.asOf, calendar: data.calendar))")
                .font(.caption)
                .accessibilityIdentifier("status.judgmentProcess.snapshot")
            Text("基线规则版本：\(DeviationScorePolicy.sixWindowBaselinePolicyVersion) · 判定规则版本：\(report.policyVersion)")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.ruleVersions")
            Text("结果版本：\(report.resultVersion) · 本判定快照的规范 JSON SHA-256 前 24 位")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.resultVersion")
            let baselineDay = data.calendar.startOfDay(for: evaluation.asOf)
            Text("基线参考日 D：\(PhoneStatusFormat.dateTime(baselineDay, calendar: data.calendar))（评估日零点；基线窗口 [D−N 天, D)，不含评估日当天）")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.baselineDay")
            let freshness = report.policy.freshnessSeconds
            Text("新鲜度窗口：\(PhoneStatusFormat.dateTime(report.asOf.addingTimeInterval(-freshness), calendar: data.calendar)) ～ \(PhoneStatusFormat.dateTime(report.asOf, calendar: data.calendar))（\(PhoneStatusFormat.duration(freshness))含边界；按采样时间计龄）")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.freshnessWindow")
            ForEach(DeviationScoreMetric.judgmentMetrics, id: \.self) { metric in
                if let result = report.metricResult(for: metric) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(scoreMetricSampleText(result, report: report))
                            .font(.caption)
                            .accessibilityIdentifier("status.judgmentProcess.value.\(metric.rawValue)")
                        if let reason = result.unavailableReason {
                            Text("未参与：\(DeviationScoreExplanationText.availabilityTitle(reason))")
                                .font(.caption2).foregroundStyle(.orange)
                                .accessibilityIdentifier("status.judgmentProcess.freshness.\(metric.rawValue)")
                        }
                    }
                }
            }
            Text(report.policy.usesShortTermChangeScoring
                ? "急性在线评分只使用心率与 SDNN；SDNN 不与 RMSSD 混算，RMSSD 不进入综合评分。呼吸频率只采集，不参与评分。本次已确认排除（运动、睡眠、生病）共命中 \(report.excludedObservationCount) 条观察；睡眠排除 7 天基础周期但不排除 30 天基础周期，运动与生病排除 7/30 天基础周期，三种确认排除均从短期参照剔除。"
                : "急性在线评分只使用心率与 SDNN；SDNN 不与 RMSSD 混算，RMSSD 不进入综合评分。呼吸频率只采集，不参与评分。本次已确认排除（运动、睡眠、生病）共命中 \(report.excludedObservationCount) 条观察；睡眠仅从最近 7 天心率与 SDNN 两项基线排除，运动与生病从六条基线排除。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func scoreMetricSampleText(_ result: DeviationScoreMetricResult, report: DeviationScoreAssessment) -> String {
        guard let value = result.latestValue, let sampledAt = result.latestSampledAt else {
            let reason = result.unavailableReason?.displayName ?? "没有新鲜读数"
            return "\(result.metric.displayName)：\(reason) · 窗口内 \(result.freshSampleCount) 个样本"
        }
        let age = max(0, report.asOf.timeIntervalSince(sampledAt))
        return "\(result.metric.displayName) \(PhoneStatusFormat.number(value)) \(PhoneStatusFormat.unit(result.metric.canonicalUnit)) · 采样 \(PhoneStatusFormat.time(sampledAt, calendar: data.calendar)) · 距判定 \(PhoneStatusFormat.duration(age)) · 窗口内 \(result.freshSampleCount) 个新鲜样本"
    }

    private func scoreRuleBlock(_ report: DeviationScoreAssessment) -> some View {
        let policy = report.policy
        return VStack(alignment: .leading, spacing: 5) {
            Text("实际评分规则").font(.caption.weight(.semibold))
            Text("每条周期先按候选窗口由小到大选第一个可用窗（如心率 60→90→120 分钟、SDNN 120→150→180 分钟等）；每格取本地 \(policy.cellMinutes) 分钟中位数。稳健 Z = (最新值 − M) ÷ (1.4826 × MAD)，周期分 = 100 × Z² ÷ (1 + Z²)。")
                .font(.caption)
                .accessibilityIdentifier("status.judgmentProcess.scoreWindowRule")
            Text(scoreWeightRule(policy))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.scoreWeightRule")
            Text("分档：≥\(PhoneStatusFormat.number(policy.obviousThreshold)) 明显偏离；\(PhoneStatusFormat.number(policy.mildThreshold))–<\(PhoneStatusFormat.number(policy.obviousThreshold)) 轻微偏离；<\(PhoneStatusFormat.number(policy.mildThreshold)) 与平时相近。方向不参与分数加减；这些阈值不是医学标准。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func scoreWeightRule(_ policy: DeviationScorePolicy) -> String {
        if policy.usesShortTermChangeScoring {
            return "基础周期权重：最近 7 天 \(PhoneStatusFormat.percent(policy.recentWeight)) / 主要 30 天 \(PhoneStatusFormat.percent(policy.primaryWeight))；长期 90 天不参与评分、条线或加分。仅一个周期有效时按 100% 计，全部不可用则基础分不足。短期变化不改变基础周期权重：心率看此前 30 分钟内至少 3 个有效 5 分钟格（每格先取中位数，再取格中位数）；SDNN 看此前 4 小时内至少 1 条独立样本。窗口 [t−固定窗口,t) 跨午夜连续且不含当前样本，不扩展。取同组、同指标的 B 与 MAD：先选 30 天周期，该组三项不可用则整组回退 7 天。Δ = X−R；只有 Δ 与 X−B 同方向且非零才取 D=min(|Δ|,|X−B|)，否则 D=0，回升不加分也不倒扣。Z = D ÷ (1.4826×MAD)，短期分 = 100×Z² ÷ (1+Z²)，原始加分 = 10×短期分 ÷ 100；单指标最终分 = min(100, 基础分+实际加分)，每指标只加一次，不在综合层重复加。综合仍沿用 011r-4：t = 评估时刻 − HRV 实际采样时刻；u = min(1, max(0, (t−2小时)/4小时))；HRV 权重 = 70% − 40% × u² × (3−2u)，心率权重 = 1 − HRV 权重（≤2小时 70%/30%，3小时 63.75%/36.25%，4小时 50%/50%，5小时 36.25%/63.75%，≥6小时 30%/70%）。HRV 超过 4 小时仍按实际采样龄参与，不截断；心率须 ≤4 小时新鲜，且心率与 SDNN 的基础分都可用才可合成综合，不用单项兜底、不填 0。"
        }
        if policy.usesSmoothHRVWeight {
            return "周期权重：最近 \(PhoneStatusFormat.percent(policy.recentWeight)) / 主要 \(PhoneStatusFormat.percent(policy.primaryWeight)) / 长期 \(PhoneStatusFormat.percent(policy.longTermWeight))，缺的周期按可用周期权重归一。心率与 SDNN 的周期分都可用才可合成。t = 评估时刻 − HRV 实际采样时刻；u = min(1, max(0, (t−2小时)/4小时))；HRV 权重 = 70% − 40% × u² × (3−2u)，心率权重 = 1 − HRV 权重（≤2小时 70%/30%，3小时 63.75%/36.25%，4小时 50%/50%，5小时 36.25%/63.75%，≥6小时 30%/70%）。HRV 超过 4 小时仍按实际采样龄继续参与，不截断；不单独触发提醒或新开事件，仍显示采样龄警告。心率仍须 ≤4 小时新鲜。任一缺失、基线不足或心率过期则数据不足，不用单项兜底、不填 0。"
        }
        return "周期权重：最近 \(PhoneStatusFormat.percent(policy.recentWeight)) / 主要 \(PhoneStatusFormat.percent(policy.primaryWeight)) / 长期 \(PhoneStatusFormat.percent(policy.longTermWeight))，缺的周期按可用周期权重归一。心率 \(PhoneStatusFormat.percent(policy.heartRateWeight)) / SDNN \(PhoneStatusFormat.percent(policy.hrvWeight))，再按 2^(−t/2) 衰减，0 ≤ t ≤ \(PhoneStatusFormat.duration(policy.freshnessSeconds))（含边界）。全部不可用则数据不足，不填 0。"
    }

    private func scoreDecisionBlock(_ report: DeviationScoreAssessment) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("综合判定").font(.caption.weight(.semibold))
            Text(scoreDecisionSummary(report))
                .font(.caption.weight(.medium))
                .accessibilityIdentifier("status.judgmentProcess.confirmation")
            Text("综合分 \(report.score.map(PhoneStatusFormat.scoreNumber) ?? "—") · 参与指标：\(report.availableMetrics.isEmpty ? "无" : report.availableMetrics.map(\.displayName).joined(separator: "、")) · 有效总权重 \(PhoneStatusFormat.percent(report.totalEffectiveWeight))。方向只表达偏高/偏低/不一致。")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.scoreSummary")
            ForEach(DeviationScoreMetric.judgmentMetrics, id: \.self) { metric in
                if let result = report.metricResult(for: metric) {
                    scoreMetricDecisionBlock(result, report: report)
                }
            }
        }
    }

    private func scoreDecisionSummary(_ report: DeviationScoreAssessment) -> String {
        DeviationScoreExplanationText.decisionSummary(report)
    }

    private func scoreMetricDecisionBlock(_ result: DeviationScoreMetricResult, report: DeviationScoreAssessment) -> some View {
        let usesShortTerm = report.policy.usesShortTermChangeScoring
        let finalResult = usesShortTerm ? result.finalScore : result.periodScore
        let score = finalResult.map(PhoneStatusFormat.scoreNumber) ?? "—"
        let band = PhoneStatusFormat.scoreBandText(result.band, direction: result.direction)
        let heading = usesShortTerm ? "最终分" : "周期综合"
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(result.metric.displayName) · \(heading) \(score) 分 · \(band)").font(.caption.weight(.semibold))
            Text(DeviationScoreExplanationText.metricFreshnessText(result, policy: report.policy, asOf: report.asOf, calendar: data.calendar))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("status.judgmentProcess.scoreFreshness.\(result.metric.rawValue)")
            if usesShortTerm, let detail = DeviationScoreExplanationText.shortTermDetail(result, policy: report.policy, calendar: data.calendar) {
                Text(detail)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("status.judgmentProcess.shortTerm.\(result.metric.rawValue)")
            }
            ForEach(report.policy.effectiveScoringLookbacks, id: \.self) { lookback in
                if let period = result.period(lookback) {
                    Text(DeviationScoreExplanationText.periodDetail(period, metric: result.metric, unavailableReason: result.unavailableReason, policy: report.policy, calendar: data.calendar))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("status.judgmentProcess.scorePeriod.\(result.metric.rawValue).\(lookback.rawValue)")
                }
            }
            Text(DeviationScoreExplanationText.metricWeightText(result, policy: report.policy))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("status.judgmentProcess.scoreWeight.\(result.metric.rawValue)")
        }
    }

    private var snapshotBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("判定快照 · 固定在顶部时点").font(.caption.weight(.semibold))
            Text("判定时点 \(PhoneStatusFormat.dateTime(assessment.asOf, calendar: data.calendar)) · 基线评估时点 \(PhoneStatusFormat.dateTime(assessment.evaluationAsOf, calendar: data.calendar))")
                .font(.caption)
                .accessibilityIdentifier("status.judgmentProcess.snapshot")
            Text("基线规则版本：\(evaluation.policy.policyVersion) · 判定规则版本：\(assessment.policyVersion)")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.ruleVersions")
            Text("结果版本：\(assessment.resultVersion) · 本判定快照的规范 JSON SHA-256 前 24 位")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.resultVersion")
            if isHistoricalSnapshot {
                Text("此快照来自旧规则版本；只显示已保存结果与版本，不按当前规则重算或回填参数。")
                    .font(.caption2).foregroundStyle(.orange)
                    .accessibilityIdentifier("status.judgmentProcess.historicalRuleNotice")
            }
            let baselineDay = data.calendar.startOfDay(for: evaluation.asOf)
            Text("基线参考日 D：\(PhoneStatusFormat.dateTime(baselineDay, calendar: data.calendar))（评估日零点；基线窗口 [D−N 天, D)，不含评估日当天）")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.baselineDay")
            if let freshnessSeconds = assessment.acuteFreshnessSeconds {
                let freshnessStart = assessment.asOf.addingTimeInterval(-freshnessSeconds)
                Text("新鲜度窗口：\(PhoneStatusFormat.dateTime(freshnessStart, calendar: data.calendar)) ～ \(PhoneStatusFormat.dateTime(assessment.asOf, calendar: data.calendar))（\(PhoneStatusFormat.duration(freshnessSeconds))含边界；按采样时间计龄）")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("status.judgmentProcess.freshnessWindow")
            } else {
                Text("新鲜度窗口：该快照未保存当时有效期参数，不按当前规则回填。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("status.judgmentProcess.freshnessWindow")
            }
            ForEach(assessment.acuteMetricResults, id: \.metric) { result in
                VStack(alignment: .leading, spacing: 1) {
                    Text(metricSummary(result))
                        .font(.caption)
                        .accessibilityIdentifier("status.judgmentProcess.value.\(result.metric.rawValue)")
                    if let issue = result.freshnessIssue {
                        Text("新鲜度：\(issue)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("status.judgmentProcess.freshness.\(result.metric.rawValue)")
                    }
                }
            }
            Text("急性在线指标只有心率、SDNN、RMSSD；呼吸频率只采集，不进入在线判定。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func metricSummary(_ result: DeviationAcuteMetricResult) -> String {
        guard let value = result.latestValue, let sampledAt = result.latestSampledAt else {
            return "\(result.metric.displayName)：没有新鲜读数 · 窗口内 \(result.freshSampleCount) 个样本"
        }
        let age = max(0, assessment.asOf.timeIntervalSince(sampledAt))
        return "\(result.metric.displayName) \(PhoneStatusFormat.number(value)) \(PhoneStatusFormat.unit(result.metric.canonicalUnit)) · 采样 \(PhoneStatusFormat.time(sampledAt, calendar: data.calendar)) · 距判定 \(PhoneStatusFormat.duration(age)) · 窗口内 \(result.freshSampleCount) 个样本"
    }

    private var participatingResults: [DeviationAcuteMetricResult] {
        assessment.acuteMetricResults.filter { $0.primaryView?.band != nil }
    }

    private var isHistoricalSnapshot: Bool {
        assessment.policyVersion != DeviationPolicy.candidateV1.policyVersion
            || evaluation.policy.policyVersion != BaselinePolicy.candidateV1.policyVersion
    }

    private func primaryVersion(for result: DeviationAcuteMetricResult) -> BaselineVersion? {
        guard let id = result.primaryView?.baselineVersionID else { return nil }
        return evaluation.version(id: id)
    }

    private var ruleBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("实际分类规则").font(.caption.weight(.semibold))
            if participatingResults.isEmpty {
                Text("本次未分类：\(assessment.abstentionReason?.displayName ?? "证据不足")。")
                    .font(.caption)
            } else {
                ForEach(participatingResults, id: \.metric) { result in
                    if let version = primaryVersion(for: result) {
                        let distribution = version.distribution
                        Text("\(result.metric.displayName) · 30 天同时段 · \(version.context.displayName) · \(distribution.sampleCount) 个样本")
                            .font(.caption)
                        Text("P5 \(PhoneStatusDecisionFormulaText.number(distribution.p05)) · P10 \(PhoneStatusDecisionFormulaText.number(distribution.p10)) · P90 \(PhoneStatusDecisionFormulaText.number(distribution.p90)) · P95 \(PhoneStatusDecisionFormulaText.number(distribution.p95)) \(PhoneStatusFormat.unit(version.metric.canonicalUnit))")
                            .font(.caption).monospacedDigit()
                            .accessibilityIdentifier("status.judgmentProcess.distribution.\(result.metric.rawValue)")
                        if let value = result.latestValue, let band = result.band {
                            Text("\(result.metric.displayName) · \(substitutionText(value: value, band: band, distribution: distribution, metric: result.metric))")
                                .font(.caption).monospacedDigit()
                                .accessibilityIdentifier("status.judgmentProcess.substitution.\(result.metric.rawValue)")
                        }
                    }
                }
                Text("低于 P5 → 明显偏低；P5–P10 → 轻微偏低；P10–P90 → 与平时相近；P90–P95 → 轻微偏高；高于 P95 → 明显偏高。比较使用未舍入原始值；ε = max(1e-12, |边界| × 1e-12)，边界及容差内归较温和一档。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text("心率、SDNN、RMSSD 的新鲜度窗口统一为 4 小时（含边界），各指标单条合格样本即可；按采样时间计龄，超过 4 小时即过期，不补零、不外推。")
                .font(.caption2).foregroundStyle(.secondary)
            if isHistoricalSnapshot {
                Text("以下为当前在线规则说明，不代表该旧快照当时的阈值或参数。")
                    .font(.caption2).foregroundStyle(.orange)
            }
            Text("联合规则：心率、SDNN、RMSSD 各自用 30 天同时段结果并列比较；方向按各自相对本人基线的原始偏高/偏低判断，同侧才联合，同侧取最严重档；不把 HRV 反向解释为生理同向，也不自动归因。不设权重、不平均、不做多点或持续确认。不同方向同时出现时弃权。缺测只表示该指标未参与，不降低其余指标置信度。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var baselineBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("三项独立基线").font(.caption.weight(.semibold))
            ForEach(assessment.acuteMetricResults, id: \.metric) { result in
                let outcomes = baselineOutcomeText(for: result)
                Text("\(result.metric.displayName)：\(outcomes)")
                    .font(.caption)
                    .accessibilityIdentifier("status.judgmentProcess.baseline.\(result.metric.rawValue)")
                Text(baselineWindowText(for: result))
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    .accessibilityIdentifier("status.judgmentProcess.baselineWindows.\(result.metric.rawValue)")
            }
            Text("7 天全天、30 天同时段、90 天长期各自独立展示与评估，不融合、不设权重。顶部三档由参与的心率、SDNN、RMSSD 的 30 天同时段结果并列比较，各自相对本人基线的原始偏高/偏低同侧时取最严重档（不把 HRV 反向解释为生理同向、不自动归因），不平均、不做多点或持续确认；7 天全天与 90 天长期只独立展示，不参与顶部联合判定。")
                .font(.caption2).foregroundStyle(.secondary)
            Text("已确认运动区间从六条日常基线（7/30/90 天 × 心率与 HRV）全部排除；已确认睡眠、生病按原有范围排除；质量合格的活动未知历史保留。当前活动状态被忽略，不改阈值、结论或置信度，也不自动推断原因。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func baselineOutcomeText(for result: DeviationAcuteMetricResult) -> String {
        if !result.lookbackViews.isEmpty {
            return result.lookbackViews.map {
                "\($0.lookback.displayName) \(baselineOutcome($0))"
            }.joined(separator: "；")
        }
        let chosen = baselineFallbackVersions(for: result.metric)
        if chosen.isEmpty {
            return "未生成可用基线版本（当前无可用样本）"
        }
        return chosen.map { version in
            "\(version.lookback.displayName) \(version.effectiveMaturityPhase.displayName)（本次无新鲜样本，未参与判定）"
        }.joined(separator: "；")
    }

    private func baselineOutcome(_ view: DeviationLookbackView?) -> String {
        guard let view else { return "无可用视图" }
        if let band = view.band {
            return "\(directionalBand(band)) · \(view.maturityPhase?.displayName ?? "—") · \(view.context?.displayName ?? "无情境")"
        }
        if let reason = view.abstentionReason { return "证据不足（\(reason.displayName)）" }
        return "证据不足"
    }

    private func substitutionText(value: Double, band: BaselineBand, distribution: BaselineDistribution, metric: BaselineMetric) -> String {
        PhoneStatusDecisionFormulaText.substitution(
            value: value,
            band: band,
            distribution: distribution,
            unit: PhoneStatusFormat.unit(metric.canonicalUnit)
        )
    }

    private func baselineWindowText(for result: DeviationAcuteMetricResult) -> String {
        let fromViews: [(BaselineLookback, BaselineVersion)] = result.lookbackViews.compactMap { view in
            guard let id = view.baselineVersionID, let version = evaluation.version(id: id) else { return nil }
            return (view.lookback, version)
        }
        let fallback = baselineFallbackVersions(for: result.metric)
        let rows: [(BaselineLookback, BaselineVersion)]
        if !fromViews.isEmpty {
            rows = fromViews
        } else if !fallback.isEmpty {
            rows = fallback.map { ($0.lookback, $0) }
        } else {
            return BaselineLookback.allCases.sorted { $0.rawValue < $1.rawValue }
                .map { "\($0.displayName)：未生成可用版本（当前无可用样本）" }
                .joined(separator: "\n")
        }
        return rows.map { lookback, version in
            let start = PhoneStatusFormat.dateTime(version.windowStart, calendar: data.calendar)
            let end = PhoneStatusFormat.dateTime(version.windowEnd, calendar: data.calendar)
            let unit = PhoneStatusFormat.unit(version.metric.canonicalUnit)
            let d = version.distribution
            return "\(lookback.displayName)：窗口 [\(start), \(end))（左闭右开）· \(d.sampleCount) 样本 · P5 \(PhoneStatusDecisionFormulaText.number(d.p05)) / P10 \(PhoneStatusDecisionFormulaText.number(d.p10)) / P90 \(PhoneStatusDecisionFormulaText.number(d.p90)) / P95 \(PhoneStatusDecisionFormulaText.number(d.p95)) \(unit) · \(version.effectiveMaturityPhase.displayName) · 版本 \(version.id)"
        }.joined(separator: "\n")
    }

    /// 011t 审查：没有新鲜样本时 lookbackViews 为空，但三组已生成版本仍然存在。
    /// 从 evaluation 中按固定的 7/30/90 顺序各选一个显示：7 天全天唯一；30 天同时段
    /// 可能有多情境，成熟度最高者优先，id 字典序稳定兜底；90 天长期同理。
    private func baselineFallbackVersions(for metric: BaselineMetric) -> [BaselineVersion] {
        let all = evaluation.versions(metric: metric)
        var result: [BaselineVersion] = []
        if let seven = evaluation.sevenDayAllDayVersion(for: metric) {
            result.append(seven)
        }
        for lookback in [BaselineLookback.primary, .longTerm] {
            let candidates = all.filter { $0.lookback == lookback && $0.context.time != .allDay }
            if let best = candidates.sorted(by: { left, right in
                if left.effectiveMaturityPhase.rank != right.effectiveMaturityPhase.rank {
                    return left.effectiveMaturityPhase.rank > right.effectiveMaturityPhase.rank
                }
                return left.id < right.id
            }).first {
                result.append(best)
            }
        }
        return result
    }


    private func directionalBand(_ band: BaselineBand) -> String {
        switch band.direction {
        case .within: return band.displayName
        case .lower: return "\(band.displayName)（偏低）"
        case .higher: return "\(band.displayName)（偏高）"
        }
    }

    private var decisionBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("心率与 HRV 联合判定").font(.caption.weight(.semibold))
            Text(jointDecisionText)
                .font(.caption)
                .accessibilityIdentifier("status.judgmentProcess.confirmation")
            Text(jointCalculationText)
                .font(.caption)
                .accessibilityIdentifier("status.judgmentProcess.calculation")
            if let decision = assessment.jointDecision {
                if !decision.decisionSampleIDs.isEmpty {
                    Text("参与判定的最新样本 \(decision.decisionSampleIDs.count) 条（每项指标各取 1 条）：\(decision.decisionSampleIDs.joined(separator: "、"))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if let latest = decision.latestEvidenceSampledAt {
                    let age = max(0, assessment.asOf.timeIntervalSince(latest))
                    Text("最新证据采样 \(PhoneStatusFormat.time(latest, calendar: data.calendar)) · 距判定 \(PhoneStatusFormat.duration(age)) · 不推断持续")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if !decision.decisionBaselineVersionIDs.isEmpty {
                    Text("判定所用基线版本：\(decision.decisionBaselineVersionIDs.joined(separator: "、"))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text("输入基线版本：\(assessment.inputBaselineVersionIDs.isEmpty ? "无" : assessment.inputBaselineVersionIDs.joined(separator: "、"))")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("status.judgmentProcess.inputVersions")
            if !nonParticipationText.isEmpty {
                Text(nonParticipationText).font(.caption).foregroundStyle(.secondary)
            }
            Text("置信度：\(confidenceText)").font(.caption)
            if let fallback = fallbackText {
                Text("回退原因：\(fallback)").font(.caption2).foregroundStyle(.secondary)
            }
            if assessment.hasReducedConfidence {
                Text("至少一项参与指标的基线使用了回退情境；缺测、过期、活动未知或缺少活动不会降低置信度。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let reason = assessment.abstentionReason {
                Text("弃权：\(reason.displayName)").font(.caption2).foregroundStyle(.orange)
            }
            Text("未用于在线判定：呼吸频率（只采集）、当前活动状态、V1–V3 离线候选。V1–V3 未启用；不显示离线衰减公式，也不给出自动心理压力分。")
                .font(.caption2).foregroundStyle(.secondary)
            Text("这里只比较个人基线与生理偏离三档，不是医学诊断或心理压力分数。")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var jointDecisionText: String {
        if assessment.status == .abstained {
            if let reason = assessment.abstentionReason {
                if reason == .conflictingAcuteMetrics {
                    return "联合判定：方向冲突，已弃权。参与指标：\(participantBandSummary)。"
                }
                return "联合判定：\(reason.displayName)。"
            }
            return "联合判定：证据不足。"
        }
        let basis = assessment.confirmationBasis?.displayName ?? "未标注"
        let names = participatingResults.map(\.metric.displayName).joined(separator: "、")
        return "联合判定：\(assessment.directionalDisplayName) · 依据：\(basis) · 参与：\(names)。各指标：\(participantBandSummary)。"
    }

    private var jointCalculationText: String {
        let participants = participatingResults.compactMap { result in
            result.band.map {
                PhoneStatusDecisionFormulaText.JointParticipant(metric: result.metric, band: $0)
            }
        }
        return PhoneStatusDecisionFormulaText.jointCalculation(
            participants: participants,
            band: assessment.band,
            status: assessment.status,
            abstentionReason: assessment.abstentionReason,
            conflictingMetrics: assessment.jointDecision?.conflictingMetrics ?? [],
            isTriggerEligible: assessment.isTriggerEligible
        )
    }


    private var participantBandSummary: String {
        participatingResults.map { result in
            let band = result.band.map { directionalBand($0) } ?? "未分类"
            return "\(result.metric.displayName) \(band)"
        }.joined(separator: "；")
    }

    private var nonParticipationText: String {
        let participating = Set(participatingResults.map(\.metric))
        var rows: [String] = []
        for result in assessment.acuteMetricResults where !participating.contains(result.metric) {
            if result.latestValue == nil || result.freshSampleCount == 0 {
                rows.append("\(result.metric.displayName)（4 小时内无合格样本）")
            } else if let reason = result.primaryView?.abstentionReason {
                rows.append("\(result.metric.displayName)（\(reason.displayName)）")
            } else if let issue = result.freshnessIssue {
                rows.append("\(result.metric.displayName)（\(issue)）")
            } else {
                rows.append("\(result.metric.displayName)（无可用 30 天同时段基线）")
            }
        }
        return rows.isEmpty ? "" : "未参与本次联合：\(rows.joined(separator: "；"))。"
    }

    private var fallbackText: String? {
        var seen = Set<String>()
        var parts: [String] = []
        for result in assessment.acuteMetricResults {
            for reason in result.primaryView?.fallbackReasons ?? [] {
                let text = "\(result.metric.displayName)：\(fallbackReasonText(reason))"
                if seen.insert(text).inserted { parts.append(text) }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }

    private var confidenceText: String {
        switch assessment.confidence {
        case .standard: return "标准"
        case .reduced: return "降低（参与指标存在情境回退）"
        case nil: return "—（没有可用的参与指标）"
        }
    }

    private func fallbackReasonText(_ reason: BaselineFallbackReason) -> String {
        switch reason {
        case .unknownActivity: return "活动状态未知"
        case .activityContextInsufficient: return "活动情境不足"
        case .wakeAlignmentInsufficient: return "起床对齐不足，已回退到同时段基线"
        }
    }
}

/// 011t：把判定过程里的数值与联合规则做成纯文案，和分档共用未舍入数值与边界容差。
enum PhoneStatusDecisionFormulaText {
    struct JointParticipant: Equatable, Sendable {
        let metric: BaselineMetric
        let band: BaselineBand
    }

    static func number(_ value: Double) -> String {
        String(value)
    }

    static func directionalBand(_ band: BaselineBand) -> String {
        switch band.direction {
        case .within: return band.displayName
        case .lower: return "\(band.displayName)（偏低）"
        case .higher: return "\(band.displayName)（偏高）"
        }
    }

    static func severity(_ band: BaselineBand) -> Int {
        switch band {
        case .obviousLower, .obviousHigher: return 2
        case .mildLower, .mildHigher: return 1
        case .similar: return 0
        }
    }

    static func substitution(
        value: Double,
        band: BaselineBand,
        distribution: BaselineDistribution,
        unit: String
    ) -> String {
        let v = "\(number(value)) \(unit)"
        let p05 = "\(number(distribution.p05)) \(unit)"
        let p10 = "\(number(distribution.p10)) \(unit)"
        let p90 = "\(number(distribution.p90)) \(unit)"
        let p95 = "\(number(distribution.p95)) \(unit)"
        switch band {
        case .obviousLower:
            return "代入 \(v)：值 v < P5 \(p05) − ε → 明显偏离（偏低）"
        case .mildLower:
            return "代入 \(v)：P5 \(p05) − ε ≤ 值 v < P10 \(p10) − ε → 轻微偏离（偏低）"
        case .similar:
            return "代入 \(v)：P10 \(p10) − ε ≤ 值 v ≤ P90 \(p90) + ε → 与平时相近（范围内）"
        case .mildHigher:
            return "代入 \(v)：P90 \(p90) + ε < 值 v ≤ P95 \(p95) + ε → 轻微偏离（偏高）"
        case .obviousHigher:
            return "代入 \(v)：值 v > P95 \(p95) + ε → 明显偏离（偏高）"
        }
    }

    static func jointCalculation(
        participants: [JointParticipant],
        band: BaselineBand?,
        status: DeviationStatus,
        abstentionReason: DeviationAbstentionReason?,
        conflictingMetrics: [BaselineMetric],
        isTriggerEligible: Bool
    ) -> String {
        if status == .abstained {
            if abstentionReason == .conflictingAcuteMetrics {
                let conflictBands = participants.filter {
                    conflictingMetrics.contains($0.metric) && $0.band != .similar
                }
                let detail = conflictBands
                    .map { "\($0.metric.displayName)「\(directionalBand($0.band))」" }
                    .joined(separator: " 与 ")
                let conflictText = detail.isEmpty
                    ? "参与指标原始方向不一致（偏高与偏低同时出现）"
                    : "\(detail) → 原始方向不一致（偏高与偏低同时出现）"
                return "联合代入：\(conflictText) → 弃权、不输出三档。不设权重、不平均、不做多点或持续确认。"
            }
            let reason = abstentionReason?.displayName ?? "证据不足"
            return "联合代入：本次不输出三档 · 原因：\(reason) · 不设权重、不平均。"
        }

        let nonSimilar = participants.filter { $0.band != .similar }
        if nonSimilar.isEmpty {
            let finalBand = band ?? .similar
            return "联合代入：全部参与指标均为与平时相近，没有偏离方向可比较 → \(directionalBand(finalBand)) · 是否达到提醒条件：\(isTriggerEligible ? "是" : "否")；不设权重、不平均、不做多点或持续确认。"
        }

        let listed = nonSimilar
            .map { "\($0.metric.displayName)「\(directionalBand($0.band))」" }
            .joined(separator: " + ")
        let thresholdResult = isTriggerEligible ? "是" : "否"

        if nonSimilar.count == 1 {
            let only = nonSimilar[0]
            let finalBand = band ?? only.band
            return "联合代入：仅 \(only.metric.displayName)「\(directionalBand(only.band))」有偏离方向，无需与其他偏离指标比较 → \(directionalBand(finalBand)) · 是否达到提醒条件：\(thresholdResult)；不设权重、不平均、不做多点或持续确认。"
        }

        let directions = Set(nonSimilar.map { $0.band.direction })
        if directions.contains(.lower) && directions.contains(.higher) {
            return "联合代入：\(listed) → 原始方向不一致（偏高与偏低同时出现） → 弃权、不输出三档。不设权重、不平均、不做多点或持续确认。"
        }

        let side = directions.contains(.lower) ? "均偏低" : "均偏高"
        let highest = nonSimilar.map { severity($0.band) }.max() ?? 0
        let top = nonSimilar.filter { severity($0.band) == highest }
        let finalBand = band ?? top.first?.band
        var comparison = "联合代入：\(listed) → 原始方向一致（\(side)），取最严重档（明显优先于轻微；相近不进入方向比较）"
        if top.count > 1 {
            comparison += "；同为最高档 \(top.count) 项，按固定指标顺序（心率、SDNN、RMSSD）取先者 \(top[0].metric.displayName)"
        }
        return comparison + " → \(finalBand.map(directionalBand) ?? "无三档") · 是否达到提醒条件：\(thresholdResult)；不设权重、不平均、不做多点或持续确认。"
    }
}
