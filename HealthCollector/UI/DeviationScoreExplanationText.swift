import Foundation
import HealthSyncCore

/// 011t-1：把 011r-1 的实际窗口、门槛、统计量与失败原因转成可复核的只读文案。
/// 所有数值来自同一份 `DeviationScoreAssessment`，不重新评估，也不改变快照。
enum DeviationScoreExplanationText {
    static func availabilityTitle(_ reason: DeviationScoreUnavailableReason?) -> String {
        switch reason {
        case .staleReading?: return "读数过期"
        case .missingReading?: return "缺测"
        case .insufficientBaseline?: return "无法计算（基线不足）"
        case nil: return "可用"
        }
    }

    static func decisionSummary(_ report: DeviationScoreAssessment) -> String {
        guard let score = report.score else {
            switch report.unavailableReason {
            case .staleReading?:
                return "本次数据不足：读数过期。最新采样超出新鲜窗口，不能作为当前评分；这不是缺测。"
            case .missingReading?:
                return "本次数据不足：缺测。没有心率或 SDNN 读数；这不是读数过期。"
            case .insufficientBaseline?:
                return "本次数据不足：无法计算。有新鲜读数，但没有任何可用周期；逐项门槛见下。"
            case nil:
                return "本次数据不足：无法计算；逐项门槛见下。"
            }
        }
        return "本次综合判定：\(report.directionalDisplayName) · 综合 \(PhoneStatusFormat.scoreNumber(score)) 分"
    }

    /// 011r-4：HRV 超过 4 小时仍计权时，供状态卡紧邻状态显示的原文提示。
    static func hrvStaleNotice(
        report: DeviationScoreAssessment,
        calendar: Calendar
    ) -> (title: String, detail: String)? {
        guard report.policy.usesSmoothHRVWeight,
              let hrv = report.metricResult(for: .hrvSDNN),
              let sampledAt = hrv.latestSampledAt,
              let age = hrv.ageSeconds,
              age > report.policy.freshnessSeconds,
              hrv.periodScore != nil,
              hrv.effectiveWeight != nil else { return nil }
        return (
            "HRV 数据已过期，仍参与计算",
            "原 HRV 采样时间：\(PhoneStatusFormat.dateTime(sampledAt, calendar: calendar)) · 采样龄 \(PhoneStatusFormat.duration(age)) · 按实际采样龄平滑计权"
        )
    }

    /// 指标级新鲜度、平滑权重与其不可用原因。采样时间/采样龄与快照时点相同。
    static func metricFreshnessText(
        _ result: DeviationScoreMetricResult,
        policy: DeviationScorePolicy,
        asOf: Date,
        calendar: Calendar
    ) -> String {
        let freshness = PhoneStatusFormat.duration(policy.freshnessSeconds)
        let threshold = "新鲜门槛：采样龄 ≤\(freshness)（含边界）"
        let halfLife = PhoneStatusFormat.number(policy.decayHalfLifeHours)
        guard let sampledAt = result.latestSampledAt else {
            return "新鲜度：未找到该指标读数 → 缺测（不是读数过期）；不进入候选窗门槛。"
        }
        let age = result.ageSeconds ?? max(0, asOf.timeIntervalSince(sampledAt))
        let head = "新鲜度：采样 \(PhoneStatusFormat.dateTime(sampledAt, calendar: calendar)) · 采样龄 \(PhoneStatusFormat.duration(age)) · \(threshold)"
        if policy.usesSmoothHRVWeight {
            if result.isFresh {
                var line = "\(head) ✓ · 按实际采样龄平滑计权（超过 4 小时仍参与）"
                if result.effectiveWeight == nil {
                    line += " · 本次未形成可用综合（需心率与 HRV 均可评分）"
                } else if let reason = result.unavailableReason {
                    line += " · \(availabilityTitle(reason))"
                }
                return line
            }
            if result.metric == .hrvSDNN, result.periodScore != nil, result.effectiveWeight != nil {
                return "\(head) ⚠ → HRV 数据已过期，仍参与计算；按实际采样龄取平滑权重。"
            }
            let name = result.metric == .hrvSDNN ? "HRV" : "心率"
            return "\(head) ✗ → \(name)读数过期，未参与本次评分（不是缺测）；过期读数不进入候选窗门槛。"
        }
        if result.isFresh {
            let decay = result.decayFactor.map { String(format: "%.3f", $0) } ?? "—"
            var line = "\(head) ✓ · 衰减 \(decay)（半衰期 \(halfLife) 小时，按采样龄计）"
            if let reason = result.unavailableReason {
                line += " · \(availabilityTitle(reason))"
            }
            return line
        }
        return "\(head) ✗ → 读数过期，未参与本次评分（不是缺测）；过期读数不进入候选窗门槛。"
    }

