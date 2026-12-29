import XCTest
@testable import HealthSyncCore

final class SubjectiveRatingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    func testFiveLevelsUseExactLabelsFacesAndOneToFiveRawValues() {
        XCTAssertEqual(SubjectiveRatingLevel.allCases.map(\.rawValue), [1, 2, 3, 4, 5])
        XCTAssertEqual(SubjectiveRatingLevel.allCases.map(\.displayName), [
            "没有压力", "轻微压力", "中等压力", "压力较大", "压力极大"
        ])
        XCTAssertEqual(SubjectiveRatingLevel.allCases.map(\.face), ["😌", "🙂", "😐", "😟", "😣"])
        XCTAssertEqual(SubjectiveRatingLevel.none.displayName, "没有压力")
        XCTAssertEqual(SubjectiveRatingLevel.extreme.rawValue, 5)
        XCTAssertEqual(SubjectiveRatingLevel.question, "现在感觉怎么样？")
        XCTAssertEqual(SubjectiveRatingDimension.psychologicalStress.isRequired, true)
        XCTAssertEqual(SubjectiveRatingDimension.physicalFatigue.isRequired, false)
        XCTAssertEqual(SubjectiveRatingDimension.mentalFatigue.isRequired, false)
    }

    func testFactorCatalogCoversTheRequiredCandidateTerms() {
        let names = Set(SubjectiveFactorKind.allCases.map(\.displayName))
        let required = [
            "工作", "学习", "人际", "家庭", "财务", "焦虑", "愤怒", "紧张", "兴奋",
            "身体疲劳", "精神疲劳", "睡眠不足", "不适", "生病", "饥饿", "运动及恢复",
            "咖啡因", "酒精", "进食", "药物", "尼古丁", "会议", "脑力工作", "社交",
            "通勤", "冷热", "噪声", "无明显因素", "不清楚", "其他（自定义）"
        ]
        XCTAssertEqual(SubjectiveFactorKind.allCases.count, required.count)
        for name in required { XCTAssertTrue(names.contains(name), "缺因素：\(name)") }
        XCTAssertEqual(SubjectiveFactorKind.finance.group, .workStudy)
        XCTAssertEqual(SubjectiveFactorKind.noise.group, .environment)
        XCTAssertEqual(SubjectiveFactorKind.noObviousFactor.group, .other)
        XCTAssertTrue(SubjectiveFactorKind.noObviousFactor.isExclusive)
        XCTAssertTrue(SubjectiveFactorKind.unknown.isExclusive)
        XCTAssertFalse(SubjectiveFactorKind.other.isExclusive)
    }

    func testTogglingFactorsKeepsOccurrenceTimeUnknownAndHandlesExclusiveChoices() {
        var factors = SubjectiveFactor.toggled(.work, in: [], at: at(0))
        XCTAssertEqual(factors.map(\.kind), [.work])
        XCTAssertNil(factors[0].occurredAt, "选择因素不能把未知发生时间自动填成现在")
        factors = SubjectiveFactor.toggled(.caffeine, in: factors, at: at(1))
        XCTAssertEqual(factors.map(\.kind), [.work, .caffeine])
        factors = SubjectiveFactor.toggled(.unknown, in: factors, at: at(2))
        XCTAssertEqual(factors.map(\.kind), [.unknown])
        XCTAssertNil(factors[0].occurredAt)
        factors = SubjectiveFactor.toggled(.work, in: factors, at: at(3))
        XCTAssertEqual(factors.map(\.kind), [.work])
        factors = SubjectiveFactor.toggled(.work, in: factors, at: at(4))
        XCTAssertTrue(factors.isEmpty)
        factors = SubjectiveFactor.toggled(.unknown, in: factors, at: at(5))
        factors = SubjectiveFactor.toggled(.other, in: factors, at: at(6))
        XCTAssertEqual(factors.map(\.kind), [.other])
        factors = SubjectiveFactor.toggled(.other, in: factors, at: at(7))
        XCTAssertTrue(factors.isEmpty)
    }

    func testCustomFactorLabelFallsBackUntilFilled() {
        XCTAssertEqual(SubjectiveFactor(kind: .other).displayName, "其他（自定义）")
        XCTAssertEqual(SubjectiveFactor(kind: .other, customLabel: "  通勤堵车  ").displayName, "通勤堵车")
        XCTAssertEqual(SubjectiveFactor(kind: .other, customLabel: "   ").displayName, "其他（自定义）")
        XCTAssertEqual(SubjectiveFactor(kind: .work).displayName, "工作")
    }

    func testCreationRecordsInitialSnapshotAndRoundTripsThroughSharedJSON() throws {
        let factor = SubjectiveFactor(kind: .unknown)
        let record = SubjectiveRatingRecord(
            createdAt: t0,
            occurredAt: at(60),
            psychologicalStress: .moderate,
            physicalFatigue: nil,
            mentalFatigue: .mild,
            factors: [factor],
            note: "会前紧张",
            context: .backfill,
            source: .watch,
            sourceDeviceID: "watch-1"
        )
        XCTAssertEqual(record.revision, 1)
        XCTAssertEqual(record.changes.count, 1)
        XCTAssertEqual(record.changes[0].kind, .created)
        XCTAssertNil(record.changes[0].before)
        XCTAssertEqual(record.changes[0].after, record.snapshot)
        XCTAssertEqual(record.latestOccurredAt, at(60))
        XCTAssertFalse(record.isWithdrawn)

        let data = try HealthSyncJSON.encode(record)
        let decoded = try HealthSyncJSON.decode(SubjectiveRatingRecord.self, from: data)
        XCTAssertEqual(decoded, record)
        XCTAssertNil(decoded.physicalFatigue)
        XCTAssertEqual(decoded.factors.first?.occurredAt, nil)
        XCTAssertEqual(decoded.occurredAt, at(60))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["psychologicalStress"] as? Int, 3)
    }

    func testUnknownOccurrenceTimeRoundTripsAsNilWithoutBeingFilledFromCreatedAt() throws {
        let record = SubjectiveRatingRecord(
            createdAt: t0, occurredAt: nil, psychologicalStress: .mild, context: .spontaneous
        )
        let decoded = try HealthSyncJSON.decode(
            SubjectiveRatingRecord.self, from: try HealthSyncJSON.encode(record)
        )
        XCTAssertNil(decoded.occurredAt)
        XCTAssertEqual(decoded.latestOccurredAt, t0)
        XCTAssertEqual(decoded.context, .spontaneous)
        XCTAssertEqual(decoded.state, .active)
    }

    func testEditUndoWithdrawRestorePreserveChangeLineage() {
        var record = SubjectiveRatingRecord(
            createdAt: t0, occurredAt: at(1), psychologicalStress: .mild
        )
        XCTAssertTrue(record.applyEdit(at: at(10)) { snapshot in
            snapshot.psychologicalStress = .extreme
            snapshot.physicalFatigue = .high
            snapshot.note = "加班后"
        })
        XCTAssertEqual(record.psychologicalStress, .extreme)
        XCTAssertEqual(record.revision, 2)
        XCTAssertEqual(record.updatedAt, at(10))
        XCTAssertEqual(record.changes.last?.before?.psychologicalStress, .mild)
        XCTAssertEqual(record.changes.last?.after.physicalFatigue, .high)
        XCTAssertFalse(record.applyEdit(at: at(11)) { _ in })
        XCTAssertEqual(record.revision, 2)

        XCTAssertTrue(record.undoLastEdit(at: at(20)))
        XCTAssertEqual(record.psychologicalStress, .mild)
        XCTAssertNil(record.physicalFatigue)
        XCTAssertEqual(record.note, "")
        XCTAssertEqual(record.changes.last?.kind, .undone)
        XCTAssertEqual(record.changes.last?.before?.psychologicalStress, .extreme)
        XCTAssertEqual(record.changes.last?.after.psychologicalStress, .mild)
        XCTAssertFalse(record.undoLastEdit(at: at(21)))

        XCTAssertTrue(record.withdraw(at: at(30)))
        XCTAssertEqual(record.state, .withdrawn)
        XCTAssertEqual(record.changes.last?.kind, .withdrawn)
        XCTAssertEqual(record.changes.last?.before?.state, .active)
        XCTAssertEqual(record.changes.last?.after.state, .withdrawn)
        let withdrawnRevision = record.revision
        XCTAssertFalse(record.applyEdit(at: at(31)) { $0.psychologicalStress = .moderate })
        XCTAssertEqual(record.revision, withdrawnRevision)
        XCTAssertTrue(record.restore(at: at(40)))
        XCTAssertEqual(record.state, .active)
        XCTAssertEqual(record.changes.last?.kind, .restored)
        XCTAssertEqual(record.changes.first?.kind, .created)
        XCTAssertEqual(record.changes.map(\.kind), [.created, .edited, .undone, .withdrawn, .restored])
        XCTAssertEqual(record.revision, 5)
    }

    func testFrequentFactorsUseActiveHistoryFrequencyThenRecentUseThenCatalogOrder() {
        var withdrawn = SubjectiveRatingRecord(
            createdAt: at(0), occurredAt: nil, psychologicalStress: .mild,
            factors: [SubjectiveFactor(kind: .finance)]
        )
        _ = withdrawn.withdraw(at: at(5))
        let first = SubjectiveRatingRecord(
            createdAt: at(10), occurredAt: nil, psychologicalStress: .mild,
            factors: [SubjectiveFactor(kind: .work, occurredAt: at(10))]
        )
        let second = SubjectiveRatingRecord(
            createdAt: at(20), occurredAt: nil, psychologicalStress: .mild,
            factors: [
                SubjectiveFactor(kind: .work, occurredAt: at(20)),
                SubjectiveFactor(kind: .sleepDeprivation, occurredAt: at(20)),
            ]
        )
        let third = SubjectiveRatingRecord(
            createdAt: at(30), occurredAt: nil, psychologicalStress: .mild,
            factors: [SubjectiveFactor(kind: .caffeine, occurredAt: at(30))]
        )
        let history = [withdrawn, first, second, third]
        XCTAssertEqual(
            SubjectiveRatingRecord.frequentFactorKinds(from: history, limit: 3),
            [.work, .caffeine, .sleepDeprivation]
        )
        XCTAssertEqual(SubjectiveRatingRecord.frequentFactorKinds(from: history, limit: 1), [.work])
        XCTAssertEqual(SubjectiveRatingRecord.frequentFactorKinds(from: history, limit: 0), [])
        XCTAssertFalse(SubjectiveRatingRecord.frequentFactorKinds(from: history, limit: 20).contains(.finance))
    }

    func testJudgmentLinkIsOptionalUserChosenAndSurvivesEditUndoWithdrawRestore() throws {
        let link = SubjectiveRatingJudgmentLink(
            recordKey: "real|1800000500000|011s-joint-hr-hrv-v1",
            asOf: at(100), recordedAt: at(120), status: .mildDeviation,
            policyVersion: "011s-joint-hr-hrv-v1", ruleFingerprint: "rule-fp"
        )
        var record = SubjectiveRatingRecord(
            createdAt: t0, occurredAt: at(100), psychologicalStress: .mild,
            factors: [SubjectiveFactor(kind: .exerciseAndRecovery)]
        )
        XCTAssertNil(record.judgmentLink)
        XCTAssertTrue(record.applyEdit(at: at(10)) { $0.judgmentLink = link })
        XCTAssertEqual(record.judgmentLink, link)
        XCTAssertEqual(record.changes.last?.before?.judgmentLink, nil)
        XCTAssertEqual(record.changes.last?.after.judgmentLink, link)

        // 用户改时间时不会擅自补/清关联；是否保留完全由用户决定。
        XCTAssertTrue(record.applyEdit(at: at(11)) { $0.occurredAt = nil })
        XCTAssertNil(record.occurredAt)
        XCTAssertEqual(record.judgmentLink, link)
        XCTAssertTrue(record.undoLastEdit(at: at(12)))
        XCTAssertEqual(record.occurredAt, at(100))
        XCTAssertEqual(record.judgmentLink, link)

        // 解除关联产生新修订，撤销能恢复原先主动选择的关联。
        XCTAssertTrue(record.applyEdit(at: at(13)) { $0.judgmentLink = nil })
        XCTAssertNil(record.judgmentLink)
        XCTAssertTrue(record.undoLastEdit(at: at(14)))
        XCTAssertEqual(record.judgmentLink, link)

        XCTAssertTrue(record.withdraw(at: at(15)))
        XCTAssertEqual(record.judgmentLink, link)
        XCTAssertTrue(record.restore(at: at(16)))
        XCTAssertEqual(record.judgmentLink, link)
        let decoded = try HealthSyncJSON.decode(
            SubjectiveRatingRecord.self, from: try HealthSyncJSON.encode(record)
        )
        XCTAssertEqual(decoded, record)
        XCTAssertEqual(decoded.judgmentLink, link)
    }

    func testLegacyRatingJSONWithoutJudgmentLinkDecodesAsNil() throws {
        let record = SubjectiveRatingRecord(
            createdAt: t0, occurredAt: nil, psychologicalStress: .moderate,
            factors: [SubjectiveFactor(kind: .unknown)], context: .backfill
        )
        let data = try HealthSyncJSON.encode(record)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["judgmentLink"], "旧格式原本就没有该键，nil 不会写出占位")
        object.removeValue(forKey: "judgmentLink")
        let legacy = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let decoded = try HealthSyncJSON.decode(SubjectiveRatingRecord.self, from: legacy)
        XCTAssertNil(decoded.judgmentLink)
        XCTAssertNil(decoded.occurredAt)
        XCTAssertEqual(decoded.state, .active)
        XCTAssertEqual(decoded.factors.map(\.kind), [.unknown])
    }

    func testJudgmentLinkReplaceNoopAndWithdrawnEditsAreRejected() throws {
        let first = SubjectiveRatingJudgmentLink(
            recordKey: "first", asOf: at(100), recordedAt: at(120),
            status: .similar, policyVersion: "policy", ruleFingerprint: "fp-first"
        )
        let second = SubjectiveRatingJudgmentLink(
            recordKey: "second", asOf: at(300), recordedAt: at(310),
            status: .obviousDeviation, policyVersion: "policy", ruleFingerprint: "fp-second"
        )
        var record = SubjectiveRatingRecord(
            createdAt: t0, occurredAt: at(100), psychologicalStress: .mild
        )
        XCTAssertTrue(record.applyEdit(at: at(10)) { $0.judgmentLink = first })
        let revisionAfterLink = record.revision
        let updatedAfterLink = record.updatedAt

        // 再点同一关联不制造空修改、不推进更新时间。
        XCTAssertFalse(record.applyEdit(at: at(11)) { $0.judgmentLink = first })
        XCTAssertEqual(record.revision, revisionAfterLink)
        XCTAssertEqual(record.updatedAt, updatedAfterLink)

        // 主动改选另一条判断是新修订，历史保留前后引用。
        XCTAssertTrue(record.applyEdit(at: at(12)) { $0.judgmentLink = second })
        XCTAssertEqual(record.judgmentLink, second)
        XCTAssertEqual(record.changes.last?.before?.judgmentLink, first)
        XCTAssertEqual(record.changes.last?.after.judgmentLink, second)

        // 撤回后不可编辑/改关联/撤销上次编辑；恢复后用户主动选择仍保留。
        XCTAssertTrue(record.withdraw(at: at(13)))
        let withdrawnRevision = record.revision
        XCTAssertFalse(record.applyEdit(at: at(14)) { $0.judgmentLink = first })
        XCTAssertFalse(record.undoLastEdit(at: at(15)))
        XCTAssertEqual(record.revision, withdrawnRevision)
        XCTAssertEqual(record.judgmentLink, second)
        XCTAssertTrue(record.restore(at: at(16)))
        XCTAssertEqual(record.judgmentLink, second)
    }

    func testFixedLegacyRatingJSONLiteralWithoutJudgmentLinkDecodesAsNil() throws {
        // 固定旧字面量：缺少 occurredAt/sourceDeviceID/可选疲劳字段以及 011u 的 judgmentLink。
        // 不能靠当前编码器删除键来模拟旧 payload，否则无法发现解码时偷偷补造关联。
        let legacy = """
        {"id":"00000000-0000-0000-0000-000000000042","createdAt":"2026-12-18T10:00:00.000Z","updatedAt":"2026-12-18T10:00:00.000Z","psychologicalStress":3,"factors":[{"id":"00000000-0000-0000-0000-000000000043","kind":"unknown"}],"note":"旧记录不含关联","source":"phone","context":"spontaneous","state":"active","changes":[{"at":"2026-12-18T10:00:00.000Z","kind":"created","after":{"psychologicalStress":3,"factors":[{"id":"00000000-0000-0000-0000-000000000043","kind":"unknown"}],"note":"旧记录不含关联","state":"active"}}]}
        """
        let decoded = try HealthSyncJSON.decode(SubjectiveRatingRecord.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.judgmentLink)
        XCTAssertNil(decoded.occurredAt)
        XCTAssertNil(decoded.physicalFatigue)
        XCTAssertNil(decoded.mentalFatigue)
        XCTAssertNil(decoded.sourceDeviceID)
        XCTAssertEqual(decoded.context, .spontaneous)
        XCTAssertEqual(decoded.factors.map(\.kind), [.unknown])
        XCTAssertEqual(decoded.changes.map(\.kind), [.created])
        XCTAssertNil(decoded.changes.first?.before)
        XCTAssertNil(decoded.changes.first?.after.judgmentLink)
    }
}
