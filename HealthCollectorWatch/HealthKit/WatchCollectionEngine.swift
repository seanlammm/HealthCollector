import Foundation
import HealthKit
import HealthSyncCore

/// 交给待发队列的一页采集结果。队列成功落盘后引擎才推进 anchor。
struct WatchCollectionPage: Equatable {
    let typeIdentifier: String
    let samples: [WatchSampleDTO]
    let deletions: [WatchDeletionDTO]
    let rangeStart: Date
    let rangeEnd: Date
    let anchorBase64: String?
}

typealias WatchCollectionPageSink = (WatchCollectionPage) async throws -> Void

enum WatchTypeCollectionStatus: String, Equatable {
    case collected
    case pageLimitReached
    case timeLimitReached
    case failed
    case skippedUnsupported
    case skippedNotAuthorized
    case cancelled
}

struct WatchTypeCollectionResult: Equatable {
    let typeIdentifier: String
    let displayName: String
    let status: WatchTypeCollectionStatus
    let sampleCount: Int
    let deletionCount: Int
    let pageCount: Int
    let errorDescription: String?
    /// 本类型从开始到返回（含查询、映射、sink 落盘）的墙钟耗时。
    /// 只用于调度诊断，不参与采集正确性判断。
    var durationMilliseconds: Int = 0
}

struct WatchCollectionRunResult: Equatable {
    var results: [WatchTypeCollectionResult] = []
    var startedAt: Date
    var finishedAt: Date
    var isCancelled = false

    var totalSamples: Int { results.reduce(0) { $0 + $1.sampleCount } }
    var totalDeletions: Int { results.reduce(0) { $0 + $1.deletionCount } }
    var failedTypes: [WatchTypeCollectionResult] { results.filter { $0.status == .failed } }
}

struct WatchRetryPolicy {
    var maxAttempts: Int = 2
    var initialDelayNanoseconds: UInt64 = 500_000_000
    var delayMultiplier: Double = 2

    func delay(afterAttempt attempt: Int) -> UInt64 {
        guard delayMultiplier > 0 else { return initialDelayNanoseconds }
        var delay = Double(initialDelayNanoseconds)
        for _ in 1..<max(1, attempt) { delay *= delayMultiplier }
        return UInt64(delay)
    }

    static let standard = WatchRetryPolicy()
    static let immediate = WatchRetryPolicy(maxAttempts: 2, initialDelayNanoseconds: 0, delayMultiplier: 1)
}

/// 手表端采集编排：逐类型 anchored 分页、删除列表、首启 30 天回填、
/// 单类型错误隔离与有限重试；只把结果交给 sink，不建长期数据库。
@MainActor
final class WatchCollectionEngine {
    static let defaultPageLimit = 500
    static let defaultMaxPages = 20
    static let defaultBackfillWindow: TimeInterval = 30 * 86_400

    private let dataStore: WatchHealthDataStore
    private let anchorStore: WatchAnchorStoring
    private let pageLimit: Int
    private let maxPages: Int
    private let backfillWindow: TimeInterval
    private let retryPolicy: WatchRetryPolicy
    private let sleep: (UInt64) async -> Void

    init(
        dataStore: WatchHealthDataStore,
        anchorStore: WatchAnchorStoring,
        pageLimit: Int = WatchCollectionEngine.defaultPageLimit,
        maxPages: Int = WatchCollectionEngine.defaultMaxPages,
        backfillWindow: TimeInterval = WatchCollectionEngine.defaultBackfillWindow,
        retryPolicy: WatchRetryPolicy = .standard,
        sleep: @escaping (UInt64) async -> Void = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.dataStore = dataStore
        self.anchorStore = anchorStore
        self.pageLimit = pageLimit
        self.maxPages = maxPages
        self.backfillWindow = backfillWindow
        self.retryPolicy = retryPolicy
        self.sleep = sleep
    }

