import Charts
import SwiftUI

struct SleepTrendCard: View {
    let dashboard: SleepDashboard
    @Binding var range: SleepTrendRange

    private var summary: SleepTrendSummary {
        SleepTrendCalculator.summary(range: range, dashboard: dashboard)
    }

    private var chartNights: [SleepNight] {
        summary.nights.filter { $0.mainSleepSeconds > 0 }
    }

    var body: some View {
        InfoCard(title: "睡眠趋势", systemImage: "chart.xyaxis.line") {
            Picker("窗口", selection: $range) {
                ForEach(SleepTrendRange.allCases) { item in
                    Text(item.label).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("sleep.trend.range")

            if summary.nights.isEmpty {
                Text("窗口内还没有可绘制的夜晚。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if chartNights.isEmpty {
                Text("窗口内有夜晚记录，但都没有主睡眠时长；缺测与无效夜保留在覆盖率里。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Chart {
                    ForEach(chartNights) { night in
                        BarMark(
                            x: .value("醒来日", chartDate(night.wakeDateKey), unit: .day),
                            y: .value("睡眠小时", night.mainSleepSeconds / 3600)
                        )
                        .foregroundStyle(barColor(for: night))
                        .cornerRadius(2)
                    }
                    if let average = summary.averageSeconds {
                        RuleMark(y: .value("平均", average / 3600))
                            .foregroundStyle(.indigo)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            .annotation(position: .top, alignment: .trailing) {
                                Text("平均 \(SleepDisplay.duration(average))")
                                    .font(.caption2)
                                    .foregroundStyle(.indigo)
                            }
                    }
                }
                .chartYAxisLabel("小时")
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: range == .seven ? 7 : 6)) { value in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month().day())
                    }
                }
                .frame(height: 170)
                .accessibilityIdentifier("sleep.trend.chart")

                if summary.hasEnoughForAverage {
                    Text("有效夜 \(summary.validNights.count) 夜的平均主睡眠 \(SleepDisplay.duration(summary.averageSeconds ?? 0))。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("sleep.trend.average")
                } else {
                    Text("有效夜不足 \(summary.minimumValidNights) 夜，暂不显示平均值；分母仍为 \(summary.denominator) 夜。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("sleep.trend.average")
                }
            }

            Divider()
            midpointBlock
            Divider()
            stageBlock
            Divider()
            coverageBlock
        }
    }

    private var midpointBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("睡眠中点")
                .font(.caption.weight(.medium))
            if summary.midpointMinutes == nil {
                Text("有效夜不足，暂无法计算中点。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("平均 \(SleepTrendCalculator.midpointText(summary.midpointMinutes)) · 最早 \(SleepTrendCalculator.midpointText(summary.earliestMidpointMinutes.map(Double.init))) · 最晚 \(SleepTrendCalculator.midpointText(summary.latestMidpointMinutes.map(Double.init)))")
                    .font(.caption.monospacedDigit())
                    .accessibilityIdentifier("sleep.trend.midpoint")
                Text("按本地时钟映射到 24 小时圆周后取圆周均值；不显示标准差或规律性评分。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var stageBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("分期占比")
                .font(.caption.weight(.medium))
            if summary.stagePercentages.isEmpty {
                Text("没有可用于分期占比的有效夜。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(stageOrder, id: \.self) { stage in
                    if let share = summary.stagePercentages[stage], share > 0 {
                        HStack(spacing: 8) {
                            Text(stage.label)
                                .font(.caption2)
                                .frame(width: 48, alignment: .leading)
                            ProgressView(value: share)
                                .tint(stage.color)
                            Text(SleepDisplay.percent(share))
                                .font(.caption2.monospacedDigit())
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                }
                Text("只统计有效夜且排除分期冲突夜；本窗口排除 \(summary.excludedStageNightCount) 夜。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("sleep.trend.stages")
            }
        }
    }

    private var coverageBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("覆盖率")
                .font(.caption.weight(.medium))
            Text("有效 \(summary.coverageText) · 缺测 \(summary.missingCount) · 记录中 \(summary.recordingCount) · 无效 \(summary.invalidCount)")
                .font(.caption.monospacedDigit())
                .accessibilityIdentifier("sleep.trend.coverage")
            if summary.isExtended {
                Text("7 天主窗口有效夜不足，已向过去延长至 \(summary.actualWindowDays) 天补充证据；主窗口分母仍为 7，没有补造夜晚。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else {
                Text("窗口 \(summary.actualWindowDays) 天，分母 \(summary.denominator) 夜；缺测保留分母。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var stageOrder: [SleepStage] {
        [.core, .deep, .rem, .unspecified, .awake, .inBed]
    }

    private func barColor(for night: SleepNight) -> Color {
        switch night.state {
        case .valid: return night.isValid ? .teal : .red.opacity(0.6)
        case .invalid: return .red.opacity(0.45)
        case .recording: return .orange.opacity(0.6)
        case .missing: return .gray.opacity(0.3)
        }
    }

    private func chartDate(_ key: String) -> Date {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return Date() }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = 12
        return Calendar.current.date(from: components) ?? Date()
    }
}
