import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class BrowseTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(
            "BrowseTests",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: AppSchema.schema, configurations: [configuration])
    }

    private func makeSample(
        uuid: String,
        sourceKey: String,
        sourceName: String,
        start: Date,
        end: Date? = nil,
        value: Double = 1,
        unit: String = "count",
        kind: String = "quantity",
        type: String = "HKQuantityTypeIdentifierStepCount"
    ) -> SampleEntity {
        SampleEntity(
            uuid: uuid,
            typeIdentifier: type,
            family: "quantity",
            startDate: start,
            endDate: end ?? start,
            valueKind: kind,
            rawValue: value,
            rawUnit: unit,
            sourceName: sourceName,
            sourceBundleIdentifier: "com.example.\(sourceKey)",
            sourceKey: sourceKey,
            deviceModel: sourceKey,
            isDemo: false
        )
    }

    func testPagerCoversMoreThanThreeHundredSyntheticSamplesWithoutDuplicates() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<350 {
            let sample = makeSample(
                uuid: "paging-\(index)",
                sourceKey: "source-\(index % 2)",
                sourceName: "来源 \(index % 2)",
                start: base.addingTimeInterval(Double(index) * 60)
            )
            context.insert(sample)
        }
        try context.save()

        let window = DetailWindow(range: .all, reference: Date(timeIntervalSince1970: 1_900_000_000))
        let total = try SamplePager.count(
            context: context,
            typeIdentifier: "HKQuantityTypeIdentifierStepCount",
            isDemo: false,
            window: window,
            sourceKey: nil
        )
        XCTAssertEqual(total, 350)

        var seen: [String] = []
        var offset = 0
        while offset < total {
            let page = try SamplePager.page(
                context: context,
                typeIdentifier: "HKQuantityTypeIdentifierStepCount",
                isDemo: false,
                window: window,
                sourceKey: nil,
                offset: offset,
                limit: 73
            )
            XCTAssertFalse(page.isEmpty)
            seen.append(contentsOf: page.map(\.uuid))
            offset += page.count
        }
        XCTAssertEqual(seen.count, 350)
        XCTAssertEqual(Set(seen).count, 350)

        let sourceCount = try SamplePager.count(
            context: context,
            typeIdentifier: "HKQuantityTypeIdentifierStepCount",
            isDemo: false,
            window: window,
            sourceKey: "source-1"
        )
        XCTAssertEqual(sourceCount, 175)
    }

    func testSourceCatalogBackfillsLegacyRowsWithoutLoadingSourceNamesFromAllSamples() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let first = makeSample(
            uuid: "legacy-1",
            sourceKey: "phone",
            sourceName: "同名 App",
            start: Date(timeIntervalSince1970: 1_800_000_000)
        )
        first.sourceKey = ""
        let second = makeSample(
            uuid: "legacy-2",
            sourceKey: "watch",
            sourceName: "同名 App",
            start: Date(timeIntervalSince1970: 1_800_000_060)
        )
        second.sourceKey = ""
        context.insert(first)
        context.insert(second)
        try context.save()

        XCTAssertEqual(try SampleSourceCatalog.backfillIfNeeded(
            context: context,
            typeIdentifier: "HKQuantityTypeIdentifierStepCount",
            isDemo: false
        ), 2)
        let sources = try SampleSourceCatalog.sources(
            context: context,
            typeIdentifier: "HKQuantityTypeIdentifierStepCount",
            isDemo: false
        )
        XCTAssertEqual(sources.count, 2)
        XCTAssertEqual(Set(sources.map(\.sourceKey)).count, 2)
        XCTAssertTrue(sources.allSatisfy { $0.displayName == "同名 App" })
    }

    func testCompatibleUnitsConvertAndUnknownUnitsStaySeparate() {
        XCTAssertEqual(UnitNormalizer.normalize(rawUnit: "kJ").convert(418.4), 100, accuracy: 0.01)
        XCTAssertEqual(UnitNormalizer.normalize(rawUnit: "count/s").convert(1), 60, accuracy: 0.001)
        XCTAssertEqual(UnitNormalizer.normalize(rawUnit: "%").convert(0.96), 96, accuracy: 0.001)
        XCTAssertEqual(UnitNormalizer.normalize(rawUnit: "kPa").convert(10), 75.00615, accuracy: 0.01)
        XCTAssertEqual(UnitNormalizer.normalize(rawUnit: "mmHg").convert(120), 120, accuracy: 0.001)
        XCTAssertFalse(UnitNormalizer.normalize(rawUnit: "furlong").isKnown)
        XCTAssertNotEqual(UnitNormalizer.normalize(rawUnit: "furlong").family, "distance")
    }

    func testDailyAggregationDoesNotAddPhoneAndWatchAndUsesStartDayBucket() {
        let calendar = Calendar(identifier: .gregorian)
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let phone = makeSample(
            uuid: "phone-steps",
            sourceKey: "phone",
            sourceName: "手机",
            start: day.addingTimeInterval(8 * 3600),
            value: 1_000
        )
        let watch = makeSample(
            uuid: "watch-steps",
            sourceKey: "watch",
            sourceName: "手表",
            start: day.addingTimeInterval(9 * 3600),
            value: 1_000
        )
        let crossing = makeSample(
            uuid: "crossing",
            sourceKey: "phone",
            sourceName: "手机",
            start: day.addingTimeInterval(23.5 * 3600),
            end: day.addingTimeInterval(24.5 * 3600),
            value: 300
        )
        let aggregation = DailyAggregator.aggregate(samples: [phone, watch, crossing], calendar: calendar)
        let phoneBucket = aggregation.buckets.first { $0.sourceKey == "phone" }
        let watchBucket = aggregation.buckets.first { $0.sourceKey == "watch" }
        XCTAssertEqual(phoneBucket?.value ?? 0, 1_300, accuracy: 0.001)
        XCTAssertEqual(watchBucket?.value ?? 0, 1_000, accuracy: 0.001)
        XCTAssertNotEqual(phoneBucket?.value ?? 0, 2_300)
        XCTAssertEqual(aggregation.crossingMidnight, 1)
        XCTAssertEqual(phoneBucket?.crossingMidnightCount, 1)
        XCTAssertEqual(phoneBucket?.day, day)
    }

    func testDailyAggregationConvertsCompatibleUnitsWithinOneSource() {
        let calendar = Calendar(identifier: .gregorian)
        let day = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let kcal = makeSample(
            uuid: "energy-kcal",
            sourceKey: "watch",
            sourceName: "手表",
            start: day.addingTimeInterval(10 * 3600),
            value: 100,
            unit: "kcal",
            kind: "cumulative",
            type: "HKQuantityTypeIdentifierActiveEnergyBurned"
        )
        let kJ = makeSample(
            uuid: "energy-kj",
            sourceKey: "watch",
            sourceName: "手表",
            start: day.addingTimeInterval(11 * 3600),
            value: 418.4,
            unit: "kJ",
            kind: "cumulative",
            type: "HKQuantityTypeIdentifierActiveEnergyBurned"
        )
        let aggregation = DailyAggregator.aggregate(samples: [kcal, kJ], calendar: calendar)
        XCTAssertEqual(aggregation.buckets.count, 1)
        XCTAssertEqual(aggregation.buckets.first?.value ?? 0, 200, accuracy: 0.01)
        XCTAssertEqual(aggregation.buckets.first?.unitLabel, "kcal")
    }

    func testCancelBetweenRegistrationAndExecuteStopsAfterExecutionAndResumesOnce() async {
        let box = QueryCancellationBox<Int>()
        var events: [String] = []
        let registration = QueryRegistration(
            execute: { events.append("execute") },
            stop: { events.append("stop") },
            willExecute: { box.cancel() }
        )
        let resumed = await Task { () -> Int in
            do {
                _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                    box.attach(registration, continuation)
                }
                return 0
            } catch is CancellationError {
                return 1
            } catch {
                return 2
            }
        }.value
        XCTAssertEqual(resumed, 1)
        XCTAssertEqual(events.filter { $0 == "execute" }.count, 1)
        XCTAssertEqual(events.filter { $0 == "stop" }.count, 2)
        // 取消发生在 execute 之前，但 attach 在 execute 返回后必须补一次 stop，
        // 不能留下“已取消但查询仍启动”的状态。
        XCTAssertEqual(events, ["stop", "execute", "stop"])
    }
}
