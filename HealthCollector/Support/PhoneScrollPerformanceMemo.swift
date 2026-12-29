import Foundation
import HealthSyncCore
import SwiftData
import SwiftUI

// 011q-20：视图 body 会随选点/滑杆/任何 @State 变化重算。这里缓存“只由数据决定”的
// 只读投影：键逐项覆盖输入，不用数组引用或随机哈希单独作正确性依据。
// 同键复用数组，输入一变键就不同，下一次读取重新构造，不保留跨版本旧数据。

/// 011q-20：状态页只展示 6 小时或最多一个自然日的历史。SwiftData 查询用近 48 小时的
/// 粗窗口先筛掉更早的 7 天补算行；具体 6h/全天窗口与 asOf 仍由合并键和各视图过滤器约束。
enum PhoneStatusHistoryQueryWindow {
    static let lookbackSeconds: TimeInterval = 48 * 60 * 60
    static let lookaheadSeconds: TimeInterval = 24 * 60 * 60
}

struct PhoneStatusHistoryTimelineMemoKey: Equatable {
    let windowStart: Date
    let windowEnd: Date
    let asOf: Date
    let policyVersion: String
    let isFixture: Bool
    let fixtureVariant: String
    let isDemo: Bool
    let ruleFingerprint: String
    let realtime: [PhoneStatusHistoryRealtimePoint]
    let backfillCount: Int
    let backfillDigest: Int
}

/// 仅对当前窗口内的补算行求摘要；先摘要素材，命中时不解码 payload，未命中才按需解码。
struct PhoneStatusHistoryBackfillMemoSignature: Equatable {
    let count: Int
    let digest: Int

    init(rows: [PhoneStatusHistoryBackfillEntity], isDemo: Bool, ruleFingerprint: String, windowStart: Date, windowEnd: Date) {
        var hasher = Hasher()
        var count = 0
        for row in rows where row.isDemo == isDemo && row.ruleFingerprint == ruleFingerprint
            && row.targetAt >= windowStart && row.targetAt <= windowEnd {
            count += 1
            hasher.combine(row.recordKey)
            hasher.combine(row.targetAt)
            hasher.combine(row.computedAt)
            hasher.combine(row.statusRaw)
            hasher.combine(row.policyVersion)
            hasher.combine(row.ruleFingerprint)
            hasher.combine(row.inputFingerprint)
            hasher.combine(row.sourceRaw)
            hasher.combine(row.payload)
        }
        self.count = count
        self.digest = hasher.finalize()
    }
}

/// 主线程 View 独占的懒缓存。不是全局缓存：生命周期与这一个状态页相同。
final class PhoneStatusHistoryTimelineMemo {
    private var lastKey: PhoneStatusHistoryTimelineMemoKey?
    private var lastPoints: [PhoneStatusTimelinePoint] = []
    private(set) var buildCount = 0
    private(set) var hitCount = 0

    func wouldHit(_ key: PhoneStatusHistoryTimelineMemoKey) -> Bool { key == lastKey }

    func points(for key: PhoneStatusHistoryTimelineMemoKey, build: () -> [PhoneStatusTimelinePoint]) -> [PhoneStatusTimelinePoint] {
        if key == lastKey {
            hitCount += 1
            return lastPoints
        }
        let next = build()
        buildCount += 1
        lastKey = key
        lastPoints = next
        return next
    }

    func reset() {
        lastKey = nil
        lastPoints = []
    }
}

// 011q-20：图表静态层（基线、采样路径与点）只随显示状态、画布尺寸变化。
// 选点/拖动只会改变游标与高亮点，不应每帧重建全部路径。
struct PhoneMetricChartStaticKey: Equatable {
    let dataIdentity: UUID
    let width: CGFloat
    let height: CGFloat
    let windowStart: Date
    let windowEnd: Date
    let bucketCount: Int
    let pointCount: Int
    let segmentCount: Int
}

struct PhoneMetricChartStaticBaseline {
    let lookback: BaselineLookback
    let path: Path
}

struct PhoneMetricChartStaticSamples {
    let path: Path
    let dotCenters: [CGPoint]
}

struct PhoneMetricChartStaticDrawing {
    let scale: PhoneMetricChartScale
    let baselines: [PhoneMetricChartStaticBaseline]
    let sampleSegments: [PhoneMetricChartStaticSamples]
}

final class PhoneMetricChartStaticCache {
    private var lastKey: PhoneMetricChartStaticKey?
    private var lastValue: PhoneMetricChartStaticDrawing?
    private(set) var buildCount = 0
    private(set) var hitCount = 0

    func value(for key: PhoneMetricChartStaticKey, build: () -> PhoneMetricChartStaticDrawing) -> PhoneMetricChartStaticDrawing {
        if key == lastKey, let lastValue {
            hitCount += 1
            return lastValue
        }
        let next = build()
        buildCount += 1
        lastKey = key
        lastValue = next
        return next
    }
}

