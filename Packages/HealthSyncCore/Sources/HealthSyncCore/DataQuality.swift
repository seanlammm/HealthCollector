import Foundation

/// 011a 只覆蓋即時生理訊號的四個指標，避免把日級、情境或衍生分數混入同一個新鮮度窗口。
public enum DataQualityMetric: String, Codable, CaseIterable, Hashable, Sendable {
    case heartRate
    case hrvSDNN
    case hrvRMSSD
    case respiratoryRate

    /// 與 HealthKitTypeCatalog 中的 HKQuantityTypeIdentifier 原始字串一致。
    public var typeIdentifier: String {
        switch self {
        case .heartRate: return "HKQuantityTypeIdentifierHeartRate"
        case .hrvSDNN: return "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"
        case .hrvRMSSD: return "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"
        case .respiratoryRate: return "HKQuantityTypeIdentifierRespiratoryRate"
        }
    }

    public init?(typeIdentifier: String) {
        guard let metric = Self.allCases.first(where: { $0.typeIdentifier == typeIdentifier }) else {
            return nil
        }
        self = metric
    }

    public var displayName: String {
        switch self {
        case .heartRate: return "心率"
        case .hrvSDNN: return "心率變異性 SDNN"
        case .hrvRMSSD: return "心率變異性 RMSSD"
        case .respiratoryRate: return "呼吸頻率"
        }
    }

    public var canonicalUnit: String {
        switch self {
        case .heartRate, .respiratoryRate: return "count/min"
        case .hrvSDNN, .hrvRMSSD: return "ms"
        }
    }
}

/// 來源以 sourceKey 優先；沒有 sourceKey 時用 bundle identifier 與名稱的組合，避免同料來源互相覆蓋。
public struct DataQualitySource: Codable, Equatable, Hashable, Sendable {
    public var sourceKey: String?
    public var name: String?
    public var bundleIdentifier: String?
    public var deviceName: String?

    public init(
        sourceKey: String? = nil,
        name: String? = nil,
        bundleIdentifier: String? = nil,
        deviceName: String? = nil
    ) {
        self.sourceKey = sourceKey
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.deviceName = deviceName
    }

    public var identityKey: String {
        if let key = sourceKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            return "key:\(key)"
        }
        let bundle = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if bundle.isEmpty && label.isEmpty { return "unknown" }
        return "source:\(bundle)|\(label)"
    }

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        if let bundleIdentifier, !bundleIdentifier.isEmpty { return bundleIdentifier }
        return "未知來源"
    }
}

/// 011a 的輸入是一筆「當時可見」的觀測。arrivalAt 是 App 首次觀測（SampleEntity.observedAt），
/// 不是 HealthKit 的系統送達時間；取樣起點 startDate 用於 15 分鐘新鮮度邊界。
public struct DataQualitySample: Codable, Equatable, Sendable {
    public let id: String
    public let typeIdentifier: String
    public let startDate: Date
    public let endDate: Date
    public let value: Double?
    public let unit: String?
    public let arrivalAt: Date
    public let source: DataQualitySource
    public let payloadStatus: String

    public init(
        id: String,
        typeIdentifier: String,
        startDate: Date,
        endDate: Date,
        value: Double?,
        unit: String?,
        arrivalAt: Date,
        source: DataQualitySource = DataQualitySource(),
        payloadStatus: String = "complete"
    ) {
        self.id = id
        self.typeIdentifier = typeIdentifier
        self.startDate = startDate
        self.endDate = endDate
        self.value = value
        self.unit = unit
        self.arrivalAt = arrivalAt
        self.source = source
        self.payloadStatus = payloadStatus
    }

    public var metric: DataQualityMetric? {
        DataQualityMetric(typeIdentifier: typeIdentifier)
    }
}

public enum DataQualityIssue: String, Codable, Hashable, Sendable {
    case missing
    case expired
    /// 到達時間晚於樣本結束；知識性標記，不會阻斷仍在新鮮度窗口內的值。
    case lateArrival
    /// 同指標的到達順序與取樣順序相反；知識性標記。
    case outOfOrderArrival
    /// 同 id 同內容的重送只計一次，採用最早 arrivalAt。
    case duplicateSameContent
    /// 同 id 的不同內容不可二選一，結果不提供 value。
    case conflictingDuplicate
    /// 相近時間來自不同來源的值不一致，結果不提供 value。
    case sourceConflict
    case invalidValue
    case missingUnit
    case unsupportedUnit
    case invalidTimeRange
    case payloadNotComplete
    case negativeArrivalDelay
}

