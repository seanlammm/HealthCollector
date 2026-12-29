import Foundation
import HealthSyncCore

/// 011q-9 / DEF-011-025：按“此刻”逐指标判定快照中的读数是否仍新鲜（仅展示用，不改评分）。
///
/// 只读取快照里评分当时保存的 `DeviationScoreMetricResult`，不重算评分、不改阈值、
/// 不修改 `metricResults` / `policy`。`result.isFresh` 是判定时点（report.asOf）的结论，
/// 这里仅把它当作“评分时曾有效”的候选门槛；采样龄 `now - latestSampledAt` 仍须落在
/// `policy.freshnessSeconds` 窗口内（含边界）才算当前有效。
/// - `isFresh == false` 的项即便采样时间看起来较新也**不是**当前有效（不推翻评分当时结论）；
/// - `latestSampledAt == nil` 单独计 `missing`；
/// - 各指标独立计龄，单项超窗不影响另一项。
enum PhoneStatusCurrentFreshness {
    /// 011r-4：HRV 采样龄在 2–6 小时内变化时连续改变平滑权重。
    /// 前台以一整分钟为最短刷新间隔；同样的 ageSeconds 不因刷新而改变。
    static let smoothHRVAgeRefreshInterval: TimeInterval = 60

    enum State: String, Equatable, Sendable {
        case current
        /// HRV 已超过 4 小时采样窗，但方案五仍按实际采样龄取平滑权重。
        case participatingBeyondWindow
        case expired
        case missing

        var isCurrent: Bool { self == .current || self == .participatingBeyondWindow }

        /// 面板文案；只有仍参与当前综合的项用“当前”，其余超窗项明确“非当前”。
        var label: String {
            switch self {
            case .current: return "4 小时窗口内有效"
            case .participatingBeyondWindow: return "已超过 4 小时 · 仍按采样龄参与当前综合"
            case .expired: return "已超窗或无有效采样（非当前）"
            case .missing: return "无有效采样"
            }
        }
    }

    struct Item: Equatable, Sendable {
        let metric: BaselineMetric
        let sampledAt: Date?
        let state: State
        /// 仅普通当前项有固定的 4 小时到期边界；平滑权重项由 nextBoundary 单独安排。
        let expiresAt: Date?
    }

    /// 单项的当前状态。`now` 由调用方传入：UI 用渲染时当前时刻，测试用固定日期。
    /// 旧的固定窗口口径保留，供旧政策与直接调用者使用。
    static func state(for result: DeviationScoreMetricResult, freshnessSeconds: TimeInterval, now: Date) -> State {
        guard let sampledAt = result.latestSampledAt else { return .missing }
        guard result.isFresh else { return .expired }
        let age = now.timeIntervalSince(sampledAt)
        // 与评分时口径一致：未来时间戳（时钟回拨）不作为当前有效；恰在边界（==）仍有效。
        return age >= 0 && age <= freshnessSeconds ? .current : .expired
    }

    /// 011r-4 方案五：超过 4 小时、但评分报告内 HRV 已有周期分和有效权重时，
    /// 它是当前综合的一部分，只是警告采样过期；不得沿用旧的 `isFresh == false → expired`。
    /// 只认实际已有的可用合成结果，不凭采样时间或单项周期分把缺失/基线不足项抬成有效。
    static func state(for result: DeviationScoreMetricResult, policy: DeviationScorePolicy, now: Date) -> State {
        let strict = state(for: result, freshnessSeconds: policy.freshnessSeconds, now: now)
        guard strict == .expired,
              policy.usesSmoothHRVWeight,
              result.metric == .hrvSDNN,
              result.periodScore != nil,
              result.effectiveWeight != nil,
              let sampledAt = result.latestSampledAt else { return strict }
        return now.timeIntervalSince(sampledAt) > policy.freshnessSeconds ? .participatingBeyondWindow : strict
    }