    /// 指标级可用周期数、权重和、完整度，以及实际权重与归一贡献。
    static func metricWeightText(
        _ result: DeviationScoreMetricResult,
        policy: DeviationScorePolicy
    ) -> String {
        let availablePeriodCount = result.periods.filter { $0.isAvailable }.count
        let complete = PhoneStatusFormat.percent(result.completeness)
        let prefix = "可用周期 \(availablePeriodCount)/\(result.periods.count) · 周期权重和 \(PhoneStatusFormat.percent(result.availablePeriodWeightSum)) · 完整度 \(complete)"
        if policy.usesSmoothHRVWeight {
            guard let effective = result.effectiveWeight,
                  let normalized = result.normalizedWeight,
                  let contribution = result.contribution else {
                return "\(prefix) · 平滑权重 \(PhoneStatusFormat.percent(result.baseWeight)) · 未计入本次综合（两项均可评分才计权）"
            }
            return "\(prefix) · 平滑权重 \(PhoneStatusFormat.percent(effective)) = 有效权重 \(PhoneStatusFormat.percent(effective)) · 归一权重 \(PhoneStatusFormat.percent(normalized)) · 贡献 \(PhoneStatusFormat.scoreNumber(contribution)) 分"
        }
        let decay = result.decayFactor.map { String(format: "%.2f", $0) } ?? "—"
        let effectiveWeight = result.effectiveWeight.map(PhoneStatusFormat.percent) ?? "—"
        let normalizedWeight = result.normalizedWeight.map(PhoneStatusFormat.percent) ?? "—"
        let contribution = result.contribution.map(PhoneStatusFormat.scoreNumber) ?? "—"
        return "\(prefix) · 基础权重 \(PhoneStatusFormat.percent(result.baseWeight)) × 衰减 \(decay) = 有效权重 \(effectiveWeight) · 归一权重 \(normalizedWeight) · 贡献 \(contribution) 分"
    }

    /// 011r-5：解释单指标短期变化实际用到的样本、参照、同组 B/MAD 与实际加分。
    static func shortTermDetail(
        _ result: DeviationScoreMetricResult,
        policy: DeviationScorePolicy,
        calendar: Calendar
    ) -> String? {
        guard let rule = policy.shortTermRule else { return nil }
        guard let term = result.shortTerm else { return "短期变化：未参与（无短期变化评估） · 不填零。" }
        let isHeartRate = result.metric == .heartRate
        let windowText = isHeartRate ? "前 \(rule.heartRateWindowMinutes) 分钟" : "前 \(term.referenceWindowMinutes) 分钟"
        let countText = isHeartRate
            ? "有效 5 分钟格 \(term.referenceCount)/≥\(term.requiredReferenceCount)"
            : "独立样本 \(term.referenceCount)/≥\(term.requiredReferenceCount)"
        let anchor = PhoneStatusFormat.dateTime(term.anchorSampledAt, calendar: calendar)
        let unit = " " + PhoneStatusFormat.unit(result.metric.canonicalUnit)
        let referenceText = term.referenceValue.map { PhoneStatusFormat.number($0) + unit } ?? "—"
        var head = "短期变化：锚点采样 \(anchor) · \(windowText) · \(countText) · 参照 \(referenceText) · 参照窗 [t−\(term.referenceWindowMinutes) 分钟,t)（跨午夜连续、不含当前样本）"
        guard term.isAvailable, let score = term.shortTermScore, score.isFinite,
              let direction = term.direction, let delta = term.delta,
              let applied = term.appliedGain, let rawGain = term.rawGain else {
            let reason = term.unavailableReason?.displayName ?? "无有效短期评估"
            return "\(head) · 未参与（\(reason)） · 不填零、不放宽窗口。"
        }
        let baselineName = term.baselineLookback.map { PhoneStatusFormat.scoreLookbackName($0) + "基线" } ?? "—"
        let median = term.baselineMedian.map(PhoneStatusFormat.number) ?? "—"
        let mad = term.baselineMAD.map(PhoneStatusFormat.number) ?? "—"
        let distance = term.directionalDistance.map(PhoneStatusFormat.number) ?? "—"
        let z = term.zScore.map(PhoneStatusFormat.scoreNumber) ?? "—"
        head += " · 同组 \(baselineName) M \(median) MAD \(mad) · Δ \(delta >= 0 ? "+" : "")\(PhoneStatusFormat.number(delta))\(unit) · D \(distance) · Z \(z)"
        head += " · 方向 \(direction.displayName) · 短期分 \(PhoneStatusFormat.scoreNumber(score)) 分 · 原始加分 \(PhoneStatusFormat.number(rawGain)) 分 · 实际加分 +\(PhoneStatusFormat.number(applied)) 分"
        if term.wasCapped { head += "（已封顶）" }
        return head + " · 短期加分已含在单指标最终分，不在综合层重复加。"
    }

