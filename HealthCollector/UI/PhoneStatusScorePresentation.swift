import SwiftUI
import HealthSyncCore

/// 011q-5：方向评分条与三周期参考线的纯文案/数值呈现。
/// 这里只读取既有 011r-1 评分，不改算分、权重、事件或通知。
enum PhoneStatusScorePresentation {
    static let scoreMetrics: [BaselineMetric] = [.heartRate, .hrvSDNN]

    private static let posix = Locale(identifier: "en_US_POSIX")

    /// 带符号的分值：偏高为正、偏低为负、居中为零。方向不一致不得冒充可画的方向条。
    static func signedValue(score: Double?, direction: DeviationScoreDirection?) -> Double? {
        guard let score, score.isFinite else { return nil }
        switch direction {
        case .higher?: return abs(score)
        case .lower?: return -abs(score)
        case .centered?: return 0
        case .mixed?, nil: return nil
        }
    }

    /// 带符号的周期分：偏高为正、偏低为负、居中为零。方向不一致不得冒充可画的方向条。
    static func signedScore(_ period: DeviationScorePeriod) -> Double? {
        signedValue(score: period.score, direction: period.direction)
    }

    /// 条长占半轴的比例：分数除以 100；不改写原始周期分。
    static func barFraction(_ period: DeviationScorePeriod?) -> Double? {
        guard let period else { return nil }
        return barFraction(score: period.score, direction: period.direction)
    }

    /// 011r-5：短期变化行沿用同一方向刻度；条长按短期分，实际加分另示且不计入条长。
    static func barFraction(score: Double?, direction: DeviationScoreDirection?) -> Double? {
        guard let signed = signedValue(score: score, direction: direction) else { return nil }
        return max(-1, min(1, signed / 100))
    }

    private static func signedNumber(_ signed: Double) -> String {
        String(format: signed < 0 ? "−%.1f" : "+%.1f", locale: posix, abs(signed))
    }

    static func periodResultText(
        _ period: DeviationScorePeriod?,
        metricResult: DeviationScoreMetricResult?
    ) -> String {
        guard let period, let score = period.score, score.isFinite else {
            return "数据不足（" + periodUnavailableReason(period: period, metricResult: metricResult) + "）"
        }
        let bandName = period.band?.displayName ?? "数据不足"
        let directionName = period.direction?.displayName ?? "方向未知"
        let headline = bandName + "（" + directionName + "）"
        if score == 0 || period.direction == .centered {
            return headline + " · 0.0 分"
        }
        if score < 0.1 {
            return headline + " · 幅度小于 0.1 分"
        }
        if let signed = signedScore(period) {
            return headline + " · " + signedNumber(signed) + " 分"
        }
        return headline + " · " + PhoneStatusFormat.scoreNumber(score) + " 分"
    }

    static func periodUnavailableReason(
        period: DeviationScorePeriod?,
        metricResult: DeviationScoreMetricResult?
    ) -> String {
        if let failures = period?.failures, !failures.isEmpty {
            return failures.map(\.displayName).joined(separator: "、")
        }
        if let reason = metricResult?.unavailableReason {
            return reason.displayName
        }
        return "基线不足"
    }

    /// 组头必须给出原读数、原单位和采样时间；过期/缺测等在读数旁直接说明。
    static func groupReadingText(
        _ result: DeviationScoreMetricResult,
        calendar: Calendar,
        isHistorical: Bool = false
    ) -> String {
        var pieces: [String] = []
        if let value = result.latestValue, value.isFinite {
            pieces.append("最新读数 \(PhoneStatusFormat.number(value)) \(PhoneStatusFormat.unit(result.metric.canonicalUnit))")
        } else {
            pieces.append("最新读数 无读数")
        }
        if let at = result.latestSampledAt {
            pieces.append("采样 \(PhoneStatusFormat.dateTime(at, calendar: calendar))")
        } else {
            pieces.append("采样时间未知")
        }
        if let reason = result.unavailableReason {
            pieces.append(reason.displayName)
        } else if isHistorical {
            pieces.append("旧快照记录（非当前可用）")
        } else {
            pieces.append("当前可用")
        }
        return pieces.joined(separator: " · ")
    }

