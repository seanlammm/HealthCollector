import XCTest
import HealthSyncCore

final class PhoneStatusHistoryTrendTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func point(
        _ offset: TimeInterval, _ status: DeviationStatus = .similar,
        source: PhoneStatusTimelinePoint.Source = .backfill
    ) -> PhoneStatusTimelinePoint {
        PhoneStatusTimelinePoint(
            asOf: base.addingTimeInterval(offset), statusRaw: status.rawValue,
            source: source, recordedAt: base.addingTimeInterval(offset + 30)
        )
    }

    func testSegmentsUseEndpointStatusAndSharePaletteAcrossSources() {
        let points = [
            point(0, .similar, source: .realtime),
            point(300, .mildDeviation),
            point(600, .obviousDeviation, source: .realtime),
            point(900, .obviousDeviation),
            point(1200, .similar),
        ]
        let segments = PhoneStatusHistoryTrend.segments(in: points)
        XCTAssertEqual(segments.count, 4)
        XCTAssertEqual(segments.map(\PhoneStatusTrendSegment.status), [
            .mildDeviation, .obviousDeviation, .obviousDeviation, .similar,
        ])
        XCTAssertEqual(segments.map { $0.to.asOf.timeIntervalSince(base) }, [300, 600, 900, 1200])
        XCTAssertEqual(segments.map { $0.from.asOf.timeIntervalSince(base) }, [0, 300, 600, 900])
        XCTAssertEqual(segments.first?.to.source, .backfill)
        XCTAssertEqual(segments[1].from.source, .backfill)
        XCTAssertEqual(segments[1].to.source, .realtime)
        XCTAssertEqual(segments.map { $0.to }, Array(points.dropFirst()))
        XCTAssertEqual(segments.map { $0.status }, [.mildDeviation, .obviousDeviation, .obviousDeviation, .similar])
    }

    func testSegmentsBreakAtEvidenceInsufficientAndMissingGaps() {
        let points = [
            point(0, .similar),
            point(300, .abstained),
            point(600, .abstained),
            point(900, .mildDeviation), // 只能与本缺测后的连续点相连，不能跨证据不足
            point(1200, .obviousDeviation),
            point(1530.001, .similar), // 330.001 秒缺口，断开
            point(1860, .similar),
        ]
        let segments = PhoneStatusHistoryTrend.segments(in: points)
        XCTAssertEqual(segments.map(\.from.asOf), [points[3].asOf, points[5].asOf])
        XCTAssertEqual(segments.map(\.to.asOf), [points[4].asOf, points[6].asOf])
        XCTAssertEqual(segments.map(\.status), [.obviousDeviation, .similar])
        XCTAssertFalse(segments.contains { $0.from.status == .abstained || $0.to.status == .abstained })
        XCTAssertEqual(
            PhoneStatusHistoryTrend.validPoints(in: points).map(\.asOf),
            [points[0].asOf, points[3].asOf, points[4].asOf, points[5].asOf, points[6].asOf]
        )
    }

    func testSegmentsKeepIsolatedValidPointsAndUseExactly330SecondBoundary() {
        let points = [
            point(0, .similar),
            point(330, .mildDeviation),
            point(660.001, .obviousDeviation),
        ]
        let segments = PhoneStatusHistoryTrend.segments(in: points)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.from.asOf.timeIntervalSince(base), 0)
        XCTAssertEqual(segments.first?.to.asOf.timeIntervalSince(base), 330)
        XCTAssertEqual(PhoneStatusHistoryTrend.validPoints(in: points).map(\.asOf), points.map(\.asOf))
    }

    func testSegmentsIgnoreUnknownLegacyStatusAsEvidenceInsufficientAndDoNotReconnectZeroGapDuplicates() {
        let unknown = PhoneStatusTimelinePoint(
            asOf: base.addingTimeInterval(300), statusRaw: "legacy-unknown",
            source: .backfill, recordedAt: base.addingTimeInterval(330)
        )
        let points = [point(0), point(300), unknown, point(600), point(600), point(900, .mildDeviation)]
        let segments = PhoneStatusHistoryTrend.segments(in: points)
        // 未知值等同证据不足并断开；同为 600 秒的两个点不是正向时间间隔，不给它们画线。
        XCTAssertEqual(segments.map { $0.from.asOf.timeIntervalSince(base) }, [600])
        XCTAssertEqual(segments.map(\.status), [.mildDeviation])
        XCTAssertEqual(PhoneStatusHistoryTrend.validPoints(in: points).count, 5)
    }
}