public enum DataQualityReadingState: String, Codable, Hashable, Sendable {
    case fresh
    case expired
    case missing
    case conflict
    case invalid
}

public struct DataQualityCandidate: Codable, Equatable, Sendable {
    public let sampleID: String
    public let value: Double?
    public let unit: String?
    public let sampledAt: Date
    public let sampleEndedAt: Date
    public let arrivalAt: Date
    public let source: DataQualitySource

    public init(
        sampleID: String,
        value: Double?,
        unit: String?,
        sampledAt: Date,
        sampleEndedAt: Date,
        arrivalAt: Date,
        source: DataQualitySource
    ) {
        self.sampleID = sampleID
        self.value = value
        self.unit = unit
        self.sampledAt = sampledAt
        self.sampleEndedAt = sampleEndedAt
        self.arrivalAt = arrivalAt
        self.source = source
    }
}

public struct DataQualityReading: Codable, Equatable, Sendable {
    public let metric: DataQualityMetric
    public let state: DataQualityReadingState
    public let value: Double?
    public let unit: String?
    public let sampledAt: Date?
    public let sampleEndedAt: Date?
    public let arrivalAt: Date?
    public let source: DataQualitySource?
    public let sampleID: String?
    public let ageSeconds: Double?
    public let issues: [DataQualityIssue]
    public let conflictingCandidates: [DataQualityCandidate]

    public var isFresh: Bool { state == .fresh }

    public var arrivalDelaySeconds: Double? {
        guard let sampledAt, let arrivalAt else { return nil }
        return arrivalAt.timeIntervalSince(sampledAt)
    }
}

public struct DataQualityEvaluation: Codable, Equatable, Sendable {
    public let asOf: Date
    public let readings: [DataQualityReading]

    public func reading(for metric: DataQualityMetric) -> DataQualityReading? {
        readings.first(where: { $0.metric == metric })
    }
}

/// 15 分鐘與 60 秒都是 011a 的候選預設，不宣稱臨床凍結；可由呼叫端傳入其他政策。
public struct DataQualityPolicy: Codable, Equatable, Sendable {
    public var freshnessWindowSeconds: TimeInterval
    public var sourceConflictWindowSeconds: TimeInterval

    public init(freshnessWindowSeconds: TimeInterval = 900, sourceConflictWindowSeconds: TimeInterval = 60) {
        self.freshnessWindowSeconds = freshnessWindowSeconds
        self.sourceConflictWindowSeconds = sourceConflictWindowSeconds
    }

    public static let candidateV1 = DataQualityPolicy()
}

public enum DataQualityEvaluator {
    /// 回放快照：只使用 endDate <= asOf 且 arrivalAt <= asOf 的觀測，再判斷重複、單位、
    /// 來源衝突與新鮮度。沒有可用值時不回退舊值，也不補零。
    public static func evaluate(
        samples: [DataQualitySample],
        asOf: Date,
        policy: DataQualityPolicy = .candidateV1
    ) -> DataQualityEvaluation {
        DataQualityEvaluation(
            asOf: asOf,
            readings: DataQualityMetric.allCases.map {
                evaluate(metric: $0, samples: samples, asOf: asOf, policy: policy)
            }
        )
    }