    func collect(
        requirements: [WatchTypeRequirement] = WatchTypeSubset.collectionRequirements,
        authorization: [String: WatchAuthorizationStatus],
        now: Date = .now,
        deadline: Date? = nil,
        sink: @escaping WatchCollectionPageSink
    ) async -> WatchCollectionRunResult {
        var run = WatchCollectionRunResult(startedAt: now, finishedAt: now)
        let units = await preferredUnits(for: requirements)

        for requirement in requirements {
            if Task.isCancelled {
                run.isCancelled = true
                break
            }
            let status = authorization[requirement.identifier] ?? .notDetermined
            guard status == .requested || status == .granted else {
                run.results.append(WatchTypeCollectionResult(
                    typeIdentifier: requirement.identifier,
                    displayName: requirement.displayName,
                    status: status == .unsupported ? .skippedUnsupported : .skippedNotAuthorized,
                    sampleCount: 0,
                    deletionCount: 0,
                    pageCount: 0,
                    errorDescription: nil
                ))
                continue
            }
            guard let sampleType = WatchSampleTypeFactory.sampleType(for: requirement) else {
                run.results.append(WatchTypeCollectionResult(
                    typeIdentifier: requirement.identifier,
                    displayName: requirement.displayName,
                    status: .skippedUnsupported,
                    sampleCount: 0,
                    deletionCount: 0,
                    pageCount: 0,
                    errorDescription: "无法构造 HealthKit 类型"
                ))
                continue
            }

            let typeStartedAt = Date()
            do {
                var result = try await collectType(
                    requirement,
                    sampleType: sampleType,
                    units: units,
                    now: now,
                    deadline: deadline,
                    sink: sink
                )
                result.durationMilliseconds = Self.elapsedMilliseconds(since: typeStartedAt)
                run.results.append(result)
            } catch is CancellationError {
                run.results.append(WatchTypeCollectionResult(
                    typeIdentifier: requirement.identifier,
                    displayName: requirement.displayName,
                    status: .cancelled,
                    sampleCount: 0,
                    deletionCount: 0,
                    pageCount: 0,
                    errorDescription: nil,
                    durationMilliseconds: Self.elapsedMilliseconds(since: typeStartedAt)
                ))
                run.isCancelled = true
                break
            } catch {
                run.results.append(WatchTypeCollectionResult(
                    typeIdentifier: requirement.identifier,
                    displayName: requirement.displayName,
                    status: .failed,
                    sampleCount: 0,
                    deletionCount: 0,
                    pageCount: 0,
                    errorDescription: error.localizedDescription,
                    durationMilliseconds: Self.elapsedMilliseconds(since: typeStartedAt)
                ))
            }
        }

        run.finishedAt = .now
        return run
    }

    private func preferredUnits(for requirements: [WatchTypeRequirement]) async -> [String: HKUnit] {
        let types = requirements.compactMap { requirement -> HKQuantityType? in
            guard requirement.kind == .quantity else { return nil }
            return HKObjectType.quantityType(
                forIdentifier: HKQuantityTypeIdentifier(rawValue: requirement.identifier)
            )
        }
        guard !types.isEmpty else { return [:] }
        return await dataStore.preferredUnits(for: types)
    }

