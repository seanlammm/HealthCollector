import XCTest
@testable import HealthCollector

final class CollectionRunSummaryTests: XCTestCase {
    func testZeroReadIsFlaggedAndExplainsRevokedPermission() {
        let summary = CollectionRunSummary(
            processed: 5,
            total: 5,
            fetched: 0,
            stored: 0,
            failed: 0,
            cancelled: false
        )

        XCTAssertTrue(summary.readNothing)
        XCTAssertTrue(summary.message.contains("未读取到任何健康样本"))
        XCTAssertTrue(summary.message.contains("不会把读取权限被撤销或拒绝作为错误返回"))
    }

    func testCancelledZeroReadDoesNotClaimPermissionProblem() {
        let summary = CollectionRunSummary(
            processed: 2,
            total: 5,
            fetched: 0,
            stored: 0,
            failed: 0,
            cancelled: true
        )

        XCTAssertFalse(summary.readNothing)
        XCTAssertTrue(summary.message.contains("暂停或取消"))
        XCTAssertFalse(summary.message.contains("数据访问"))
    }

    func testSuccessfulRunReportsCountsAndFailures() {
        let summary = CollectionRunSummary(
            processed: 5,
            total: 5,
            fetched: 12,
            sampleFetched: 12,
            stored: 3,
            failed: 1,
            cancelled: false
        )

        XCTAssertFalse(summary.readNothing)
        XCTAssertTrue(summary.message.contains("读取 12 条"))
        XCTAssertTrue(summary.message.contains("新增或更新 3 条"))
        XCTAssertTrue(summary.message.contains("1 个类型失败"))
    }

    func testOnlyCharacteristicsFetchedStillCountsAsNoSamples() {
        let summary = CollectionRunSummary(
            processed: 203,
            total: 203,
            fetched: 5,
            sampleFetched: 0,
            stored: 0,
            failed: 0,
            cancelled: false
        )

        XCTAssertTrue(summary.readNothing, "静态特征值不能掩盖没有读到样本")
        XCTAssertTrue(summary.message.contains("未读取到任何健康样本"))
        XCTAssertTrue(summary.message.contains("仅读取到 5 条静态特征值"))
    }

    func testAllTypesFailedIsNotTreatedAsPermissionWarning() {
        let summary = CollectionRunSummary(
            processed: 5,
            total: 5,
            fetched: 0,
            stored: 0,
            failed: 5,
            cancelled: false
        )

        XCTAssertFalse(summary.readNothing)
        XCTAssertTrue(summary.message.contains("5 个类型失败"))
    }

    func testDeletionOnlyRunIsNotPermissionWarning() {
        let summary = CollectionRunSummary(
            processed: 203,
            total: 203,
            fetched: 0,
            sampleFetched: 0,
            stored: 0,
            deleted: 1,
            failed: 0,
            cancelled: false
        )

        XCTAssertFalse(summary.readNothing, "删除事件证明读取链路可用，不能误报未授权")
        XCTAssertTrue(summary.message.contains("没有新增健康样本"))
        XCTAssertTrue(summary.message.contains("处理了 1 条删除"))
        XCTAssertFalse(summary.message.contains("不会把读取权限被撤销或拒绝作为错误返回"))
    }

    func testNoNewChangesWithReadableHistoryDoesNotWarn() {
        let summary = CollectionRunSummary(
            processed: 203,
            total: 203,
            fetched: 0,
            sampleFetched: 0,
            stored: 0,
            deleted: 0,
            failed: 0,
            cancelled: false,
            probeFoundSample: true
        )

        XCTAssertFalse(summary.readNothing)
        XCTAssertTrue(summary.message.contains("增量已是最新"))
        XCTAssertFalse(summary.message.contains("未读取到任何健康样本"))
    }
}
