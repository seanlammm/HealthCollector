import Foundation
import HealthSyncCore
import SwiftData
import XCTest
@testable import HealthCollector

@MainActor
final class CapabilityProbeTests: XCTestCase {
    private func makeStore() -> (store: CapabilityProbeStore, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CapabilityProbeTests-\(UUID().uuidString)", isDirectory: true)
        return (
            CapabilityProbeStore(
                directory: root.appendingPathComponent("state", isDirectory: true),
                exportsDirectory: root.appendingPathComponent("exports", isDirectory: true)
            ),
            root
        )
    }

    private func makeSession() -> CapabilityProbeSession {
        CapabilityProbeSession(
            id: "probe-session-1",
            side: "iPhone",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            plannedHours: 8,
            startBatteryPercent: 88.5,
            startBatteryState: "unplugged",
            appMode: "test",
            deviceModel: "iPhone-test",
            systemVersion: "27.2.1",
            appVersion: "0.1.0"
        )
    }

    private func makePermission() -> CapabilityProbePermissionSnapshot {
        CapabilityProbePermissionSnapshot(
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000),
            authorizationStatus: "authorized",
            alertSetting: "enabled",
            soundSetting: "enabled",
            notificationCenterSetting: "enabled",
            timeSensitiveSetting: "enabled",
            scheduledDeliverySetting: "enabled",
            lockScreenSetting: "enabled",
            criticalAlertSetting: "disabled"
        )
    }

    func testStateRoundTripAndReportFile() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = makeSession()
        let record = CapabilityProbeNotificationRecord(
            id: "0110-probe-test",
            sessionID: session.id,
            trigger: .simulated,
            scheduledAt: session.startedAt,
            fireAt: session.startedAt.addingTimeInterval(30),
            addedAt: session.startedAt,
            willPresentAt: session.startedAt.addingTimeInterval(32)
        )
        let state = CapabilityProbeState(
            session: session,
            notifications: [record],
            batteryPoints: [CapabilityProbeBatteryPoint(
                at: session.startedAt, percent: 88.5, state: "unplugged", lowPowerMode: false, context: "start"
            )],
            activations: [CapabilityProbeActivationPoint(
                at: session.startedAt, reason: "sessionStart", applicationState: "active", lowPowerMode: false
            )],
            permissionAtStart: makePermission()
        )
        try store.save(state)
        XCTAssertEqual(store.load(), state)

        let timing = CapabilityProbeTimingSummary(offsetsSeconds: [2])
        let report = CapabilityProbeReport(
            schemaVersion: 1,
            generatedAt: session.startedAt.addingTimeInterval(3600),
            session: session,
            notifications: [record],
            notificationSummary: CapabilityProbeNotificationSummary(
                scheduledCount: 1, addedCount: 1, addErrorCount: 0,
                simulatedCount: 1, deviationCount: 0, willPresentCount: 1,
                deliveredListCount: 0, deliveredObservedCount: 0, responseCount: 0,
                pendingAtEndCount: 0, willPresentDelay: timing,
                deliveredDateDelay: CapabilityProbeTimingSummary(),
                responseDelay: CapabilityProbeTimingSummary(), note: "test"
            ),
            permissionAtStart: makePermission(),
            permissionAtEnd: nil,
            samples: CapabilityProbeSampleSummary(
                endedInWindowCount: 0, observedInWindowCount: 0,
                byType: [], bySource: [], arrivalDelay: CapabilityProbeTimingSummary(), note: "test"
            ),
            observer: CapabilityProbeObserverSummary(
                logCount: 0, inWindowCount: 0, errorCount: 0, outcomeBuckets: [], note: "test"
            ),
            battery: CapabilityProbeBatterySummary(
                pointCount: 1, startPercent: 88.5, endPercent: nil,
                minPercent: 88.5, maxPercent: 88.5, dropPercent: nil,
                durationHours: 1, percentPointsPerHour: nil,
                lowPowerModePointCount: 0, note: "test"
            ),
            activations: state.activations,
            diagnostics: CapabilityProbeDiagnosticsSummary(
                eventCount: 0, inWindowCount: 0, byKind: [], note: "test"
            ),
            limitations: ["test"]
        )
        let url = try store.writeReport(report)
        XCTAssertEqual(try HealthSyncJSON.decode(CapabilityProbeReport.self, from: Data(contentsOf: url)), report)
        XCTAssertEqual(store.latestReportURL(), url)
        XCTAssertEqual(try Data(contentsOf: url).isEmpty, false)
    }

    func testCorruptStateFallsBackToEmpty() throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.directory.appendingPathComponent("state.json"))
        let state = store.load()
        XCTAssertNil(state.session)
        XCTAssertTrue(state.notifications.isEmpty)
    }

    func testNotificationSummaryCountsAndOffsets() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let present = CapabilityProbeNotificationRecord(
            id: "a", sessionID: "s", trigger: .simulated,
            scheduledAt: start, fireAt: start,
            addedAt: start, willPresentAt: start.addingTimeInterval(2),
            systemNotificationDate: start.addingTimeInterval(-0.5),
            deliveredObservedAt: start.addingTimeInterval(10),
            responseAt: start.addingTimeInterval(40),
            responseAction: "default", responseDefaultAction: true,
            pendingAtEnd: true
        )
        let silent = CapabilityProbeNotificationRecord(
            id: "b", sessionID: "s", trigger: .simulated,
            scheduledAt: start, fireAt: start.addingTimeInterval(30),
            addError: "simulated failure"
        )
        let summary = CapabilityProbeCenter.collectNotificationSummary(records: [present, silent])
        XCTAssertEqual(summary.scheduledCount, 2)
        XCTAssertEqual(summary.addedCount, 1)
        XCTAssertEqual(summary.addErrorCount, 1)
        XCTAssertEqual(summary.simulatedCount, 2)
        XCTAssertEqual(summary.deviationCount, 0)
        XCTAssertEqual(summary.willPresentCount, 1)
        XCTAssertEqual(summary.deliveredListCount, 1)
        XCTAssertEqual(summary.deliveredObservedCount, 1)
        XCTAssertEqual(summary.responseCount, 1)
        XCTAssertEqual(summary.pendingAtEndCount, 1)
        XCTAssertEqual(summary.willPresentDelay.p50Seconds, 2)
        XCTAssertEqual(summary.deliveredDateDelay.negativeCount, 1)
        XCTAssertEqual(summary.deliveredDateDelay.usableCount, 0)
        XCTAssertEqual(summary.responseDelay.p50Seconds, 40)
        XCTAssertEqual(summary.responseDelay.within15MinutesCount, 1)
    }

    func testStartTwiceIsRejectedAndScheduleRequiresSession() async  {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let center = CapabilityProbeCenter(store: store)
        let firstID = await center.scheduleSimulated(delay: 30)
        XCTAssertNil(firstID)
        XCTAssertNotNil(center.lastError)

        await center.startSession(appMode: "unit-test")
        XCTAssertTrue(center.hasActiveSession)
        XCTAssertEqual(center.state.session?.plannedHours, 8)
        let firstSession = center.state.session
        await center.startSession(appMode: "unit-test")
        XCTAssertEqual(center.state.session, firstSession)
        XCTAssertNotNil(center.lastError)
        center.clearSession()
        XCTAssertFalse(center.hasActiveSession)
    }

    func testEndSessionBuildsAggregatedReportAndCountsSampleArrival() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = ModelConfiguration(
            "CapabilityProbeTests-\(UUID().uuidString)",
            schema: AppSchema.schema,
            isStoredInMemoryOnly: true,
            allowsSave: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: AppSchema.schema, configurations: [configuration])
        let center = CapabilityProbeCenter(store: store)
        await center.startSession(appMode: "unit-test")
        let sessionID = try XCTUnwrap(center.state.session?.id)
        let now = Date()
        let sample = SampleEntity(
            uuid: "probe-sample-1",
            typeIdentifier: "HKQuantityTypeIdentifierHeartRate",
            family: "quantity",
            startDate: now.addingTimeInterval(-60),
            endDate: now,
            valueKind: "quantity",
            rawValue: 72,
            rawUnit: "count/min",
            sourceName: "probe-test-source",
            observedAt: now
        )
        container.mainContext.insert(sample)
        try container.mainContext.save()

        await center.endSession(container: container)

        let url = try XCTUnwrap(center.lastReportURL)
        let report = try HealthSyncJSON.decode(CapabilityProbeReport.self, from: Data(contentsOf: url))
        XCTAssertEqual(report.session.id, sessionID)
        XCTAssertNil(center.state.session)
        XCTAssertNotNil(report.session.endedAt)
        XCTAssertEqual(report.samples.endedInWindowCount, 1)
        XCTAssertEqual(report.samples.observedInWindowCount, 1)
        XCTAssertEqual(report.samples.byType.first?.id, "HKQuantityTypeIdentifierHeartRate")
        XCTAssertEqual(report.samples.byType.first?.count, 1)
        XCTAssertEqual(report.samples.bySource.first?.id, "probe-test-source")
        XCTAssertEqual(report.samples.arrivalDelay.count, 1)
        XCTAssertEqual(report.samples.arrivalDelay.within15MinutesCount, 1)
        XCTAssertEqual(report.notificationSummary.scheduledCount, 0)
        XCTAssertEqual(report.notificationSummary.deviationCount, 0)
        XCTAssertTrue(report.limitations.contains { $0.contains("来源名称") })
        XCTAssertFalse(report.limitations.contains { $0.contains("不含 HealthKit 数值、设备名") })
        XCTAssertNil(center.state.session)
        XCTAssertEqual(center.state.notifications.count, 0)
    }

    /// 复现 011-0 真机崩溃路径：锁屏通知的 delegate 回调从后台线程进入。
    /// completionHandler 必须在主线程（且状态已经写入）才调用，否则 UIKit 的
    /// state-restoration snapshot 会触发 “Call must be made on main thread” 的 SIGABRT。
    func testNotificationDelegateCompletesOnMainThreadAfterPersistence() async throws {
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = makeSession()
        let record = CapabilityProbeNotificationRecord(
            id: "delegate-test",
            sessionID: session.id,
            trigger: .simulated,
            scheduledAt: session.startedAt,
            fireAt: session.startedAt
        )
        try store.save(CapabilityProbeState(session: session, notifications: [record]))
        let center = CapabilityProbeCenter(store: store)
        let delegate = CapabilityProbeNotificationDelegate()
        delegate.center = center

        let responseExpectation = expectation(description: "response completion on main thread")
        DispatchQueue.global(qos: .userInitiated).async {
            delegate.processResponse(
                identifier: "delegate-test",
                actionIdentifier: UNNotificationDefaultActionIdentifier
            ) {
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertNotNil(center.state.notifications.first?.responseAt)
                responseExpectation.fulfill()
            }
        }
        await fulfillment(of: [responseExpectation], timeout: 3)
        let responded = try XCTUnwrap(center.state.notifications.first)
        XCTAssertNotNil(responded.responseAt)
        XCTAssertEqual(responded.responseAction, "default")
        XCTAssertEqual(responded.responseDefaultAction, true)

        let presentExpectation = expectation(description: "willPresent completion on main thread")
        DispatchQueue.global(qos: .userInitiated).async {
            delegate.processWillPresent(identifier: "delegate-test") { options in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertTrue(options.contains(.banner))
                XCTAssertTrue(options.contains(.sound))
                presentExpectation.fulfill()
            }
        }
        await fulfillment(of: [presentExpectation], timeout: 3)
        XCTAssertNotNil(center.state.notifications.first?.willPresentAt)
    }
}