    static func item(for result: DeviationScoreMetricResult, freshnessSeconds: TimeInterval, now: Date) -> Item {
        let state = state(for: result, freshnessSeconds: freshnessSeconds, now: now)
        let expiresAt: Date? = state == .current
            ? result.latestSampledAt.map { $0.addingTimeInterval(freshnessSeconds) }
            : nil
        return Item(metric: result.metric, sampledAt: result.latestSampledAt, state: state, expiresAt: expiresAt)
    }

    static func item(for result: DeviationScoreMetricResult, policy: DeviationScorePolicy, now: Date) -> Item {
        let state = state(for: result, policy: policy, now: now)
        let expiresAt: Date? = state == .current
            ? result.latestSampledAt.map { $0.addingTimeInterval(policy.freshnessSeconds) }
            : nil
        return Item(metric: result.metric, sampledAt: result.latestSampledAt, state: state, expiresAt: expiresAt)
    }

    static func items(report: DeviationScoreAssessment, now: Date) -> [Item] {
        report.metricResults.map {
            item(for: $0, policy: report.policy, now: now)
        }
    }

    /// 011r-4：只有实际参与综合、权重随采样龄变化的 HRV 才需要无新样本重判。
    /// 2 小时前权重固定为上限；2–6 小时以一分钟为最短刷新间隔；到 6 小时下限后不再随时间重算。
    static func needsAgeReevaluation(
        report: DeviationScoreAssessment, now: Date, completedAt: Date? = nil
    ) -> Bool {
        guard report.policy.usesSmoothHRVWeight,
              let curve = report.policy.hrvWeightCurve,
              let hrv = report.metricResults.first(where: { $0.metric == .hrvSDNN }),
              let sampledAt = hrv.latestSampledAt,
              hrv.periodScore != nil,
              hrv.effectiveWeight != nil else { return false }
        let currentState = state(for: hrv, policy: report.policy, now: now)
        guard currentState.isCurrent else { return false }
        let start = sampledAt.addingTimeInterval(curve.startAgeHours * 3600)
        let end = sampledAt.addingTimeInterval(curve.endAgeHours * 3600)
        guard now > start else { return false }
        // 011r-4 复审 P2：成功计算以 completedAt 为龄重判锚，而非起算 asOf。
        // 慢于 60 秒的计算刚保存时仍在本次宽限内，下一次更新安排在完成后一分钟。
        let anchor = max(report.asOf, completedAt ?? report.asOf)
        if now >= end { return anchor < end }
        if anchor < start { return true }
        return now.timeIntervalSince(anchor) > smoothHRVAgeRefreshInterval
    }

    /// 只安排仍会改变判定口径的边界：普通新鲜项的 4 小时到期、HRV 权重开始变化、
    /// 2–6 小时窗口内的下一分钟，以及到达 6 小时末次更新。已陈旧、正待重算时不返回过去时刻。
    static func nextBoundary(
        report: DeviationScoreAssessment, now: Date, completedAt: Date? = nil
    ) -> Date? {
        guard report.policy.usesSmoothHRVWeight else {
            return items(report: report, now: now).compactMap(\.expiresAt).min()
        }
        var candidates: [Date] = []
        for result in report.metricResults {
            guard result.isFresh, let sampledAt = result.latestSampledAt, sampledAt <= now else { continue }
            let expiry = sampledAt.addingTimeInterval(report.policy.freshnessSeconds)
            if now <= expiry { candidates.append(expiry) }
        }
        if let curve = report.policy.hrvWeightCurve,
           let hrv = report.metricResults.first(where: { $0.metric == .hrvSDNN }),
           let sampledAt = hrv.latestSampledAt,
           hrv.periodScore != nil,
           hrv.effectiveWeight != nil,
           state(for: hrv, policy: report.policy, now: now).isCurrent {
            let start = sampledAt.addingTimeInterval(curve.startAgeHours * 3600)
            let end = sampledAt.addingTimeInterval(curve.endAgeHours * 3600)
            let anchor = max(report.asOf, completedAt ?? report.asOf)
            if now <= start {
                candidates.append(start)
            } else if now < end {
                let nextTick = anchor.addingTimeInterval(smoothHRVAgeRefreshInterval)
                if nextTick >= now { candidates.append(min(nextTick, end)) }
            }
        }
        return candidates.min()
    }
}