    static func directionBarAccessibilityText(_ period: DeviationScorePeriod?) -> String {
        guard let period, let signed = signedScore(period), let score = period.score else {
            return "方向评分条：无可用周期分，未填充；不填零。"
        }
        let scale = "共用刻度 −100 到 +100，零点居中。"
        if period.direction == .centered || score == 0 {
            return "方向评分条：0.0 分，居中，无填充；" + scale
        }
        let side = signed > 0 ? "右" : "左"
        let direction = period.direction?.displayName ?? "方向未知"
        if score < 0.1 {
            return "方向评分条：" + direction + "，幅度小于 0.1 分，从零点向" + side + "的极小非零填充；" + scale
        }
        let percentage = String(format: "%.1f", locale: posix, abs(score))
        return "方向评分条：" + direction + "，" + signedNumber(signed) + " 分，从零点向" + side + "，条长占半轴 " + percentage + "%；" + scale
    }

    static func rowAccessibilityText(
        lookback: BaselineLookback,
        period: DeviationScorePeriod?,
        metricResult: DeviationScoreMetricResult?
    ) -> String {
        let result = periodResultText(period, metricResult: metricResult)
        return PhoneStatusFormat.scoreLookbackName(lookback) + "：" + result + "。" + directionBarAccessibilityText(period)
    }

    /// 011r-5：短期变化为独立第三行。未参与不得显示 0 分；只有有效短期分才显示方向与幅度。
    static func shortTermResultText(
        metricResult: DeviationScoreMetricResult
    ) -> String {
        guard let shortTerm = metricResult.shortTerm else {
            return "未参与（无短期变化评估）"
        }
        guard shortTerm.isAvailable, let score = shortTerm.shortTermScore, score.isFinite,
              let direction = shortTerm.direction, let applied = shortTerm.appliedGain, applied.isFinite else {
            return "未参与（" + (shortTerm.unavailableReason?.displayName ?? "无有效短期评估") + "）"
        }
        let directionName = direction.displayName
        let scoreText = "短期分 " + PhoneStatusFormat.scoreNumber(score) + " 分"
        let directionSummary: String
        switch direction {
        case .higher: directionSummary = "偏高"
        case .lower: directionSummary = "偏低"
        case .centered: directionSummary = "居中"
        case .mixed: directionSummary = "方向不一致"
        }
        var text = directionSummary + " · " + scoreText + " · 实际加分 " + signedNumber(max(0, applied)) + " 分"
        if shortTerm.wasCapped { text += " · 已封顶" }
        return text
    }

    static func shortTermBarAccessibilityText(metricResult: DeviationScoreMetricResult) -> String {
        guard let shortTerm = metricResult.shortTerm, shortTerm.isAvailable,
              let score = shortTerm.shortTermScore, let direction = shortTerm.direction else {
            return "短期变化方向评分条：未参与，未填充；不补零。"
        }
        let signed = signedValue(score: score, direction: direction)
        let scale = "共用刻度 −100 到 +100，零点居中。"
        if direction == .centered || score == 0 {
            return "短期变化方向评分条：0.0 分，居中，无填充；" + scale
        }
        guard let signed else { return "短期变化方向评分条：方向不一致，未填充；" + scale }
        let side = signed > 0 ? "右" : "左"
        if score < 0.1 {
            return "短期变化方向评分条：" + direction.displayName + "，短期分小于 0.1 分，从零点向" + side + "的极小非零填充；" + scale
        }
        let percentage = String(format: "%.1f", locale: posix, abs(score))
        return "短期变化方向评分条：" + direction.displayName + "，" + signedNumber(signed) + " 分，从零点向" + side + "，条长占半轴 " + percentage + "%；" + scale
    }

    static func shortTermRowAccessibilityText(
        metric: BaselineMetric,
        metricResult: DeviationScoreMetricResult
    ) -> String {
        metric.displayName + " · 短期变化：" + shortTermResultText(metricResult: metricResult) + "。" + shortTermBarAccessibilityText(metricResult: metricResult)
    }

