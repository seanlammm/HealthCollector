import Foundation

/// DEF-011-001：双端提醒的轮次账本。
/// 一个提醒轮次由 NotificationIntent.id 标识；不同轮次各自保留，不能跨轮互相完成。
/// 原始提交保留评分、来源与用户提交时间；到达时间只作审计，不参与有效值排序。
public enum DeviceRoundOutcome: String, Codable, Equatable, Sendable {
    case open
    case resolved
    case pendingProductDecision
}

public struct DeviceRoundDelivery: Codable, Equatable, Hashable, Sendable {
    public let roundID: String
    public let eventID: String?
    public let device: NotificationDevice
    public let deliveredAt: Date
    public let dedupeKey: String

    public init(intent: NotificationIntent, device: NotificationDevice, deliveredAt: Date) {
        self.roundID = intent.id
        self.eventID = intent.eventID
        self.device = device
        self.deliveredAt = deliveredAt
        self.dedupeKey = intent.dedupeKey
    }
}

public struct DeviceRatingSubmission: Codable, Equatable, Hashable, Sendable {
    public let eventID: String
    public let roundID: String
    public let ratingID: UUID
    public let ratingLevel: SubjectiveRatingLevel
    public let device: NotificationDevice
    public let submittedAt: Date
    public let receivedAt: Date

    public init(eventID: String, roundID: String, ratingID: UUID, ratingLevel: SubjectiveRatingLevel, device: NotificationDevice, submittedAt: Date, receivedAt: Date) {
        self.eventID = eventID
        self.roundID = roundID
        self.ratingID = ratingID
        self.ratingLevel = ratingLevel
        self.device = device
        self.submittedAt = submittedAt
        self.receivedAt = receivedAt
    }
}

public struct DeviceRoundResolution: Codable, Equatable, Hashable, Sendable {
    public let eventID: String
    public let roundID: String
    public let outcome: DeviceRoundOutcome
    public let conflict: Bool
    public let submissions: [DeviceRatingSubmission]
    public let effectiveRatingID: UUID?
    public let effectiveRatingLevel: SubjectiveRatingLevel?

    public var countsTowardStatistics: Bool { outcome == .resolved }
}

/// DEF-011-001：另一端已经完成/跳过/结束的轮次也要停止本端提醒，但不产生统计评分。
public enum DeviceRoundClosureReason: String, Codable, Equatable, Hashable, Sendable {
    case rated
    case skipped
    case sleepingAtReminder
    case motionConfirmed
    case ended
    case expired
    case retracted
}

public struct DeviceRoundClosure: Codable, Equatable, Hashable, Sendable {
    public let roundID: String
    public let eventID: String
    public let device: NotificationDevice
    public let closedAt: Date
    public let reason: DeviceRoundClosureReason

    public init(roundID: String, eventID: String, device: NotificationDevice, closedAt: Date, reason: DeviceRoundClosureReason) {
        self.roundID = roundID
        self.eventID = eventID
        self.device = device
        self.closedAt = closedAt
        self.reason = reason
    }
}

