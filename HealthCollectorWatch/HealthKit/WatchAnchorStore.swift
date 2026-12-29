import Foundation

/// 手表端单类型锚点状态。锚点只在对应页数据成功写入待发队列后推进，
/// 崩溃时最多重读一页，iPhone 端按样本 UUID 幂等吸收。
struct WatchAnchorState: Codable, Equatable, Sendable {
    var anchorBase64: String?
    var predicateStart: Date?
    var predicateFingerprint: String?
    var lastSampleEnd: Date?
    var consecutiveFailures: Int
    var lastErrorDescription: String?
    var updatedAt: Date?

    init(
        anchorBase64: String? = nil,
        predicateStart: Date? = nil,
        predicateFingerprint: String? = nil,
        lastSampleEnd: Date? = nil,
        consecutiveFailures: Int = 0,
        lastErrorDescription: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.anchorBase64 = anchorBase64
        self.predicateStart = predicateStart
        self.predicateFingerprint = predicateFingerprint
        self.lastSampleEnd = lastSampleEnd
        self.consecutiveFailures = consecutiveFailures
        self.lastErrorDescription = lastErrorDescription
        self.updatedAt = updatedAt
    }
}

@MainActor
protocol WatchAnchorStoring: AnyObject {
    func state(for typeIdentifier: String) -> WatchAnchorState?
    func save(_ state: WatchAnchorState, for typeIdentifier: String)
}

/// 用 UserDefaults 保存锚点（体积小、非健康明细）。正式 App 与测试可替换实现。
@MainActor
final class UserDefaultsWatchAnchorStore: WatchAnchorStoring {
    private let defaults: UserDefaults
    private let keyPrefix: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(defaults: UserDefaults = .standard, keyPrefix: String = "HealthCollectorWatch.anchor.") {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
    }

    func state(for typeIdentifier: String) -> WatchAnchorState? {
        guard let data = defaults.data(forKey: keyPrefix + typeIdentifier) else { return nil }
        return try? decoder.decode(WatchAnchorState.self, from: data)
    }

    func save(_ state: WatchAnchorState, for typeIdentifier: String) {
        guard let data = try? encoder.encode(state) else { return }
        defaults.set(data, forKey: keyPrefix + typeIdentifier)
    }
}