    static func snapshotStatusText(
        staleness: PhoneStatusSnapshotStaleness?,
        isFixture: Bool
    ) -> String {
        if isFixture { return "固定合成样例，不代表真实数据" }
        switch staleness {
        case .fresh?: return "今日已按最新数据更新"
        case .newDay?: return "沿用上一份快照；重算完成前仅作历史回看，正在后台补算今日"
        case .inputChanged?: return "样本或自评有更新；旧结论仅作历史回看，正在后台重算"
        case .ruleChanged?: return "规则已变化；旧结论仅作历史回看，正在后台重算"
        case .sampleExpired?: return "指标采样已超过 4 小时窗口，旧快照仅供历史回看，正在重判"
        case .weightAging?: return "HRV 实际采样龄增长，正在按当前时刻更新平滑权重；无需新样本，不单独触发事件"
        case .missing?: return "待算"
        case nil: return "更新状态待确认"
        }
    }

}

enum PhoneMetricBaselineLineStyle: String, CaseIterable {
    case solid
    case dashed
    case dotted

    var displayName: String {
        switch self {
        case .solid: return "实线"
        case .dashed: return "长虚线"
        case .dotted: return "点线"
        }
    }

    var dash: [CGFloat] {
        switch self {
        case .solid: return []
        case .dashed: return [7, 4]
        case .dotted: return [1.5, 4]
        }
    }

    var color: Color { Color.secondary }
}

/// 某个已评估时刻的动态基线结果；minuteStart 是本地分钟桶键，evaluationAt 是实际送入 Core 的 t。
struct PhoneDynamicBaselineBucket: Equatable, Sendable {
    let minuteStart: Date
    let evaluationAt: Date
    let points: [PhoneDynamicBaselinePoint]

    func point(for lookback: BaselineLookback) -> PhoneDynamicBaselinePoint? {
        points.first { $0.lookback == lookback }
    }

    var availableMedians: [Double] {
        points.compactMap { point in
            guard point.isAvailable, let median = point.median, median.isFinite else { return nil }
            return median
        }
    }
}

/// 当前可视窗口的稀疏预计算基线。只保存网格桶，不把网格值伪装成任意选中时刻的值。
struct PhoneDynamicBaselineSeries: Equatable, Sendable {
    let metric: BaselineMetric
    let windowStart: Date
    let windowEnd: Date
    let stepMinutes: Int
    let buckets: [PhoneDynamicBaselineBucket]

    /// 只按本地分钟精确命中预计算桶；不取邻近桶冒充所选分钟。
    func bucket(containing date: Date, calendar: Calendar) -> PhoneDynamicBaselineBucket? {
        guard !buckets.isEmpty else { return nil }
        let key = PhoneDynamicBaselineSeriesBuilder.minuteStart(for: date, calendar: calendar)
        var lower = 0
        var upper = buckets.count - 1
        while lower <= upper {
            let mid = lower + (upper - lower) / 2
            let bucket = buckets[mid]
            if bucket.minuteStart == key { return bucket }
            if bucket.minuteStart < key {
                lower = mid + 1
            } else {
                upper = mid - 1
            }
        }
        return nil
    }

    /// 只有评估时刻与所选时刻完全相同才可复用（例如滑块恰好落在网格点）；不用同一分钟的起点冒充任意秒。
    func bucket(exactlyAt date: Date) -> PhoneDynamicBaselineBucket? {
        buckets.first { $0.evaluationAt == date }
    }

    /// 纵轴要容纳所有固定网格桶中的全部可用中位数，而不是只容纳所选时刻的一条。
    var availableMedians: [Double] {
        buckets.flatMap(\.availableMedians)
    }
}

/// 011q-13：曲线和纵轴只依赖固定网格，选点精确值不得参与绘图或缩放。
struct PhoneMetricChartScale: Equatable, Sendable {
    let lower: Double
    let span: Double
}

/// 与 Canvas draw 共用的纯几何计算，便于把固定网格/纵轴作为独立 L1 回归。
enum PhoneMetricChartPlot {
    static let leftInset: CGFloat = 6
    static let topInset: CGFloat = 8

