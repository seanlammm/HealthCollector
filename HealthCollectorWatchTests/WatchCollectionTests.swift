import Foundation
import HealthKit
import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchCollectionTests: XCTestCase {
    private let heartRate = WatchTypeSubset.requirements.first {
        $0.identifier == "HKQuantityTypeIdentifierHeartRate"
    }!
    private let stepCount = WatchTypeSubset.requirements.first {
        $0.identifier == "HKQuantityTypeIdentifierStepCount"
    }!
    private let sleep = WatchTypeSubset.requirements.first {
        $0.identifier == "HKCategoryTypeIdentifierSleepAnalysis"
    }!
    private let heartRateUnit = HKUnit.count().unitDivided(by: HKUnit.minute())

    private func quantitySample(
        value: Double = 66,
        start: Date
    ) -> HKQuantitySample {
        let quantityType = HKObjectType.quantityType(forIdentifier: .heartRate)!
        return HKQuantitySample(
            type: quantityType,
            quantity: HKQuantity(unit: heartRateUnit, doubleValue: value),
            start: start,
            end: start.addingTimeInterval(60),
            metadata: [HKMetadataKeyTimeZone: "Asia/Shanghai"]
        )
    }

    private func emptyPage(anchor: Data? = nil) -> WatchAnchoredPage {
        WatchAnchoredPage(samples: [], deleted: [], anchorData: anchor)
    }

    func testQuantityMapperUsesPreferredUnitAndMetadata() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let sample = quantitySample(value: 72, start: start)
        let dto = WatchSampleMapper.map(
            sample,
            requirement: heartRate,
            units: [heartRate.identifier: heartRateUnit],
            observedAt: start
        )
        XCTAssertNotNil(dto)
        XCTAssertEqual(dto?.rawValue, 72)
        XCTAssertEqual(dto?.rawUnit, "count/min")
        XCTAssertEqual(dto?.family, "quantity")
        XCTAssertEqual(dto?.valueKind, "quantity")
        XCTAssertEqual(dto?.payloadStatus, "complete")
        XCTAssertEqual(dto?.typeIdentifier, heartRate.identifier)
        XCTAssertEqual(dto?.sourceTimeZoneIdentifier, "Asia/Shanghai")
        XCTAssertNotNil(dto?.metadataJSON)
    }

    func testSleepCategoryMapperKeepsCodeAndLabel() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let categoryType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        let sample = HKCategorySample(
            type: categoryType,
            value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
            start: start,
            end: start.addingTimeInterval(600)
        )
        let dto = WatchSampleMapper.map(
            sample,
            requirement: sleep,
            units: [:],
            observedAt: start
        )
        XCTAssertEqual(dto?.categoryCode, HKCategoryValueSleepAnalysis.asleepCore.rawValue)
        XCTAssertEqual(dto?.rawStringValue, "asleepCore")
        XCTAssertEqual(dto?.valueKind, "category")
        XCTAssertEqual(dto?.family, "category")
    }

    func testFirstRunUsesThirtyDayBackfillAndStableFingerprint() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [emptyPage()]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: .immediate
        )
        _ = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested],
            now: now
        ) { _ in }

        let state = anchors.state(for: heartRate.identifier)
        XCTAssertNotNil(state?.predicateStart)
        XCTAssertEqual(
            state!.predicateStart!.timeIntervalSince1970,
            now.addingTimeInterval(-30 * 86_400).timeIntervalSince1970,
            accuracy: 1
        )
        let fingerprint = state?.predicateFingerprint

        _ = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested],
            now: now.addingTimeInterval(86_400)
        ) { _ in }
        XCTAssertEqual(anchors.state(for: heartRate.identifier)?.predicateStart, state?.predicateStart)
        XCTAssertEqual(anchors.state(for: heartRate.identifier)?.predicateFingerprint, fingerprint)
    }

    func testPaginationSendsEachPageAndAdvancesAnchorAfterSink() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let page1 = WatchAnchoredPage(
            samples: [quantitySample(value: 60, start: start), quantitySample(value: 61, start: start.addingTimeInterval(60))],
            deleted: [],
            anchorData: Data("a1".utf8)
        )
        let page2 = WatchAnchoredPage(
            samples: [quantitySample(value: 62, start: start.addingTimeInterval(120))],
            deleted: [],
            anchorData: Data("a2".utf8)
        )
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [page1, page2]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            pageLimit: 2,
            retryPolicy: .immediate
        )
        var sent: [WatchCollectionPage] = []
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested]
        ) { sent.append($0) }

        XCTAssertEqual(run.results.first?.status, .collected)
        XCTAssertEqual(run.totalSamples, 3)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].samples.count, 2)
        XCTAssertEqual(anchors.state(for: heartRate.identifier)?.anchorBase64, Data("a2".utf8).base64EncodedString())
    }

    func testSinkFailureDoesNotAdvanceAnchor() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let page = WatchAnchoredPage(
            samples: [quantitySample(start: start)],
            deleted: [],
            anchorData: Data("a1".utf8)
        )
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [page]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: .immediate
        )
        struct SinkFailure: Error {}
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested]
        ) { _ in throw SinkFailure() }

        XCTAssertEqual(run.results.first?.status, .failed)
        XCTAssertNil(anchors.state(for: heartRate.identifier)?.anchorBase64)
        XCTAssertEqual(anchors.state(for: heartRate.identifier)?.consecutiveFailures, 1)
    }

    func testFailureIsolationBetweenTypes() async {
        let store = FakeWatchHealthDataStore(
            pages: [stepCount.identifier: [
                WatchAnchoredPage(
                    samples: [],
                    deleted: [],
                    anchorData: Data("s1".utf8)
                )
            ]],
            errors: [heartRate.identifier: [NSError(domain: "test", code: 1)]]
        )
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: WatchRetryPolicy(maxAttempts: 1, initialDelayNanoseconds: 0, delayMultiplier: 1)
        )
        let run = await engine.collect(
            requirements: [heartRate, stepCount],
            authorization: [heartRate.identifier: .requested, stepCount.identifier: .requested]
        ) { _ in }

        XCTAssertEqual(run.results.count, 2)
        XCTAssertEqual(run.results[0].status, .failed)
        XCTAssertEqual(run.results[1].status, .collected)
        XCTAssertNil(anchors.state(for: heartRate.identifier)?.anchorBase64)
        XCTAssertEqual(anchors.state(for: stepCount.identifier)?.anchorBase64, Data("s1".utf8).base64EncodedString())
    }

    func testTransientErrorIsRetried() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakeWatchHealthDataStore(
            pages: [heartRate.identifier: [
                WatchAnchoredPage(samples: [quantitySample(start: start)], deleted: [], anchorData: Data("a1".utf8))
            ]],
            errors: [heartRate.identifier: [NSError(domain: "test", code: 2)]]
        )
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: WatchRetryPolicy(maxAttempts: 2, initialDelayNanoseconds: 0, delayMultiplier: 1)
        )
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested]
        ) { _ in }

        XCTAssertEqual(run.results.first?.status, .collected)
        XCTAssertEqual(store.callCount(for: heartRate.identifier), 2)
    }

    func testPageBudgetStopsWithResumableAnchor() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [
            WatchAnchoredPage(
                samples: [quantitySample(start: start), quantitySample(start: start.addingTimeInterval(60))],
                deleted: [],
                anchorData: Data("a1".utf8)
            ),
            WatchAnchoredPage(
                samples: [quantitySample(start: start.addingTimeInterval(120)), quantitySample(start: start.addingTimeInterval(180))],
                deleted: [],
                anchorData: Data("a2".utf8)
            ),
        ]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            pageLimit: 2,
            maxPages: 2,
            retryPolicy: .immediate
        )
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested]
        ) { _ in }

        XCTAssertEqual(run.results.first?.status, .pageLimitReached)
        XCTAssertEqual(run.totalSamples, 4)
        XCTAssertEqual(anchors.state(for: heartRate.identifier)?.anchorBase64, Data("a2".utf8).base64EncodedString())
    }

    func testDeletionPageIsForwarded() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let deletedID = UUID()
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [
            WatchAnchoredPage(
                samples: [],
                deleted: [WatchDeletedSample(uuid: deletedID, typeIdentifier: heartRate.identifier)],
                anchorData: Data("a1".utf8)
            )
        ]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: .immediate
        )
        var sent: [WatchCollectionPage] = []
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested]
        ) { sent.append($0) }

        XCTAssertEqual(run.totalDeletions, 1)
        XCTAssertEqual(sent.first?.deletions.first?.id, deletedID.uuidString)
    }

    func testDeadlineStopsWithTimeLimitReached() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [
            WatchAnchoredPage(
                samples: [quantitySample(start: start), quantitySample(start: start.addingTimeInterval(60))],
                deleted: [],
                anchorData: Data("a1".utf8)
            )
        ]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: .immediate
        )
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested],
            deadline: Date.now.addingTimeInterval(-1)
        ) { _ in }

        XCTAssertEqual(run.results.first?.status, .timeLimitReached)
        XCTAssertEqual(run.totalSamples, 0)
        XCTAssertEqual(store.totalCalls, 0)
    }

    func testUnauthorizedTypesAreSkippedWithoutQuerying() async {
        let store = FakeWatchHealthDataStore()
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(dataStore: store, anchorStore: anchors)
        let run = await engine.collect(
            requirements: [heartRate, stepCount],
            authorization: [heartRate.identifier: .notDetermined, stepCount.identifier: .unsupported]
        ) { _ in }

        XCTAssertEqual(run.results[0].status, .skippedNotAuthorized)
        XCTAssertEqual(run.results[1].status, .skippedUnsupported)
        XCTAssertEqual(store.totalCalls, 0)
    }

    func testCollectionOrderPutsSleepAndVitalsBeforeActivity() {
        let identifiers = WatchTypeSubset.collectionRequirements.map(\.identifier)
        XCTAssertEqual(identifiers, WatchTypeSubset.collectionOrder)
        XCTAssertEqual(Set(identifiers), Set(WatchTypeSubset.identifiers))
        XCTAssertEqual(identifiers.count, WatchTypeSubset.requirements.count)

        func index(_ identifier: String) -> Int {
            identifiers.firstIndex(of: identifier)!
        }
        XCTAssertEqual(index(sleep.identifier), 0)
        XCTAssertLessThan(index(sleep.identifier), index(heartRate.identifier))
        XCTAssertLessThan(
            index(sleep.identifier),
            index("HKQuantityTypeIdentifierRestingHeartRate")
        )
        XCTAssertLessThan(
            index(sleep.identifier),
            index("HKQuantityTypeIdentifierStepCount")
        )
    }

    func testCollectionRecordsPerTypeDurationAndBudget() async {
        let store = FakeWatchHealthDataStore(pages: [heartRate.identifier: [emptyPage()]])
        let anchors = MemoryAnchorStore()
        let engine = WatchCollectionEngine(
            dataStore: store,
            anchorStore: anchors,
            retryPolicy: .immediate
        )
        let run = await engine.collect(
            requirements: [heartRate],
            authorization: [heartRate.identifier: .requested]
        ) { _ in }

        XCTAssertEqual(run.results.count, 1)
        XCTAssertGreaterThanOrEqual(run.results[0].durationMilliseconds, 0)
        XCTAssertEqual(WatchAppRuntime.collectionBudgetSeconds, 25)
    }
}

