import Foundation

/// 011q-14：历史状态自动补算（只读研究/回看语义）。
///
/// 补算点永远回答的是「在目标时点 `targetAt` 当时，仅凭那一刻之前已经可见的数据会得到什么判定」。
/// 它既不覆写实时记录，也不产生当前状态、提醒、待评或实时成功率。
/// 计算复用 `DeviationScoreEngine.Prepared`（按 asOf 升序推进），评分门槛、运动/睡眠/生病排除与 4 小时新鲜度
/// 全部沿用现有引擎；本文件只负责：整 5 分钟目标网格、输入可见性指纹、缓存复用、取消/分批与只读合并。
public struct PhoneStatusBackfillPoint: Codable, Equatable, Sendable, Identifiable {
    /// 目标时点（整 5 分钟，钟面时间对齐）。
    public let targetAt: Date
    /// 实际计算完成的时刻（不是目标时点，也不是被补算的历史时间）。
    public let computedAt: Date
    public let statusRaw: String
    public let abstentionReasonRaw: String?
    public let score: Double?
    public let bandRaw: String?
    public let policyVersion: String
    public let ruleFingerprint: String
    public let inputFingerprint: String
    /// 参与该次判定的样本数（仅该时点可见的合格样本）。
    public let evidenceCount: Int
    /// 该时点可见的最新证据采样时间；缺测时为 nil。
    public let latestEvidenceAt: Date?

    public var id: String {
        "backfill-\(HealthSyncDate.milliseconds(from: targetAt))"
    }

    public var status: DeviationStatus {
        DeviationStatus(rawValue: statusRaw) ?? .abstained
    }

    public var abstentionReason: DeviationAbstentionReason? {
        abstentionReasonRaw.flatMap(DeviationAbstentionReason.init(rawValue:))
    }

    public var band: DeviationScoreBand? {
        bandRaw.flatMap(DeviationScoreBand.init(rawValue:))
    }

    public init(
        targetAt: Date,
        computedAt: Date,
        statusRaw: String,
        abstentionReasonRaw: String?,
        score: Double?,
        bandRaw: String?,
        policyVersion: String,
        ruleFingerprint: String,
        inputFingerprint: String,
        evidenceCount: Int,
        latestEvidenceAt: Date?
    ) {
        self.targetAt = targetAt
        self.computedAt = computedAt
        self.statusRaw = statusRaw
        self.abstentionReasonRaw = abstentionReasonRaw
        self.score = score
        self.bandRaw = bandRaw
        self.policyVersion = policyVersion
        self.ruleFingerprint = ruleFingerprint
        self.inputFingerprint = inputFingerprint
        self.evidenceCount = evidenceCount
        self.latestEvidenceAt = latestEvidenceAt
    }
}

/// 已持久化的补算缓存条目：只比较输入/规则指纹，不把旧的显示结果当作新输入。
public struct PhoneStatusBackfillCachedPoint: Equatable, Sendable {
    public let targetAt: Date
    public let inputFingerprint: String
    public let ruleFingerprint: String
    public init(targetAt: Date, inputFingerprint: String, ruleFingerprint: String) {
        self.targetAt = targetAt
        self.inputFingerprint = inputFingerprint
        self.ruleFingerprint = ruleFingerprint
    }
}

/// 一次补算的结果。`points` 只含新算/输入变化的点（需要写回）；未受影响的点保持原样。
public struct PhoneStatusBackfillRunResult: Equatable, Sendable {
    public let points: [PhoneStatusBackfillPoint]
    /// 本次扫描到的目标时点总数。
    public let scannedTargetCount: Int
    /// 指纹未变而直接复用的点数。
    public let reusedCount: Int
    /// 被取消（或达到批上限）时，下一个尚未处理的目标；nil 表示范围内全部处理完。
    public let nextTarget: Date?
    public let cancelled: Bool

    public var hasMore: Bool { nextTarget != nil }

    public init(points: [PhoneStatusBackfillPoint], scannedTargetCount: Int, reusedCount: Int, nextTarget: Date?, cancelled: Bool) {
        self.points = points
        self.scannedTargetCount = scannedTargetCount
        self.reusedCount = reusedCount
        self.nextTarget = nextTarget
        self.cancelled = cancelled
    }
}

public struct PhoneStatusBackfillEngine: Sendable {
    public static let strideSeconds: TimeInterval = 300
    public static let engineVersion = "history-backfill-v1"
    public static let defaultRuleFingerprint = "\(DeviationScorePolicy.current.policyVersion)|\(engineVersion)|stride=300"

