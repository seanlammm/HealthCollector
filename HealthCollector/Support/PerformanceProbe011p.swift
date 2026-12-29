import Foundation
import QuartzCore
import UIKit

/// 011p 真机性能探针的跨线程计数器（不加主线程负担）。
/// 只计数，不含任何健康明细。
enum PerformanceCounter011p {
    private static let lock = NSLock()
    private static var value = 0
    private static var historyMemoBuilds = 0
    private static var historyMemoHits = 0
    private static var historyBackfillRowsDecoded = 0
    private static var ratingMemoBuilds = 0
    private static var ratingMemoHits = 0

    static func noteHistoryTimelineMemoBuild(decodedBackfillRows: Int) {
        lock.lock()
        historyMemoBuilds += 1
        historyBackfillRowsDecoded += decodedBackfillRows
        lock.unlock()
    }

    static func noteHistoryTimelineMemoHit() {
        lock.lock()
        historyMemoHits += 1
        lock.unlock()
    }

    static func noteSubjectiveListMemo(build: Bool) {
        lock.lock()
        if build { ratingMemoBuilds += 1 } else { ratingMemoHits += 1 }
        lock.unlock()
    }

    static var historyTimelineMemoCounts: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "builds": historyMemoBuilds, "hits": historyMemoHits,
            "decodedBackfillRows": historyBackfillRowsDecoded
        ]
    }

    static var subjectiveListMemoCounts: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return ["builds": ratingMemoBuilds, "hits": ratingMemoHits]
    }

    static func noteLiveFullCompute(isDemo: Bool) {
        lock.lock()
        value += 1
        lock.unlock()
    }

    static var liveFullComputeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 011p 真机大库性能探针：仅当进程带有 `-UITest011pProbe` 启动参数时启用。
/// 输出 Application Support/HealthCollector/Diagnostics/011p-performance.jsonl。
/// 只记录时间、计数与界面事件，不含健康数值、样本内容或自评文本。
@MainActor
final class PerformanceProbe011p: NSObject {
    static let launchArgument = "-UITest011pProbe"
    static let autoLaunchArgument = "-UITest011pAuto"
    private static let isEnabled = ProcessInfo.processInfo.arguments.contains(launchArgument)
    static var isAutoMeasurementEnabled: Bool {
        isEnabled && ProcessInfo.processInfo.arguments.contains(autoLaunchArgument)
    }
    static func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
    static func stamp() -> CFTimeInterval { ProcessInfo.processInfo.systemUptime }
    static func phaseStart(_ name: String) -> CFTimeInterval {
        event("phase.begin", ["name": name])
        return stamp()
    }
    static func phaseEnd(_ name: String, since start: CFTimeInterval) {
        event("phase.end", ["name": name, "ms": round1((stamp() - start) * 1000)])
    }
    private static var shared: PerformanceProbe011p?

    private struct Measurement {
        let token: Int
        let started: CFTimeInterval
        let name: String
        var fields: [String: Any]
        var maxGapMs: Double = 0
    }

    private let fileURL = StoragePaths.diagnosticsDirectory.appendingPathComponent("011p-performance.jsonl")
    private var handle: FileHandle?
    private var heartbeatTimer: DispatchSourceTimer?
    private var displayLink: CADisplayLink?
    private var measurement: Measurement?
    private var nextToken = 0
    private var sequence = 0
    private var foreground = false
    private var seenActive = false
    private var lastTick: CFTimeInterval = 0
    private var allTimeMaxGapMs: Double = 0
    private var allTimeTicks = 0
    private var over500Count = 0
    private var foregroundMaxGapMs: Double = 0
    private var foregroundTicks = 0
    private var resumeIndex = 0
    private var tabSwitchIndex = 0