public struct DeviceNotificationRoundLedger: Codable, Equatable, Sendable {
    public private(set) var deliveries: [DeviceRoundDelivery] = []
    public private(set) var submissions: [DeviceRatingSubmission] = []
    public private(set) var closures: [DeviceRoundClosure] = []

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case deliveries, submissions, closures
    }

    // 旧状态没有 closures 字段时仍可读取；恢复旧账本不能丢投递与评分原记录。
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deliveries = try values.decodeIfPresent([DeviceRoundDelivery].self, forKey: .deliveries) ?? []
        submissions = try values.decodeIfPresent([DeviceRatingSubmission].self, forKey: .submissions) ?? []
        closures = try values.decodeIfPresent([DeviceRoundClosure].self, forKey: .closures) ?? []
    }

    private static func deliveryIdentity(_ delivery: DeviceRoundDelivery) -> String {
        delivery.device.rawValue + "|" + delivery.roundID + "|" + delivery.dedupeKey
    }

    public func isRoundCompleted(_ roundID: String) -> Bool {
        submissions.contains { $0.roundID == roundID } || isRoundClosed(roundID)
    }

    public func isRoundClosed(_ roundID: String) -> Bool {
        closures.contains { $0.roundID == roundID }
    }

    public func hasDelivered(_ roundID: String, on device: NotificationDevice) -> Bool {
        deliveries.contains { $0.roundID == roundID && $0.device == device }
    }

    public func isEventCompleted(_ eventID: String) -> Bool {
        submissions.contains { $0.eventID == eventID }
    }

    /// 只关闭已经生成的轮次；评分后的新追问是新的 intent，仍可正常送达。
    @discardableResult
    public mutating func close(
        roundIDs: [String], eventID: String, device: NotificationDevice,
        reason: DeviceRoundClosureReason, at closedAt: Date
    ) -> Bool {
        var changed = false
        for roundID in roundIDs where !closures.contains(where: { $0.roundID == roundID }) {
            closures.append(DeviceRoundClosure(
                roundID: roundID, eventID: eventID, device: device, closedAt: closedAt, reason: reason
            ))
            changed = true
        }
        return changed
    }

    /// 已投递过（含另一端同步来的投递）的轮次不再投递；离线各自投递的结果合并后两笔都保留。
    @discardableResult
    public mutating func recordDelivery(
        _ intent: NotificationIntent,
        on device: NotificationDevice,
        at deliveredAt: Date
    ) -> DeviceDeliveryDecision {
        if isRoundCompleted(intent.id) { return .cancelledBecauseEventCompleted }
        if deliveries.contains(where: { $0.roundID == intent.id && $0.device == device }) {
            return .duplicateOnSameDevice
        }
        deliveries.append(DeviceRoundDelivery(intent: intent, device: device, deliveredAt: deliveredAt))
        return .accepted
    }

    /// 同 ratingID 重复回传不新增。跨端两份不同评分都保留，并按 submittedAt 解析。
    @discardableResult
    public mutating func recordSubmission(
        eventID: String,
        roundID: String,
        ratingID: UUID,
        ratingLevel: SubjectiveRatingLevel,
        device: NotificationDevice,
        submittedAt: Date,
        receivedAt: Date
    ) -> Bool {
        guard !submissions.contains(where: { $0.ratingID == ratingID }) else { return false }
        submissions.append(DeviceRatingSubmission(
            eventID: eventID, roundID: roundID, ratingID: ratingID, ratingLevel: ratingLevel,
            device: device, submittedAt: submittedAt, receivedAt: receivedAt
        ))
        return true
    }

    /// 没有提交的轮次也返回 open，便于 UI 与路由查询。
    public func resolution(eventID: String, roundID: String) -> DeviceRoundResolution {
        let mine = submissions.filter { $0.roundID == roundID }
        let allLevels = Set(mine.map(\.ratingLevel))
        guard let latestAt = mine.map(\.submittedAt).max() else {
            return DeviceRoundResolution(
                eventID: eventID, roundID: roundID, outcome: .open, conflict: false,
                submissions: [], effectiveRatingID: nil, effectiveRatingLevel: nil
            )
        }
        let latest = mine.filter { $0.submittedAt == latestAt }
        let latestLevels = Set(latest.map(\.ratingLevel))
        if latestLevels.count > 1 {
            return DeviceRoundResolution(
                eventID: eventID, roundID: roundID, outcome: .pendingProductDecision,
                conflict: true, submissions: mine, effectiveRatingID: nil, effectiveRatingLevel: nil
            )
        }
        let winner = latest.sorted { $0.ratingID.uuidString < $1.ratingID.uuidString }.first
        return DeviceRoundResolution(
            eventID: eventID, roundID: roundID, outcome: .resolved,
            conflict: allLevels.count > 1, submissions: mine,
            effectiveRatingID: winner?.ratingID, effectiveRatingLevel: winner?.ratingLevel
        )
    }

    public func resolution(forRoundID roundID: String) -> DeviceRoundResolution? {
        guard let sample = submissions.first(where: { $0.roundID == roundID }) else { return nil }
        return resolution(eventID: sample.eventID, roundID: roundID)
    }

    /// 同一事件按轮次分别解析；每一轮最多贡献一次统计值。
    public func resolutions(forEventID eventID: String) -> [DeviceRoundResolution] {
        var seen: [String] = []
        for item in submissions where item.eventID == eventID && !seen.contains(item.roundID) {
            seen.append(item.roundID)
        }
        return seen.map { resolution(eventID: eventID, roundID: $0) }
    }

    /// 幂等合并另一端的账本快照：只做并集，不按到达顺序替换用户提交值。
    @discardableResult
    public mutating func merge(_ other: DeviceNotificationRoundLedger) -> Bool {
        let deliveryBefore = deliveries.count
        let submissionBefore = submissions.count
        let closureBefore = closures.count
        let knownDeliveries = Set(deliveries.map(Self.deliveryIdentity))
        let knownSubmissions = Set(submissions.map(\.ratingID))
        for delivery in other.deliveries where !knownDeliveries.contains(Self.deliveryIdentity(delivery)) {
            deliveries.append(delivery)
        }
        for submission in other.submissions where !knownSubmissions.contains(submission.ratingID) {
            submissions.append(submission)
        }
        let knownClosures = Set(closures.map(\.roundID))
        for closure in other.closures where !knownClosures.contains(closure.roundID) {
            closures.append(closure)
        }
        return deliveries.count != deliveryBefore || submissions.count != submissionBefore
            || closures.count != closureBefore
    }
}

/// 同一提醒轮次在两端各留原始记录，但统计与每日回顾只取该轮的有效值。
/// 未进入账本的评分（主动自评、睡前/每日回顾等）原样保留；已解析的冲突只计最后一笔；
/// 提交时间并列且评分不同则等待产品确认，不猜测设备优先，也不把冲突轮计入统计。
public struct DeviceRoundRatingSelection: Equatable, Sendable {
    public let countedRatings: [SubjectiveRatingRecord]
    public let conflictResolutions: [DeviceRoundResolution]
    public let pendingResolutions: [DeviceRoundResolution]
}