    public init() {}

    /// 不晚于 `date` 的最近整 5 分钟（保持同一时区的钟面刻度；秒与纳秒归零）。
    public static func alignedTarget(atOrBefore date: Date, calendar: Calendar) -> Date {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let minute = components.minute ?? 0
        var floored = DateComponents()
        floored.year = components.year
        floored.month = components.month
        floored.day = components.day
        floored.hour = components.hour
        floored.minute = minute - (minute % 5)
        floored.second = 0
        floored.nanosecond = 0
        return calendar.date(from: floored) ?? date
    }

    /// 不早于 `date` 的最近整 5 分钟。
    public static func alignedTarget(atOrAfter date: Date, calendar: Calendar) -> Date {
        let floor = alignedTarget(atOrBefore: date, calendar: calendar)
        if floor >= date { return floor }
        return calendar.date(byAdding: .second, value: 300, to: floor) ?? floor.addingTimeInterval(300)
    }

    /// `[windowStart, windowEnd]` 内的整 5 分钟目标网格（升序）。
    public static func targets(
        windowStart: Date,
        windowEnd: Date,
        calendar: Calendar,
        strideSeconds: TimeInterval = 300
    ) -> [Date] {
        guard strideSeconds > 0, windowEnd >= windowStart else { return [] }
        var result: [Date] = []
        var cursor = alignedTarget(atOrAfter: windowStart, calendar: calendar)
        while cursor <= windowEnd {
            result.append(cursor)
            guard let next = calendar.date(byAdding: .second, value: Int(strideSeconds), to: cursor) else { break }
            guard next > cursor else { break }
            cursor = next
        }
        return result
    }

    /// 稳定（跨进程一致）的 64 位 FNV-1a 滚动摘要；Swift.Hasher 每次启动随机，不能持久化比较。
    private struct RollingDigest {
        private var hash: UInt64 = 1_469_598_103_934_665_603
        private static let prime: UInt64 = 1_099_511_628_211

        mutating func combine(_ token: String) {
            for byte in token.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* Self.prime
            }
            // 分隔符：避免相邻 token 拼接歧义。
            hash ^= 0xFF
            hash = hash &* Self.prime
        }

