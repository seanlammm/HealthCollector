import Foundation
import HealthSyncCore
import SwiftUI
import SwiftData

/// T-011-29 v1.1：历史可见性由采样/结束时刻决定，后来到达不改写当时已采得的历史输入。
/// 界面说明集中在此，避免用「已到达」把可见性误说成到达时刻规则。
enum PhoneStatusHistoryBackfillCopy {
    static let scopeNotice = "按整 5 分钟目标时点回看；只使用目标时刻已采得的样本（允许后来到达）与已确认的运动排除，沿用现有评分、4 小时新鲜度与证据门槛。补算不改变顶部当前状态，不补提醒或待评，也不计入实时成功率。虚线为补算趋势，实线为实时点相连趋势；灰带为缺测，不把两端当作中间实测。"
}

/// 011q-14：历史补算（只读）展示。数据全部来自独立的 `PhoneStatusHistoryBackfillEntity`；
/// 实时记录只作为只读投影合并展示，同刻实时优先且不改写实时记录。
struct PhoneStatusHistoryBackfillSection: View {
    let isDemo: Bool
    let data: PhoneStatusScreenData
    let realtimePoints: [PhoneStatusHistoryPoint]
    let window: DateInterval

    @Query private var rows: [PhoneStatusHistoryBackfillEntity]
    @State private var selectedKey: String?

    init(isDemo: Bool, data: PhoneStatusScreenData, realtimePoints: [PhoneStatusHistoryPoint], window: DateInterval) {
        self.isDemo = isDemo
        self.data = data
        self.realtimePoints = realtimePoints
        self.window = window
        let demo = isDemo
        let rule = PhoneStatusHistoryBackfillStore.ruleFingerprint()
        _rows = Query(
            filter: #Predicate<PhoneStatusHistoryBackfillEntity> { $0.isDemo == demo && $0.ruleFingerprint == rule },
            sort: [SortDescriptor(\PhoneStatusHistoryBackfillEntity.targetAt)]
        )
    }

    private var backfillPoints: [PhoneStatusBackfillPoint] {
        rows.map { PhoneStatusHistoryBackfillStore.point(from: $0) }.filter {
            $0.targetAt >= window.start && $0.targetAt <= window.end && $0.targetAt <= data.asOf
        }
    }

    private var timeline: [PhoneStatusTimelinePoint] {
        let realtime = realtimePoints
            .filter { $0.source.isRealtime && $0.asOf >= window.start && $0.asOf <= window.end }
            .map {
                PhoneStatusHistoryRealtimePoint(
                    asOf: $0.asOf, statusRaw: $0.status.rawValue,
                    recordKey: $0.recordKey.isEmpty ? "realtime-\(HealthSyncDate.milliseconds(from: $0.asOf))" : $0.recordKey,
                    recordedAt: $0.recordedAt,
                    computedAt: $0.evaluatedAt ?? $0.completedAt ?? $0.recordedAt
                )
            }
        return PhoneStatusHistoryTimeline.merge(backfill: backfillPoints, realtime: realtime)
    }

    private var selectedPoint: PhoneStatusTimelinePoint? {
        guard let selectedKey else { return timeline.last }
        return timeline.first { key(for: $0) == selectedKey } ?? timeline.last
    }

    private func key(for point: PhoneStatusTimelinePoint) -> String {
        "\(point.source.rawValue)|\(HealthSyncDate.milliseconds(from: point.asOf))|\(point.realtimeRecordKey ?? "")"
    }

    private func x(for date: Date, width: CGFloat) -> CGFloat {
        let span = max(window.duration, 1)
        let fraction = min(max(date.timeIntervalSince(window.start) / span, 0), 1)
        return CGFloat(fraction) * width
    }

    private func select(x: CGFloat, width: CGFloat) {
        let points = timeline
        guard !points.isEmpty, width > 0, window.duration > 0 else { return }
        let fraction = Double(min(max(x / width, 0), 1))
        let time = window.start.addingTimeInterval(fraction * window.duration)
        let nearest = points.min {
            abs($0.asOf.timeIntervalSince(time)) < abs($1.asOf.timeIntervalSince(time))
        }
        if let nearest { selectedKey = key(for: nearest) }
    }