    static func scale(curve: PhoneMetricCurve, buckets: [PhoneDynamicBaselineBucket]) -> PhoneMetricChartScale {
        var allValues = curve.points.map(\.value)
        if let band = curve.personalBand { allValues.append(contentsOf: [band.range.lower, band.range.upper]) }
        for bucket in buckets { allValues.append(contentsOf: bucket.availableMedians) }
        let rawLower = allValues.min() ?? 0
        let rawUpper = allValues.max() ?? rawLower
        let padding = max((rawUpper - rawLower) * 0.08, 0.5)
        return PhoneMetricChartScale(lower: rawLower - padding, span: max((rawUpper - rawLower) + padding * 2, 0.1))
    }

    /// 011q-20：密集曲线按水平像素桶抽稀，每桶顺时间保留首点、值最小点、值最大点和末点。
    /// 输入必须是单个连续段；分段在调用前独立处理，因此不会跨缺口连线或补零。
    static func pixelBucketPoints(
        _ points: [PhoneCurvePoint], windowStart: Date, windowEnd: Date,
        plotWidth: CGFloat
    ) -> [PhoneCurvePoint] {
        guard points.count > 2 else { return points }
        let bucketCount = max(1, Int(ceil(max(1, plotWidth))))
        let windowSeconds = max(1, windowEnd.timeIntervalSince(windowStart))
        func bucketIndex(_ point: PhoneCurvePoint) -> Int {
            let t = point.sampledAt.timeIntervalSince(windowStart) / windowSeconds
            return min(max(Int(CGFloat(t) * CGFloat(bucketCount)), 0), bucketCount - 1)
        }
        var reduced: [PhoneCurvePoint] = []
        reduced.reserveCapacity(min(points.count, bucketCount * 4))
        var index = 0
        while index < points.count {
            let bucket = bucketIndex(points[index])
            var cursor = index
            var low = index
            var high = index
            var last = index
            while cursor < points.count, bucketIndex(points[cursor]) == bucket {
                if points[cursor].value < points[low].value { low = cursor }
                if points[cursor].value > points[high].value { high = cursor }
                last = cursor
                cursor += 1
            }
            if cursor - index <= 2 {
                reduced.append(contentsOf: points[index..<cursor])
            } else {
                for chosen in [index, low, high, last].sorted() where reduced.last?.id != points[chosen].id {
                    reduced.append(points[chosen])
                }
            }
            index = cursor
        }
        return reduced
    }

    static func baselineSegments(
        curve: PhoneMetricCurve, buckets: [PhoneDynamicBaselineBucket], lookback: BaselineLookback,
        scale: PhoneMetricChartScale, size: CGSize
    ) -> [[CGPoint]] {
        let width = max(1, size.width - leftInset * 2)
        let chartHeight = max(1, size.height - topInset * 2)
        let windowSeconds = max(1, curve.windowEnd.timeIntervalSince(curve.windowStart))
        var segments: [[CGPoint]] = []
        var current: [CGPoint] = []
        for bucket in buckets {
            guard let point = bucket.point(for: lookback), point.isAvailable,
                  let median = point.median, median.isFinite else {
                if !current.isEmpty { segments.append(current); current = [] }
                continue
            }
            let t = point.at.timeIntervalSince(curve.windowStart) / windowSeconds
            let v = (median - scale.lower) / scale.span
            current.append(CGPoint(x: leftInset + width * CGFloat(t), y: topInset + chartHeight * CGFloat(1 - v)))
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }
}

/// 011q-13 精确选点请求带同一显示状态的数据身份：换范围或数据重建后，旧异步结果不能暂留。
struct PhoneDynamicExactBaselineRequest: Equatable, Sendable {
    let dataIdentity: UUID
    let selectedAt: Date
    let windowStart: Date
    let windowEnd: Date
    let stepMinutes: Int
}

enum PhoneDynamicBaselineSeriesBuilder {
    /// 后台预计算网格。选中分钟的精确点由图表按需计算并缓存，不能用最近网格冒充。
    static let defaultStepMinutes = 15
    static let selectionDebounceMilliseconds = 120

    static func minuteStart(for date: Date, calendar: Calendar) -> Date {
        calendar.dateInterval(of: .minute, for: date)?.start ?? date
    }

