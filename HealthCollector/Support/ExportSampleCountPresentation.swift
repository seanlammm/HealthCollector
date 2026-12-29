import Foundation

/// 导出入口的本地样本摘要状态。读取失败必须与真实的零条记录区分开。
enum ExportSampleCountPresentation: Equatable, Sendable {
    case loading
    case value(Int)
    case failure

    init(count: Int?, error: String?) {
        if let count {
            self = .value(count)
        } else if error != nil {
            self = .failure
        } else {
            self = .loading
        }
    }

    var text: String {
        switch self {
        case .loading: return "读取中…"
        case .value(let count): return "\(count)"
        case .failure: return "读取失败"
        }
    }

    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }

    var isLoading: Bool { self == .loading }
}
