import SwiftUI
import WidgetKit

/// 手表表盘 complication 的入口。
///
/// 存在的意义不只是展示：watchOS 只给拥有表盘 complication 的 App
/// 后台刷新预算，因此它是 HealthCollectorWatch 后台自动采集的资格前提。
@main
struct HealthCollectorWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        CollectorStatusWidget()
    }
}