    /// 每个本地分钟桶只在分钟起点评估；窗口起点在一个分钟中间时，首桶仍用实际窗口起点而非更早的分钟起点。
    /// 网格按本地日历步进；始终包含窗口起点所在分钟和窗口终点所在分钟，不取邻近分钟代替。
    static func evaluationTimes(
        in window: DateInterval,
        stepMinutes: Int = defaultStepMinutes,
        calendar: Calendar
    ) -> [Date] {
        guard window.end >= window.start else { return [] }
        let step = max(1, stepMinutes)
        let startMinute = minuteStart(for: window.start, calendar: calendar)
        let endMinute = minuteStart(for: window.end, calendar: calendar)
        var times: [Date] = []
        var key = startMinute
        while key <= endMinute {
            times.append(max(key, window.start))
            guard let next = calendar.date(byAdding: .minute, value: step, to: key), next > key else { break }
            key = next
        }
        if let last = times.last,
           minuteStart(for: last, calendar: calendar) != endMinute,
           max(endMinute, window.start) <= window.end {
            times.append(max(endMinute, window.start))
        }
        return times
    }

    /// 只保留可能参与 HR/SDN 三周期 baseline 的样本：指标相关、在某个候选历史窗口的并集内、到达/结束不晚于 t。
    /// 质量、单位、去重、排除区间和全部入选门槛仍由 Core 的 evaluateAll 原样执行；结果与传全量样本一致。
    static func relevantObservations(
        _ observations: [BaselineObservation],
        at date: Date,
        calendar: Calendar
    ) -> [BaselineObservation] {
        let dayStart = calendar.startOfDay(for: date)
        let lookbackDays = PhoneDynamicBaseline.lookbacks.map(\.rawValue).max() ?? 1
        let historyStart = calendar.date(byAdding: .day, value: -lookbackDays, to: dayStart)
            ?? dayStart.addingTimeInterval(-TimeInterval(lookbackDays) * 86_400)
        return observations.filter { observation in
            guard PhoneDynamicBaseline.metrics.contains(observation.metric) else { return false }
            guard observation.sampledAt >= historyStart, observation.sampledAt < dayStart else { return false }
            guard observation.arrivalAt <= date, observation.sampleEndedAt <= date else { return false }
            return true
        }
    }

    /// 为当前可视窗口生成心率/SDNN 的稀疏网格；取消时返回 nil，不交付半成品。
    static func buildSeries(
        window: DateInterval,
        observations: [BaselineObservation],
        calendar: Calendar,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        prepared: PhoneDynamicBaselinePrepared? = nil,
        stepMinutes: Int = defaultStepMinutes,
        shouldCancel: () -> Bool = { false }
    ) -> [BaselineMetric: PhoneDynamicBaselineSeries]? {
        guard window.end >= window.start else { return [:] }
        let step = max(1, stepMinutes)
        let times = evaluationTimes(in: window, stepMinutes: step, calendar: calendar)
        // 静态清洗、排序与本地钟点只准备一次，整张网格、全部六条线及后续非网格秒选点共享；
        // 每次 t 仍由 Core 重新判定可见性、去重与生效排除。未传入时兼容既有调用并现场准备。
        let prepared = prepared ?? PhoneDynamicBaseline.prepare(observations: observations, calendar: calendar)
        var grouped: [BaselineMetric: [PhoneDynamicBaselineBucket]] = [:]
        for at in times {
            if shouldCancel() { return nil }
            let points = prepared.evaluateAll(at: at, confirmedExclusions: confirmedExclusions)
            let minute = minuteStart(for: at, calendar: calendar)
            for metric in PhoneDynamicBaseline.metrics {
                let metricPoints = points.filter { $0.metric == metric }
                guard !metricPoints.isEmpty else { continue }
                grouped[metric, default: []].append(
                    PhoneDynamicBaselineBucket(minuteStart: minute, evaluationAt: at, points: metricPoints)
                )
            }
        }
        if shouldCancel() { return nil }
        var result: [BaselineMetric: PhoneDynamicBaselineSeries] = [:]
        for metric in PhoneDynamicBaseline.metrics {
            guard let buckets = grouped[metric], !buckets.isEmpty else { continue }
            result[metric] = PhoneDynamicBaselineSeries(
                metric: metric,
                windowStart: window.start,
                windowEnd: window.end,
                stepMinutes: step,
                buckets: buckets
            )
        }
        return result
    }