public extension DeviceNotificationRoundLedger {
    func ratingSelection(from ratings: [SubjectiveRatingRecord]) -> DeviceRoundRatingSelection {
        var recordsByID: [UUID: SubjectiveRatingRecord] = [:]
        for record in ratings where recordsByID[record.id] == nil { recordsByID[record.id] = record }
        let roundIDs = Set(submissions.filter { recordsByID[$0.ratingID] != nil }.map(\.roundID))
        var excludedIDs = Set<UUID>()
        var conflicts: [DeviceRoundResolution] = []
        for roundID in roundIDs.sorted() {
            guard let resolution = resolution(forRoundID: roundID) else { continue }
            let presentIDs = resolution.submissions.map(\.ratingID).filter { recordsByID[$0] != nil }
            guard !presentIDs.isEmpty else { continue }
            if resolution.outcome == .resolved, let effectiveID = resolution.effectiveRatingID,
               presentIDs.contains(effectiveID) {
                excludedIDs.formUnion(presentIDs.filter { $0 != effectiveID })
            } else {
                excludedIDs.formUnion(presentIDs)
            }
            if resolution.conflict { conflicts.append(resolution) }
        }
        let orderedConflicts = conflicts.sorted {
            let lhs = $0.submissions.map(\.submittedAt).min() ?? .distantPast
            let rhs = $1.submissions.map(\.submittedAt).min() ?? .distantPast
            if lhs != rhs { return lhs < rhs }
            return $0.roundID < $1.roundID
        }
        return DeviceRoundRatingSelection(
            countedRatings: ratings.filter { !excludedIDs.contains($0.id) },
            conflictResolutions: orderedConflicts,
            pendingResolutions: orderedConflicts.filter { $0.outcome == .pendingProductDecision }
        )
    }
}

/// 两端之间同步提醒与评分的最小消息。ledger 可作为幂等快照整体合并，重连重发不会重复入账。
public struct DeviceNotificationSyncMessage: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public enum Kind: String, Codable, Equatable, Sendable {
        case prompt
        case rating
        case ledger
    }

    public let schemaVersion: Int
    public let messageID: UUID
    public let sender: NotificationDevice
    public let sentAt: Date
    public let kind: Kind
    public let intent: NotificationIntent?
    public let eventID: String?
    public let roundID: String?
    public let ratingID: UUID?
    public let ratingLevel: SubjectiveRatingLevel?
    public let submittedAt: Date?
    public let ledger: DeviceNotificationRoundLedger?

    public init(
        messageID: UUID = UUID(),
        sender: NotificationDevice,
        sentAt: Date,
        kind: Kind,
        intent: NotificationIntent? = nil,
        eventID: String? = nil,
        roundID: String? = nil,
        ratingID: UUID? = nil,
        ratingLevel: SubjectiveRatingLevel? = nil,
        submittedAt: Date? = nil,
        ledger: DeviceNotificationRoundLedger? = nil,
        schemaVersion: Int = DeviceNotificationSyncMessage.schemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.messageID = messageID
        self.sender = sender
        self.sentAt = sentAt
        self.kind = kind
        self.intent = intent
        self.eventID = eventID
        self.roundID = roundID
        self.ratingID = ratingID
        self.ratingLevel = ratingLevel
        self.submittedAt = submittedAt
        self.ledger = ledger
    }

    public var isValid: Bool {
        guard schemaVersion == Self.schemaVersion else { return false }
        switch kind {
        case .prompt: return intent?.eventID != nil
        case .rating: return eventID != nil && roundID != nil && ratingID != nil && ratingLevel != nil && submittedAt != nil
        case .ledger: return ledger != nil
        }
    }
}

/// 设备状态路由的纯决策，真机检测与系统提交在 App 侧。
public enum DeviceNotificationRoute: String, Equatable, Sendable {
    case phoneCard
    case phoneSystem
    case watch
    case bothWhileDisconnected
}

public struct DeviceNotificationAvailability: Equatable, Sendable {
    public let phoneInForeground: Bool
    public let watchAvailable: Bool
    public let watchReachable: Bool

    public init(phoneInForeground: Bool, watchAvailable: Bool, watchReachable: Bool) {
        self.phoneInForeground = phoneInForeground
        self.watchAvailable = watchAvailable
        self.watchReachable = watchReachable
    }
}

public enum DeviceNotificationRouter {
    /// 前台应用用卡片；锁屏/后台时，可到达的已配对手表优先；手表不可用回手机；
    /// 手表可用但两端互不可达时允许双端各自提醒防漏。
    public static func route(_ availability: DeviceNotificationAvailability) -> DeviceNotificationRoute {
        if availability.phoneInForeground { return .phoneCard }
        guard availability.watchAvailable else { return .phoneSystem }
        return availability.watchReachable ? .watch : .bothWhileDisconnected
    }
}
