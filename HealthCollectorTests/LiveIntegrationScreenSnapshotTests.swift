import XCTest
@testable import HealthCollector

/// DEF-011-005：纯值快照派生与首页 onChange 触发表的单元测试。
/// 这些测试不构建 SwiftUI 视图，也不读取共享协调器；只验证观察者写回/重载的判定。
final class LiveIntegrationScreenSnapshotTests: XCTestCase {
    private let firstDate = Date(timeIntervalSince1970: 1_000)
    private let secondDate = Date(timeIntervalSince1970: 1_100)

    // MARK: - 快照派生

    func testSnapshotCarriesPureCoordinatorValues() {
        let snapshot = LiveIntegrationScreenSnapshot(
            pendingPromptID: "prompt-1",
            refreshOutcome: .failed,
            lastError: "网络不可用",
            lastEvaluatedAt: firstDate,
            enabled: true,
            presentedNotificationEventID: "notification-1"
        )
        XCTAssertEqual(snapshot.pendingPromptID, "prompt-1")
        XCTAssertEqual(snapshot.failureMessage, "实时评估刷新失败：网络不可用")
        XCTAssertEqual(snapshot.lastEvaluatedAt, firstDate)
        XCTAssertTrue(snapshot.enabled)
        XCTAssertEqual(snapshot.presentedNotificationEventID, "notification-1")
    }

    func testFailureMessageRequiresFailedOutcomeAndConcreteError() {
        XCTAssertEqual(
            LiveIntegrationScreenSnapshot.failureMessage(outcome: .failed, lastError: "数据库忙"),
            "实时评估刷新失败：数据库忙"
        )
        XCTAssertNil(LiveIntegrationScreenSnapshot.failureMessage(outcome: nil, lastError: "旧错误"))
        XCTAssertNil(LiveIntegrationScreenSnapshot.failureMessage(outcome: .evaluated, lastError: "旧错误"))
        XCTAssertNil(LiveIntegrationScreenSnapshot.failureMessage(outcome: .skippedDisabled, lastError: "旧错误"))
        XCTAssertNil(LiveIntegrationScreenSnapshot.failureMessage(outcome: .skippedBusy, lastError: "旧错误"))
        XCTAssertNil(LiveIntegrationScreenSnapshot.failureMessage(outcome: .failed, lastError: nil))
    }

    func testSnapshotFailureMessageIgnoresStaleLastErrorWhenOutcomeIsNotFailed() {
        let evaluated = LiveIntegrationScreenSnapshot(
            refreshOutcome: .evaluated,
            lastError: "上次失败遗留"
        )
        XCTAssertNil(evaluated.failureMessage)
        let failed = LiveIntegrationScreenSnapshot(refreshOutcome: .failed, lastError: "当前失败")
        XCTAssertEqual(failed.failureMessage, "实时评估刷新失败：当前失败")
    }

    // MARK: - 首次出现

    func testInitialUpdateMirrorsPendingAndFailureWithoutReloadOrProbe() {
        let current = LiveIntegrationScreenSnapshot(
            pendingPromptID: "prompt-1",
            refreshOutcome: .failed,
            lastError: "网络不可用",
            lastEvaluatedAt: firstDate,
            enabled: true
        )
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: nil, current: current)
        XCTAssertTrue(update.isInitial)
        XCTAssertEqual(update.pendingPromptID, "prompt-1")
        XCTAssertEqual(update.failureMessage, "实时评估刷新失败：网络不可用")
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertTrue(update.updatesFailureMessage)
        XCTAssertFalse(update.reloadForPendingPromptChange)
        XCTAssertFalse(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertFalse(update.shouldReload)
    }