    private func collectType(
        _ requirement: WatchTypeRequirement,
        sampleType: HKSampleType,
        units: [String: HKUnit],
        now: Date,
        deadline: Date?,
        sink: @escaping WatchCollectionPageSink
    ) async throws -> WatchTypeCollectionResult {
        var state = anchorStore.state(for: requirement.identifier) ?? WatchAnchorState()
        let start = state.predicateStart ?? now.addingTimeInterval(-backfillWindow)
        let fingerprint = makeFingerprint(start: start)
        if let existing = state.predicateFingerprint, existing != fingerprint {
            // 回填窗口/口径变化时旧 anchor 不可再用，重建并重读。
            state.anchorBase64 = nil
            state.lastSampleEnd = nil
        }
        state.predicateStart = start
        state.predicateFingerprint = fingerprint
        state.updatedAt = now
        anchorStore.save(state, for: requirement.identifier)

        let predicate = HKQuery.predicateForSamples(withStart: start, end: nil, options: [])
        var anchorData = state.anchorBase64.flatMap { Data(base64Encoded: $0) }
        var pages = 0
        var sampleCount = 0
        var deletionCount = 0
        var exhaustedPageBudget = true
        var timedOut = false

        do {
            while pages < maxPages {
                try Task.checkCancellation()
                if let deadline, Date.now >= deadline {
                    exhaustedPageBudget = false
                    timedOut = true
                    break
                }
                pages += 1
                let page = try await fetchPage(
                    type: sampleType,
                    predicate: predicate,
                    anchorData: anchorData,
                    typeIdentifier: requirement.identifier
                )
                try Task.checkCancellation()

                let mapped = page.samples.compactMap {
                    WatchSampleMapper.map($0, requirement: requirement, units: units, observedAt: now)
                }
                let deletions = page.deleted.map {
                    WatchDeletionDTO(id: $0.uuid.uuidString, typeIdentifier: requirement.identifier)
                }
                let pageRange = dateRange(samples: page.samples, fallback: now)
                let anchorBase64 = page.anchorData?.base64EncodedString()

                if !mapped.isEmpty || !deletions.isEmpty {
                    let collectionPage = WatchCollectionPage(
                        typeIdentifier: requirement.identifier,
                        samples: mapped,
                        deletions: deletions,
                        rangeStart: pageRange.start,
                        rangeEnd: pageRange.end,
                        anchorBase64: anchorBase64
                    )
                    // 只有队列落盘成功才允许推进 anchor；失败时下次从头重读本页。
                    try await sink(collectionPage)
                }

                sampleCount += mapped.count
                deletionCount += deletions.count
                let anchorBeforePage = anchorData
                if let newAnchorData = page.anchorData {
                    state.anchorBase64 = newAnchorData.base64EncodedString()
                    anchorData = newAnchorData
                }
                if let last = page.samples.map(\.endDate).max() {
                    if state.lastSampleEnd == nil || last > (state.lastSampleEnd ?? .distantPast) {
                        state.lastSampleEnd = last
                    }
                }
                state.consecutiveFailures = 0
                state.lastErrorDescription = nil
                state.updatedAt = .now
                anchorStore.save(state, for: requirement.identifier)

                let objectCount = page.samples.count + page.deleted.count
                if objectCount == 0 { exhaustedPageBudget = false; break }
                if objectCount < pageLimit { exhaustedPageBudget = false; break }
                // 系统在满页上返回同一个 anchor 时停止，避免死循环；下次运行继续。
                if let newAnchorData = page.anchorData, newAnchorData == anchorBeforePage {
                    exhaustedPageBudget = false
                    break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            state.consecutiveFailures += 1
            state.lastErrorDescription = error.localizedDescription
            state.updatedAt = .now
            anchorStore.save(state, for: requirement.identifier)
            return WatchTypeCollectionResult(
                typeIdentifier: requirement.identifier,
                displayName: requirement.displayName,
                status: .failed,
                sampleCount: sampleCount,
                deletionCount: deletionCount,
                pageCount: pages,
                errorDescription: error.localizedDescription
            )
        }

        let reachedLimit = exhaustedPageBudget && pages >= maxPages
        return WatchTypeCollectionResult(
            typeIdentifier: requirement.identifier,
            displayName: requirement.displayName,
            status: timedOut ? .timeLimitReached : (reachedLimit ? .pageLimitReached : .collected),
            sampleCount: sampleCount,
            deletionCount: deletionCount,
            pageCount: pages,
            errorDescription: nil
        )
    }

    private func fetchPage(
        type: HKSampleType,
        predicate: NSPredicate,
        anchorData: Data?,
        typeIdentifier: String
    ) async throws -> WatchAnchoredPage {
        var attempt = 1
        while true {
            do {
                return try await dataStore.anchoredBatch(
                    type: type,
                    predicate: predicate,
                    anchorData: anchorData,
                    limit: pageLimit
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < retryPolicy.maxAttempts else { throw error }
                let delay = retryPolicy.delay(afterAttempt: attempt)
                attempt += 1
                if delay > 0 { await sleep(delay) }
            }
        }
    }

    private static func elapsedMilliseconds(since start: Date) -> Int {
        max(0, Int((Date().timeIntervalSince(start) * 1000).rounded()))
    }

    private func makeFingerprint(start: Date) -> String {
        "watch-anchored-v1|\(Int(backfillWindow.rounded()))|\(start.timeIntervalSince1970)"
    }

    private func dateRange(samples: [HKSample], fallback: Date) -> (start: Date, end: Date) {
        guard let min = samples.map(\.startDate).min(),
              let max = samples.map(\.endDate).max() else {
            return (fallback, fallback)
        }
        return (min, max)
    }
}

enum WatchSampleTypeFactory {
    static func sampleType(for requirement: WatchTypeRequirement) -> HKSampleType? {
        switch requirement.kind {
        case .quantity:
            return HKObjectType.quantityType(
                forIdentifier: HKQuantityTypeIdentifier(rawValue: requirement.identifier)
            )
        case .category:
            return HKObjectType.categoryType(
                forIdentifier: HKCategoryTypeIdentifier(rawValue: requirement.identifier)
            )
        case .workout:
            return HKObjectType.workoutType()
        }
    }
}