    static func startIfNeeded() {
        guard isEnabled, shared == nil else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: StoragePaths.diagnosticsDirectory, withIntermediateDirectories: true)
        try? fm.removeItem(at: StoragePaths.diagnosticsDirectory.appendingPathComponent("011p-performance.jsonl"))
        let url = StoragePaths.diagnosticsDirectory.appendingPathComponent("011p-performance.jsonl")
        guard fm.createFile(atPath: url.path, contents: nil), let handle = try? FileHandle(forWritingTo: url) else { return }
        let probe = PerformanceProbe011p()
        probe.handle = handle
        probe.lastTick = ProcessInfo.processInfo.systemUptime
        shared = probe
        probe.record("probe.start")
        probe.installHeartbeat()
    }

    static func event(_ name: String, _ fields: [String: Any] = [:]) { shared?.record(name, fields) }

    static func noteSceneActive() { shared?.sceneActive() }
    static func noteSceneInactive() { shared?.sceneInactive() }
    static func noteTabSwitch(from: String, to: String) { shared?.tabSwitch(from: from, to: to) }

    private func installHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.heartbeat() }
        timer.resume()
        heartbeatTimer = timer
    }

    private func heartbeat() {
        let now = ProcessInfo.processInfo.systemUptime
        let gap = (now - lastTick) * 1000
        lastTick = now
        allTimeTicks += 1
        allTimeMaxGapMs = max(allTimeMaxGapMs, gap)
        if gap > 500 {
            over500Count += 1
            record("mainThreadGap", ["ms": Self.round1(gap), "over500": true])
        }
        if foreground {
            foregroundTicks += 1
            foregroundMaxGapMs = max(foregroundMaxGapMs, gap)
        }
        if var current = measurement {
            current.maxGapMs = max(current.maxGapMs, gap)
            measurement = current
        }
    }

    private func sceneActive() {
        guard !foreground else { return }
        let first = !seenActive
        seenActive = true
        foreground = true
        foregroundMaxGapMs = 0
        foregroundTicks = 0
        lastTick = ProcessInfo.processInfo.systemUptime
        if first {
            record("scene.firstActive")
            startMeasurement(name: "launch.firstFrame", fields: ["firstActivation": true])
        } else {
            resumeIndex += 1
            record("scene.resume", ["index": resumeIndex])
            startMeasurement(name: "resume.firstFrame", fields: ["index": resumeIndex])
        }
    }

    private func sceneInactive() {
        guard foreground else { return }
        record("foreground.summary", [
            "maxGapMs": Self.round1(foregroundMaxGapMs),
            "heartbeatTicks": foregroundTicks,
            "allTimeMaxGapMs": Self.round1(allTimeMaxGapMs),
            "over500Count": over500Count,
            "allTimeTicks": allTimeTicks
        ])
        foreground = false
        displayLink?.invalidate()
        displayLink = nil
        if let pending = measurement {
            record("measurement.cancelled", ["name": pending.name, "index": pending.fields["index"] ?? -1])
            measurement = nil
        }
        lastTick = ProcessInfo.processInfo.systemUptime
    }

    private func tabSwitch(from: String, to: String) {
        tabSwitchIndex += 1
        record("tabSwitch.begin", ["from": from, "to": to, "index": tabSwitchIndex])
        startMeasurement(name: "tabSwitch", fields: ["from": from, "to": to, "index": tabSwitchIndex])
    }

    private func startMeasurement(name: String, fields: [String: Any]) {
        if let old = measurement {
            record("measurement.cancelled", ["name": old.name])
        }
        nextToken += 1
        let token = nextToken
        measurement = Measurement(token: token, started: ProcessInfo.processInfo.systemUptime, name: name, fields: fields)
        displayLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.measurement?.token == token else { return }
            self.finishMeasurement(timedOut: true)
        }
    }

    @objc private func displayLinkTick(_ link: CADisplayLink) {
        guard link === displayLink else { return }
        finishMeasurement(timedOut: false)
    }

    private func finishMeasurement(timedOut: Bool) {
        guard let current = measurement else { return }
        measurement = nil
        displayLink?.invalidate()
        displayLink = nil
        var fields = current.fields
        fields["ms"] = Self.round1((ProcessInfo.processInfo.systemUptime - current.started) * 1000)
        fields["windowMaxGapMs"] = Self.round1(current.maxGapMs)
        fields["timedOut"] = timedOut
        record(current.name, fields)
    }

    private func record(_ name: String, _ fields: [String: Any] = [:]) {
        sequence += 1
        var payload: [String: Any] = [
            "seq": sequence,
            "event": name,
            "uptime": ProcessInfo.processInfo.systemUptime,
            "wall": Date().timeIntervalSince1970,
            "liveCount": PerformanceCounter011p.liveFullComputeCount,
            // 011q-20：每条事件都带累计 memo 计数，便于在不改动页面文案的前提下
            // 核对同一数据版本滚动是否重复解码/合并，而不是只查看 reload 代次。
            "historyMemoBuilds": PerformanceCounter011p.historyTimelineMemoCounts["builds"] ?? 0,
            "historyMemoHits": PerformanceCounter011p.historyTimelineMemoCounts["hits"] ?? 0,
            "historyBackfillRowsDecoded": PerformanceCounter011p.historyTimelineMemoCounts["decodedBackfillRows"] ?? 0,
            "ratingMemoBuilds": PerformanceCounter011p.subjectiveListMemoCounts["builds"] ?? 0,
            "ratingMemoHits": PerformanceCounter011p.subjectiveListMemoCounts["hits"] ?? 0
        ]
        for (key, value) in fields { payload[key] = value }
        guard JSONSerialization.isValidJSONObject(payload),
              var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        handle?.seekToEndOfFile()
        try? handle?.write(contentsOf: data)
    }

}