struct PhoneHistoryChartStaticKey: Equatable {
    let dataIdentity: UUID
    let width: CGFloat
    let height: CGFloat
    let windowStart: Date
    let windowEnd: Date
    let pointCount: Int
}

struct PhoneHistoryChartStaticDot {
    let asOf: Date
    let x: CGFloat
    let y: CGFloat
    let status: DeviationStatus
}

struct PhoneHistoryChartStaticLink {
    let from: CGPoint
    let to: CGPoint
    let status: DeviationStatus
}

struct PhoneHistoryChartStaticDrawing {
    let dots: [PhoneHistoryChartStaticDot]
    let links: [PhoneHistoryChartStaticLink]
    let validCount: Int
    let abstainedCount: Int
    let latestStatus: DeviationStatus?
    let latestAsOf: Date?
}

struct PhoneHistoryChartSummaryKey: Equatable {
    let dataIdentity: UUID
    let windowStart: Date
    let windowEnd: Date
    let pointCount: Int
}

struct PhoneHistoryChartSummary {
    let validCount: Int
    let abstainedCount: Int
    let latestStatus: DeviationStatus?
    let latestAsOf: Date?
}

final class PhoneHistoryChartStaticCache {
    private var lastKey: PhoneHistoryChartStaticKey?
    private var lastValue: PhoneHistoryChartStaticDrawing?
    private var lastSummaryKey: PhoneHistoryChartSummaryKey?
    private var lastSummary: PhoneHistoryChartSummary?
    private(set) var buildCount = 0
    private(set) var hitCount = 0
    private(set) var summaryBuildCount = 0

    func value(for key: PhoneHistoryChartStaticKey, build: () -> PhoneHistoryChartStaticDrawing) -> PhoneHistoryChartStaticDrawing {
        if key == lastKey, let lastValue {
            hitCount += 1
            return lastValue
        }
        let next = build()
        buildCount += 1
        lastKey = key
        lastValue = next
        return next
    }

    /// 011q-20：accessibilityLabel 在每次 body 求值都要读摘要；不再逐次过滤排序整列历史点。
    func summary(
        for key: PhoneHistoryChartSummaryKey,
        build: () -> PhoneHistoryChartSummary
    ) -> PhoneHistoryChartSummary {
        if key == lastSummaryKey, let lastSummary { return lastSummary }
        let next = build()
        summaryBuildCount += 1
        lastSummaryKey = key
        lastSummary = next
        return next
    }
}

/// 011q-20：共享时间线静态层只随数据版本、范围与画布尺寸改变。
/// 选点只重画游标与选中样式；覆盖斜线/点阵和偏离条路径都来自这份缓存。
struct PhoneSharedTimelineStaticKey: Equatable {
    let dataIdentity: UUID
    let width: CGFloat
    let height: CGFloat
    let windowStart: Date
    let windowEnd: Date
    let deviationIDs: [String]
    let coverageCount: Int
    let coverageDomainStart: Date
}

struct PhoneSharedTimelineStaticLabel {
    let text: String
    let point: CGPoint
}

struct PhoneSharedTimelineStaticDeviation {
    let id: String
    let isInstant: Bool
    let fromX: CGFloat
    let toX: CGFloat
    let fillPath: Path
}

struct PhoneSharedTimelineStaticDrawing {
    let coverageBackground: Path
    let missingHatch: Path
    let insufficientEvidenceDots: Path
    let uncomputedLines: Path
    let coverageLabels: [PhoneSharedTimelineStaticLabel]
    let deviations: [PhoneSharedTimelineStaticDeviation]
    let deviationLabels: [PhoneSharedTimelineStaticLabel]
    let axisPath: Path
    let axisLabels: [PhoneSharedTimelineStaticLabel]
}

final class PhoneSharedTimelineStaticCache {
    private var lastKey: PhoneSharedTimelineStaticKey?
    private var lastValue: PhoneSharedTimelineStaticDrawing?
    private(set) var buildCount = 0
    private(set) var hitCount = 0

    func value(
        for key: PhoneSharedTimelineStaticKey,
        build: () -> PhoneSharedTimelineStaticDrawing
    ) -> PhoneSharedTimelineStaticDrawing {
        if key == lastKey, let lastValue {
            hitCount += 1
            return lastValue
        }
        let next = build()
        buildCount += 1
        lastKey = key
        lastValue = next
        return next
    }
}

struct SubjectiveRatingListMemoKey: Equatable {
    let isDemo: Bool
    let ratingCount: Int
    let ratingDigest: Int
    let sleepCount: Int
    let sleepDigest: Int
    let ratingLimit: Int
    let sleepLimit: Int

