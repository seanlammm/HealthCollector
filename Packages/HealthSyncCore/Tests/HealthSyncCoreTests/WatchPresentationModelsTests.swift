import XCTest
@testable import HealthSyncCore

final class WatchPresentationModelsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(
        status: DeviationStatus = .similar,
        band: BaselineBand? = .similar,
        reason: DeviationAbstentionReason? = nil,
        latest: Date? = nil,
        scoreDirection: DeviationScoreDirection? = nil
    ) -> WatchComplicationSnapshot {
        WatchComplicationSnapshot(
            capturedAt: now,
            status: status,
            band: band,
            abstentionReason: reason,
            latestHeartRateSampledAt: latest ?? now.addingTimeInterval(-60),
            scoreDirection: scoreDirection
        )
    }

    private func scoreReport(direction: DeviationScoreDirection) -> DeviationScoreAssessment {
        DeviationScoreAssessment(
            asOf: now,
            timeZoneIdentifier: "UTC",
            policy: .current,
            metricResults: [],
            score: 34.2,
            band: .similar,
            direction: direction,
            availableMetrics: [],
            totalEffectiveWeight: 1,
            unavailableReason: nil,
            participantSampleIDs: [],
            participantWindowIDs: [],
            excludedObservationCount: 0
        )
    }

    private func assessment(
        status: DeviationStatus = .mildDeviation,
        band: BaselineBand? = .mildHigher,
        latest: Date? = nil,
        metricLatest: Date? = nil,
        scoreReport: DeviationScoreAssessment? = nil
    ) -> DeviationAssessment {
        let metricResult: [DeviationAcuteMetricResult]
        if let metricLatest {
            metricResult = [DeviationAcuteMetricResult(
                metric: .heartRate,
                freshSampleCount: 1,
                latestSampleID: "hr-1",
                latestValue: 81,
                latestSampledAt: metricLatest,
                lookbackViews: []
            )]
        } else {
            metricResult = []
        }
        return DeviationAssessment(
            asOf: now,
            evaluationAsOf: now,
            policyVersion: "test-policy",
            status: status,
            band: band,
            confidence: .standard,
            maturityPhase: .graded,
            maturitySource: .automatic,
            baselineVersionID: "baseline-1",
            selectedContext: nil,
            acuteMetricResults: metricResult,
            qualifyingHeartRateSampleIDs: [],
            qualifyingBaselineVersionIDs: [],
            qualifyingSpanSeconds: 0,
            qualifyingRunStartAt: nil,
            latestHeartRateSampledAt: latest,
            requiredSampleCount: 1,
            requiredSpanSeconds: 0,
            confirmationBasis: .heartRateOnly,
            supportingMetrics: [],
            isTriggerEligible: false,
            abstentionReason: status == .abstained ? .noFreshHeartRate : nil,
            scoreReport: scoreReport
        )
    }

    func testWatchPagesHaveTheExactFixedTwoPageOrderAndTitles() {
        XCTAssertEqual(WatchPage.allCases.count, 2)
        XCTAssertEqual(WatchPage.allCases.map(\.rawValue), [0, 1])
        XCTAssertEqual(WatchPage.allCases.map(\.displayName), [
            "状态", "Debug"
        ])
        XCTAssertEqual(WatchPage.allCases.map(\.id), [0, 1])
        XCTAssertTrue(WatchPage.allCases.allSatisfy { !$0.systemImage.isEmpty })
    }

    func testNilSnapshotIsNotSyncedAndNeverCarriesAPreviousThreeTierStatus() {
        let content = WatchComplicationResolver.content(snapshot: nil, now: now)
        XCTAssertEqual(content.state, .notSynced)
        XCTAssertEqual(content.displayText, "尚未同步")
        XCTAssertEqual(content.accessibilityText, "尚未同步")
        XCTAssertEqual(content.symbolName, "iphone")
        XCTAssertFalse(content.isThreeTier)
        XCTAssertNil(content.direction)
        // 未同步没有可沿用的采样时间，未来多久都不得变成真实基线不足或过期。
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: nil, now: now.addingTimeInterval(86_400)).state, .notSynced)
    }

    func testThreeTierStatusesCarryTheirDirectionInWords() {
        let cases: [(DeviationStatus, BaselineBand, WatchComplicationState, String, String)] = [
            (.similar, .similar, .similar, "与平时相近", "与平时\n相近"),
            (.mildDeviation, .mildLower, .mildDeviation, "轻微偏离（偏低）", "轻微\n偏离\n偏低"),
            (.mildDeviation, .mildHigher, .mildDeviation, "轻微偏离（偏高）", "轻微\n偏离\n偏高"),
            (.obviousDeviation, .obviousLower, .obviousDeviation, "明显偏离（偏低）", "明显\n偏离\n偏低"),
            (.obviousDeviation, .obviousHigher, .obviousDeviation, "明显偏离（偏高）", "明显\n偏离\n偏高")
        ]
        for (status, band, state, text, circular) in cases {
            let content = WatchComplicationResolver.content(
                snapshot: snapshot(status: status, band: band, latest: now.addingTimeInterval(-1)),
                now: now
            )
            XCTAssertEqual(content.state, state, "\(band)")
            XCTAssertEqual(content.direction, band.direction)
            XCTAssertEqual(content.displayText, text)
            XCTAssertEqual(content.circularDisplayText, circular)
            XCTAssertTrue(content.compactText.contains(band.displayName))
            XCTAssertTrue(content.isThreeTier)
        }
    }

    func testCircularCopyBreaksEveryStateAndDirectionWithoutEllipsisOrTruncation() {
        var contents: [(WatchComplicationContent, String)] = [
            (WatchComplicationContent(state: .similar), "与平时相近"),
            (WatchComplicationContent(state: .dataExpired), "数据过期"),
            (WatchComplicationContent(state: .baselineInsufficient), "基线不足"),
            (WatchComplicationContent(state: .notSynced), "尚未同步"),
            (WatchComplicationContent(state: .noValue), "—")
        ]
        for state in [WatchComplicationState.mildDeviation, .obviousDeviation] {
            contents.append((WatchComplicationContent(state: state), state.displayName))
            contents.append((WatchComplicationContent(state: state, direction: .within), state.displayName))
            contents.append((WatchComplicationContent(state: state, direction: .lower), "\(state.displayName)偏低"))
            contents.append((WatchComplicationContent(state: state, direction: .higher), "\(state.displayName)偏高"))
        }
        for state in [WatchComplicationState.similar, .dataExpired, .baselineInsufficient, .notSynced, .noValue] {
            for direction in [BaselineDirection.lower, .higher, .within] {
                contents.append((WatchComplicationContent(state: state, direction: direction), state.displayName))
            }
        }
        for (content, compactExpected) in contents {
            let text = content.circularDisplayText
            let lines = text.components(separatedBy: "\n")
            XCTAssertEqual(content.circularDisplayLines, lines)
            XCTAssertEqual(text.replacingOccurrences(of: "\n", with: ""), compactExpected)
            XCTAssertGreaterThanOrEqual(lines.count, 1)
            XCTAssertLessThanOrEqual(lines.count, 3)
            XCTAssertTrue(lines.allSatisfy { !$0.isEmpty && $0.count <= 3 }, text)
            XCTAssertFalse(text.contains("…"), text)
            XCTAssertFalse(text.contains("…"), content.displayText)
            XCTAssertFalse(text.contains("…"), content.accessibilityText)
        }
        let mild = WatchComplicationContent(state: .mildDeviation, direction: .higher)
        XCTAssertEqual(mild.displayText, "轻微偏离（偏高）")
        XCTAssertEqual(mild.accessibilityText, "轻微偏离，偏高")
        XCTAssertEqual(mild.symbolName, "arrow.up.circle.fill")
        XCTAssertEqual(mild.circularDisplayText, "轻微\n偏离\n偏高")
    }

    func testSimilarStatusKeepsTheSameSnapshotScoreDirectionInEveryTextSurface() {
        let expectations: [(DeviationScoreDirection?, String, String, String)] = [
            (.mixed, "与平时相近（方向不一致）", "方向不一致", "与平时相近，方向不一致"),
            (.lower, "与平时相近（偏低）", "偏低", "与平时相近，偏低"),
            (.higher, "与平时相近（偏高）", "偏高", "与平时相近，偏高"),
            (.centered, "与平时相近", "与平时相近", "与平时相近"),
            (nil, "与平时相近", "与平时相近", "与平时相近")
        ]
        for (scoreDirection, display, direction, accessibility) in expectations {
            let content = WatchComplicationResolver.content(
                snapshot: snapshot(latest: now.addingTimeInterval(-1), scoreDirection: scoreDirection),
                now: now
            )
            XCTAssertEqual(content.state, .similar)
            XCTAssertEqual(content.scoreDirection, scoreDirection)
            XCTAssertEqual(content.displayText, display)
            XCTAssertEqual(content.accessibilityText, accessibility)
            XCTAssertTrue(content.compactText.contains(direction), "\(String(describing: scoreDirection))")
            let circularJoined = content.circularDisplayText.replacingOccurrences(of: "\n", with: "")
            XCTAssertTrue(circularJoined.contains(direction), "\(String(describing: scoreDirection))")
            if let scoreDirection, scoreDirection != .centered {
                XCTAssertEqual(content.circularDisplayText, "与平时\n相近\n\(direction)")
                XCTAssertEqual(content.compactText, "与平时相近 \(direction)")
            } else {
                XCTAssertEqual(content.circularDisplayText, "与平时\n相近")
                XCTAssertEqual(content.compactText, "与平时相近")
            }
            // accessoryInline 的既有符号规则独立，不因新增文字方向而变成箭头。
            XCTAssertEqual(content.inlineDisplayText, "●")
            XCTAssertEqual(content.inlineTint, .green)
            XCTAssertEqual(content.symbolName, "equal.circle.fill")
        }
    }

    func testMildAndObviousScoreDirectionControlsTextAndNonInlineSymbolAndKeepsLegacyFallback() {
        for (status, band) in [(DeviationStatus.mildDeviation, BaselineBand.mildLower),
                               (DeviationStatus.obviousDeviation, BaselineBand.obviousHigher)] {
            let legacy = WatchComplicationResolver.content(snapshot: snapshot(status: status, band: band), now: now)
            XCTAssertFalse(legacy.displayText.contains("方向不一致"))
            let mixed = WatchComplicationResolver.content(
                snapshot: snapshot(status: status, band: band, scoreDirection: .mixed), now: now
            )
            XCTAssertEqual(mixed.displayText, "\(status.displayName)（方向不一致）")
            XCTAssertEqual(mixed.accessibilityText, "\(status.displayName)，方向不一致")
            XCTAssertTrue(mixed.compactText.hasSuffix("方向不一致"))
            XCTAssertTrue(mixed.circularDisplayText.hasSuffix("\n方向不一致"))
            // 图标与文字来自同一张手机快照；mixed 不沿用旧 band 的箭头，避免视觉猜测高低。
            XCTAssertEqual(mixed.symbolName, "exclamationmark.circle.fill")
            XCTAssertNotEqual(mixed.symbolName, legacy.symbolName)
            XCTAssertEqual(mixed.inlineDisplayText, legacy.inlineDisplayText)
        }
    }

    func testNonInlineSymbolsFollowAllScoreDirectionsWhileInlineStaysBaselineOnly() {
        let expectations: [(DeviationScoreDirection, String)] = [
            (.higher, "arrow.up.circle.fill"),
            (.lower, "arrow.down.circle.fill"),
            (.centered, "exclamationmark.circle.fill"),
            (.mixed, "exclamationmark.circle.fill")
        ]
        for state in [WatchComplicationState.mildDeviation, .obviousDeviation] {
            for (scoreDirection, expectedSymbol) in expectations {
                let content = WatchComplicationContent(
                    state: state, direction: .higher, scoreDirection: scoreDirection
                )
                XCTAssertEqual(content.symbolName, expectedSymbol, "\(state) \(scoreDirection)")
                if scoreDirection == .mixed {
                    XCTAssertTrue(content.displayText.contains("方向不一致"))
                    XCTAssertFalse(content.symbolName.contains("arrow"))
                }
                // 011f-3 的照片表盘 inline 独立规则不读取 symbolName，继续只看 band 旧方向。
                XCTAssertEqual(content.inlineDisplayText, state == .mildDeviation ? "▲" : "▲▲")
                XCTAssertEqual(content.inlineTint, state == .mildDeviation ? .yellow : .red)
            }
            let legacy = WatchComplicationContent(state: state, direction: .lower)
            XCTAssertEqual(legacy.symbolName, "arrow.down.circle.fill")
            XCTAssertNil(legacy.scoreDirection)
            let legacyNoDirection = WatchComplicationContent(state: state, direction: .none)
            XCTAssertEqual(legacyNoDirection.symbolName, "exclamationmark.circle.fill")
        }
    }

    func testInlineSymbolsEncodeThreeTiersWithDirectionAndNoExtraArrowsOrText() {
        let directions: [BaselineDirection?] = [nil, .within, .higher, .lower]
        for direction in directions {
            let similar = WatchComplicationContent(state: .similar, direction: direction)
            XCTAssertEqual(similar.inlineDisplayText, "●")
            XCTAssertEqual(similar.inlineTint, .green)
        }
        let cases: [(WatchComplicationState, BaselineDirection?, String, WatchInlineTint)] = [
            (.mildDeviation, .higher, "▲", .yellow),
            (.mildDeviation, .lower, "▼", .yellow),
            (.mildDeviation, .within, "轻微", .yellow),
            (.mildDeviation, nil, "轻微", .yellow),
            (.obviousDeviation, .higher, "▲▲", .red),
            (.obviousDeviation, .lower, "▼▼", .red),
            (.obviousDeviation, .within, "明显", .red),
            (.obviousDeviation, nil, "明显", .red)
        ]
        for (state, direction, expected, tint) in cases {
            let content = WatchComplicationContent(state: state, direction: direction)
            let text = content.inlineDisplayText
            XCTAssertEqual(text, expected, "\(state) \(String(describing: direction))")
            XCTAssertEqual(content.inlineTint, tint)
            XCTAssertFalse(text.contains("↑"), text)
            XCTAssertFalse(text.contains("↓"), text)
            XCTAssertFalse(text.contains("\n"), text)
            XCTAssertFalse(text.contains("…"), text)
        }
        let directionalStates: [WatchComplicationContent] = [
            WatchComplicationContent(state: .similar),
            WatchComplicationContent(state: .mildDeviation, direction: .higher),
            WatchComplicationContent(state: .mildDeviation, direction: .lower),
            WatchComplicationContent(state: .obviousDeviation, direction: .higher),
            WatchComplicationContent(state: .obviousDeviation, direction: .lower)
        ]
        // 系统统一着色丢掉颜色后，形状与数量仍能区分相近、轻微和高低、明显和高低。
        XCTAssertEqual(Set(directionalStates.map(\.inlineDisplayText)).count, 5)
    }

    func testInlineSymbolsWithoutDirectionUseTierTintAndNonDirectionalFallback() {
        for direction in [BaselineDirection?.none, BaselineDirection?.some(.within)] {
            let mild = WatchComplicationContent(state: .mildDeviation, direction: direction)
            XCTAssertEqual(mild.inlineDisplayText, "轻微")
            XCTAssertEqual(mild.inlineTint, .yellow)
            XCTAssertFalse(mild.inlineDisplayText.contains("▲"))
            XCTAssertFalse(mild.inlineDisplayText.contains("▼"))
            XCTAssertFalse(mild.inlineDisplayText.contains("偏高"))
            XCTAssertFalse(mild.inlineDisplayText.contains("偏低"))

            let obvious = WatchComplicationContent(state: .obviousDeviation, direction: direction)
            XCTAssertEqual(obvious.inlineDisplayText, "明显")
            XCTAssertEqual(obvious.inlineTint, .red)
            XCTAssertFalse(obvious.inlineDisplayText.contains("▲"))
            XCTAssertFalse(obvious.inlineDisplayText.contains("▼"))
            XCTAssertFalse(obvious.inlineDisplayText.contains("偏高"))
            XCTAssertFalse(obvious.inlineDisplayText.contains("偏低"))
        }
        XCTAssertEqual(WatchComplicationContent(state: .similar, direction: .higher).inlineDisplayText, "●")
        XCTAssertEqual(WatchComplicationContent(state: .similar, direction: .lower).inlineDisplayText, "●")
    }

    func testInlineSymbolsClearOldTierStatesAndKeepReadScreenDistinct() {
        let cases: [(WatchComplicationState, String)] = [
            (.dataExpired, "○"),
            (.baselineInsufficient, "—"),
            (.notSynced, "尚未同步"),
            (.noValue, "—")
        ]
        let directions: [BaselineDirection?] = [nil, .within, .higher, .lower]
        for (state, expected) in cases {
            for direction in directions {
                let content = WatchComplicationContent(state: state, direction: direction)
                XCTAssertEqual(content.inlineDisplayText, expected, "\(state) \(String(describing: direction))")
                XCTAssertNil(content.inlineTint)
                for stale in ["●", "▲", "▼", "↑", "↓"] {
                    XCTAssertFalse(content.inlineDisplayText.contains(stale), "\(content.inlineDisplayText) retains \(stale)")
                }
                XCTAssertFalse(content.inlineDisplayText.contains("…"))
            }
        }
        let baseline = WatchComplicationContent(state: .baselineInsufficient)
        let noValue = WatchComplicationContent(state: .noValue)
        XCTAssertEqual(baseline.inlineDisplayText, noValue.inlineDisplayText)
        XCTAssertEqual(baseline.accessibilityText, "基线不足")
        XCTAssertEqual(noValue.accessibilityText, "暂无有效值")
        XCTAssertNotEqual(baseline.accessibilityText, noValue.accessibilityText)
        XCTAssertNotEqual(WatchComplicationContent.dataExpired.inlineDisplayText, WatchComplicationContent(state: .similar).inlineDisplayText)
    }

    func testInlineSymbolsLeaveScreenReaderAndOtherFamiliesCopyIntact() {
        let mildHigher = WatchComplicationContent(state: .mildDeviation, direction: .higher)
        XCTAssertEqual(mildHigher.inlineDisplayText, "▲")
        XCTAssertEqual(mildHigher.displayText, "轻微偏离（偏高）")
        XCTAssertEqual(mildHigher.compactText, "轻微偏离 偏高")
        XCTAssertEqual(mildHigher.circularDisplayText, "轻微\n偏离\n偏高")
        XCTAssertEqual(mildHigher.circularDisplayLines, ["轻微", "偏离", "偏高"])
        XCTAssertEqual(mildHigher.accessibilityText, "轻微偏离，偏高")
        XCTAssertFalse(mildHigher.accessibilityText.contains("▲"))
        let obviousHigher = WatchComplicationContent(state: .obviousDeviation, direction: .higher)
        XCTAssertEqual(obviousHigher.inlineDisplayText, "▲▲")
        XCTAssertEqual(obviousHigher.accessibilityText, "明显偏离，偏高")
        XCTAssertEqual(obviousHigher.symbolName, "arrow.up.circle.fill")
        let obvious = WatchComplicationContent(state: .obviousDeviation)
        XCTAssertEqual(obvious.inlineDisplayText, "明显")
        XCTAssertEqual(obvious.displayText, "明显偏离")
        XCTAssertEqual(obvious.accessibilityText, "明显偏离")
        let expired = WatchComplicationContent(state: .dataExpired)
        XCTAssertEqual(expired.inlineDisplayText, "○")
        XCTAssertEqual(expired.displayText, "数据过期")
        XCTAssertEqual(expired.accessibilityText, "数据过期")
        XCTAssertEqual(expired.circularDisplayText, "数据\n过期")
        XCTAssertEqual(WatchComplicationContent(state: .baselineInsufficient).accessibilityText, "基线不足")
        XCTAssertEqual(WatchComplicationContent(state: .noValue).accessibilityText, "暂无有效值")
    }

    func testExactlyFourHoursIsFreshAndASubsecondMoreExpiresEveryStatus() {
        XCTAssertEqual(WatchComplicationResolver.freshnessWindowSeconds, 14_400)
        let edge = snapshot(status: .mildDeviation, band: .mildHigher, latest: now.addingTimeInterval(-14_400))
        let freshContent = WatchComplicationResolver.content(snapshot: edge, now: now)
        XCTAssertEqual(freshContent.state, .mildDeviation)
        XCTAssertEqual(freshContent.inlineDisplayText, "▲")
        XCTAssertEqual(freshContent.inlineTint, .yellow)

        let stale = snapshot(status: .mildDeviation, band: .mildHigher, latest: now.addingTimeInterval(-14_400.001))
        let content = WatchComplicationResolver.content(snapshot: stale, now: now)
        XCTAssertEqual(content.state, .dataExpired)
        XCTAssertNil(content.direction)
        XCTAssertEqual(content.displayText, "数据过期")
        XCTAssertEqual(content.inlineDisplayText, "○")
        XCTAssertNil(content.inlineTint)

        for (status, band) in [
            (DeviationStatus.similar, BaselineBand.similar),
            (.mildDeviation, .mildHigher),
            (.obviousDeviation, .obviousLower)
        ] {
            let expired = snapshot(status: status, band: band, latest: now.addingTimeInterval(-20_000))
            XCTAssertEqual(WatchComplicationResolver.content(snapshot: expired, now: now).state, .dataExpired)
        }
    }

    func testBaselineInsufficientWinsOverExpiryBetweenTheseStates() {
        let content = snapshot(
            status: .abstained,
            band: nil,
            reason: .insufficientHeartRateBaseline,
            latest: now.addingTimeInterval(-10_000)
        )
        let resolved = WatchComplicationResolver.content(snapshot: content, now: now)
        XCTAssertEqual(resolved.state, .baselineInsufficient)
        XCTAssertEqual(resolved.displayText, "基线不足")
    }

    func testAbstentionWithoutQualifyingBaselineDoesNotInheritThreeTierText() {
        let noFresh = snapshot(status: .abstained, band: nil, reason: .noFreshHeartRate, latest: now.addingTimeInterval(-60))
        let noFreshResolved = WatchComplicationResolver.content(snapshot: noFresh, now: now)
        XCTAssertEqual(noFreshResolved.state, .noValue)
        XCTAssertEqual(noFreshResolved.displayText, "—")
        let staleNoFresh = snapshot(status: .abstained, band: nil, reason: .noFreshHeartRate, latest: now.addingTimeInterval(-20_000))
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: staleNoFresh, now: now).state, .dataExpired)
        let future = snapshot(status: .abstained, band: nil, reason: .evaluationIsInFuture, latest: now.addingTimeInterval(60))
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: future, now: now).state, .noValue)
    }

    func testMissingBandForAThreeTierStatusFailsClosedToNoValue() {
        let incomplete = snapshot(status: .obviousDeviation, band: nil, latest: now.addingTimeInterval(-30))
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: incomplete, now: now).state, .noValue)
    }

    func testSnapshotFromAssessmentCopiesFieldsAndFallsBackToTheHeartRateMetricTimestamp() {
        let latest = now.addingTimeInterval(-123)
        let a = assessment(status: .obviousDeviation, band: .obviousHigher, latest: nil, metricLatest: latest)
        let s = WatchComplicationSnapshot(assessment: a)
        XCTAssertEqual(s.capturedAt, now)
        XCTAssertEqual(s.status, .obviousDeviation)
        XCTAssertEqual(s.band, .obviousHigher)
        XCTAssertEqual(s.latestHeartRateSampledAt, latest)
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: s, now: now).state, .obviousDeviation)
    }

    func testSnapshotFromAssessmentCarriesScoreDirectionForReadOnlyWatchText() {
        let latest = now.addingTimeInterval(-10)
        let report = scoreReport(direction: .mixed)
        let a = assessment(status: .similar, band: .similar, metricLatest: latest, scoreReport: report)
        let s = WatchComplicationSnapshot(assessment: a)
        XCTAssertEqual(s.scoreDirection, .mixed)
        let content = WatchComplicationResolver.content(snapshot: s, now: now)
        XCTAssertEqual(content.displayText, "与平时相近（方向不一致）")
        XCTAssertEqual(content.accessibilityText, "与平时相近，方向不一致")
        XCTAssertEqual(content.inlineDisplayText, "●")
    }

    func testScoreDirectionRoundTripsAndOldSnapshotWithoutTheFieldKeepsLegacyCopy() throws {
        let original = snapshot(status: .similar, band: .similar, scoreDirection: .mixed)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(WatchComplicationSnapshot.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.scoreDirection, .mixed)
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: decoded, now: now).displayText, "与平时相近（方向不一致）")
        let legacy = snapshot(status: .similar, band: .similar)
        let legacyData = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: legacyData, as: UTF8.self).contains("scoreDirection"))
        let legacyDecoded = try JSONDecoder().decode(WatchComplicationSnapshot.self, from: legacyData)
        XCTAssertNil(legacyDecoded.scoreDirection)
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: legacyDecoded, now: now).displayText, "与平时相近")
        let legacyContentData = try JSONEncoder().encode(WatchComplicationContent(state: .similar, direction: .within))
        XCTAssertFalse(String(decoding: legacyContentData, as: UTF8.self).contains("scoreDirection"))
    }

    func testSnapshotRoundTripsAndHasNoPendingInput() throws {
        let original = snapshot(status: .mildDeviation, band: .mildLower, latest: now.addingTimeInterval(-10))
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(WatchComplicationSnapshot.self, from: data)
        XCTAssertEqual(decoded, original)
        let json = String(decoding: data, as: UTF8.self).lowercased()
        XCTAssertFalse(json.contains("pending"))
        XCTAssertFalse(json.contains("todo"))
    }

    func testAllComplicationCopyIsFreeOfPendingAndBadgeWording() {
        var contents: [WatchComplicationContent] = [
            .notSynced, .noValue, .dataExpired, .baselineInsufficient
        ]
        for state in [WatchComplicationState.similar, .mildDeviation, .obviousDeviation] {
            for direction in [BaselineDirection.within, .lower, .higher] {
                contents.append(WatchComplicationContent(state: state, direction: direction))
            }
        }
        for content in contents {
            for text in [content.displayText, content.compactText, content.inlineDisplayText, content.circularDisplayText, content.accessibilityText] {
                for forbidden in ["待评", "待办", "角标", "未读", "提醒", "数量"] {
                    XCTAssertFalse(text.contains(forbidden), "\(text) contains \(forbidden)")
                }
            }
            XCTAssertFalse(content.symbolName.isEmpty)
        }
    }

    func testTimelineSchedulesAnExpiredEntryAtTheHeartRateExpiryAndRefreshesAfterIt() {
        let latest = now.addingTimeInterval(-100)
        let expiredSnapshot = snapshot(status: .obviousDeviation, band: .obviousHigher, latest: latest)
        let plan = WatchComplicationTimelineBuilder.plan(snapshot: expiredSnapshot, now: now)
        XCTAssertEqual(plan.entries.count, 2)
        XCTAssertEqual(plan.entries[0].date, now)
        XCTAssertEqual(plan.entries[0].content.state, .obviousDeviation)
        XCTAssertEqual(plan.entries[1].date, latest.addingTimeInterval(14_400))
        XCTAssertEqual(plan.entries[1].content.state, .dataExpired)
        XCTAssertEqual(plan.nextRefreshAt, latest.addingTimeInterval(14_401))
    }

    func testTimelineForNoValueOrInsufficientBaselineUsesOnlyFallbackRefresh() {
        let noValuePlan = WatchComplicationTimelineBuilder.plan(snapshot: nil, now: now)
        XCTAssertEqual(noValuePlan.entries.count, 1)
        XCTAssertEqual(noValuePlan.entries[0].content, .notSynced)
        XCTAssertEqual(noValuePlan.nextRefreshAt, now.addingTimeInterval(WatchComplicationTimelineBuilder.fallbackRefreshSeconds))

        let insufficient = snapshot(status: .abstained, band: nil, reason: .insufficientHeartRateBaseline, latest: now.addingTimeInterval(-1))
        let plan = WatchComplicationTimelineBuilder.plan(snapshot: insufficient, now: now)
        XCTAssertEqual(plan.entries.count, 1)
        XCTAssertEqual(plan.entries[0].content.state, .baselineInsufficient)
        XCTAssertEqual(plan.nextRefreshAt, now.addingTimeInterval(900))
    }

    func testTimelineAtASubSecondExpiredSampleHasNoStaleThreeTierEntry() {
        let latest = now.addingTimeInterval(-14_400.001)
        let stale = snapshot(status: .mildDeviation, band: .mildLower, latest: latest)
        let plan = WatchComplicationTimelineBuilder.plan(snapshot: stale, now: now)
        XCTAssertEqual(plan.entries.count, 1)
        XCTAssertEqual(plan.entries[0].content.state, .dataExpired)
        XCTAssertEqual(plan.nextRefreshAt, now.addingTimeInterval(WatchComplicationTimelineBuilder.fallbackRefreshSeconds))
    }

    func testHRVOnlyComplicationUsesJointEvidenceTimestampAndInclusiveFourHourExpiry() {
        let latest = now.addingTimeInterval(-100)
        let hrvOnly = WatchComplicationSnapshot(
            capturedAt: latest,
            status: .obviousDeviation,
            band: .obviousHigher,
            latestHeartRateSampledAt: nil,
            latestEvidenceSampledAt: latest
        )
        XCTAssertEqual(hrvOnly.freshnessReferenceAt, latest)
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: hrvOnly, now: now).state, .obviousDeviation)
        XCTAssertEqual(
            WatchComplicationResolver.content(snapshot: hrvOnly, now: latest.addingTimeInterval(14_400)).state,
            .obviousDeviation
        )
        XCTAssertEqual(
            WatchComplicationResolver.content(snapshot: hrvOnly, now: latest.addingTimeInterval(14_400.001)).state,
            .dataExpired
        )
        let plan = WatchComplicationTimelineBuilder.plan(snapshot: hrvOnly, now: now)
        XCTAssertEqual(plan.entries.map(\.date), [now, latest.addingTimeInterval(14_400)])
        XCTAssertEqual(plan.entries.map(\.content.state), [.obviousDeviation, .dataExpired])
        XCTAssertEqual(plan.nextRefreshAt, latest.addingTimeInterval(14_401))
    }

    func testJointAbstentionReasonsMapOnlyInsufficientAcuteBaselineToBaselineInsufficient() {
        let insufficient = WatchComplicationSnapshot(
            capturedAt: now,
            status: .abstained,
            band: nil,
            abstentionReason: .insufficientAcuteBaseline,
            latestHeartRateSampledAt: nil,
            latestEvidenceSampledAt: now.addingTimeInterval(-60)
        )
        XCTAssertEqual(WatchComplicationResolver.content(snapshot: insufficient, now: now).state, .baselineInsufficient)

        for reason in [DeviationAbstentionReason.conflictingAcuteMetrics, .noFreshAcuteMetric] {
            let abstained = WatchComplicationSnapshot(
                capturedAt: now,
                status: .abstained,
                band: nil,
                abstentionReason: reason,
                latestHeartRateSampledAt: nil,
                latestEvidenceSampledAt: now.addingTimeInterval(-60)
            )
            XCTAssertEqual(WatchComplicationResolver.content(snapshot: abstained, now: now).state, .noValue, "\(reason)")
        }
    }
}
