import HealthSyncCore
import SwiftUI
import WidgetKit

/// 011f：表盘只显示手机同步的三档状态/方向、尚未同步、数据过期或基线不足；没有待评、角标或数量。
/// 共享快照在 App Group 中，缺失、损坏或旧 schema 一律按尚未同步显示。
struct CollectorStatusEntry: TimelineEntry {
    let date: Date
    let content: WatchComplicationContent
}

struct CollectorStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> CollectorStatusEntry {
        CollectorStatusEntry(date: Date(), content: .notSynced)
    }

    func getSnapshot(in context: Context, completion: @escaping (CollectorStatusEntry) -> Void) {
        let now = Date()
        completion(CollectorStatusEntry(date: now, content: currentContent(at: now)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CollectorStatusEntry>) -> Void) {
        let now = Date()
        let plan = WatchComplicationTimelineBuilder.plan(snapshot: currentSnapshot(), now: now)
        let entries = plan.entries.map { entry in
            CollectorStatusEntry(date: entry.date, content: entry.content)
        }
        completion(Timeline(entries: entries, policy: .after(plan.nextRefreshAt)))
    }

    private func currentSnapshot() -> WatchComplicationSnapshot? {
        guard let url = WatchComplicationFileStore.defaultSnapshotURL() else { return nil }
        return WatchComplicationFileStore.loadSnapshot(from: url)
    }

    private func currentContent(at date: Date) -> WatchComplicationContent {
        WatchComplicationResolver.content(snapshot: currentSnapshot(), now: date)
    }
}

struct CollectorStatusWidget: Widget {
    let kind = "HealthCollectorStatus"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CollectorStatusProvider()) { entry in
            CollectorStatusView(entry: entry)
        }
        .configurationDisplayName("生理状态")
        .description("只显示手机同步的三档状态、尚未同步、数据过期或基线不足；不显示待评、角标或数量。点按打开 App。")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct CollectorStatusView: View {
    let entry: CollectorStatusEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryInline:
                // 011f-3：照片表盘 inline 槽位用简洁符号取代旧点阵：相近 ●，
                // 轻微 ▲/▼，明显 ▲▲/▼▼；无方向显示轻微/明显兜底而不猜高低。
                // 语义色只是辅助，系统统一着色时仍可凭形状和数量读出档位与方向。
                Text(entry.content.inlineDisplayText)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(inlineTintColor)
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    Label(entry.content.displayText, systemImage: entry.content.symbolName)
                        .font(.headline)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                    Text(entry.date, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            default:
                circularBody
            }
        }
        .containerBackground(for: .widget) { Color.clear }
        .accessibilityLabel(entry.content.accessibilityText)
    }

    /// 011f-3 三档语义色；系统 Widget 渲染模式可能统一着色，形状/数量仍独立可辨。
    private var inlineTintColor: Color {
        switch entry.content.inlineTint {
        case .green: return .green
        case .yellow: return .yellow
        case .red: return .red
        case nil: return .primary
        }
    }

    /// DEF-011-027：真机 WidgetKit 会把圆形槽位里的 SwiftUI Text 压缩成单行并截断，
    /// 即使 Text 内已经换行。圆形槽位改为显示一张由 ImageRenderer 在普通 SwiftUI
    /// 布局中合成的模板 Image：每行是独立、完整的短词，不交给表盘文字模板二次截断。
    /// 只影响圆形视觉；读屏仍使用完整 accessibilityText，同步/评分模型不变。
    @ViewBuilder private var circularBody: some View {
        ZStack {
            AccessoryWidgetBackground()
            if let artwork = renderedCircularArtwork() {
                artwork
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                // 普通 SwiftUI 渲染器异常时仍显示同一布局（不丢失状态或方向）。
                CollectorCircularArtwork(content: entry.content)
            }
        }
    }

    @MainActor private func renderedCircularArtwork() -> Image? {
        let side: CGFloat = 58
        let renderer = ImageRenderer(
            content: CollectorCircularArtwork(content: entry.content)
                .frame(width: side, height: side)
                .foregroundStyle(.white)
        )
        renderer.scale = 3
        renderer.proposedSize = ProposedViewSize(width: side, height: side)
        guard let image = renderer.cgImage else { return nil }
        return Image(decorative: image, scale: 3).renderingMode(.template)
    }
}

/// 圆形表盘专用的文字排版，只在普通 SwiftUI 上下文中被栅格化。
/// 两行名称保留状态图标；三行（明显/轻微偏离+方向）优先完整显示文字、不再塞图标。
struct CollectorCircularArtwork: View {
    let content: WatchComplicationContent

    var body: some View {
        let lines = content.circularDisplayLines
        let dense = lines.count >= 3
        VStack(spacing: dense ? 0 : 1) {
            if !dense {
                Image(systemName: content.symbolName)
                    .font(.system(size: lines.count == 1 ? 18 : 11, weight: .semibold))
                    .frame(height: lines.count == 1 ? 19 : 12)
            }
            ForEach(lines.indices, id: \.self) { index in
                Text(lines[index])
                    .font(.system(size: dense ? 12 : (lines.count == 1 ? 18 : 11), weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
    }
}