    init(
        ratings: [SubjectiveRatingEntity], sleepAnswers: [SubjectiveSleepAnswerEntity], isDemo: Bool,
        ratingLimit: Int = .max, sleepLimit: Int = .max
    ) {
        var ratingHasher = Hasher()
        var ratingCount = 0
        for row in ratings where row.isDemo == isDemo {
            ratingCount += 1
            ratingHasher.combine(row.ratingID)
            ratingHasher.combine(row.createdAt)
            ratingHasher.combine(row.updatedAt)
            ratingHasher.combine(row.occurredAt)
            ratingHasher.combine(row.psychologicalStressRaw)
            ratingHasher.combine(row.physicalFatigueRaw)
            ratingHasher.combine(row.mentalFatigueRaw)
            ratingHasher.combine(row.sourceRaw)
            ratingHasher.combine(row.contextRaw)
            ratingHasher.combine(row.stateRaw)
            ratingHasher.combine(row.revision)
            ratingHasher.combine(row.payloadJSON)
        }
        var sleepHasher = Hasher()
        var sleepCount = 0
        for row in sleepAnswers where row.isDemo == isDemo {
            sleepCount += 1
            sleepHasher.combine(row.answerID)
            sleepHasher.combine(row.promptID)
            sleepHasher.combine(row.contextRaw)
            sleepHasher.combine(row.sourceRaw)
            sleepHasher.combine(row.sourceDeviceID)
            sleepHasher.combine(row.reminderAt)
            sleepHasher.combine(row.originalReminderAt)
            sleepHasher.combine(row.promptEventID)
            sleepHasher.combine(row.promptIntentID)
            sleepHasher.combine(row.answeredAt)
            sleepHasher.combine(row.payloadJSON)
        }
        self.isDemo = isDemo
        self.ratingCount = ratingCount
        self.ratingDigest = ratingHasher.finalize()
        self.sleepCount = sleepCount
        self.sleepDigest = sleepHasher.finalize()
        self.ratingLimit = ratingLimit
        self.sleepLimit = sleepLimit
    }
}

struct SubjectiveRatingListSnapshot {
    let records: [SubjectiveRatingRecord]
    let sleepAnswers: [SubjectiveSleepAnswer]
    let ratingTotal: Int
    let sleepTotal: Int

    init(
        records: [SubjectiveRatingRecord], sleepAnswers: [SubjectiveSleepAnswer],
        ratingTotal: Int? = nil, sleepTotal: Int? = nil
    ) {
        self.records = records
        self.sleepAnswers = sleepAnswers
        self.ratingTotal = ratingTotal ?? records.count
        self.sleepTotal = sleepTotal ?? sleepAnswers.count
    }
}

/// 011q-20：大库先按实体排序键排序，只为当前页解码；总数来自全部过滤后的行，
/// 排序与旧解码后排序一致（latestOccurredAt = occurredAt ?? createdAt，再按 createdAt 倒序）。
enum SubjectiveRatingListPageBuilder {
    static let pageSize = 25

    static func snapshot(
        ratings: [SubjectiveRatingEntity], sleepAnswers: [SubjectiveSleepAnswerEntity],
        isDemo: Bool, ratingLimit: Int = Int.max, sleepLimit: Int = Int.max
    ) -> SubjectiveRatingListSnapshot {
        let sortedRatings = ratings.filter { $0.isDemo == isDemo }.sorted { lhs, rhs in
            let lhsDate = lhs.occurredAt ?? lhs.createdAt
            let rhsDate = rhs.occurredAt ?? rhs.createdAt
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.createdAt > rhs.createdAt
        }
        let sortedSleep = sleepAnswers.filter { $0.isDemo == isDemo }
            .sorted { $0.answeredAt > $1.answeredAt }
        return SubjectiveRatingListSnapshot(
            records: sortedRatings.prefix(max(0, ratingLimit)).compactMap { try? $0.decodeRecord() },
            sleepAnswers: sortedSleep.prefix(max(0, sleepLimit)).compactMap { try? $0.decodeAnswer() },
            ratingTotal: sortedRatings.count, sleepTotal: sortedSleep.count
        )
    }
}

final class SubjectiveRatingListMemo {
    private var lastKey: SubjectiveRatingListMemoKey?
    private var lastSnapshot = SubjectiveRatingListSnapshot(records: [], sleepAnswers: [])
    private(set) var buildCount = 0
    private(set) var hitCount = 0

    func wouldHit(_ key: SubjectiveRatingListMemoKey) -> Bool { key == lastKey }

    func snapshot(for key: SubjectiveRatingListMemoKey, build: () -> SubjectiveRatingListSnapshot) -> SubjectiveRatingListSnapshot {
        if key == lastKey {
            hitCount += 1
            return lastSnapshot
        }
        let next = build()
        buildCount += 1
        lastKey = key
        lastSnapshot = next
        return next
    }

    func reset() {
        lastKey = nil
        lastSnapshot = SubjectiveRatingListSnapshot(records: [], sleepAnswers: [])
    }
}
