import Foundation

/// 011f-4：Watch 两个页面的固定顺序；默认只读状态，Debug 保留采集与诊断。
public enum WatchPage: Int, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case statusOverview = 0
    case diagnostics = 1

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .statusOverview: return "状态"
        case .diagnostics: return "Debug"
        }
    }

    public var systemImage: String {
        switch self {
        case .statusOverview: return "waveform.path.ecg"
        case .diagnostics: return "ladybug"
        }
    }
}

/// Complication 只能处于这些状态之一。它没有“待评”字段或参数：
/// 待评、通知角标和待办数量在结构上不可能改变表盘。
public enum WatchComplicationState: String, Codable, Hashable, Sendable {
    case similar
    case mildDeviation
    case obviousDeviation
    case dataExpired
    case baselineInsufficient
    case notSynced
    case noValue

    public var displayName: String {
        switch self {
        case .similar: return "与平时相近"
        case .mildDeviation: return "轻微偏离"
        case .obviousDeviation: return "明显偏离"
        case .dataExpired: return "数据过期"
        case .baselineInsufficient: return "基线不足"
        case .notSynced: return "尚未同步"
        case .noValue: return "—"
        }
    }
}

/// 表盘呈现的全部内容。不含任何待评、提醒、数量或待办文案。
public struct WatchComplicationContent: Codable, Equatable, Hashable, Sendable {
    public let state: WatchComplicationState
    public let direction: BaselineDirection?
    /// 011r-5 起的综合判定方向（含「方向不一致」）。旧快照没有这个字段；
    /// 此时保留原 direction 兼容行为，不能把未知方向猜成居中。
    public let scoreDirection: DeviationScoreDirection?

    public init(
        state: WatchComplicationState,
        direction: BaselineDirection? = nil,
        scoreDirection: DeviationScoreDirection? = nil
    ) {
        self.state = state
        self.direction = direction
        self.scoreDirection = scoreDirection
    }

    public static let noValue = WatchComplicationContent(state: .noValue)
    public static let dataExpired = WatchComplicationContent(state: .dataExpired)
    public static let baselineInsufficient = WatchComplicationContent(state: .baselineInsufficient)
    public static let notSynced = WatchComplicationContent(state: .notSynced)

    /// 三档文字里可读出的方向。011r-5 的综合方向优先，旧 scoreDirection 缺失时
    /// 沿用原 BaselineDirection 行为。居中不附方向；无方向不猜测高低。
    private var applicableDirectionText: String? {
        if let scoreDirection {
            return scoreDirection == .centered ? nil : scoreDirection.displayName
        }
        guard state == .mildDeviation || state == .obviousDeviation,
              let direction, direction != .within else { return nil }
        return direction.displayName
    }

    /// 对外的三档文字和方向。没有方向时只显示占位/过期/基线不足文案。
    /// 相近档也保留手机同快照给出的综合方向（如「方向不一致」），不再一律省略。
    public var displayText: String {
        switch state {
        case .similar, .mildDeviation, .obviousDeviation:
            if let applicableDirectionText {
                return "\(state.displayName)（\(applicableDirectionText)）"
            }
            return state.displayName
        case .dataExpired:
            return WatchComplicationState.dataExpired.displayName
        case .baselineInsufficient:
            return WatchComplicationState.baselineInsufficient.displayName
        case .notSynced:
            return WatchComplicationState.notSynced.displayName
        case .noValue:
            return "—"
        }
    }

    /// 单行 rectangular 使用的紧凑文案：只保留三档 + 方向。
    public var compactText: String {
        switch state {
        case .similar, .mildDeviation, .obviousDeviation:
            if let applicableDirectionText {
                return "\(state.displayName) \(applicableDirectionText)"
            }
            return state.displayName
        case .dataExpired, .baselineInsufficient, .notSynced, .noValue:
            return displayText
        }
    }

    /// 011f-3：照片表盘 accessoryInline 用简洁对称符号编码档位与方向（取代点阵）。
    /// 相近绿 ●；轻微偏高黄 ▲、偏低黄 ▼；明显偏高红 ▲▲、偏低红 ▼▼。
    /// 双三角等大、不加箭头或文字。无明确方向时不得猜高低，沿用档位色并显示
    /// 「轻微」/「明显」兜底（最终文案待产品确认）；系统统一着色时仍凭形状和数量
    /// 读出档位与方向。过期 ○、基线不足 —、尚未同步短文案、无值 —；后两种横线
    /// 可见字形相同，由 accessibilityText 与手表 App 的完整说明区分。其余表盘家族不变。
    public var inlineDisplayText: String {
        switch state {
        case .similar:
            return "●"
        case .mildDeviation, .obviousDeviation:
            switch direction {
            case .higher:
                return state == .mildDeviation ? "▲" : "▲▲"
            case .lower:
                return state == .mildDeviation ? "▼" : "▼▼"
            case .within, .none:
                return state == .mildDeviation ? "轻微" : "明显"
            }
        case .dataExpired:
            return "○"
        case .baselineInsufficient:
            return "—"
        case .notSynced:
            return "尚未同步"
        case .noValue:
            return "—"
        }
    }

