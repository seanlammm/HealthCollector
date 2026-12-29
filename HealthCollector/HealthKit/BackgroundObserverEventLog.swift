import Foundation

/// 后台 observer 回调的持久记录。只用于诊断“系统到底有没有在 App 不在前台时回调”，
/// 不代表后台交付已被系统保证。
struct BackgroundObserverEvent: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let at: Date
    let identifier: String
    let displayName: String
    let appState: String
    let outcome: String
    let isError: Bool

    init(
        id: UUID = UUID(),
        at: Date,
        identifier: String,
        displayName: String,
        appState: String,
        outcome: String,
        isError: Bool
    ) {
        self.id = id
        self.at = at
        self.identifier = identifier
        self.displayName = displayName
        self.appState = appState
        self.outcome = outcome
        self.isError = isError
    }
}

/// UserDefaults 持久化，避免“打开 App 后最后一条状态被覆盖”。
struct BackgroundObserverEventLog {
    static let defaultsKey = "HealthCollector.backgroundObserverEvents"
    static let maximumCount = 50

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = AppPreferences.defaults, key: String = Self.defaultsKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> [BackgroundObserverEvent] {
        guard let data = defaults.data(forKey: key) else { return [] }
        guard let events = try? JSONDecoder().decode([BackgroundObserverEvent].self, from: data) else {
            return []
        }
        return Array(events.prefix(Self.maximumCount))
    }

    @discardableResult
    func append(_ event: BackgroundObserverEvent) -> [BackgroundObserverEvent] {
        var events = load()
        events.insert(event, at: 0)
        if events.count > Self.maximumCount {
            events.removeLast(events.count - Self.maximumCount)
        }
        save(events)
        return events
    }

    /// 回调到达时先落一条“处理中”，采集结束后只更新同一条，避免一回调两行。
    /// 即使 App 在采集途中被系统终止，至少留下回调到达的时间与类型。
    @discardableResult
    func update(id: UUID, outcome: String, isError: Bool) -> [BackgroundObserverEvent] {
        var events = load()
        guard let index = events.firstIndex(where: { $0.id == id }) else { return events }
        let old = events[index]
        events[index] = BackgroundObserverEvent(
            id: old.id,
            at: old.at,
            identifier: old.identifier,
            displayName: old.displayName,
            appState: old.appState,
            outcome: outcome,
            isError: isError
        )
        save(events)
        return events
    }

    private func save(_ events: [BackgroundObserverEvent]) {
        if let data = try? JSONEncoder().encode(events) {
            defaults.set(data, forKey: key)
        }
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }
}
