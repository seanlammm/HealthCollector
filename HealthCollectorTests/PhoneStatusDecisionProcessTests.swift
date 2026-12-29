import XCTest
import HealthSyncCore
@testable import HealthCollector

final class PhoneStatusDecisionProcessTests: XCTestCase {
    private func distribution(p05: Double, p10: Double, p90: Double, p95: Double) throws -> BaselineDistribution {
        let json = "{\"sampleCount\":21,\"median\":10,\"mad\":4,\"p05\":\(p05),\"p10\":\(p10),\"p90\":\(p90),\"p95\":\(p95),\"minValue\":0,\"maxValue\":20}"
        return try HealthSyncJSON.decode(BaselineDistribution.self, from: Data(json.utf8))
    }

    func testSubstitutionPreservesOrderingAtBoundariesAndShowsTolerance() throws {
        let d = try distribution(p05: 50, p10: 55, p90: 70, p95: 75.96)
        XCTAssertEqual(d.classify(76), .obviousHigher)
        let text = PhoneStatusDecisionFormulaText.substitution(value: 76, band: .obviousHigher, distribution: d, unit: "count/min")
        XCTAssertTrue(text.contains("76.0 count/min：值 v > P95 75.96 count/min + ε"), text)
        XCTAssertFalse(text.contains("P95 76.0"), "不得把阈值四舍五入到和值相等而写出假不等式：\(text)")
        XCTAssertEqual(d.classify(d.p95 + 1e-13), .mildHigher, "边界容差内归较温和一档：P95 边界属于轻微偏高")
        XCTAssertEqual(d.classify(d.p95 + 1e-8), .obviousHigher, "超出容差才升一档")
        XCTAssertEqual(BaselineDistribution.boundaryTolerance(d.p95), max(1e-12, abs(d.p95) * 1e-12))
    }

    func testSubstitutionCoversAllFiveBandsWithExactThresholds() throws {
        let d = try distribution(p05: 1, p10: 2, p90: 18, p95: 19)
        let cases: [(Double, BaselineBand, String)] = [
            (0, .obviousLower, "值 v < P5 1.0 ms − ε → 明显偏离（偏低）"),
            (1.5, .mildLower, "P5 1.0 ms − ε ≤ 值 v < P10 2.0 ms − ε → 轻微偏离（偏低）"),
            (10, .similar, "P10 2.0 ms − ε ≤ 值 v ≤ P90 18.0 ms + ε → 与平时相近（范围内）"),
            (18.5, .mildHigher, "P90 18.0 ms + ε < 值 v ≤ P95 19.0 ms + ε → 轻微偏离（偏高）"),
            (20, .obviousHigher, "值 v > P95 19.0 ms + ε → 明显偏离（偏高）")
        ]
        for (value, band, expected) in cases {
            XCTAssertEqual(d.classify(value), band)
            let text = PhoneStatusDecisionFormulaText.substitution(value: value, band: band, distribution: d, unit: "ms")
            XCTAssertTrue(text.contains(expected), text)
        }
    }

    private func participant(_ metric: BaselineMetric, _ band: BaselineBand) -> PhoneStatusDecisionFormulaText.JointParticipant {
        .init(metric: metric, band: band)
    }

    func testJointCalculationDistinguishesAllSimilarAndSingleDirection() {
        let allSimilar = [participant(.heartRate, .similar), participant(.hrvSDNN, .similar), participant(.hrvRMSSD, .similar)]
        let similarText = PhoneStatusDecisionFormulaText.jointCalculation(
            participants: allSimilar, band: .similar, status: .similar, abstentionReason: nil,
            conflictingMetrics: [], isTriggerEligible: false
        )
        XCTAssertTrue(similarText.contains("全部参与指标均为与平时相近，没有偏离方向可比较"), similarText)
        XCTAssertTrue(similarText.contains("是否达到提醒条件：否"), similarText)
        XCTAssertFalse(similarText.contains("原始方向一致"), "全相近不能声称发生了方向比较：\(similarText)")

        let single = [participant(.heartRate, .obviousHigher), participant(.hrvSDNN, .similar), participant(.hrvRMSSD, .similar)]
        let singleText = PhoneStatusDecisionFormulaText.jointCalculation(
            participants: single, band: .obviousHigher, status: .obviousDeviation, abstentionReason: nil,
            conflictingMetrics: [], isTriggerEligible: true
        )
        XCTAssertTrue(singleText.contains("仅 心率「明显偏离（偏高）」有偏离方向，无需与其他偏离指标比较"), singleText)
        XCTAssertTrue(singleText.contains("是否达到提醒条件：是"), singleText)
        XCTAssertFalse(singleText.contains("原始方向一致"), singleText)
    }

    func testJointCalculationExplainsSameDirectionSeverityAndTieOrder() {
        let sameDirection = [participant(.heartRate, .mildHigher), participant(.hrvSDNN, .obviousHigher), participant(.hrvRMSSD, .similar)]
        let text = PhoneStatusDecisionFormulaText.jointCalculation(
            participants: sameDirection, band: .obviousHigher, status: .obviousDeviation, abstentionReason: nil,
            conflictingMetrics: [], isTriggerEligible: true
        )
        XCTAssertTrue(text.contains("原始方向一致（均偏高）"), text)
        XCTAssertTrue(text.contains("取最严重档"), text)
        XCTAssertTrue(text.contains("→ 明显偏离（偏高）"), text)
        XCTAssertTrue(text.contains("心率变异性 SDNN「明显偏离（偏高）」"), text)
        XCTAssertFalse(text.contains("同为最高档"), text)

        let tied = [participant(.heartRate, .obviousHigher), participant(.hrvSDNN, .obviousHigher), participant(.hrvRMSSD, .similar)]
        let tiedText = PhoneStatusDecisionFormulaText.jointCalculation(
            participants: tied, band: .obviousHigher, status: .obviousDeviation, abstentionReason: nil,
            conflictingMetrics: [], isTriggerEligible: true
        )
        XCTAssertTrue(tiedText.contains("同为最高档 2 项，按固定指标顺序（心率、SDNN、RMSSD）取先者 心率"), tiedText)
        XCTAssertFalse(tiedText.contains("等权比较"), "这里不做加权或平均，不能写等权比较：\(tiedText)")
    }

    func testJointCalculationConflictListsConflictingBandsAndAbstains() {
        let conflict = [participant(.heartRate, .obviousHigher), participant(.hrvSDNN, .mildLower), participant(.hrvRMSSD, .similar)]
        let text = PhoneStatusDecisionFormulaText.jointCalculation(
            participants: conflict, band: nil, status: .abstained, abstentionReason: .conflictingAcuteMetrics,
            conflictingMetrics: [.heartRate, .hrvSDNN], isTriggerEligible: false
        )
        XCTAssertTrue(text.contains("心率「明显偏离（偏高）」 与 心率变异性 SDNN「轻微偏离（偏低）」"), text)
        XCTAssertTrue(text.contains("原始方向不一致（偏高与偏低同时出现）"), text)
        XCTAssertTrue(text.contains("弃权、不输出三档"), text)
        XCTAssertFalse(text.contains("是否达到提醒条件"), text)

        let abstained = PhoneStatusDecisionFormulaText.jointCalculation(
            participants: [], band: nil, status: .abstained, abstentionReason: .noFreshAcuteMetric,
            conflictingMetrics: [], isTriggerEligible: false
        )
        XCTAssertTrue(abstained.contains("本次不输出三档"), abstained)
        XCTAssertTrue(abstained.contains(DeviationAbstentionReason.noFreshAcuteMetric.displayName), abstained)
    }
}
