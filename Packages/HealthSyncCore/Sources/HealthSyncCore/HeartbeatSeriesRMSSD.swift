import Foundation

/// 一行等於現有 heartbeat_series JSONL 的一筆 HKHeartbeatSeriesQuery 回呼。
public struct HeartbeatSeriesBeat: Codable, Equatable, Sendable {
    public let timeSinceSeriesStart: Double
    public let precededByGap: Bool

    public init(timeSinceSeriesStart: Double, precededByGap: Bool) {
        self.timeSinceSeriesStart = timeSinceSeriesStart
        self.precededByGap = precededByGap
    }
}

public enum HeartbeatSeriesQualityIssue: String, Codable, Hashable, Sendable {
    case noBeats
    case invalidRecord
    case gapPresent
    case invalidInterval
    case outOfOrderTimestamps
    case insufficientIntervals
}

public struct HeartbeatSeriesRMSSDAnalysis: Codable, Equatable, Sendable {
    public let beatCount: Int
    public let invalidRecordCount: Int
    public let gapCount: Int
    public let validIntervalCount: Int
    public let invalidIntervalCount: Int
    public let usedDifferenceCount: Int
    public let rmssdMilliseconds: Double?
    public let issues: [HeartbeatSeriesQualityIssue]

    public var hasValue: Bool { rmssdMilliseconds != nil }
}

/// 011a 的 RMSSD 資料品質計算。僅使用成功解碼、有限、非負、嚴格遞增的相鄰心搏間期，
/// 且在 precededByGap == true 的心搏前切段；不把重疊或跨段的間期當成連續差值。
/// 未套用 300–2000 ms 等生理門檻，也未接入 UI 或正式的 HRV 分數。
public enum HeartbeatSeriesRMSSD {
    public static let minimumDifferenceCount = 2

    public static func analyze(jsonl: String) -> HeartbeatSeriesRMSSDAnalysis {
        var beats: [HeartbeatSeriesBeat] = []
        var invalidRecordCount = 0
        let decoder = JSONDecoder()

        for rawLine in jsonl.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            guard let data = line.data(using: .utf8),
                  let beat = try? decoder.decode(HeartbeatSeriesBeat.self, from: data),
                  beat.timeSinceSeriesStart.isFinite,
                  beat.timeSinceSeriesStart >= 0 else {
                invalidRecordCount += 1
                continue
            }
            beats.append(beat)
        }
        return analyze(beats: beats, invalidRecordCount: invalidRecordCount)
    }

    public static func analyze(
        beats: [HeartbeatSeriesBeat],
        invalidRecordCount: Int = 0
    ) -> HeartbeatSeriesRMSSDAnalysis {
        var outOfOrder = false
        if beats.count > 1 {
            for index in 1..<beats.count where beats[index].timeSinceSeriesStart < beats[index - 1].timeSinceSeriesStart {
                outOfOrder = true
                break
            }
        }
        let ordered = beats.sorted { $0.timeSinceSeriesStart < $1.timeSinceSeriesStart }

        var runs: [[Double]] = []
        var currentRun: [Double] = []
        var gapCount = 0
        for beat in ordered {
            if beat.precededByGap && !currentRun.isEmpty {
                runs.append(currentRun)
                currentRun = []
                gapCount += 1
            }
            currentRun.append(beat.timeSinceSeriesStart)
        }
        if !currentRun.isEmpty { runs.append(currentRun) }

        var validIntervalCount = 0
        var invalidIntervalCount = 0
        var usedDifferenceCount = 0
        var sumOfSquaredSuccessiveDifferences = 0.0
        var intervals: [Double] = []

        func accumulateDifferences() {
            guard intervals.count >= 2 else {
                intervals.removeAll(keepingCapacity: true)
                return
            }
            for index in 1..<intervals.count {
                let difference = intervals[index] - intervals[index - 1]
                sumOfSquaredSuccessiveDifferences += difference * difference
                usedDifferenceCount += 1
            }
            intervals.removeAll(keepingCapacity: true)
        }

        for run in runs {
            guard run.count > 1 else { continue }
            for index in 1..<run.count {
                let interval = run[index] - run[index - 1]
                if interval.isFinite && interval > 0 {
                    intervals.append(interval)
                    validIntervalCount += 1
                } else {
                    invalidIntervalCount += 1
                    accumulateDifferences()
                }
            }
            accumulateDifferences()
        }

        var issues: [HeartbeatSeriesQualityIssue] = []
        if beats.isEmpty { issues.append(.noBeats) }
        if invalidRecordCount > 0 { issues.append(.invalidRecord) }
        if outOfOrder { issues.append(.outOfOrderTimestamps) }
        if invalidIntervalCount > 0 { issues.append(.invalidInterval) }
        if gapCount > 0 { issues.append(.gapPresent) }
        if usedDifferenceCount < minimumDifferenceCount { issues.append(.insufficientIntervals) }

        let rmssd: Double? = usedDifferenceCount >= minimumDifferenceCount
            ? sqrt(sumOfSquaredSuccessiveDifferences / Double(usedDifferenceCount)) * 1000
            : nil
        return HeartbeatSeriesRMSSDAnalysis(
            beatCount: beats.count,
            invalidRecordCount: invalidRecordCount,
            gapCount: gapCount,
            validIntervalCount: validIntervalCount,
            invalidIntervalCount: invalidIntervalCount,
            usedDifferenceCount: usedDifferenceCount,
            rmssdMilliseconds: rmssd,
            issues: issues
        )
    }
}