    /// 给当前所选实际时刻按需精确评估，不归一到分钟起点；到达/结束可见性沿用该时刻本身。
    static func evaluateExactBucket(
        metric: BaselineMetric,
        at date: Date,
        observations: [BaselineObservation],
        calendar: Calendar,
        confirmedExclusions: [BaselineExcludedInterval] = [],
        prepared: PhoneDynamicBaselinePrepared? = nil
    ) -> PhoneDynamicBaselineBucket {
        // 精确秒仍对所选实际时刻求六条线，不复用预计算网格中邻近分钟的值；
        // 同一可视状态的索引已由网格建立时直接复用，否则才现场准备。
        let prepared = prepared ?? PhoneDynamicBaseline.prepare(observations: observations, calendar: calendar)
        let points = prepared.evaluateAll(at: date, confirmedExclusions: confirmedExclusions)
        return PhoneDynamicBaselineBucket(
            minuteStart: minuteStart(for: date, calendar: calendar),
            evaluationAt: date,
            points: points.filter { $0.metric == metric }
        )
    }
}

extension PhoneStatusScorePresentation {
    static func baselineLineStyle(for lookback: BaselineLookback) -> PhoneMetricBaselineLineStyle {
        switch lookback {
        case .recent: return .solid
        case .primary: return .dashed
        case .longTerm: return .dotted
        }
    }

    /// 011q-12：一条动态基线独立成组；标题与线型标记对齐，说明逐项换行，不用「·」串成一段。
    static func dynamicBaselineLegendContent(
        metric: BaselineMetric,
        points: [PhoneDynamicBaselinePoint]?,
        selectedAt: Date?,
        calendar: Calendar,
        isLoading: Bool = false,
        scoringLookbacks: [BaselineLookback] = BaselineLookback.allCases
    ) -> PhoneDynamicBaselineLegendContent {
        let usesDualBaseline = !scoringLookbacks.contains(.longTerm)
        if metric == .hrvRMSSD {
            return PhoneDynamicBaselineLegendContent(
                state: .unavailable, selectedAtLine: nil, lines: [],
                message: usesDualBaseline
                    ? "RMSSD 未建立双基线；保留原数据曲线，不套用 SDNN。"
                    : "RMSSD 未建立三周期基线；保留原数据曲线，不套用 SDNN。"
            )
        }
        guard let selectedAt else {
            return PhoneDynamicBaselineLegendContent(
                state: .noSelection, selectedAtLine: nil, lines: [],
                message: usesDualBaseline
                    ? "选择时间后显示该时刻的动态双基线。"
                    : "选择时间后显示该时刻的动态三周期基线。"
            )
        }
        let selectedLine = "所选时刻：" + PhoneStatusFormat.dateTimeWithSeconds(selectedAt, calendar: calendar)
        if isLoading || points == nil {
            return PhoneDynamicBaselineLegendContent(
                state: .loading, selectedAtLine: selectedLine, lines: [],
                message: "所选实际时刻的动态基线正在精确计算…"
            )
        }
        let lines: [PhoneDynamicBaselineLegendLine] = scoringLookbacks.map { lookback in
            let title = PhoneStatusFormat.scoreLookbackName(lookback) + "基线"
            let style = baselineLineStyle(for: lookback)
            var details = ["线型：" + style.displayName]
            guard let point = points?.first(where: { $0.lookback == lookback }) else {
                details.append("该周期无结果，此处断线")
                return PhoneDynamicBaselineLegendLine(lookback: lookback, title: title, details: details)
            }
            let unit = PhoneStatusFormat.unit(metric.canonicalUnit)
            if point.isAvailable, let median = point.median, median.isFinite {
                details.append("中位数：" + PhoneStatusFormat.number(median) + " " + unit)
                if let window = dynamicBaselineWindowValue(point, calendar: calendar) {
                    details.append("实际窗口：" + window)
                }
                if let band = point.bandMinutes { details.append("钟点带：±" + String(band) + " 分钟") }
                details.append(contentsOf: dynamicBaselineCoverageDetails(point))
            } else {
                details.append("无合格窗：" + dynamicBaselineFailureText(point))
                if let window = dynamicBaselineWindowValue(point, calendar: calendar) {
                    details.append("实际窗口：" + window)
                }
                if point.cellCount > 0 || point.coverageDaySpan > 0 {
                    details.append(contentsOf: dynamicBaselineCoverageDetails(point))
                }
                details.append("此处断线")
            }
            return PhoneDynamicBaselineLegendLine(lookback: lookback, title: title, details: details)
        }
        return PhoneDynamicBaselineLegendContent(
            state: .results, selectedAtLine: selectedLine, lines: lines, message: nil
        )
    }