    /// 单个周期的实际入选窗、全部候选门槛与全部失败原因。
    static func periodDetail(
        _ period: DeviationScorePeriod,
        metric: BaselineMetric,
        unavailableReason: DeviationScoreUnavailableReason?,
        policy: DeviationScorePolicy,
        calendar: Calendar
    ) -> String {
        let name = PhoneStatusFormat.scoreLookbackName(period.lookback)
        let weight = PhoneStatusFormat.percent(period.weight)
        if let score = period.score, let window = period.selectedWindow {
            let normalized = period.normalizedWeight.map(PhoneStatusFormat.percent) ?? "—"
            let contribution = period.contribution.map(PhoneStatusFormat.scoreNumber) ?? "—"
            let band = PhoneStatusFormat.scoreBandText(period.band, direction: period.direction)
            var lines = [
                "\(name)：\(PhoneStatusFormat.scoreNumber(score)) 分 · \(band) · 已选候选 \(window.candidateIndex + 1)（±\(window.bandMinutes) 分钟） · 周期权重 \(weight) → 归一 \(normalized) · 贡献 \(contribution) 分",
                "入选规则：按候选窗口由小到大，选第一个全部门槛通过的窗口。",
            ]
            for (index, attempt) in period.attempts.enumerated() {
                lines.append(windowDetail(
                    attempt, metric: metric, policy: policy, calendar: calendar,
                    isSelected: index == period.selectedIndex
                ))
            }
            return lines.joined(separator: "\n")
        }

        var lines: [String]
        if period.attempts.isEmpty {
            lines = [
                "\(name)：未计算（\(availabilityTitle(unavailableReason))） · 周期权重 \(weight)（未计入归一）",
                unavailableExplanation(unavailableReason),
            ]
        } else {
            lines = [
                "\(name)：\(availabilityTitle(.insufficientBaseline)) · 周期权重 \(weight)（未计入归一）",
                "周期失败原因（所有候选汇总）：\(failureList(period.failures))。没有周期分时不填 0。",
            ]
            for attempt in period.attempts {
                lines.append(windowDetail(
                    attempt, metric: metric, policy: policy, calendar: calendar,
                    isSelected: false
                ))
            }
        }
        return lines.joined(separator: "\n")
    }