    /// accessoryInline 三档的语义色；无判定状态不着色。颜色只作辅助，
    /// 系统统一着色覆盖颜色时，inlineDisplayText 的形状和数量仍是区档依据。
    public var inlineTint: WatchInlineTint? {
        switch state {
        case .similar: return .green
        case .mildDeviation: return .yellow
        case .obviousDeviation: return .red
        case .dataExpired, .baselineInsufficient, .notSynced, .noValue: return nil
        }
    }

    /// 圆形表盘使用的显式分行文案（011f DEF-011-027）。
    /// 圆形槽位很窄，依赖单行自动缩字会把「轻微偏离」截成「轻微…」；
    /// 这里在不丢字的前提下主动把状态名称分成两字一行，并在第二行后放方向。
    /// 仅影响圆形视觉排版；对外的 displayText / accessibilityText 与同步模型不变。
    public var circularDisplayText: String {
        let stateText: String
        switch state {
        case .similar: stateText = "与平时\n相近"
        case .mildDeviation: stateText = "轻微\n偏离"
        case .obviousDeviation: stateText = "明显\n偏离"
        case .dataExpired: return "数据\n过期"
        case .baselineInsufficient: return "基线\n不足"
        case .notSynced: return "尚未\n同步"
        case .noValue: return "—"
        }
        if let applicableDirectionText {
            return stateText + "\n" + applicableDirectionText
        }
        return stateText
    }

    /// 圆形视觉逐行的输入；与 circularDisplayText 同源，Widget 不再把一个含换行的
    /// Text 交给表盘文字模板（真机上会被压成单行并截断）。
    public var circularDisplayLines: [String] {
        circularDisplayText.components(separatedBy: "\n")
    }

    public var accessibilityText: String {
        switch state {
        case .similar, .mildDeviation, .obviousDeviation:
            if let applicableDirectionText {
                return "\(state.displayName)，\(applicableDirectionText)"
            }
            return state.displayName
        case .dataExpired:
            return "数据过期"
        case .baselineInsufficient:
            return "基线不足"
        case .notSynced:
            return "尚未同步"
        case .noValue:
            return "暂无有效值"
        }
    }

    public var symbolName: String {
        switch state {
        case .similar: return "equal.circle.fill"
        case .mildDeviation, .obviousDeviation:
            // 非 inline 的图标必须与同一张快照的文字方向一致。综合方向为
            // mixed 时不能借用旧 band 的单一高／低速箭头，改用中性的提醒图标。
            if let scoreDirection {
                switch scoreDirection {
                case .higher: return "arrow.up.circle.fill"
                case .lower: return "arrow.down.circle.fill"
                case .mixed, .centered: return "exclamationmark.circle.fill"
                }
            }
            // 旧快照没有综合方向时才回退到旧 band 方向。
            switch direction {
            case .higher: return "arrow.up.circle.fill"
            case .lower: return "arrow.down.circle.fill"
            case .within, .none: return "exclamationmark.circle.fill"
            }
        case .dataExpired: return "clock.badge.exclamationmark"
        case .baselineInsufficient: return "chart.bar"
        case .notSynced: return "iphone"
        case .noValue: return "circle.dashed"
        }
    }

    public var isThreeTier: Bool {
        state == .similar || state == .mildDeviation || state == .obviousDeviation
    }
}

/// 011f-3 accessoryInline 三档的语义色，仅用于辅助识别；形状/数量仍独立编码档位与方向。
public enum WatchInlineTint: String, Codable, Hashable, Sendable {
    case green
    case yellow
    case red
}

/// 只保存 resolver 需要的字段，刻意不放待评、通知数量或未读数。
public struct WatchComplicationSnapshot: Codable, Equatable, Hashable, Sendable {
    public let capturedAt: Date
    public let status: DeviationStatus
    public let band: BaselineBand?
    public let abstentionReason: DeviationAbstentionReason?
    public let latestHeartRateSampledAt: Date?
    /// 011s：联合判定最新参与证据的采样时间；旧快照缺失时回退到心率样本时间。
    public let latestEvidenceSampledAt: Date?
    /// 011f-4 / DEF-011-030：手机综合判定的方向。旧快照缺失时按旧文案行为保留。
    public let scoreDirection: DeviationScoreDirection?

    public init(
        capturedAt: Date,
        status: DeviationStatus,
        band: BaselineBand?,
        abstentionReason: DeviationAbstentionReason? = nil,
        latestHeartRateSampledAt: Date?,
        latestEvidenceSampledAt: Date? = nil,
        scoreDirection: DeviationScoreDirection? = nil
    ) {
        self.capturedAt = capturedAt
        self.status = status
        self.band = band
        self.abstentionReason = abstentionReason
        self.latestHeartRateSampledAt = latestHeartRateSampledAt
        self.latestEvidenceSampledAt = latestEvidenceSampledAt
        self.scoreDirection = scoreDirection
    }