    private func color(for status: DeviationStatus) -> Color {
        switch status {
        case .abstained: return .gray
        case .similar: return .green
        case .mildDeviation: return .orange
        case .obviousDeviation: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("历史状态补算（只读）")
                .font(.caption.weight(.semibold))
                .accessibilityIdentifier("status.history.backfill")
            Text(PhoneStatusHistoryBackfillCopy.scopeNotice)
                .font(.caption2).foregroundStyle(.secondary)
            let merged = timeline
            if merged.isEmpty {
                Text("所选范围内暂无已补算时点：补算可能尚未完成，或数据暂不可读。不会把未完成或读取失败当作无数据而写入空白结果。")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("status.history.backfill.empty")
            } else {
                let backfillCount = merged.filter { $0.source == .backfill }.count
                let realtimeCount = merged.filter { $0.source == .realtime }.count
                let missingCount = merged.filter { $0.status == .abstained }.count
                Text("补算 \(backfillCount) 点 · 实时 \(realtimeCount) 点 · 缺测 \(missingCount) 点")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("status.history.backfill.summary")
                GeometryReader { geometry in
                    Canvas { context, size in
                        let full = CGRect(origin: .zero, size: size)
                        context.fill(Path(full), with: .color(Color.gray.opacity(0.06)))
                        let bandWidth = max(3, size.width * CGFloat(300 / max(window.duration, 1)))
                        for point in merged where point.status == .abstained {
                            let center = x(for: point.asOf, width: size.width)
                            let rect = CGRect(
                                x: max(0, center - bandWidth / 2), y: 0,
                                width: min(bandWidth, size.width - max(0, center - bandWidth / 2)),
                                height: size.height
                            )
                            context.fill(Path(rect), with: .color(Color.gray.opacity(0.28)))
                        }
                        // 仅在相邻、都有效且间隔不超过一个 5 分钟步长的点之间画趋势线；不跨缺口。
                        if merged.count >= 2 {
                            for index in 1..<merged.count {
                                let previous = merged[index - 1]
                                let current = merged[index]
                                guard previous.status != .abstained, current.status != .abstained else { continue }
                                let gap = current.asOf.timeIntervalSince(previous.asOf)
                                guard gap > 0, gap <= 330 else { continue }
                                var path = Path()
                                path.move(to: CGPoint(x: x(for: previous.asOf, width: size.width), y: size.height / 2))
                                path.addLine(to: CGPoint(x: x(for: current.asOf, width: size.width), y: size.height / 2))
                                let bothBackfill = previous.source == .backfill && current.source == .backfill
                                context.stroke(
                                    path, with: .color(Color.secondary.opacity(0.7)),
                                    style: StrokeStyle(lineWidth: 1.4, dash: bothBackfill ? [4, 3] : [])
                                )
                            }
                        }
                        for point in merged {
                            let center = CGPoint(x: x(for: point.asOf, width: size.width), y: size.height / 2)
                            let isSelected = key(for: point) == selectedKey
                            let radius: CGFloat = point.source == .realtime ? 4 : 3.2
                            let dot = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                            context.fill(Path(ellipseIn: dot), with: .color(color(for: point.status)))
                            if isSelected {
                                let ring = CGRect(x: center.x - radius - 3, y: center.y - radius - 3, width: (radius + 3) * 2, height: (radius + 3) * 2)
                                context.stroke(Path(ellipseIn: ring), with: .color(.primary), lineWidth: 1.5)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                        select(x: value.location.x, width: geometry.size.width)
                    })
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("历史补算趋势图：补算 \(backfillCount) 点，实时 \(realtimeCount) 点，缺测 \(missingCount) 点")
                    .accessibilityIdentifier("status.history.backfill.chart")
                }
                .frame(height: 76)
                HStack {
                    Text(PhoneStatusFormat.time(window.start, calendar: data.calendar))
                    Spacer()
                    Text(PhoneStatusFormat.time(window.end, calendar: data.calendar))
                }
                .font(.caption2).foregroundStyle(.secondary)
                legend
                if let point = selectedPoint {
                    selectedDetail(point)
                }
                Text("补算记录（最近优先）")
                    .font(.caption2.weight(.semibold))
                ForEach(Array(merged.filter { $0.source == .backfill }.suffix(6).reversed()), id: \.asOf) { point in
                    Button { selectedKey = key(for: point) } label: {
                        HStack(alignment: .top, spacing: 6) {
                            Circle().fill(color(for: point.status)).frame(width: 8, height: 8).padding(.top, 3)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(point.status.displayName) · 目标 \(PhoneStatusFormat.dateTime(point.asOf, calendar: data.calendar))")
                                    .font(.caption2.weight(.medium))
                                Text("来源 补算 · 计算 \(PhoneStatusFormat.dateTime(point.backfill?.computedAt ?? .distantPast, calendar: data.calendar)) · 证据 \(point.backfill?.evidenceCount ?? 0) 条")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("status.history.backfill.row.\(HealthSyncDate.milliseconds(from: point.asOf))")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var legend: some View {
        HStack(spacing: 10) {
            Label("实时", systemImage: "circle.fill")
            Label("补算", systemImage: "circle")
            Label("缺测灰带", systemImage: "rectangle.fill").foregroundStyle(.gray)
        }
        .font(.caption2).foregroundStyle(.secondary)
        .accessibilityIdentifier("status.history.backfill.legend")
    }

    @ViewBuilder
    private func selectedDetail(_ point: PhoneStatusTimelinePoint) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if point.source == .realtime {
                Text("所选时点：来源 实时（原始秒）· 判定 \(point.status.displayName)")
                    .font(.caption2.weight(.medium))
                Text("目标时点 \(PhoneStatusFormat.dateTimeWithSeconds(point.asOf, calendar: data.calendar)) · 实际计算时间 \(PhoneStatusFormat.dateTimeWithSeconds(point.realtimeComputedAt ?? point.recordedAt ?? point.asOf, calendar: data.calendar)) · 记录 \(PhoneStatusFormat.dateTimeWithSeconds(point.recordedAt ?? point.asOf, calendar: data.calendar))")
                    .font(.caption2).foregroundStyle(.secondary)
                if let superseded = point.supersededBackfill {
                    Text("同刻实时优先：以下补算结果仅追溯，不覆盖实时记录（补算计算于 \(PhoneStatusFormat.dateTime(superseded.computedAt, calendar: data.calendar))）")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else if let backfill = point.backfill {
                Text("所选时点：来源 补算（只读）· 判定 \(point.status.displayName)")
                    .font(.caption2.weight(.medium))
                Text("目标时点 \(PhoneStatusFormat.dateTime(backfill.targetAt, calendar: data.calendar)) · 实际计算时间 \(PhoneStatusFormat.dateTimeWithSeconds(backfill.computedAt, calendar: data.calendar))")
                    .font(.caption2).foregroundStyle(.secondary)
                Text(scoreDetail(backfill)).font(.caption2).foregroundStyle(.secondary)
                if let reason = backfill.abstentionReasonRaw {
                    Text("未判定原因：\(reason)（证据不足/无数据，不按邻近状态推断）")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text("规则 \(backfill.policyVersion) · 输入指纹 \(String(backfill.inputFingerprint.prefix(12)))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("status.history.backfill.selected")
    }

    private func scoreDetail(_ backfill: PhoneStatusBackfillPoint) -> String {
        var detail = "证据 \(backfill.evidenceCount) 条"
        if let score = backfill.score { detail += " · 综合分 " + String(format: "%.1f", score) }
        if let band = backfill.band { detail += " · \(band.displayName)" }
        if let latest = backfill.latestEvidenceAt { detail += " · 最新证据 \(PhoneStatusFormat.time(latest, calendar: data.calendar))" }
        return detail
    }
}