        var hex: String { String(format: "%016llx", hash) }
    }

    /// 历史补算重建的是「该时点已采得的数据在当时会得出什么」，不是「当时手机已收到哪些包」。
    /// 只按采样/结束时间决定历史可见性；迟到同步的包仍可补齐它已覆盖的过去时点，
    /// 而采样结束晚于目标的未来读数在目标时点绝不可见。把 arrivalAt 规范为采样结束时刻，
    /// 让复用引擎的可见性、基线和指纹一致使用这一历史语义，单纯晚到不改变历史输入。
    static func historicallyAvailable(_ observation: BaselineObservation) -> BaselineObservation {
        let availableAt = max(observation.sampledAt, observation.sampleEndedAt)
        return BaselineObservation(
            id: observation.id,
            metric: observation.metric,
            value: observation.value,
            unit: observation.unit,
            sampledAt: observation.sampledAt,
            sampleEndedAt: observation.sampleEndedAt,
            arrivalAt: availableAt,
            source: observation.source,
            activity: observation.activity,
            quality: observation.quality,
            qualityIssues: observation.qualityIssues
        )
    }

    private func observationToken(_ observation: BaselineObservation) -> String {
        if let data = try? HealthSyncJSON.encode(observation),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        // 编码不应失败；退化为字段拼写仍保持确定。
        return [
            observation.id, observation.metric.rawValue, String(observation.value.bitPattern), observation.unit,
            String(observation.sampledAt.timeIntervalSince1970),
            String(observation.sampleEndedAt.timeIntervalSince1970),
            String(observation.arrivalAt.timeIntervalSince1970),
            observation.quality.rawValue
        ].joined(separator: "~")
    }

    private func exclusionToken(_ interval: BaselineExcludedInterval) -> String {
        if let data = try? HealthSyncJSON.encode(interval),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return [
            interval.id, interval.kind.rawValue,
            String(interval.start.timeIntervalSince1970),
            String(interval.end.timeIntervalSince1970),
            String(interval.confirmedAt.timeIntervalSince1970)
        ].joined(separator: "~")
    }

    /// 只读补算主入口。
    /// - observations / exclusions：可传全量；样本只看 `max(sampledAt, sampleEndedAt) <= targetAt`，
    ///   迟到到达但已在目标时点前采完的样本照常进入该目标的指纹与评分（arrivalAt 不推迟历史生效），
    ///   采样结束晚于目标的未来读数绝不参与；排除看 `max(confirmedAt, start) <= targetAt`。
    /// - existing：已持久化补算点的指纹；指纹与规则均相同才复用，否则重算并返回新点。
    /// - batchLimit：本次最多**新算**多少个目标（复用不计）；剩余从 `nextTarget` 续算。
    /// - shouldCancel：每算一个点前检查；取消时已算出的点保留在返回值里，并给出 `nextTarget`。
    public func run(
        observations: [BaselineObservation],
        exclusions: [BaselineExcludedInterval] = [],
        windowStart: Date,
        windowEnd: Date,
        calendar: Calendar = Calendar(identifier: .gregorian),
        computedAt: Date = Date(),
        existing: [PhoneStatusBackfillCachedPoint] = [],
        ruleFingerprint: String = PhoneStatusBackfillEngine.defaultRuleFingerprint,
        batchLimit: Int? = nil,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) -> PhoneStatusBackfillRunResult {
        let effectiveEnd = min(windowEnd, computedAt)
        let grid = Self.targets(windowStart: windowStart, windowEnd: effectiveEnd, calendar: calendar)
        guard !grid.isEmpty else {
            return PhoneStatusBackfillRunResult(points: [], scannedTargetCount: 0, reusedCount: 0, nextTarget: nil, cancelled: false)
        }
        let stride = max(1, Self.strideSeconds)

        let historicalObservations = observations.map(Self.historicallyAvailable)
        var observationEntries: [(visibleAt: Date, token: String)] = historicalObservations.map {
            (max($0.sampledAt, $0.sampleEndedAt), observationToken($0))
        }
        observationEntries.sort {
            if $0.visibleAt != $1.visibleAt { return $0.visibleAt < $1.visibleAt }
            return $0.token < $1.token
        }
        var exclusionEntries: [(activatesAt: Date, token: String)] = exclusions.map {
            (max($0.confirmedAt, $0.start), exclusionToken($0))
        }
        exclusionEntries.sort {
            if $0.activatesAt != $1.activatesAt { return $0.activatesAt < $1.activatesAt }
            return $0.token < $1.token
        }
        var existingByTarget: [Int64: PhoneStatusBackfillCachedPoint] = [:]
        for cached in existing where cached.ruleFingerprint == ruleFingerprint {
            existingByTarget[HealthSyncDate.milliseconds(from: cached.targetAt)] = cached
        }

        var observationDigest = RollingDigest()
        var exclusionDigest = RollingDigest()
        var observationIndex = 0
        var exclusionIndex = 0
        var prepared: DeviationScoreEngine.Prepared? = nil
        let policy = DeviationScorePolicy.current
        let timeZoneIdentifier = calendar.timeZone.identifier

        var points: [PhoneStatusBackfillPoint] = []
        var reused = 0
        var nextTarget: Date? = nil
        var cancelled = false
        let limit = batchLimit.map { max(0, $0) }

        for target in grid {
            while observationIndex < observationEntries.count,
                  observationEntries[observationIndex].visibleAt <= target {
                observationDigest.combine(observationEntries[observationIndex].token)
                observationIndex += 1
            }
            while exclusionIndex < exclusionEntries.count,
                  exclusionEntries[exclusionIndex].activatesAt <= target {
                exclusionDigest.combine(exclusionEntries[exclusionIndex].token)
                exclusionIndex += 1
            }
            let fingerprintSeed = [
                ruleFingerprint, timeZoneIdentifier, String(Int64(stride)),
                String(HealthSyncDate.milliseconds(from: target)),
                observationDigest.hex, exclusionDigest.hex
            ].joined(separator: "|")
            let fingerprint = HealthSyncJSON.sha256Hex(Data(fingerprintSeed.utf8))
            let targetMs = HealthSyncDate.milliseconds(from: target)
            if let cached = existingByTarget[targetMs], cached.inputFingerprint == fingerprint {
                reused += 1
                continue
            }
            if let limit, points.count >= limit {
                nextTarget = target
                break
            }
            if shouldCancel() {
                nextTarget = target
                cancelled = true
                break
            }
            if prepared == nil {
                prepared = DeviationScoreEngine.Prepared(
                    observations: historicalObservations,
                    calendar: calendar,
                    confirmedExclusions: exclusions,
                    policy: policy
                )
            }
            guard var engine = prepared else {
                nextTarget = target
                break
            }
            let report = engine.assess(asOf: target)
            prepared = engine
            let legacy = DeviationDetector.assessment(from: report, evaluationAsOf: target)
            let latestEvidence = report.metricResults.compactMap { $0.isFresh ? $0.latestSampledAt : nil }.max()
            points.append(PhoneStatusBackfillPoint(
                targetAt: target,
                computedAt: computedAt,
                statusRaw: legacy.status.rawValue,
                abstentionReasonRaw: legacy.abstentionReason?.rawValue,
                score: report.score,
                bandRaw: report.band?.rawValue,
                policyVersion: report.policyVersion,
                ruleFingerprint: ruleFingerprint,
                inputFingerprint: fingerprint,
                evidenceCount: report.participantSampleIDs.count,
                latestEvidenceAt: latestEvidence
            ))
        }

        return PhoneStatusBackfillRunResult(
            points: points,
            scannedTargetCount: grid.count,
            reusedCount: reused,
            nextTarget: nextTarget,
            cancelled: cancelled
        )
    }
}

