import XCTest
import HealthSyncCore
@testable import HealthCollector

final class DailyReviewExportServiceTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("daily-review-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func snapshot(isFixture: Bool = false, validMonitoredSeconds valid: TimeInterval = 1800) -> DailyReviewSnapshot {
        let levels = SubjectiveRatingLevel.allCases.map { DailyReviewLevelCount(level: $0, count: $0 == .moderate ? 1 : 0) }
        let subjective = DailyReviewSubjectiveSummary(
            ratingCount: 1,
            psychologicalStressCounts: levels,
            physicalFatigueCounts: levels,
            mentalFatigueCounts: levels,
            firstRatingAt: base.addingTimeInterval(80),
            lastRatingAt: base.addingTimeInterval(80),
            firstPsychologicalStress: .moderate,
            lastPsychologicalStress: .moderate,
            firstPhysicalFatigue: nil,
            lastPhysicalFatigue: nil,
            firstMentalFatigue: nil,
            lastMentalFatigue: nil,
            changeSummary: "今日 1 次自评；暂无可比较的前后变化。"
        )
        let shares: [DailyReviewStatusShare] = valid == 0 ? [
            DailyReviewStatusShare(status: .similar, seconds: 0, fraction: nil),
            DailyReviewStatusShare(status: .mildDeviation, seconds: 0, fraction: nil),
            DailyReviewStatusShare(status: .obviousDeviation, seconds: 0, fraction: nil)
        ] : [
            DailyReviewStatusShare(status: .similar, seconds: 1000, fraction: 1000 / valid),
            DailyReviewStatusShare(status: .mildDeviation, seconds: 500, fraction: 500 / valid),
            DailyReviewStatusShare(status: .obviousDeviation, seconds: 300, fraction: 300 / valid)
        ]
        return DailyReviewSnapshot(
            schemaVersion: 1,
            generatedAt: base.addingTimeInterval(3100),
            localDate: "2026-12-16",
            timeZoneIdentifier: "Asia/Shanghai",
            windowStart: base,
            windowEnd: base.addingTimeInterval(3600),
            isFixture: isFixture,
            coverage: DailyReviewCoverage(windowSeconds: 3600, validMonitoredSeconds: valid, abstainedSeconds: 300, missingSeconds: 3600 - valid - 300, coverageFraction: valid / 3600),
            deviation: DailyReviewDeviationSummary(episodeCount: 2, durationSeconds: 900, statusShares: shares),
            subjective: subjective,
            confirmedFactors: [DailyReviewFactorCount(factor: .work, count: 2)],
            unfinishedItems: [DailyReviewUnfinishedItem(id: "bedtime-self-rating", kind: "bedtimeSelfRating", label: "睡前自评或每日回顾自评未填写")],
            timeline: [DailyReviewTimelineEvent(id: "rating:1", kind: .rating, at: base.addingTimeInterval(80), title: "自评", detail: "心理压力：中等压力")],
            feedback: nil,
            promptCount: 3,
            completedPromptCount: 1,
            completionFraction: 1.0 / 3.0,
            baselineChangeCount: 1
        )
    }

    private func watchSync(status: String, pending: Int = 0, pendingSamples: Int = 0, pendingBytes: Int = 0, gap: Int = 0, gapSamples: Int = 0, rejected: Int = 0) -> ExportWatchSyncSnapshot {
        ExportWatchSyncSnapshot(
            contractVersion: 1, status: status, pendingBatchCount: pending,
            pendingSampleCount: pendingSamples, pendingBytes: pendingBytes,
            gapCount: gap, gapSamples: gapSamples, rejectedBatchCount: rejected, devices: []
        )
    }

    func testCompleteExportWritesTwoFilesWithMatchingSizeHashAndRoundTrips() throws {
        let directory = try temporaryDirectory()
        let original = snapshot()
        let outcome = try DailyReviewExportService.export(
            reviews: [original], watchSync: .empty, generatedAt: original.generatedAt,
            appVersion: "0.1.0", timeZoneIdentifier: "Asia/Shanghai", exportsDirectory: directory
        )
        XCTAssertEqual(outcome.manifest.status, .complete)
        XCTAssertEqual(outcome.manifest.reviewCount, 1)
        XCTAssertFalse(outcome.manifest.containsFixtureData)
        XCTAssertEqual(outcome.manifest.files.map(\.path), ["daily_reviews.json"])
        let data = try Data(contentsOf: outcome.payloadURL)
        XCTAssertEqual(data.count, outcome.manifest.files[0].bytes)
        XCTAssertEqual(HealthSyncJSON.sha256Hex(data), outcome.manifest.files[0].sha256)
        XCTAssertEqual(try HealthSyncJSON.decode(DailyReviewExportPayload.self, from: data), outcome.payload)
        XCTAssertEqual(outcome.payload.reviews, [original])
        XCTAssertEqual(outcome.payload.timeZoneIdentifier, "Asia/Shanghai")
        XCTAssertEqual(try HealthSyncJSON.decode(DailyReviewExportManifest.self, from: Data(contentsOf: outcome.manifestURL)), outcome.manifest)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: outcome.directoryURL.path))
        XCTAssertEqual(names, Set(["manifest.json", "daily_reviews.json"]))
        XCTAssertEqual(outcome.directoryURL.lastPathComponent, "DailyReviewExport_\(outcome.manifest.exportID)")
        let verified = try DailyReviewExportService.verifyExport(at: outcome.directoryURL)
        XCTAssertEqual(verified.manifest, outcome.manifest)
        XCTAssertEqual(verified.payload, outcome.payload)
    }

    func testZeroValidExportEncodesNullShareFractionsAndRoundTrips() throws {
        let directory = try temporaryDirectory()
        let original = snapshot(validMonitoredSeconds: 0)
        XCTAssertEqual(original.coverage.validMonitoredSeconds, 0)
        XCTAssertEqual(original.coverage.coverageFraction, 0)
        XCTAssertTrue(original.deviation.statusShares.allSatisfy { $0.seconds == 0 && $0.fraction == nil })
        let outcome = try DailyReviewExportService.export(
            reviews: [original], watchSync: .empty, generatedAt: original.generatedAt,
            appVersion: "0.1.0", timeZoneIdentifier: "Asia/Shanghai", exportsDirectory: directory
        )
        let raw = try String(contentsOf: outcome.payloadURL, encoding: .utf8)
        XCTAssertEqual(raw.components(separatedBy: "\"fraction\":null").count - 1, 3)
        let payload = try HealthSyncJSON.decode(DailyReviewExportPayload.self, from: Data(contentsOf: outcome.payloadURL))
        let shares = try XCTUnwrap(payload.reviews.first).deviation.statusShares
        XCTAssertEqual(shares.map { $0.seconds }, [0, 0, 0])
        XCTAssertTrue(shares.allSatisfy { $0.fraction == nil })
        let verified = try DailyReviewExportService.verifyExport(at: outcome.directoryURL)
        XCTAssertEqual(verified.payload, outcome.payload)
    }

    func testPendingWatchBatchesForcePartialWithCountsAndExplicitNotice() throws {
        let directory = try temporaryDirectory()
        let outcome = try DailyReviewExportService.export(
            reviews: [snapshot()], watchSync: watchSync(status: "pending", pending: 3, pendingSamples: 50, pendingBytes: 1234),
            generatedAt: base, exportsDirectory: directory
        )
        XCTAssertEqual(outcome.manifest.status, .partial)
        XCTAssertFalse(outcome.manifest.watchSync.isComplete)
        XCTAssertEqual(outcome.manifest.watchSync.pendingBatchCount, 3)
        XCTAssertTrue(outcome.manifest.watchSync.notice.contains("未同步"))
        XCTAssertTrue(outcome.manifest.watchSync.notice.contains("3 批"))
        XCTAssertTrue(outcome.manifest.watchSync.notice.contains("50 条样本"))
        XCTAssertTrue(outcome.manifest.watchSync.notice.contains("1234 字节"))
        XCTAssertTrue(outcome.manifest.statusReasons.contains(where: { $0.contains("未同步批次") }))
        XCTAssertTrue(outcome.manifest.watchSync.statusReasons.contains(where: { $0.contains("未同步批次") }))
    }

    func testGapAndRejectedAreBothReportedAndNeverClaimComplete() throws {
        let directory = try temporaryDirectory()
        let outcome = try DailyReviewExportService.export(
            reviews: [snapshot()], watchSync: watchSync(status: "rejected", gap: 2, gapSamples: 5, rejected: 1),
            generatedAt: base, exportsDirectory: directory
        )
        XCTAssertEqual(outcome.manifest.status, .partial)
        XCTAssertTrue(outcome.manifest.watchSync.notice.contains("队列缺口 2"))
        XCTAssertTrue(outcome.manifest.watchSync.notice.contains("被拒绝批次 1"))
        XCTAssertGreaterThanOrEqual(outcome.manifest.statusReasons.count, 2)
        XCTAssertTrue(outcome.manifest.statusReasons.contains(where: { $0.contains("缺口") }))
        XCTAssertTrue(outcome.manifest.statusReasons.contains(where: { $0.contains("拒绝") }))
    }

    func testFixtureDataAlwaysMarksPartialAndContainsFixtureData() throws {
        let directory = try temporaryDirectory()
        let outcome = try DailyReviewExportService.export(
            reviews: [snapshot(isFixture: true)], watchSync: .empty, generatedAt: base, exportsDirectory: directory
        )
        XCTAssertEqual(outcome.manifest.status, .partial)
        XCTAssertTrue(outcome.manifest.containsFixtureData)
        XCTAssertTrue(outcome.manifest.statusReasons.contains(where: { $0.contains("固定样例") }))
        XCTAssertTrue(outcome.payload.reviews.allSatisfy(\.isFixture))
        let verified = try DailyReviewExportService.verifyExport(at: outcome.directoryURL)
        XCTAssertTrue(verified.manifest.containsFixtureData)
    }

    func testOrdinaryDemoExportIsRejectedBeforeWritingFiles() throws {
        let directory = try temporaryDirectory()
        XCTAssertThrowsError(try DailyReviewExportService.export(
            reviews: [snapshot()], watchSync: .empty, generatedAt: base,
            exportsDirectory: directory, isDemoMode: true
        )) { error in
            XCTAssertEqual(error as? DailyReviewExportError, .demoDataBlocked)
            XCTAssertTrue(error.localizedDescription.contains("演示模式"))
            XCTAssertTrue(error.localizedDescription.contains("合成数据"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [], "演示阻断必须发生在写文件前")
    }

    func testFixtureDataInDemoModeStillExportsMarkedPartialWithFixtureReason() throws {
        let directory = try temporaryDirectory()
        let outcome = try DailyReviewExportService.export(
            reviews: [snapshot(isFixture: true)], watchSync: .empty, generatedAt: base,
            exportsDirectory: directory, isDemoMode: true
        )
        XCTAssertEqual(outcome.manifest.status, .partial)
        XCTAssertTrue(outcome.manifest.containsFixtureData)
        XCTAssertTrue(outcome.manifest.statusReasons.contains(where: { $0.contains("固定样例") }))
        XCTAssertEqual(try DailyReviewExportService.verifyExport(at: outcome.directoryURL).manifest, outcome.manifest)
    }

    func testTamperedPayloadFailsHashAndSizeVerification() throws {
        let directory = try temporaryDirectory()
        let outcome = try DailyReviewExportService.export(reviews: [snapshot()], watchSync: .empty, generatedAt: base, exportsDirectory: directory)
        var bytes = try Data(contentsOf: outcome.payloadURL)
        bytes.append(Data(" ".utf8))
        try bytes.write(to: outcome.payloadURL)
        XCTAssertThrowsError(try DailyReviewExportService.verifyExport(at: outcome.directoryURL)) { error in
            guard case DailyReviewExportError.verificationFailed(let message) = error else {
                XCTFail("expected verificationFailed, got \(error)"); return
            }
            XCTAssertTrue(message.contains("字节数") || message.contains("SHA-256"))
        }
    }

    func testNonIdleStatusWithZeroCountsStillGetsAReasonAndUniqueDirectories() throws {
        let directory = try temporaryDirectory()
        let first = try DailyReviewExportService.export(reviews: [snapshot()], watchSync: watchSync(status: "pending"), generatedAt: base, exportsDirectory: directory)
        let second = try DailyReviewExportService.export(reviews: [snapshot()], watchSync: watchSync(status: "pending"), generatedAt: base, exportsDirectory: directory)
        XCTAssertEqual(first.manifest.status, .partial)
        XCTAssertFalse(first.manifest.watchSync.isComplete)
        XCTAssertFalse(first.manifest.watchSync.statusReasons.isEmpty)
        XCTAssertTrue(first.manifest.watchSync.notice.contains("未同步"))
        XCTAssertNotEqual(first.directoryURL, second.directoryURL)
        XCTAssertNotEqual(first.manifest.exportID, second.manifest.exportID)
    }
}
