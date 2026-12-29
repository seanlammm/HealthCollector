import XCTest
@testable import HealthSyncCore
import Foundation

private final class BaselineReconciliationTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "UTC")!
        return value
    }

    private var asOf: Date { date(2026, 12, 16, 12, 20) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func day(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
        let shifted = calendar.date(byAdding: .day, value: -daysAgo, to: asOf)!
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: shifted)!
    }

    private func obs(
        _ id: String,
        _ value: Double = 70,
        at when: Date,
        unit: String? = nil,
        arrivalAt: Date? = nil,
        sampleEndedAt: Date? = nil,
        activity: BaselineActivityContext = .unknown,
        quality: BaselineObservationQuality = .accepted
    ) -> BaselineObservation {
        BaselineObservation(
            id: id, metric: .heartRate, value: value, unit: unit,
            sampledAt: when, sampleEndedAt: sampleEndedAt, arrivalAt: arrivalAt,
            activity: activity, quality: quality
        )
    }

    private func reasons(_ row: BaselineReconciliationRow) -> [BaselineReconciliationExclusionReason: Int] {
        Dictionary(uniqueKeysWithValues: row.exclusionReasons.map { ($0.reason, $0.count) })
    }

    // 011r：同一份原始有效样本必须在 7 天全天、30 天同时段、90 天长期三种参考基线里逐条对平。
    func testReconciliationAccountsEveryRawValidSampleAndAppliesExclusionsOnlyToCorrectReference() {
        var observations: [BaselineObservation] = []
        for d in 1...20 {
            observations.append(obs("base-\(d)-05", 70 + Double(d % 5), at: day(d, 12, 5)))
            observations.append(obs("base-\(d)-15", 71 + Double(d % 5), at: day(d, 12, 15)))
        }
        let first = observations[0]
        let duplicate = BaselineObservation(
            id: first.id, metric: .heartRate, value: first.value, unit: first.unit,
            sampledAt: first.sampledAt, arrivalAt: first.sampledAt.addingTimeInterval(60)
        )

        let exerciseAt = day(2, 12, 10)
        let sleepAt = day(3, 12, 10)
        let illnessAt = day(15, 12, 10)
        observations += [
            duplicate,
            obs("hr-exercise", 135, at: exerciseAt,
                activity: BaselineActivityContext(level: .high, evidenceSampleIDs: ["workout-1"])),
            obs("hr-sleep", 55, at: sleepAt,
                activity: BaselineActivityContext(level: .low, evidenceSampleIDs: ["sleep-1"])),
            obs("hr-illness", 88, at: illnessAt),
            obs("hr-other-time", 66, at: day(1, 1, 0)),
            obs("hr-old", 64, at: day(40, 12, 5)),
            // 以下是原始记录，但不算“原始有效”样本：quality / 数值 / 单位 / 倒置 / 未来。
            obs("invalid-rejected", 80, at: day(4, 12, 5), quality: .rejected),
            obs("invalid-unit", 80, at: day(4, 12, 10), unit: "%"),
            obs("invalid-nan", .nan, at: day(4, 12, 15)),
            obs("invalid-reversed", 80, at: day(5, 12, 5), sampleEndedAt: day(5, 12, 4)),
            obs("invalid-future-arrival", 80, at: day(5, 12, 10), arrivalAt: asOf.addingTimeInterval(60)),
            obs("invalid-future-sample", 80, at: asOf.addingTimeInterval(60)),
        ]
        let exclusions = [
            BaselineExcludedInterval(id: "exercise", kind: .confirmedExercise,
                start: day(2, 12, 9), end: day(2, 12, 11), confirmedAt: asOf.addingTimeInterval(-60)),
            BaselineExcludedInterval(id: "sleep", kind: .confirmedSleep,
                start: day(3, 12, 9), end: day(3, 12, 11), confirmedAt: asOf.addingTimeInterval(-60)),
            BaselineExcludedInterval(id: "illness", kind: .confirmedIllness,
                start: day(15, 12, 9), end: day(15, 12, 11), confirmedAt: asOf.addingTimeInterval(-60)),
        ]
        let policy = BaselinePolicy.candidateV1
        let primaryContext = BaselineContextKey(
            time: .timeOfDay(policy.timeOfDayBand(minuteOfDay: 12 * 60 + 20)), activity: nil
        )
        let evaluation = BaselineEngine.build(
            observations: observations, asOf: asOf, calendar: calendar, confirmedExclusions: exclusions
        )
        XCTAssertEqual(evaluation.exclusions.duplicateCount, 1)
        XCTAssertEqual(evaluation.exclusions.confirmedIllnessExcludedCount, 1)

        let rows = BaselineReconciliationEngine.build(
            observations: observations, evaluation: evaluation, primaryContext: primaryContext,
            calendar: calendar, confirmedExclusions: exclusions
        )
        XCTAssertEqual(rows.count, 9)
        XCTAssertEqual(Set(rows.map(\.metric)), Set(BaselineReconciliationEngine.metrics))
        XCTAssertTrue(rows.allSatisfy(\.reconciles))

        let primary = rows.first {
            $0.metric == .heartRate && $0.reference == .primarySameTime
        }!
        XCTAssertEqual(primary.rawValidCount, 46)
        XCTAssertEqual(primary.includedCount, 42)
        XCTAssertEqual(primary.excludedCount, 4)
        XCTAssertEqual(reasons(primary), [
            .duplicate: 1, .confirmedIllness: 1, .outsideLookbackWindow: 1,
            .outsideSameTimeReference: 1,
        ])
        XCTAssertEqual(primary.context, primaryContext)
        XCTAssertNotNil(primary.baselineVersionID)
        XCTAssertEqual(primary.windowStart, day(30, 0, 0))
        XCTAssertEqual(primary.windowEnd, day(0, 0, 0))
        XCTAssertEqual(primary.sampleUtilization ?? -1, 42.0 / 46.0, accuracy: 1e-12)

        let auxiliary = rows.first {
            $0.metric == .heartRate && $0.reference == .recentAllDayAuxiliary
        }!
        XCTAssertEqual(auxiliary.rawValidCount, 46)
        XCTAssertEqual(auxiliary.includedCount, 15)
        XCTAssertEqual(auxiliary.excludedCount, 31)
        XCTAssertEqual(reasons(auxiliary), [
            .duplicate: 1, .confirmedIllness: 1, .confirmedExercise: 1, .confirmedSleep: 1,
            .outsideLookbackWindow: 27,
        ])
        XCTAssertEqual(auxiliary.windowStart, day(7, 0, 0))
        XCTAssertEqual(auxiliary.windowEnd, day(0, 0, 0))
        XCTAssertEqual(auxiliary.sampleUtilization ?? -1, 15.0 / 46.0, accuracy: 1e-12)

        let primaryVersion = evaluation.version(
            metric: .heartRate, context: primaryContext, lookback: .primary
        )!
        let primaryEvidence = Set(primaryVersion.evidence.map(\.id))
        XCTAssertTrue(primaryEvidence.contains("hr-exercise"), "30 天同时段不按活动过滤")
        XCTAssertTrue(primaryEvidence.contains("hr-sleep"), "30 天同时段只排除已确认生病")
        XCTAssertTrue(primaryEvidence.contains("base-1-05"), "活动未知的历史样本仍保留")
        XCTAssertFalse(primaryEvidence.contains("hr-illness"))

        let sevenDayVersion = evaluation.sevenDayAllDayVersion(for: .heartRate)!
        let sevenDayEvidence = Set(sevenDayVersion.evidence.map(\.id))
        XCTAssertFalse(sevenDayEvidence.contains("hr-exercise"), "运动只从 7 天全天排除")
        XCTAssertFalse(sevenDayEvidence.contains("hr-sleep"), "睡眠只从 7 天全天排除")
        XCTAssertFalse(sevenDayEvidence.contains("hr-illness"))
        XCTAssertTrue(sevenDayEvidence.contains("hr-other-time"), "7 天全天包含其他钟点")
        XCTAssertTrue(sevenDayEvidence.contains("base-1-05"))

        let longTerm = rows.first {
            $0.metric == .heartRate && $0.reference == .longTermSameTime
        }!
        XCTAssertEqual(longTerm.rawValidCount, 46)
        XCTAssertEqual(longTerm.includedCount, 43)
        XCTAssertEqual(longTerm.excludedCount, 3)
        XCTAssertEqual(reasons(longTerm), [
            .duplicate: 1, .confirmedIllness: 1, .outsideSameTimeReference: 1,
        ])
        XCTAssertEqual(longTerm.context, primaryContext)
        let longTermVersion = evaluation.version(
            metric: .heartRate, context: primaryContext, lookback: .longTerm
        )!
        let longTermEvidence = Set(longTermVersion.evidence.map(\.id))
        XCTAssertTrue(longTermEvidence.contains("hr-exercise"), "90 天长期不按活动过滤")
        XCTAssertTrue(longTermEvidence.contains("hr-sleep"))
        XCTAssertTrue(longTermEvidence.contains("hr-old"), "90 天长期包含 40 天前的合格样本")
        XCTAssertTrue(longTermEvidence.contains("base-1-05"))
        XCTAssertFalse(longTermEvidence.contains("hr-illness"))
        XCTAssertFalse(longTermEvidence.contains("hr-other-time"))
        XCTAssertEqual(longTerm.windowStart, day(90, 0, 0))
        XCTAssertEqual(longTerm.windowEnd, day(0, 0, 0))
        XCTAssertEqual(longTerm.sampleUtilization ?? -1, 43.0 / 46.0, accuracy: 1e-12)

        // 011v：每个指标 × 三项独立基线的利用率 = 实际参与 ÷ 原始有效；
        // 覆盖率沿用该版本成熟度评估的有效天 ÷ 观测跨度，并同时给出原始计数。
        for (row, version) in [(primary, primaryVersion), (auxiliary, sevenDayVersion), (longTerm, longTermVersion)] {
            XCTAssertEqual(row.coverage, version.maturity.coverage)
            XCTAssertEqual(row.effectiveDayCount, version.maturity.effectiveDayCount)
            XCTAssertEqual(row.observedDaySpan, version.maturity.observedDaySpan)
            let coverage = row.coverage ?? -1
            let effectiveDays = row.effectiveDayCount ?? -1
            let spanDays = row.observedDaySpan ?? 0
            XCTAssertEqual(coverage, Double(effectiveDays) / Double(spanDays), accuracy: 1e-12)
            XCTAssertEqual(row.sampleUtilization ?? -1, Double(row.includedCount) / Double(row.rawValidCount), accuracy: 1e-12)
            XCTAssertEqual(row.sampleUtilization ?? -1, 1 - Double(row.excludedCount) / Double(row.rawValidCount), accuracy: 1e-12)
        }

        // 原始记录不删除：无效/未来/重复的输入仍在传入数组里，对账只降计数不改写原始数据。
        XCTAssertEqual(observations.count, 52)
        XCTAssertEqual(observations.filter { $0.id == "invalid-rejected" }.count, 1)
    }

    func testNoBaselineVersionExplainsAllExcludedSamples() {
        let sample = obs("lonely", 70, at: day(1, 12, 5))
        let evaluation = BaselineEngine.build(observations: [], asOf: asOf, calendar: calendar)
        let context = BaselineContextKey(
            time: .timeOfDay(BaselinePolicy.candidateV1.timeOfDayBand(minuteOfDay: 12 * 60 + 20)), activity: nil
        )
        let rows = BaselineReconciliationEngine.build(
            observations: [sample], evaluation: evaluation, primaryContext: context, calendar: calendar
        )
        let heart = rows.filter { $0.metric == .heartRate }
        XCTAssertEqual(heart.count, 3)
        XCTAssertEqual(Set(heart.map(\.reference)), Set([.primarySameTime, .recentAllDayAuxiliary, .longTermSameTime]))
        XCTAssertTrue(heart.allSatisfy { $0.rawValidCount == 1 && $0.includedCount == 0 })
        XCTAssertTrue(heart.allSatisfy { $0.excludedCount == 1 && $0.reconciles })
        XCTAssertTrue(heart.allSatisfy { reasons($0) == [.noBaselineVersion: 1] })
        XCTAssertTrue(heart.allSatisfy { $0.baselineVersionID == nil })
        XCTAssertTrue(rows.filter { $0.metric != .heartRate }.allSatisfy { $0.rawValidCount == 0 })
        for row in heart {
            XCTAssertEqual(row.sampleUtilization ?? -1, 0, accuracy: 1e-12, "原始有效 > 0 时，实际参与 0 应显示 0%")
            XCTAssertNil(row.coverage, "没有基线版本时不能虚报覆盖率")
            XCTAssertNil(row.effectiveDayCount)
            XCTAssertNil(row.observedDaySpan)
        }
        for row in rows where row.metric != .heartRate {
            XCTAssertNil(row.sampleUtilization, "原始有效为 0 时利用率不定义，不能当作 0%")
            XCTAssertNil(row.coverage)
        }
    }
}