    public init(assessment: DeviationAssessment) {
        let metricLatest = assessment.heartRateMetricResult?.latestSampledAt
        self.init(
            capturedAt: assessment.asOf,
            status: assessment.status,
            band: assessment.band,
            abstentionReason: assessment.abstentionReason,
            latestHeartRateSampledAt: assessment.latestHeartRateSampledAt ?? metricLatest,
            latestEvidenceSampledAt: assessment.latestEvidenceSampledAt,
            scoreDirection: assessment.scoreReport?.direction
        )
    }

    /// 011s：无心率但有 HRV 的三档不能被误判为过期；旧快照回退到原心率字段。
    public var freshnessReferenceAt: Date? {
        latestEvidenceSampledAt ?? latestHeartRateSampledAt
    }
}

/// 表盘取值的唯一入口：先判基线不足，再判新鲜度，最后输出三档和方向。
/// 011q 起按采样时间计龄：年龄恰好 4 小时仍新鲜，超过 4 小时即过期，不使用未来数据。
public enum WatchComplicationResolver {
    public static let freshnessWindowSeconds: TimeInterval = DeviationPolicy.candidateV1.acuteFreshnessSeconds

    public static func content(
        snapshot: WatchComplicationSnapshot?,
        now: Date,
        freshnessWindowSeconds: TimeInterval = freshnessWindowSeconds
    ) -> WatchComplicationContent {
        guard let snapshot else { return .notSynced }

        if snapshot.status == .abstained,
           snapshot.abstentionReason == .insufficientHeartRateBaseline
            || snapshot.abstentionReason == .insufficientAcuteBaseline {
            return .baselineInsufficient
        }

        if let latest = snapshot.freshnessReferenceAt,
           now.timeIntervalSince(latest) > freshnessWindowSeconds {
            return .dataExpired
        }

        if snapshot.status == .abstained {
            return .noValue
        }

        if let latest = snapshot.freshnessReferenceAt, latest > now {
            return .noValue
        }

        switch snapshot.status {
        case .abstained:
            return .noValue
        case .similar, .mildDeviation, .obviousDeviation:
            // 三档必须带方向；残缺快照失败关闭为无值，不能偷偷沿用旧三档。
            guard let band = snapshot.band else { return .noValue }
            let state: WatchComplicationState
            switch snapshot.status {
            case .similar: state = .similar
            case .mildDeviation: state = .mildDeviation
            case .obviousDeviation: state = .obviousDeviation
            case .abstained: return .noValue
            }
            return WatchComplicationContent(
                state: state,
                direction: band.direction,
                scoreDirection: snapshot.scoreDirection
            )
        }
    }
}

public struct WatchComplicationTimelineEntry: Codable, Equatable, Sendable {
    public let date: Date
    public let content: WatchComplicationContent

    public init(date: Date, content: WatchComplicationContent) {
        self.date = date
        self.content = content
    }
}

public struct WatchComplicationTimelinePlan: Codable, Equatable, Sendable {
    public let entries: [WatchComplicationTimelineEntry]
    public let nextRefreshAt: Date

    public init(entries: [WatchComplicationTimelineEntry], nextRefreshAt: Date) {
        self.entries = entries
        self.nextRefreshAt = nextRefreshAt
    }
}

public enum WatchComplicationTimelineBuilder {
    /// 候选刷新间隔，仅用于没有更早过期条目时的兜底重载。
    public static let fallbackRefreshSeconds: TimeInterval = 15 * 60

    public static func plan(
        snapshot: WatchComplicationSnapshot?,
        now: Date,
        freshnessWindowSeconds: TimeInterval = WatchComplicationResolver.freshnessWindowSeconds,
        fallbackRefreshSeconds: TimeInterval = fallbackRefreshSeconds
    ) -> WatchComplicationTimelinePlan {
        let current = WatchComplicationResolver.content(
            snapshot: snapshot,
            now: now,
            freshnessWindowSeconds: freshnessWindowSeconds
        )
        let currentEntry = WatchComplicationTimelineEntry(date: now, content: current)

        if current.isThreeTier, let latest = snapshot?.freshnessReferenceAt {
            let expiry = latest.addingTimeInterval(freshnessWindowSeconds)
            if expiry > now {
                return WatchComplicationTimelinePlan(
                    entries: [currentEntry, WatchComplicationTimelineEntry(date: expiry, content: .dataExpired)],
                    nextRefreshAt: expiry.addingTimeInterval(1)
                )
            }
        }

        return WatchComplicationTimelinePlan(
            entries: [currentEntry],
            nextRefreshAt: now.addingTimeInterval(fallbackRefreshSeconds)
        )
    }
}
