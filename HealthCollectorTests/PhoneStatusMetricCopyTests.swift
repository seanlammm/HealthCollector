import XCTest
import HealthSyncCore
@testable import HealthCollector

final class PhoneStatusMetricCopyTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func fixture() -> PhoneStatusScreenData {
        PhoneStatusDataBuilder.fixture(asOf: utcDate(2026, 12, 16, 12, 0))
    }

    private func reading(at date: Date, isFresh: Bool) -> PhoneTimelineMetricReading {
        PhoneTimelineMetricReading(metric: .heartRate, at: date, value: 90, ageSeconds: 60, isFresh: isFresh)
    }

    func testComparisonResultUsesOnlyTheBandAndDirection() {
        let data = fixture()
        let primary = data.assessment.heartRateLookbackViews.first { $0.lookback == .primary }!
        XCTAssertEqual(PhoneStatusMetricCopy.comparisonResult(primary), "明显偏离（偏高）")
        for view in data.assessment.heartRateLookbackViews where view.band == nil {
            XCTAssertEqual(PhoneStatusMetricCopy.comparisonResult(view), "数据不足")
        }
        let unavailable = DeviationLookbackView(
            lookback: .primary, band: nil, maturityPhase: nil, maturitySource: nil,
            baselineVersionID: nil, context: nil, confidence: nil, fallbackReasons: [],
            abstentionReason: nil
        )
        XCTAssertEqual(PhoneStatusMetricCopy.comparisonResult(unavailable), "数据不足")
        let expected: [BaselineBand: String] = [
            .similar: "与平时相近",
            .mildLower: "轻微偏离（偏低）", .mildHigher: "轻微偏离（偏高）",
            .obviousLower: "明显偏离（偏低）", .obviousHigher: "明显偏离（偏高）",
        ]
        for (band, label) in expected {
            let view = DeviationLookbackView(
                lookback: .primary, band: band, maturityPhase: nil, maturitySource: nil,
                baselineVersionID: nil, context: nil, confidence: nil, fallbackReasons: [],
                abstentionReason: nil
            )
            XCTAssertEqual(PhoneStatusMetricCopy.comparisonResult(view), label)
        }
    }

    func testFreshnessLabelHasExactlyThreeStates() {
        let now = utcDate(2026, 12, 16, 10, 30)
        XCTAssertEqual(PhoneStatusMetricCopy.freshnessLabel(for: reading(at: now, isFresh: true)), "有效")
        XCTAssertEqual(PhoneStatusMetricCopy.freshnessLabel(for: reading(at: now, isFresh: false)), "已过期")
        XCTAssertEqual(PhoneStatusMetricCopy.freshnessLabel(for: nil), "无读数")
    }

    func testReadingCaptionShowsSelectedSampledAndExpiryWithoutAgeOrDuration() {
        let selected = utcDate(2026, 12, 16, 10, 30)
        let sampled = selected.addingTimeInterval(-60)
        let fresh = PhoneStatusMetricCopy.readingCaption(selectedAt: selected, reading: reading(at: sampled, isFresh: true), calendar: utc)
        XCTAssertEqual(fresh, "所选时间 10:30 · 采样时间 10:29 · 有效")
        XCTAssertFalse(fresh.contains("前"))
        XCTAssertFalse(fresh.contains("小时"))
        let expired = PhoneStatusMetricCopy.readingCaption(selectedAt: selected, reading: reading(at: sampled, isFresh: false), calendar: utc)
        XCTAssertEqual(expired, "所选时间 10:30 · 采样时间 10:29 · 已过期")
        XCTAssertEqual(PhoneStatusMetricCopy.readingCaption(selectedAt: selected, reading: nil, calendar: utc), "所选时间 10:30 · 无读数")
    }

    func testReadingCaptionUsesDateTimeForPreviousDaySample() {
        let selected = utcDate(2026, 12, 16, 00, 05)
        let sampled = utcDate(2026, 12, 15, 23, 55)
        let caption = PhoneStatusMetricCopy.readingCaption(selectedAt: selected, reading: reading(at: sampled, isFresh: true), calendar: utc)
        XCTAssertTrue(caption.contains("采样时间 12月15日 23:55"), caption)
        XCTAssertTrue(caption.contains("所选时间 00:05"), caption)
    }

    func testBandLegendNamesContextLimitsAndUnitWithoutPercentileCodes() {
        // 011r-1 起新评分不再生成旧百分位个人带；bandLegend 仅保留纯展示格式的兼容覆盖。
        let band = PhoneCurvePersonalBand(
            range: PhonePersonalRange(lower: 60, upper: 100, median: 80),
            context: BaselineContextKey(time: .timeOfDay(BaselineMinuteBand(startMinute: 600, endMinute: 720))),
            intervals: []
        )
        let curve = PhoneMetricCurveBuilder.build(
            metric: .heartRate, observations: [], range: .sixHours,
            asOf: utcDate(2026, 12, 16, 10, 30), calendar: utc, personalBand: band
        )
        let legend = try! XCTUnwrap(PhoneStatusMetricCopy.bandLegend(curve))
        XCTAssertTrue(legend.hasPrefix("个人常见范围："), legend)
        XCTAssertTrue(legend.contains("下限"), legend)
        XCTAssertTrue(legend.contains("上限"), legend)
        XCTAssertTrue(legend.contains("次/分"), legend)
        XCTAssertFalse(legend.contains("P10"), legend)
        XCTAssertFalse(legend.contains("P90"), legend)
    }

    func testBandLegendIsAbsentWhenCurveHasNoPersonalBand() {
        let curve = PhoneMetricCurveBuilder.build(
            metric: .heartRate, observations: [], range: .sixHours,
            asOf: utcDate(2026, 12, 16, 10, 30), personalBand: nil
        )
        XCTAssertNil(curve.personalBand)
        XCTAssertNil(PhoneStatusMetricCopy.bandLegend(curve))
    }
}