    static func windowDetail(
        _ window: DeviationScoreWindow,
        metric: BaselineMetric,
        policy: DeviationScorePolicy,
        calendar: Calendar,
        isSelected: Bool
    ) -> String {
        let candidates = DeviationScoreWindowTable.candidates(metric: metric, lookback: window.lookback)
        let candidate = candidates.indices.contains(window.candidateIndex) ? candidates[window.candidateIndex] : nil
        let failed = Set(window.failures)
        let minDays = candidate.map { String($0.minimumEffectiveDays) } ?? "—"
        let minCells = candidate.map { String($0.minimumCellCount) } ?? "—"
        let minCoverage = PhoneStatusFormat.percent(policy.minimumCoverage)
        let maxDispersion = PhoneStatusFormat.number(policy.maximumRelativeDispersion)
        let dayMark = failed.contains(.insufficientEffectiveDays) ? "✗" : "✓"
        let cellMark = (failed.contains(.noValidCells) || failed.contains(.insufficientCellCount)) ? "✗" : "✓"
        let coverageMark = failed.contains(.insufficientCoverage) ? "✗" : "✓"
        let dispersionMark: String = window.relativeDispersion == nil ? "—" : (failed.contains(.excessiveDispersion) ? "✗" : "✓")
        let medianMark: String = window.median.map { $0.isFinite && $0 != 0 ? "✓" : "✗" } ?? "—"
        let madMark: String = window.mad.map { $0.isFinite && $0 > 0 ? "✓" : "✗" } ?? "—"
        let finiteMark: String = (window.median == nil || window.mad == nil) ? "—" : (failed.contains(.nonFinite) ? "✗" : "✓")
        let status: String
        if isSelected {
            status = "已选（首个全部门槛通过）"
        } else if window.isUsable {
            status = "通过但未选（更小的候选已入选）"
        } else {
            status = "未通过"
        }
        let time = String(format: "%02d:%02d", window.anchorLocalMinute / 60, window.anchorLocalMinute % 60)
        let head = "候选 \(window.candidateIndex + 1) · ±\(window.bandMinutes) 分钟 · \(status)"
        let actualWindow = "实际窗口 [D−\(window.lookback.rawValue) 天,D)：\(PhoneStatusFormat.dateTime(window.windowStart, calendar: calendar)) ～ \(PhoneStatusFormat.dateTime(window.windowEnd, calendar: calendar)) · 锚点采样 \(PhoneStatusFormat.dateTime(window.anchorSampledAt, calendar: calendar))（本地钟点 \(time)） · 最新值 \(number(window.latestValue)) \(PhoneStatusFormat.unit(metric.canonicalUnit))"
        let thresholds = "门槛与实测：有效日 \(window.effectiveDayCount)/≥\(minDays) \(dayMark)；格数 \(window.cellCount)/≥\(minCells) \(cellMark)；覆盖率 \(PhoneStatusFormat.percent(window.coverage))（\(window.effectiveDayCount)÷\(window.coverageDaySpan) 天）/≥\(minCoverage) \(coverageMark)；相对离散度 \(decimal(window.relativeDispersion, digits: 3))/≤\(maxDispersion) \(dispersionMark)；中位数 M \(decimal(window.median, digits: 3))≠0 \(medianMark)；MAD \(decimal(window.mad, digits: 3))>0 \(madMark)；数值有限 \(finiteMark)"
        let z = decimal(window.zScore, digits: 3)
        let score = PhoneStatusFormat.scoreNumber(window.score)
        let direction = window.direction?.displayName ?? "—"
        let band: String = window.score.map { PhoneStatusFormat.scoreBandText(DeviationScoreBand.band(forScore: $0), direction: window.direction) } ?? "—"
        let statistics = "统计：M \(decimal(window.median, digits: 3)) · MAD \(decimal(window.mad, digits: 3)) · Z \(z) · 方向 \(direction) · 分数 \(score)（\(band)）"
        let failures = failed.isEmpty ? "无" : window.failures.map(\.displayName).joined(separator: "、")
        return [head, actualWindow, thresholds, statistics, "所有失败原因：\(failures)"].joined(separator: "\n")
    }

    private static func unavailableExplanation(_ reason: DeviationScoreUnavailableReason?) -> String {
        switch reason {
        case .staleReading?: return "读数过期：最新采样在新鲜门槛之外；有读数但过期，不等同缺测，不能进入候选窗评分。"
        case .missingReading?: return "缺测：没有该指标读数；不等同读数过期。"
        case .insufficientBaseline?: return "无法计算：有新鲜读数，但候选窗未达门槛；逐项门槛见下。"
        case nil: return "无法计算：没有可用的周期证据。"
        }
    }

    private static func failureList(_ failures: [DeviationScoreFailure]) -> String {
        failures.isEmpty ? "无" : failures.map(\.displayName).joined(separator: "、")
    }

    private static func decimal(_ value: Double?, digits: Int) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.\(digits)f", value)
    }

    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        if value.rounded() == value { return String(format: "%.0f", value) }
        return String(format: "%.3f", value)
    }
}