// MARK: - 只读合并（同刻实时优先）

/// 实时评估历史的最小只读投影（来源仍是 `PhoneStatusHistoryEntity` 中 source=realtime 的原始记录）。
public struct PhoneStatusHistoryRealtimePoint: Equatable, Sendable {
    public let asOf: Date
    public let statusRaw: String
    public let recordKey: String
    public let recordedAt: Date
    /// 实时记录实际完成评估/计算并落库的时刻（来源 q10 的 evaluatedAt/completedAt）；旧记录可为空。
    public let computedAt: Date?
    public init(asOf: Date, statusRaw: String, recordKey: String, recordedAt: Date, computedAt: Date? = nil) {
        self.asOf = asOf
        self.statusRaw = statusRaw
        self.recordKey = recordKey
        self.recordedAt = recordedAt
        self.computedAt = computedAt
    }
}

public struct PhoneStatusTimelinePoint: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        case realtime = "realtime"
        case backfill = "history_backfill"
    }

    public let asOf: Date
    public let statusRaw: String
    public let source: Source
    /// 仅补算来源有点；实时来源保留原始记录键与记录时刻。
    public let backfill: PhoneStatusBackfillPoint?
    public let realtimeRecordKey: String?
    public let recordedAt: Date?
    /// 实时优先而被隐藏的同刻补算结果（用于追溯，不参与绘图）。
    public let supersededBackfill: PhoneStatusBackfillPoint?
    /// 实时来源的实际计算时刻（只读投影，用于追溯）。
    public let realtimeComputedAt: Date?

    public var status: DeviationStatus { DeviationStatus(rawValue: statusRaw) ?? .abstained }

    public init(
        asOf: Date, statusRaw: String, source: Source,
        backfill: PhoneStatusBackfillPoint? = nil,
        realtimeRecordKey: String? = nil,
        recordedAt: Date? = nil,
        supersededBackfill: PhoneStatusBackfillPoint? = nil,
        realtimeComputedAt: Date? = nil
    ) {
        self.asOf = asOf
        self.statusRaw = statusRaw
        self.source = source
        self.backfill = backfill
        self.realtimeRecordKey = realtimeRecordKey
        self.recordedAt = recordedAt
        self.supersededBackfill = supersededBackfill
        self.realtimeComputedAt = realtimeComputedAt
    }
}

