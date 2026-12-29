import XCTest
import HealthSyncCore
@testable import HealthCollector

final class PhoneHistorySelectionLogicTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func date(_ offset: TimeInterval) -> Date { base.addingTimeInterval(offset) }

    private func point(
        _ offset: TimeInterval,
        _ status: DeviationStatus = .similar,
        recorded: TimeInterval? = nil,
        policy: String = "policy-current"
    ) -> PhoneStatusHistoryPoint {
        PhoneStatusHistoryPoint(
            asOf: date(offset),
            recordedAt: date(recorded ?? offset),
            status: status,
            policyVersion: policy
        )
    }

    func testVisiblePointsFiltersPolicyAndInclusiveWindowAndSortsByAsOfThenRecordedAt() {
        let window = DateInterval(start: date(0), end: date(3600))
        let points = [
            point(3600, .mildDeviation, recorded: 3601),
            point(1800, .obviousDeviation, recorded: 1802),
            point(1800, .similar, recorded: 1805),
            point(0, .similar, recorded: 0),
            point(-1, .similar),
            point(3601, .similar),
            point(900, .similar, policy: "policy-old"),
        ]

        let visible = PhoneHistorySelectionLogic.visiblePoints(
            history: points,
            policyVersion: "policy-current",
            window: window
        )

        XCTAssertEqual(visible.map(\.asOf), [date(0), date(1800), date(1800), date(3600)])
        XCTAssertEqual(visible.map(\.recordedAt), [date(0), date(1802), date(1805), date(3601)])
        XCTAssertEqual(visible.map(\.status), [.similar, .obviousDeviation, .similar, .mildDeviation])
    }

    func testReconcilePreservesAnyManualInWindowSelectionIncludingGapsAndEdges() {
        let window = DateInterval(start: date(0), end: date(3600))
        let points = [point(600), point(1800), point(3000)]

        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(3000), isManual: false)
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(1200), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(1200), isManual: true), "缺口时点必须保留，不吸附邻点"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(0), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(0), isManual: true), "窗口起边界有效"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(3600), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(3600), isManual: true), "窗口止边界有效"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(-1), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(3000), isManual: false), "窗口外选取回到范围内最新记录"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(3601), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(3000), isManual: false)
        )
    }

    func testReconcileIsNilWhenNoVisiblePoints() {
        let window = DateInterval(start: date(0), end: date(3600))
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(1800), isManual: true, points: [] as [PhoneStatusHistoryPoint], window: window),
            PhoneHistorySelectionResult(selectedAt: nil, isManual: false)
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: [] as [PhoneStatusHistoryPoint], window: window),
            PhoneHistorySelectionResult(selectedAt: nil, isManual: false)
        )
    }

    /// 011q-3 review M1 的条件级回归：新快照窗口里旧选点越界且有新历史点时，必须落在新最新点，
    /// 不能因为 reconcile 时仍拿旧点集而停在旧最新。HomeView 还须先读历史再 apply。
    func testReconcileAfterNewSnapshotUsesNewestInNewWindow() {
        let newWindow = DateInterval(start: date(3600), end: date(7200))
        let freshPoints = [point(3600, .similar), point(5400, .mildDeviation), point(7200, .obviousDeviation)]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(300), isManual: true, points: freshPoints, window: newWindow),
            PhoneHistorySelectionResult(selectedAt: date(7200), isManual: false)
        )
    }

    func testAutomaticNewestSelectionFollowsNewSnapshotUntilUserChoosesThenResets() {
        let window = DateInterval(start: date(0), end: date(3600))
        let firstPoints = [point(600), point(1800)]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(600), isManual: false, points: firstPoints, window: window),
            PhoneHistorySelectionResult(selectedAt: date(1800), isManual: false)
        )
        let manuallyChosen = PhoneHistorySelectionLogic.reconcile(
            current: date(1200), isManual: true, points: firstPoints, window: window
        )
        XCTAssertEqual(manuallyChosen, PhoneHistorySelectionResult(selectedAt: date(1200), isManual: true))
        let freshPoints = [point(600), point(1800), point(3000)]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(1200), isManual: true, points: freshPoints, window: window),
            PhoneHistorySelectionResult(selectedAt: date(1200), isManual: true),
            "用户手动选点仍在窗内，即使出现更新记录也不跳走"
        )
        let laterWindow = DateInterval(start: date(2400), end: date(3600))
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(1200), isManual: true, points: freshPoints, window: laterWindow),
            PhoneHistorySelectionResult(selectedAt: date(3000), isManual: false),
            "越界重置到范围内最新后回到自动默认"
        )
        let laterPoints = [point(2400), point(3000), point(3600)]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(3000), isManual: false, points: laterPoints, window: laterWindow),
            PhoneHistorySelectionResult(selectedAt: date(3600), isManual: false),
            "未手动选点时新快照的最新判定继续能更新"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(3000), isManual: true, points: [] as [PhoneStatusHistoryPoint], window: laterWindow),
            PhoneHistorySelectionResult(selectedAt: nil, isManual: false)
        )
    }

    func testClampedDateAndMatchingPointUseStrictOneSecondTolerance() {
        let window = DateInterval(start: date(0), end: date(3600))
        XCTAssertEqual(PhoneHistorySelectionLogic.clamped(date(-10), to: window), date(0))
        XCTAssertEqual(PhoneHistorySelectionLogic.clamped(date(1800), to: window), date(1800))
        XCTAssertEqual(PhoneHistorySelectionLogic.clamped(date(3610), to: window), date(3600))

        let first = point(1800, .mildDeviation)
        let second = point(2400, .similar)
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(1800), in: [first, second]), first)
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(1800.999), in: [first, second]), first)
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: date(1801), in: [first, second]))
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(2399.001), in: [first, second]), second)
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(2400.999), in: [first, second]), second)
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: date(2401), in: [first, second]))
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func timelinePoint(_ offset: TimeInterval, _ status: DeviationStatus = .similar,
        source: PhoneStatusTimelinePoint.Source = .backfill) -> PhoneStatusTimelinePoint {
        PhoneStatusTimelinePoint(
            asOf: date(offset), statusRaw: status.rawValue, source: source,
            recordedAt: date(offset + 30)
        )
    }

    func testMergedSelectionUsesLatestPointAndKeepsManualGapAcrossReconciliation() {
        let window = DateInterval(start: date(0), end: date(3600))
        let points = [
            timelinePoint(300, .similar, source: .realtime), timelinePoint(600, .mildDeviation),
            timelinePoint(900, .abstained), timelinePoint(1500, .obviousDeviation),
        ]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(1500), isManual: false)
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(1200), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(1200), isManual: true),
            "缺口中手动选点保留，不吸附到补算 900 或后面 1500"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(3601), isManual: true, points: points, window: window),
            PhoneHistorySelectionResult(selectedAt: date(1500), isManual: false)
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: date(300), isManual: true, points: [] as [PhoneStatusHistoryPoint], window: window),
            PhoneHistorySelectionResult(selectedAt: nil, isManual: false)
        )
    }

    func testMergedMatchingPointDistinguishesRealtimeAndBackfillWithinOneSecond() {
        let live = timelinePoint(600, .similar, source: .realtime)
        let backfill = timelinePoint(900, .mildDeviation)
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(600), in: [live, backfill]), live)
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(600.999), in: [live, backfill]), live)
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: date(601), in: [live, backfill]))
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(899.001), in: [live, backfill]), backfill)
        XCTAssertEqual(PhoneHistorySelectionLogic.matchingPoint(at: date(900.999), in: [live, backfill]), backfill)
        XCTAssertNil(PhoneHistorySelectionLogic.matchingPoint(at: date(901), in: [live, backfill]))
    }


    private func timelinePoint(on start: Date, offset: TimeInterval, _ status: DeviationStatus = .similar) -> PhoneStatusTimelinePoint {
        PhoneStatusTimelinePoint(
            asOf: start.addingTimeInterval(offset), statusRaw: status.rawValue, source: .backfill,
            recordedAt: start.addingTimeInterval(offset + 30)
        )
    }
    /// 011q-19：下卡固定本地自然日全天；今天截止当前（快照更晚时至少可见快照的 asOf），历史日完整。
    func testDayContextUsesFullLocalDateAndCapsTodayAtCurrentTime() {
        let calendar = utcCalendar
        let start = calendar.startOfDay(for: base)
        let now = start.addingTimeInterval(11 * 3_600)
        let asOf = start.addingTimeInterval(10.5 * 3_600)

        let today = PhoneHistorySelectionLogic.dayContext(asOf: asOf, now: now, calendar: calendar)
        XCTAssertEqual(today.window.start, start)
        XCTAssertEqual(today.window.end, start.addingTimeInterval(86_400))
        XCTAssertEqual(today.selectableEnd, now)
        XCTAssertTrue(today.isToday)

        let fixedFixture = PhoneHistorySelectionLogic.dayContext(
            asOf: asOf, now: now, calendar: calendar, isFixture: true
        )
        XCTAssertEqual(fixedFixture.selectableEnd, asOf, "固定样例的当前时刻必须是冻结的 asOf，不能被真实挂钟推过样例数据")
        XCTAssertTrue(fixedFixture.isToday)

        let snapshotAhead = PhoneHistorySelectionLogic.dayContext(
            asOf: asOf, now: start.addingTimeInterval(9 * 3_600), calendar: calendar
        )
        XCTAssertEqual(snapshotAhead.selectableEnd, asOf, "固定时钟的 asOf 不得被真实 now 截断")

        let past = PhoneHistorySelectionLogic.dayContext(
            asOf: start.addingTimeInterval(-3_600), now: now, calendar: calendar
        )
        XCTAssertFalse(past.isToday)
        XCTAssertEqual(past.window.start, start.addingTimeInterval(-86_400))
        XCTAssertEqual(past.window.end, start)
        XCTAssertEqual(past.selectableEnd, past.window.end)
    }

    /// 011q-19：今天默认当前；历史日默认最后一个有效判定（跳过证据不足）；空日居中；
    /// 手动选到的缺测时点保留、不吸附，越出今天或日界才回自动默认。
    func testDayReconciliationUsesCurrentLastValidOrMidpointAndKeepsManualGaps() {
        let calendar = utcCalendar
        let start = calendar.startOfDay(for: base)
        let today = PhoneHistorySelectionLogic.dayContext(
            asOf: start.addingTimeInterval(8 * 3_600), now: start.addingTimeInterval(11 * 3_600), calendar: calendar
        )
        let points = [timelinePoint(on: start, offset: 7_200), timelinePoint(on: start, offset: 10_800, .abstained), timelinePoint(on: start, offset: 14_400, .mildDeviation)]

        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: points, context: today),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(11 * 3_600), isManual: false)
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: start.addingTimeInterval(18_000), isManual: true, points: points, context: today),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(18_000), isManual: true), "今天缺测时点也保留，不吸附"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: start.addingTimeInterval(12 * 3_600), isManual: true, points: points, context: today),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(11 * 3_600), isManual: false), "今天未来超出当前，回自动默认"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: start.addingTimeInterval(-1), isManual: true, points: points, context: today),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(11 * 3_600), isManual: false)
        )

        let past = PhoneHistoryDayContext(
            window: DateInterval(start: start.addingTimeInterval(-86_400), end: start),
            selectableEnd: start, isToday: false
        )
        let pastPoints = [timelinePoint(on: start, offset: -25_200, .similar), timelinePoint(on: start, offset: -10_800, .obviousDeviation), timelinePoint(on: start, offset: -7_200, .abstained)]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: pastPoints, context: past),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(-10_800), isManual: false),
            "历史日默认最后有效点，不取只有证据不足的尾点"
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: start.addingTimeInterval(-20_000), isManual: true, points: pastPoints, context: past),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(-20_000), isManual: true)
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: [timelinePoint(on: start, offset: -7_200, .abstained)], context: past),
            PhoneHistorySelectionResult(selectedAt: past.window.start.addingTimeInterval(past.window.duration / 2), isManual: false),
            "无有效点（含只有证据不足）固定居中"
        )
    }

    func testEmptyTodayAfternoonIsClampedToCurrentAndZoomIsAlwaysTwoHours() {
        let calendar = utcCalendar
        let start = calendar.startOfDay(for: base)
        let afternoon = PhoneHistorySelectionLogic.dayContext(
            asOf: start.addingTimeInterval(18 * 3_600), now: start.addingTimeInterval(18 * 3_600), calendar: calendar
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: [], context: afternoon),
            PhoneHistorySelectionResult(selectedAt: start.addingTimeInterval(12 * 3_600), isManual: false),
            "空日居中；下午居中时刻仍在今天可选范围内"
        )
        let morning = PhoneHistorySelectionLogic.dayContext(
            asOf: start.addingTimeInterval(10 * 3_600), now: start.addingTimeInterval(10 * 3_600), calendar: calendar
        )
        XCTAssertEqual(
            PhoneHistorySelectionLogic.reconcile(current: nil, isManual: false, points: [], context: morning),
            PhoneHistorySelectionResult(selectedAt: morning.window.start.addingTimeInterval(10 * 3_600), isManual: false),
            "空日居中若超过今天的最大可选当前时刻，则限制到当前时刻"
        )

        let selected = start.addingTimeInterval(14.5 * 3_600)
        let zoom = PhoneHistorySelectionLogic.zoomWindow(centeredAt: selected)
        XCTAssertEqual(zoom.start, selected.addingTimeInterval(-3_600))
        XCTAssertEqual(zoom.end, selected.addingTimeInterval(3_600))
        XCTAssertEqual(zoom.duration, 7_200)
        let points = [timelinePoint(on: start, offset: 13.5 * 3_600), timelinePoint(on: start, offset: 14.5 * 3_600), timelinePoint(on: start, offset: 15.5 * 3_600)]
        XCTAssertEqual(
            PhoneHistorySelectionLogic.points(in: zoom, from: points).map(\.asOf),
            [points[0].asOf, points[1].asOf, points[2].asOf], "两小时窗口含两端两秒之前的边界点，不凭空生成点"
        )
        XCTAssertTrue(PhoneHistorySelectionLogic.points(in: zoom, from: [timelinePoint(on: start, offset: 13.5 * 3_600 - 0.1)]).isEmpty)
    }

    /// 011q-19：放大窗始终按选时 ±1 小时；选时靠近自然日两端时窗口可跨日，但宽度不缩为日界内片段。
    func testZoomWindowKeepsTwoHoursAtLocalDayBoundaries() {
        let calendar = utcCalendar
        let start = calendar.startOfDay(for: base)
        let midnight = PhoneHistorySelectionLogic.zoomWindow(centeredAt: start)
        XCTAssertEqual(midnight.start, start.addingTimeInterval(-3_600))
        XCTAssertEqual(midnight.end, start.addingTimeInterval(3_600))
        XCTAssertEqual(midnight.duration, 7_200, "00:00 放大窗仍是跨前一日 23:00–01:00 的完整两小时")
        let evening = start.addingTimeInterval(23.75 * 3_600)
        let late = PhoneHistorySelectionLogic.zoomWindow(centeredAt: evening)
        XCTAssertEqual(late.start, start.addingTimeInterval(22.75 * 3_600))
        XCTAssertEqual(late.end, start.addingTimeInterval(24.75 * 3_600))
        XCTAssertEqual(late.duration, 7_200, "23:45 放大窗仍是 22:45–00:45，不截断右段")
        let crossDay = [timelinePoint(on: start, offset: -1_800), timelinePoint(on: start, offset: 1_800)]
        XCTAssertEqual(PhoneHistorySelectionLogic.points(in: midnight, from: crossDay).map(\.asOf), crossDay.map(\.asOf))
    }

    /// 011q-19 复核：历史日滑块最右是所选自然日的 24:00，不能显示次日日期。
    func testDaySelectionTextUsesSelectedDay2400InsteadOfNextCalendarDate() {
        let calendar = utcCalendar
        let start = calendar.startOfDay(for: base)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        let window = DateInterval(start: start, end: end)
        let prefix = "\(calendar.component(.month, from: start))月\(calendar.component(.day, from: start))日"
        XCTAssertEqual(PhoneHistorySelectionLogic.daySelectionText(for: end, in: window, calendar: calendar), prefix + " 24:00")
        XCTAssertEqual(PhoneHistorySelectionLogic.daySelectionText(for: end.addingTimeInterval(-1), in: window, calendar: calendar), prefix + " 23:59")
        XCTAssertEqual(PhoneHistorySelectionLogic.daySelectionText(for: start, in: window, calendar: calendar), prefix + " 00:00")
        XCTAssertFalse(PhoneHistorySelectionLogic.daySelectionText(for: end, in: window, calendar: calendar).contains("\(calendar.component(.day, from: end))日"))
    }
}
