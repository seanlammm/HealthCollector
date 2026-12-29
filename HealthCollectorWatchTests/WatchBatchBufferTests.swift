import HealthSyncCore
import XCTest
@testable import HealthCollectorWatch

@MainActor
final class WatchBatchBufferTests: XCTestCase {
    private var start: Date { Date(timeIntervalSince1970: 1_700_000_000) }

    func testAppendAccumulatesAndTakeResets() {
        var buffer = WatchBatchBuffer()
        XCTAssertTrue(buffer.append(page(samples: 2, start: start)))
        XCTAssertTrue(buffer.append(page(samples: 1, start: start.addingTimeInterval(60))))
        XCTAssertFalse(buffer.isEmpty)

        let content = buffer.take()
        XCTAssertEqual(content?.samples.count, 3)
        XCTAssertEqual(content?.rangeStart, start)
        XCTAssertEqual(content?.rangeEnd, start.addingTimeInterval(61))
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertNil(buffer.take())
    }

    func testFullBufferRejectsNextPage() {
        var buffer = WatchBatchBuffer(maxSamples: 2)
        XCTAssertTrue(buffer.append(page(samples: 2, start: start)))
        XCTAssertTrue(buffer.isFull)
        XCTAssertFalse(buffer.append(page(samples: 1, start: start.addingTimeInterval(60))))
        XCTAssertEqual(buffer.take()?.samples.count, 2)
    }

    func testEmptyBufferAcceptsOversizedPage() {
        var buffer = WatchBatchBuffer(maxSamples: 1)
        XCTAssertTrue(buffer.append(page(samples: 2, start: start)))
        XCTAssertEqual(buffer.take()?.samples.count, 2)
    }

    func testByteLimitRejectsPageWhenBufferNotEmpty() {
        var buffer = WatchBatchBuffer(maxBytes: 1)
        XCTAssertTrue(buffer.append(page(samples: 1, start: start)))
        XCTAssertFalse(buffer.append(page(samples: 1, start: start.addingTimeInterval(60))))
        XCTAssertEqual(buffer.take()?.samples.count, 1)
    }

    func testDeletionsAndRangeArePreserved() {
        var buffer = WatchBatchBuffer()
        let deletion = WatchDeletionDTO(
            id: UUID().uuidString,
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            deletedAt: start
        )
        XCTAssertTrue(buffer.append(page(samples: 1, start: start, deletions: [deletion])))
        let content = buffer.take()
        XCTAssertEqual(content?.deletions, [deletion])
        XCTAssertEqual(content?.rangeStart, start)
    }

    private func page(
        samples: Int,
        start: Date,
        deletions: [WatchDeletionDTO] = []
    ) -> WatchCollectionPage {
        WatchCollectionPage(
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            samples: (0..<samples).map { index in
                WatchSampleDTO(
                    id: UUID().uuidString,
                    typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
                    family: "quantity",
                    valueKind: "quantity",
                    startDate: start.addingTimeInterval(Double(index)),
                    endDate: start.addingTimeInterval(Double(index) + 1),
                    observedAt: start,
                    rawValue: 60 + Double(index),
                    rawUnit: "count/min"
                )
            },
            deletions: deletions,
            rangeStart: start,
            rangeEnd: start.addingTimeInterval(Double(max(samples - 1, 0)) + 1),
            anchorBase64: nil
        )
    }
}