    public static func evaluate(
        metric: DataQualityMetric,
        samples: [DataQualitySample],
        asOf: Date,
        policy: DataQualityPolicy = .candidateV1
    ) -> DataQualityReading {
        let matching = samples.filter { $0.typeIdentifier == metric.typeIdentifier }
        let visible = matching.filter { $0.endDate <= asOf && $0.arrivalAt <= asOf }
        let grouped = Dictionary(grouping: visible, by: \.id)

        var usable: [DataQualitySample] = []
        var informational: [DataQualityIssue] = []
        var invalidIssues: [DataQualityIssue] = []
        var invalidCandidates: [DataQualitySample] = []
        var conflictCandidates: [DataQualityCandidate] = []
        var duplicateIDs = Set<String>()

        for id in grouped.keys.sorted() {
            let records = grouped[id] ?? []
            guard let first = records.first else { continue }

            let sameContent = records.allSatisfy { duplicateContentEquals($0, first) }
            if !sameContent {
                conflictCandidates.append(contentsOf: records.map(candidate))
                informational.append(.conflictingDuplicate)
                continue
            }

            let canonical = records.sorted(by: sampleComesBefore).first ?? first
            if records.count > 1 {
                informational.append(.duplicateSameContent)
                duplicateIDs.insert(id)
            }

            var candidateIssues: [DataQualityIssue] = []
            if canonical.endDate < canonical.startDate { candidateIssues.append(.invalidTimeRange) }
            guard let value = canonical.value, value.isFinite else {
                candidateIssues.append(.invalidValue)
                invalidIssues.append(contentsOf: candidateIssues)
                invalidCandidates.append(canonical)
                continue
            }
            let trimmedUnit = canonical.unit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedUnit.isEmpty {
                candidateIssues.append(.missingUnit)
            } else if normalizedUnit(trimmedUnit, for: metric) == nil {
                candidateIssues.append(.unsupportedUnit)
            }
            if canonical.payloadStatus != "complete" { candidateIssues.append(.payloadNotComplete) }
            if !candidateIssues.isEmpty {
                invalidIssues.append(contentsOf: candidateIssues)
                invalidCandidates.append(canonical)
                continue
            }
            usable.append(canonical)
        }

        if !conflictCandidates.isEmpty {
            let candidates = conflictCandidates.sorted(by: candidateComesBefore)
            let latest = candidates.last
            var issues = uniqueIssues(informational)
            if Set(candidates.map { $0.source.identityKey }).count > 1 { issues.append(.sourceConflict) }
            return DataQualityReading(
                metric: metric,
                state: .conflict,
                value: nil,
                unit: metric.canonicalUnit,
                sampledAt: latest?.sampledAt,
                sampleEndedAt: latest?.sampleEndedAt,
                arrivalAt: latest?.arrivalAt,
                source: nil,
                sampleID: nil,
                ageSeconds: latest.map { asOf.timeIntervalSince($0.sampledAt) },
                issues: uniqueIssues(issues),
                conflictingCandidates: candidates
            )
        }

        guard !usable.isEmpty else {
            if let latest = invalidCandidates.sorted(by: sampleComesBefore).last {
                return DataQualityReading(
                    metric: metric,
                    state: .invalid,
                    value: latest.value,
                    unit: latest.unit,
                    sampledAt: latest.startDate,
                    sampleEndedAt: latest.endDate,
                    arrivalAt: latest.arrivalAt,
                    source: latest.source,
                    sampleID: latest.id,
                    ageSeconds: asOf.timeIntervalSince(latest.startDate),
                    issues: uniqueIssues(informational + invalidIssues),
                    conflictingCandidates: []
                )
            }
            return DataQualityReading(
                metric: metric,
                state: .missing,
                value: nil,
                unit: nil,
                sampledAt: nil,
                sampleEndedAt: nil,
                arrivalAt: nil,
                source: nil,
                sampleID: nil,
                ageSeconds: nil,
                issues: uniqueIssues(informational + [.missing]),
                conflictingCandidates: []
            )
        }

        let latestStart = usable.map(\.startDate).max() ?? asOf
        let windowStart = latestStart.addingTimeInterval(-policy.sourceConflictWindowSeconds)
        let near = usable.filter { $0.startDate >= windowStart && $0.startDate <= latestStart }
        let bySource = Dictionary(grouping: near, by: { $0.source.identityKey })
        let latestBySource: [DataQualitySample] = bySource.keys.sorted().compactMap { key in
            bySource[key]?.sorted(by: sampleComesBefore).last
        }
        let distinctValues = Set(latestBySource.compactMap { $0.value?.bitPattern })

        if latestBySource.count > 1 && distinctValues.count > 1 {
            let candidates = latestBySource.map(candidate).sorted(by: candidateComesBefore)
            let latest = candidates.last
            return DataQualityReading(
                metric: metric,
                state: .conflict,
                value: nil,
                unit: metric.canonicalUnit,
                sampledAt: latest?.sampledAt,
                sampleEndedAt: latest?.sampleEndedAt,
                arrivalAt: latest?.arrivalAt,
                source: nil,
                sampleID: nil,
                ageSeconds: latest.map { asOf.timeIntervalSince($0.sampledAt) },
                issues: uniqueIssues(informational + invalidIssues + [.sourceConflict]),
                conflictingCandidates: candidates
            )
        }

        let chosen = usable.sorted(by: sampleComesBefore).last ?? usable[0]
        var issues = informational + invalidIssues
        if chosen.arrivalAt > chosen.endDate { issues.append(.lateArrival) }
        if chosen.arrivalAt < chosen.startDate { issues.append(.negativeArrivalDelay) }
        if duplicateIDs.contains(chosen.id) { issues.append(.duplicateSameContent) }
        if hasOutOfOrderArrival(usable) { issues.append(.outOfOrderArrival) }

        let age = asOf.timeIntervalSince(chosen.startDate)
        let state: DataQualityReadingState
        if age > policy.freshnessWindowSeconds {
            state = .expired
            issues.append(.expired)
        } else {
            state = .fresh
        }

        return DataQualityReading(
            metric: metric,
            state: state,
            value: chosen.value,
            unit: metric.canonicalUnit,
            sampledAt: chosen.startDate,
            sampleEndedAt: chosen.endDate,
            arrivalAt: chosen.arrivalAt,
            source: chosen.source,
            sampleID: chosen.id,
            ageSeconds: age,
            issues: uniqueIssues(issues),
            conflictingCandidates: []
        )
    }