public enum PhoneStatusHistoryTimeline {
    /// 合并规则：
    /// - 实时点保留其原始秒，永远不被移动、不被改写；
    /// - 与某个补算目标同刻（毫秒相同）的实时点优先，该补算点只作为 `supersededBackfill` 追溯；
    /// - 其它补算点按整 5 分钟目标时点显示；其它实时点按原始时刻追加；
    /// - 严禁为缺口生成连线、插值或邻近沿用：本函数只返回已存在（或已补算）的点。
    public static func merge(
        backfill: [PhoneStatusBackfillPoint],
        realtime: [PhoneStatusHistoryRealtimePoint]
    ) -> [PhoneStatusTimelinePoint] {
        func key(_ date: Date) -> Int64 { HealthSyncDate.milliseconds(from: date) }
        // 同一毫秒若有多个实时记录，保留记录时间最新的一条（纯只读，不改写任何实时行）。
        var realtimeByMs: [Int64: PhoneStatusHistoryRealtimePoint] = [:]
        for point in realtime {
            let ms = key(point.asOf)
            if let existing = realtimeByMs[ms] {
                if point.recordedAt >= existing.recordedAt { realtimeByMs[ms] = point }
            } else {
                realtimeByMs[ms] = point
            }
        }
        var merged: [PhoneStatusTimelinePoint] = []
        var consumedRealtime: Set<Int64> = []
        for point in backfill {
            let ms = key(point.targetAt)
            if let live = realtimeByMs[ms] {
                consumedRealtime.insert(ms)
                merged.append(PhoneStatusTimelinePoint(
                    asOf: live.asOf, statusRaw: live.statusRaw, source: .realtime,
                    realtimeRecordKey: live.recordKey, recordedAt: live.recordedAt,
                    supersededBackfill: point, realtimeComputedAt: live.computedAt
                ))
            } else {
                merged.append(PhoneStatusTimelinePoint(
                    asOf: point.targetAt, statusRaw: point.statusRaw, source: .backfill,
                    backfill: point, recordedAt: point.computedAt
                ))
            }
        }
        for live in realtimeByMs.values where !consumedRealtime.contains(key(live.asOf)) {
            merged.append(PhoneStatusTimelinePoint(
                asOf: live.asOf, statusRaw: live.statusRaw, source: .realtime,
                realtimeRecordKey: live.recordKey, recordedAt: live.recordedAt,
                realtimeComputedAt: live.computedAt
            ))
        }
        return merged.sorted {
            if $0.asOf != $1.asOf { return $0.asOf < $1.asOf }
            if $0.source != $1.source { return $0.source == .realtime }
            return ($0.realtimeRecordKey ?? "") < ($1.realtimeRecordKey ?? "")
        }
    }
}

/// 011q-16：历史趋势图只连接相邻的有效判定。
/// `status` 取线段终点：同状态水平连接、跨状态变色，不产生新的判定时点。
public struct PhoneStatusTrendSegment: Equatable, Sendable {
    public let from: PhoneStatusTimelinePoint
    public let to: PhoneStatusTimelinePoint
    public var status: DeviationStatus { to.status }

    public init(from: PhoneStatusTimelinePoint, to: PhoneStatusTimelinePoint) {
        self.from = from
        self.to = to
    }
}

public enum PhoneStatusHistoryTrend {
    /// 只读补算按整 5 分钟落格；间隔超过一格即不得跨缺口连线。
    public static let maximumAdjacentGap: TimeInterval = 330

    /// 排序、去重口径沿用 `PhoneStatusHistoryTimeline.merge`；返回出现在图中的有效点（不含证据不足）。
    public static func validPoints(in points: [PhoneStatusTimelinePoint]) -> [PhoneStatusTimelinePoint] {
        points.filter { $0.status != .abstained }.sorted(by: ordered)
    }

    /// 仅连接相邻有效点：证据不足（包括旧原始值）、缺测（超过一格）、零间隔异常都断开。
    /// 证据不足点会主动清空前一个有效点，不能先过滤掉它再跨过去连线。
    public static func segments(in points: [PhoneStatusTimelinePoint]) -> [PhoneStatusTrendSegment] {
        var result: [PhoneStatusTrendSegment] = []
        var previous: PhoneStatusTimelinePoint?
        let sorted = points.sorted(by: ordered)
        var index = 0
        while index < sorted.count {
            let timestamp = HealthSyncDate.milliseconds(from: sorted[index].asOf)
            var sameTimestamp: [PhoneStatusTimelinePoint] = []
            while index < sorted.count,
                  HealthSyncDate.milliseconds(from: sorted[index].asOf) == timestamp {
                sameTimestamp.append(sorted[index])
                index += 1
            }
            // 同一时刻只要还有证据不足记录，该时刻整组断线；不能因排序把有效同刻点接上前段。
            guard !sameTimestamp.contains(where: { $0.status == .abstained }),
                  let point = sameTimestamp.first else {
                previous = nil
                continue
            }
            if let previous {
                let previousTimestamp = HealthSyncDate.milliseconds(from: previous.asOf)
                let gapMilliseconds = timestamp - previousTimestamp
                if gapMilliseconds > 0,
                   gapMilliseconds <= Int64(maximumAdjacentGap * 1000) {
                    result.append(PhoneStatusTrendSegment(from: previous, to: point))
                }
            }
            previous = point
        }
        return result
    }

    private static func ordered(_ lhs: PhoneStatusTimelinePoint, _ rhs: PhoneStatusTimelinePoint) -> Bool {
        if lhs.asOf != rhs.asOf { return lhs.asOf < rhs.asOf }
        if lhs.source != rhs.source { return lhs.source == .realtime }
        return (lhs.realtimeRecordKey ?? "") < (rhs.realtimeRecordKey ?? "")
    }
}