    private static func dynamicBaselineWindowValue(
        _ point: PhoneDynamicBaselinePoint,
        calendar: Calendar
    ) -> String? {
        guard let start = point.windowStart, let end = point.windowEnd else { return nil }
        return PhoneStatusFormat.dateTime(start, calendar: calendar)
            + "–" + PhoneStatusFormat.dateTime(end, calendar: calendar)
    }

    private static func dynamicBaselineCoverageDetails(_ point: PhoneDynamicBaselinePoint) -> [String] {
        let days = point.coverageDaySpan > 0
            ? "\(point.effectiveDayCount)/\(point.coverageDaySpan) 天"
            : "\(point.effectiveDayCount) 天"
        return [
            "有效日：" + days,
            "格数：" + String(point.cellCount) + " 格",
            "覆盖：" + PhoneStatusFormat.percent(point.coverage),
        ]
    }

    private static func dynamicBaselineFailureText(_ point: PhoneDynamicBaselinePoint) -> String {
        let names = point.failures.map(\.displayName)
        return names.isEmpty ? "中位数不可用" : names.joined(separator: "、")
    }
}

/// 一条动态基线图例；details 中每项单独成行，title 单独与线型标记对齐。
struct PhoneDynamicBaselineLegendLine: Equatable, Identifiable {
    let lookback: BaselineLookback
    let title: String
    let details: [String]

    var id: BaselineLookback { lookback }
    var accessibilityText: String { ([title] + details).joined(separator: "，") }
}

/// 011q-12：整张图共享的所选时刻只出现一次，随后逐条显示 7/30/90 天基线的独立说明。
struct PhoneDynamicBaselineLegendContent: Equatable {
    enum State: Equatable { case unavailable, noSelection, loading, results }

    let state: State
    let selectedAtLine: String?
    let lines: [PhoneDynamicBaselineLegendLine]
    let message: String?

    var accessibilityText: String {
        var pieces: [String] = []
        if let selectedAtLine { pieces.append(selectedAtLine) }
        if let message { pieces.append(message) }
        pieces.append(contentsOf: lines.map(\.accessibilityText))
        let text = pieces.joined(separator: "；")
        guard !text.isEmpty else { return "" }
        return text.hasSuffix("。") ? text : text + "。"
    }
}
/// 011q-5：同一快照按心率、SDNN 分组；两组共用 −100 / 0 / +100 刻度，零点居中。
struct PhoneScoreComparisonGroups: View {
    let report: DeviationScoreAssessment
    let calendar: Calendar
    var isHistorical: Bool = false

    private var usesShortTerm: Bool { report.policy.usesShortTermChangeScoring }