@MainActor
private final class FakeWatchHealthDataStore: WatchHealthDataStore {
    private var pages: [String: [WatchAnchoredPage]]
    private var errors: [String: [Error]]
    private var calls: [String: Int] = [:]

    init(pages: [String: [WatchAnchoredPage]] = [:], errors: [String: [Error]] = [:]) {
        self.pages = pages
        self.errors = errors
    }

    var totalCalls: Int { calls.values.reduce(0, +) }

    func callCount(for typeIdentifier: String) -> Int { calls[typeIdentifier] ?? 0 }

    func anchoredBatch(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchorData: Data?,
        limit: Int
    ) async throws -> WatchAnchoredPage {
        calls[type.identifier, default: 0] += 1
        if var queue = errors[type.identifier], !queue.isEmpty {
            let error = queue.removeFirst()
            errors[type.identifier] = queue
            throw error
        }
        if var queue = pages[type.identifier], !queue.isEmpty {
            let page = queue.removeFirst()
            pages[type.identifier] = queue
            return page
        }
        return WatchAnchoredPage(samples: [], deleted: [], anchorData: anchorData)
    }

    func preferredUnits(for types: [HKQuantityType]) async -> [String: HKUnit] {
        var result: [String: HKUnit] = [:]
        for type in types {
            result[type.identifier] = HKUnit.count().unitDivided(by: HKUnit.minute())
        }
        return result
    }
}

@MainActor
private final class MemoryAnchorStore: WatchAnchorStoring {
    private var states: [String: WatchAnchorState] = [:]

    func state(for typeIdentifier: String) -> WatchAnchorState? {
        states[typeIdentifier]
    }

    func save(_ state: WatchAnchorState, for typeIdentifier: String) {
        states[typeIdentifier] = state
    }
}
