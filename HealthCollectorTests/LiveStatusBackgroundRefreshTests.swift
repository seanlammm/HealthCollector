import XCTest
@testable import HealthCollector

@MainActor
final class LiveStatusBackgroundRefreshTests: XCTestCase {
    func testOnlyRealEvaluatedOutcomeCompletesBackgroundTaskSuccessfully() {
        let evaluated = LiveStatusBackgroundRefresh.result(
            outcome: .evaluated, lastError: nil,
            lastRefreshSummary: "本次评估：与平时相近。", lastSkippedReason: nil
        )
        XCTAssertTrue(evaluated.succeeded)
        XCTAssertEqual(evaluated.detail, "本次评估：与平时相近。")

        let disabled = LiveStatusBackgroundRefresh.result(
            outcome: .skippedDisabled, lastError: nil,
            lastRefreshSummary: "旧摘要", lastSkippedReason: "disabled"
        )
        XCTAssertFalse(disabled.succeeded)
        XCTAssertEqual(disabled.detail, "未评估：disabled")

        let busy = LiveStatusBackgroundRefresh.result(
            outcome: .skippedBusy, lastError: nil,
            lastRefreshSummary: "旧摘要", lastSkippedReason: "busy"
        )
        XCTAssertFalse(busy.succeeded)
        XCTAssertEqual(busy.detail, "未评估：正忙（未排入本轮）")

        let cancelled = LiveStatusBackgroundRefresh.result(
            outcome: .failed, lastError: nil,
            lastRefreshSummary: "旧摘要", lastSkippedReason: "cancelled"
        )
        XCTAssertFalse(cancelled.succeeded)
        XCTAssertEqual(cancelled.detail, "未完成：cancelled")

        let failure = LiveStatusBackgroundRefresh.result(
            outcome: .failed, lastError: "数据库不可读",
            lastRefreshSummary: "旧摘要", lastSkippedReason: "evaluationFailed"
        )
        XCTAssertFalse(failure.succeeded)
        XCTAssertEqual(failure.detail, "失败：数据库不可读")
    }

    func testWatchBackgroundDrainSucceedsOnlyWithChannelAndCompletedEffectiveEvaluations() {
        func drain(_ ready: Bool, _ imports: Int, _ successes: Int) -> Bool {
            WatchSyncRuntime.BackgroundDrainResult(
                sessionReady: ready, effectiveImports: imports,
                successfulEvaluations: successes, lastEvaluation: successes > 0 ? .evaluated : nil
            ).succeeded
        }
        XCTAssertTrue(drain(true, 0, 0), "无有效增量时只需回执通道可用")
        XCTAssertTrue(drain(true, 2, 2))
        XCTAssertFalse(drain(true, 1, 0), "忙时跳过/取消/失败不得记成功")
        XCTAssertFalse(drain(true, 2, 1), "漏掉的有效批次不得记成功")
        XCTAssertFalse(drain(false, 0, 0), "会话未激活不得记成功")
        XCTAssertFalse(drain(false, 1, 1), "会话未就绪不得记成功")
    }
}
