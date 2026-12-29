import SwiftUI

enum SleepDisplay {
    static func duration(_ seconds: TimeInterval) -> String {
        let totalMinutes = Int((max(0, seconds) / 60).rounded())
        if totalMinutes <= 0 { return "0 分钟" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 { return "\(minutes) 分钟" }
        if minutes == 0 { return "\(hours) 小时" }
        return "\(hours) 小时 \(minutes) 分"
    }

    static func clock(_ date: Date, timeZoneIdentifier: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        return formatter.string(from: date)
    }

    static func dateTime(_ date: Date, timeZoneIdentifier: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        formatter.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        return formatter.string(from: date)
    }

    static func dateLabel(_ wakeDateKey: String) -> String {
        let parts = wakeDateKey.split(separator: "-")
        guard parts.count == 3,
              let month = Int(parts[1]),
              let day = Int(parts[2]) else { return wakeDateKey }
        return "\(month)月\(day)日"
    }

    static func percent(_ ratio: Double) -> String {
        "\(Int((ratio * 100).rounded()))%"
    }

    static func timeZoneLabel(_ identifier: String) -> String {
        guard let zone = TimeZone(identifier: identifier) else { return identifier }
        let seconds = zone.secondsFromGMT()
        let sign = seconds >= 0 ? "+" : "-"
        let absolute = abs(seconds)
        let hours = absolute / 3600
        let minutes = (absolute % 3600) / 60
        return "UTC\(sign)\(hours):\(String(format: "%02d", minutes))"
    }
}

extension SleepStage {
    var color: Color {
        switch self {
        case .core: return .indigo
        case .deep: return .purple
        case .rem: return .cyan
        case .unspecified: return .blue.opacity(0.55)
        case .awake: return .orange
        case .inBed: return .gray.opacity(0.35)
        case .unknown: return .gray
        }
    }

    var displayOrder: Int {
        switch self {
        case .core: return 0
        case .deep: return 1
        case .rem: return 2
        case .unspecified: return 3
        case .awake: return 4
        case .inBed: return 5
        case .unknown: return 6
        }
    }
}

extension SleepNightState {
    var color: Color {
        switch self {
        case .valid: return .green
        case .recording: return .orange
        case .invalid: return .red
        case .missing: return .gray
        }
    }
}

struct SleepStatusBadge: View {
    let state: SleepNightState

    var body: some View {
        StatusBadge(text: state.label, color: state.color)
            .accessibilityIdentifier("sleep.night.state")
    }
}

struct SleepStageSlice: Identifiable {
    let stage: SleepStage
    let seconds: TimeInterval
    var id: String { stage.rawValue }
}

struct SleepStageBar: View {
    let slices: [SleepStageSlice]
    var identifier: String = "sleep.night.stageBar"

    private var total: TimeInterval {
        slices.reduce(0) { $0 + max(0, $1.seconds) }
    }

    var body: some View {
        GeometryReader { geometry in
            if total <= 0 {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.gray.opacity(0.2))
            } else {
                HStack(spacing: 0) {
                    ForEach(slices) { slice in
                        Rectangle()
                            .fill(slice.stage.color)
                            .frame(width: max(1, geometry.size.width * CGFloat(max(0, slice.seconds) / total)))
                    }
                }
            }
        }
        .frame(height: 18)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityIdentifier(identifier)
    }

    private var accessibilityText: String {
        let parts = slices.map { "\($0.stage.label) \(SleepDisplay.duration($0.seconds))" }
        return parts.isEmpty ? "无分期数据" : parts.joined(separator: "，")
    }
}

struct SleepStageLegend: View {
    let episode: SleepEpisode
    var includeAwake: Bool = false

    private var slices: [SleepStageSlice] {
        SleepStage.allCases
            .filter { stage in
                let included = stage.isAsleep || (includeAwake && stage == .awake)
                return included && (episode.stageSeconds[stage] ?? 0) > 0
            }
            .sorted { $0.displayOrder < $1.displayOrder }
            .map { SleepStageSlice(stage: $0, seconds: episode.stageSeconds[$0] ?? 0) }
    }

    var body: some View {
        VStack(spacing: 6) {
            ForEach(slices) { slice in
                HStack(spacing: 8) {
                    Circle()
                        .fill(slice.stage.color)
                        .frame(width: 8, height: 8)
                    Text(slice.stage.label)
                        .font(.caption)
                    Spacer()
                    Text(SleepDisplay.duration(slice.seconds))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let percentages = episode.stagePercentages, let ratio = percentages[slice.stage] {
                        Text(SleepDisplay.percent(ratio))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
            if episode.hasStageOverlap {
                Text("同一设备存在异分期重叠，分期占比不可用；总睡眠仍按并集计算。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityIdentifier("sleep.night.stageLegend")
    }
}

struct SleepIssueRow: View {
    let issue: SleepIssue

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: issue.severity == .blocking ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(issue.severity == .blocking ? .red : .orange)
                .font(.caption)
                .padding(.top, 2)
            Text(issue.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