    private static func duplicateContentEquals(_ a: DataQualitySample, _ b: DataQualitySample) -> Bool {
        guard a.typeIdentifier == b.typeIdentifier,
              a.startDate == b.startDate,
              a.endDate == b.endDate,
              a.value?.bitPattern == b.value?.bitPattern,
              normalizedUnit(a.unit ?? "", for: a.metric ?? .heartRate) == normalizedUnit(b.unit ?? "", for: b.metric ?? .heartRate),
              a.source == b.source,
              a.payloadStatus == b.payloadStatus else { return false }
        return true
    }

    private static func normalizedUnit(_ raw: String, for metric: DataQualityMetric) -> String? {
        let unit = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch metric {
        case .heartRate, .respiratoryRate:
            if ["count/min", "count/minute", "counts/min", "bpm", "beats/min"].contains(unit) { return "count/min" }
            return nil
        case .hrvSDNN, .hrvRMSSD:
            if ["ms", "millisecond", "milliseconds"].contains(unit) { return "ms" }
            return nil
        }
    }

    private static func sampleComesBefore(_ a: DataQualitySample, _ b: DataQualitySample) -> Bool {
        if a.startDate != b.startDate { return a.startDate < b.startDate }
        if a.arrivalAt != b.arrivalAt { return a.arrivalAt < b.arrivalAt }
        return a.id < b.id
    }

    private static func candidateComesBefore(_ a: DataQualityCandidate, _ b: DataQualityCandidate) -> Bool {
        if a.sampledAt != b.sampledAt { return a.sampledAt < b.sampledAt }
        if a.arrivalAt != b.arrivalAt { return a.arrivalAt < b.arrivalAt }
        return a.sampleID < b.sampleID
    }

    private static func candidate(_ sample: DataQualitySample) -> DataQualityCandidate {
        DataQualityCandidate(
            sampleID: sample.id,
            value: sample.value,
            unit: sample.unit,
            sampledAt: sample.startDate,
            sampleEndedAt: sample.endDate,
            arrivalAt: sample.arrivalAt,
            source: sample.source
        )
    }

    private static func hasOutOfOrderArrival(_ samples: [DataQualitySample]) -> Bool {
        let ordered = samples.sorted {
            if $0.arrivalAt != $1.arrivalAt { return $0.arrivalAt < $1.arrivalAt }
            return $0.id < $1.id
        }
        var latestStart = Date.distantPast
        for sample in ordered {
            if sample.startDate < latestStart { return true }
            if sample.startDate > latestStart { latestStart = sample.startDate }
        }
        return false
    }

    private static func uniqueIssues(_ issues: [DataQualityIssue]) -> [DataQualityIssue] {
        var seen = Set<DataQualityIssue>()
        return issues.filter { seen.insert($0).inserted }
    }
}
