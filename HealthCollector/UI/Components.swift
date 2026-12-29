import SwiftUI

struct InfoCard<Content: View>: View {
    let title: String
    let systemImage: String
    let content: Content

    init(title: String, systemImage: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    var detail: String? = nil
    var tint: Color = .teal

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tint)
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.13), in: Capsule())
    }
}

struct EmptyState: View {
    let title: String
    let message: String
    let systemImage: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(message)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

enum StatusStyle {
    static func color(for status: String) -> Color {
        switch status {
        case "complete", "exported", "completed", "available", "completeForSelectedScope":
            return .green
        case "partial", "noReadableSamples", "notCompleted", "notEnabled", "notRequested", "notStarted", "onDemandOnly", "requiresOnDemandAccess":
            return .orange
        case "failed", "missing":
            return .red
        case "unsupportedOS", "unsupportedPlatform", "notImplemented", "deprecatedReplaced":
            return .gray
        case "requiresSpecialAccess", "requiresAdditionalClient":
            return .purple
        default:
            return .secondary
        }
    }

    static func label(for status: String) -> String {
        switch status {
        case "complete": return "已完成"
        case "completeForSelectedScope": return "所选范围完整"
        case "partial": return "部分"
        case "failed": return "失败"
        case "exported": return "已导出"
        case "noReadableSamples": return "无样本"
        case "notEnabled": return "未启用"
        case "notRequested": return "未请求"
        case "notStarted": return "未开始"
        case "notCompleted": return "未完成"
        case "unsupportedOS": return "系统不支持"
        case "unsupportedPlatform": return "平台不支持"
        case "notImplemented": return "未实现"
        case "onDemandOnly": return "按需读取"
        case "requiresSpecialAccess": return "需特殊授权"
        case "requiresAdditionalClient": return "需额外客户端"
        case "missing": return "缺失"
        case "completed": return "已提交"
        default: return status
        }
    }
}

extension View {
    func card() -> some View {
        padding(14)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
