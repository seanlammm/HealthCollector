import XCTest
import SwiftData
import HealthSyncCore
@testable import HealthCollector

@MainActor
final class SubjectiveRatingJudgmentCandidateSelectionTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let policy = DeviationPolicy.candidateV1.policyVersion

    private func entity(
        _ key: String,
        offset: TimeInterval,
        status: String = "similar",
        policyVersion: String? = nil,
        isDemo: Bool = false
    ) -> PhoneStatusHistoryEntity {
        PhoneStatusHistoryEntity(
            recordKey: key,
            isDemo: isDemo,
            asOf: base.addingTimeInterval(offset),
            recordedAt: base.addingTimeInterval(offset + 30),
            statusRaw: status,
            policyVersion: policyVersion ?? policy,
            ruleFingerprint: "fp-\(key)"
        )
    }

    func testCandidatesUseCurrentPolicyKnownStatusDemoAndInclusiveFourHourBoundary() {
        let entities = [
            entity("close", offset: 0, status: "obviousDeviation"),
            entity("tieA", offset: 3_600, status: "mildDeviation"),
            entity("tieB", offset: -3_600, status: "abstained"),
            entity("boundary-before", offset: -14_400, status: "mildDeviation"),
            entity("boundary-after", offset: 14_400, status: "similar"),
            entity("outside-before", offset: -14_401),
            entity("outside-after", offset: 14_401),
            entity("old-policy", offset: -5, policyVersion: "old-policy-v0"),
            entity("demo-row", offset: -5, isDemo: true),
            entity("unknown-status", offset: -2, status: "notAStatus"),
        ]
        let result = SubjectiveRatingJudgmentCandidateSelection.candidates(
            from: entities, isDemo: false, occurredAt: base, policyVersion: policy
        )
        XCTAssertEqual(
            result.map(\.recordKey),
            ["close", "tieB", "tieA", "boundary-before", "boundary-after"]
        )
        XCTAssertTrue(result.allSatisfy { $0.policyVersion == policy })
        XCTAssertTrue(result.allSatisfy { DeviationStatus(rawValue: $0.statusRaw) != nil })
        XCTAssertEqual(
            SubjectiveRatingJudgmentCandidateSelection.candidates(
                from: entities, isDemo: false, occurredAt: nil, policyVersion: policy
            ),
            []
        )
    }

    func testLinkDoesNotCoerceUnknownStatusOrOldPolicyRowsIntoAJudgment() {
        XCTAssertNil(SubjectiveRatingJudgmentCandidateSelection.link(
            from: entity("bad", offset: 0, status: "notAStatus")
        ))
        let known = entity("known", offset: 10, status: "abstained")
        let link = SubjectiveRatingJudgmentCandidateSelection.link(from: known)
        XCTAssertEqual(link?.recordKey, "known")
        XCTAssertEqual(link?.status, .abstained)
        XCTAssertEqual(link?.policyVersion, policy)
        XCTAssertEqual(link?.ruleFingerprint, "fp-known")
    }
}