    func testInitialUpdateMirrorsClearedValues() {
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated, lastError: "旧错误")
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: nil, current: current)
        XCTAssertTrue(update.isInitial)
        XCTAssertNil(update.pendingPromptID)
        XCTAssertNil(update.failureMessage)
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertTrue(update.updatesFailureMessage)
        XCTAssertFalse(update.shouldReload)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
    }

    // MARK: - 无变化

    func testUnchangedSnapshotDoesNothing() {
        let snapshot = LiveIntegrationScreenSnapshot(
            pendingPromptID: "prompt-1",
            refreshOutcome: .failed,
            lastError: "网络不可用",
            lastEvaluatedAt: firstDate,
            enabled: true
        )
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: snapshot, current: snapshot)
        XCTAssertFalse(update.isInitial)
        XCTAssertEqual(update.pendingPromptID, "prompt-1")
        XCTAssertEqual(update.failureMessage, "实时评估刷新失败：网络不可用")
        XCTAssertFalse(update.updatesPendingPromptID)
        XCTAssertFalse(update.updatesFailureMessage)
        XCTAssertFalse(update.reloadForPendingPromptChange)
        XCTAssertFalse(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertFalse(update.shouldReload)
    }

    // MARK: - pending prompt id 变化

    func testPendingPromptAppearingWritesIDAndReloads() {
        let previous = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated)
        let current = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertFalse(update.isInitial)
        XCTAssertEqual(update.pendingPromptID, "prompt-1")
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertFalse(update.updatesFailureMessage)
        XCTAssertTrue(update.reloadForPendingPromptChange)
        XCTAssertFalse(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    func testPendingPromptReplacementWritesNewIDAndReloads() {
        let previous = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated)
        let current = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-2", refreshOutcome: .evaluated)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertEqual(update.pendingPromptID, "prompt-2")
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertTrue(update.reloadForPendingPromptChange)
        XCTAssertFalse(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    func testPendingPromptClearingWritesNilAndReloads() {
        let previous = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated)
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertNil(update.pendingPromptID)
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertTrue(update.reloadForPendingPromptChange)
        XCTAssertFalse(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    // MARK: - 错误文案单独镜像

    func testFailureMessageAppearingMirrorsWithoutReload() {
        let previous = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated)
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .failed, lastError: "网络不可用")
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertEqual(update.failureMessage, "实时评估刷新失败：网络不可用")
        XCTAssertTrue(update.updatesFailureMessage)
        XCTAssertFalse(update.updatesPendingPromptID)
        XCTAssertFalse(update.shouldReload)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
    }

    func testFailureMessageClearsWhenOutcomeLeavesFailedDespiteStaleLastError() {
        let previous = LiveIntegrationScreenSnapshot(refreshOutcome: .failed, lastError: "网络不可用")
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated, lastError: "网络不可用")
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertNil(update.failureMessage)
        XCTAssertTrue(update.updatesFailureMessage)
        XCTAssertFalse(update.shouldReload)
    }

    func testFailureMessageUpdatesWhenLastErrorChangesDuringFailedOutcome() {
        let previous = LiveIntegrationScreenSnapshot(refreshOutcome: .failed, lastError: "错误一")
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .failed, lastError: "错误二")
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertEqual(update.failureMessage, "实时评估刷新失败：错误二")
        XCTAssertTrue(update.updatesFailureMessage)
        XCTAssertFalse(update.shouldReload)
    }

    // MARK: - lastEvaluatedAt / enabled 只触发 reload

    func testLastEvaluatedAtChangeReloadsAndProbesWithoutMirroringHomeState() {
        let previous = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .failed, lastError: "E", lastEvaluatedAt: firstDate, enabled: true)
        let current = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .failed, lastError: "E", lastEvaluatedAt: secondDate, enabled: true)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertFalse(update.updatesPendingPromptID)
        XCTAssertFalse(update.updatesFailureMessage)
        XCTAssertFalse(update.reloadForPendingPromptChange)
        XCTAssertTrue(update.reloadForEvaluationChange)
        XCTAssertTrue(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    func testLastEvaluatedAtClearingAlsoReloadsAndProbes() {
        let previous = LiveIntegrationScreenSnapshot(lastEvaluatedAt: firstDate, enabled: true)
        let current = LiveIntegrationScreenSnapshot(lastEvaluatedAt: nil, enabled: true)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertTrue(update.reloadForEvaluationChange)
        XCTAssertTrue(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
        XCTAssertFalse(update.updatesPendingPromptID)
        XCTAssertFalse(update.updatesFailureMessage)
    }

    func testEnabledChangeReloadsWithoutProbeOrHomeStateWrite() {
        let previous = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: false)
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertFalse(update.updatesPendingPromptID)
        XCTAssertFalse(update.updatesFailureMessage)
        XCTAssertFalse(update.reloadForPendingPromptChange)
        XCTAssertTrue(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    // MARK: - 历史写入完成后补一次重读

    func testJournalRevisionChangeReloadsAgainWithoutDuplicatingEvaluationProbeOrMirrors() {
        let previous = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, journalRevision: 0)
        let current = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, journalRevision: 1)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertTrue(update.reloadForEvaluationChange)
        XCTAssertTrue(update.shouldReload)
        XCTAssertFalse(update.reloadForPendingPromptChange)
        XCTAssertFalse(update.updatesPendingPromptID)
        XCTAssertFalse(update.updatesFailureMessage)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
    }

    func testJournalRevisionFailureAfterEvaluationAlsoRequestsReloadOnly() {
        let previous = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, journalRevision: 0)
        let current = LiveIntegrationScreenSnapshot(refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, journalRevision: 1)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertTrue(update.shouldReload)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertNil(update.failureMessage)
    }

    // MARK: - 组合变化

    func testCombinedPendingAndEvaluationChangeReportsBothTriggers() {
        let previous = LiveIntegrationScreenSnapshot(pendingPromptID: nil, refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: false)
        let current = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: secondDate, enabled: true)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertEqual(update.pendingPromptID, "prompt-1")
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertTrue(update.reloadForPendingPromptChange)
        XCTAssertTrue(update.reloadForEvaluationChange)
        XCTAssertTrue(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    func testCombinedPendingFailureAndEnabledChangeKeepsSingleMirrors() {
        let previous = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastError: "旧错误", lastEvaluatedAt: firstDate, enabled: false)
        let current = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-2", refreshOutcome: .failed, lastError: "新错误", lastEvaluatedAt: firstDate, enabled: true)
        let update = LiveIntegrationScreenLogic.homeUpdate(previous: previous, current: current)
        XCTAssertEqual(update.pendingPromptID, "prompt-2")
        XCTAssertEqual(update.failureMessage, "实时评估刷新失败：新错误")
        XCTAssertTrue(update.updatesPendingPromptID)
        XCTAssertTrue(update.updatesFailureMessage)
        XCTAssertTrue(update.reloadForPendingPromptChange)
        XCTAssertTrue(update.reloadForEvaluationChange)
        XCTAssertFalse(update.logsLastEvaluatedAtProbe)
        XCTAssertTrue(update.shouldReload)
    }

    func testSnapshotEqualityCoversAllDerivedFields() {
        let base = LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, presentedNotificationEventID: "event-1")
        XCTAssertEqual(base, base)
        XCTAssertNotEqual(base, LiveIntegrationScreenSnapshot(pendingPromptID: nil, refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, presentedNotificationEventID: "event-1"))
        XCTAssertNotEqual(base, LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .failed, lastError: "E", lastEvaluatedAt: firstDate, enabled: true, presentedNotificationEventID: "event-1"))
        XCTAssertNotEqual(base, LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: secondDate, enabled: true, presentedNotificationEventID: "event-1"))
        XCTAssertNotEqual(base, LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: false, presentedNotificationEventID: "event-1"))
        XCTAssertNotEqual(base, LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, presentedNotificationEventID: nil))
        XCTAssertNotEqual(base, LiveIntegrationScreenSnapshot(pendingPromptID: "prompt-1", refreshOutcome: .evaluated, lastEvaluatedAt: firstDate, enabled: true, presentedNotificationEventID: "event-1", journalRevision: 1))
    }
}