    private var axisHint: String {
        if usesShortTerm {
            return "共用方向刻度 −100 / 0 / +100，零点居中。偏低向左并加负号，偏高向右并加正号；条长按短期分或基础周期分 ÷ 100 占半轴；实际加分单独列出，不计入条长。方向不代表好坏，SDNN 不反转，异向不抵消。"
        }
        return "共用方向刻度 −100 / 0 / +100，零点居中。偏低向左并加负号，偏高向右并加正号；条长按周期分 ÷ 100 占半轴。方向不代表好坏，SDNN 不反转，异向不抵消。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(axisHint)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("status.comparison.axisHint")
            HStack(spacing: 0) {
                Text("−100").frame(maxWidth: .infinity, alignment: .leading)
                Text("0").frame(maxWidth: .infinity, alignment: .center)
                Text("+100").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("共用方向评分刻度：−100、0、+100，零点居中")
            .accessibilityIdentifier("status.comparison.axis")
            ForEach(PhoneStatusScorePresentation.scoreMetrics, id: \.self) { metric in
                VStack(alignment: .leading, spacing: 5) {
                    Text(metric.displayName)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("status.comparison.group.\(metric.rawValue)")
                    if let result = report.metricResult(for: metric) {
                        Text(PhoneStatusScorePresentation.groupReadingText(result, calendar: calendar, isHistorical: isHistorical))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("status.comparison.groupHeader.\(metric.rawValue)")
                        if usesShortTerm {
                            PhoneShortTermDirectionRow(metric: metric, result: result, isHistorical: isHistorical)
                        }
                        ForEach(report.policy.effectiveScoringLookbacks, id: \.self) { lookback in
                            PhoneScoreDirectionRow(metric: metric, result: result, lookback: lookback, isHistorical: isHistorical)
                        }
                    } else {
                        Text(usesShortTerm
                            ? "\(metric.displayName) 未建立 7 天与 30 天基础评分；短期变化也需有效基础评分，不填零、不借用其他周期。"
                            : "\(metric.displayName) 未建立三周期评分；不填零，也不借用其他周期。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

private struct PhoneShortTermDirectionRow: View {
    let metric: BaselineMetric
    let result: DeviationScoreMetricResult
    var isHistorical: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("短期变化")
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(PhoneStatusScorePresentation.shortTermResultText(metricResult: result))
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PhoneScoreDirectionBar(fraction: PhoneStatusScorePresentation.barFraction(
                score: result.shortTerm?.shortTermScore,
                direction: result.shortTerm?.direction
            ))
            .frame(height: 12)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((isHistorical ? "历史旧快照，非当前结论 · " : "") + PhoneStatusScorePresentation.shortTermRowAccessibilityText(metric: metric, metricResult: result))
        .accessibilityIdentifier("status.comparison.row.\(metric.rawValue).shortTerm")
    }
}

private struct PhoneScoreDirectionRow: View {
    let metric: BaselineMetric
    let result: DeviationScoreMetricResult
    let lookback: BaselineLookback
    var isHistorical: Bool = false
    private var period: DeviationScorePeriod? { result.period(lookback) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(PhoneStatusFormat.scoreLookbackName(lookback))
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(PhoneStatusScorePresentation.periodResultText(period, metricResult: result))
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PhoneScoreDirectionBar(fraction: PhoneStatusScorePresentation.barFraction(period))
                .frame(height: 12)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((isHistorical ? "历史旧快照，非当前结论 · " : "") + metric.displayName + " · " + PhoneStatusScorePresentation.rowAccessibilityText(lookback: lookback, period: period, metricResult: result))
        .accessibilityIdentifier("status.comparison.row.\(metric.rawValue).\(lookback.rawValue)")
    }
}

private struct PhoneScoreDirectionBar: View {
    let fraction: Double?

    var body: some View {
        Canvas { context, size in
            let mid = size.width / 2
            let lineY = size.height / 2
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: lineY))
            axis.addLine(to: CGPoint(x: size.width, y: lineY))
            context.stroke(axis, with: .color(.secondary.opacity(0.55)), lineWidth: 1)
            var center = Path()
            center.move(to: CGPoint(x: mid, y: 1))
            center.addLine(to: CGPoint(x: mid, y: size.height - 1))
            context.stroke(center, with: .color(.secondary.opacity(0.55)), lineWidth: 1)
            guard let fraction, fraction != 0 else { return }
            let half = size.width / 2
            let barWidth = max(1, half * CGFloat(abs(fraction)))
            let originX = fraction < 0 ? mid - barWidth : mid
            let rect = CGRect(x: originX, y: 2, width: barWidth, height: size.height - 4)
            context.fill(Path(roundedRect: rect, cornerRadius: min(3, barWidth / 2)), with: .color(.accentColor.opacity(0.75)))
        }
    }
}
