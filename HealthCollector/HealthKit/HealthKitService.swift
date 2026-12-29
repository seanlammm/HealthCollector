import Foundation
import HealthKit

/// 注册表条目解析结果。把“SDK 当前没有这个 key”“旧系统不支持”“运行时不提供”
/// 和“按需/特殊访问”分开，授权台账不再把映射缺失伪造成 readDenied 或 unsupportedOS。
enum HealthKitTypeResolution {
    case available(runtimeIdentifier: String, objectType: HKObjectType)
    case unsupportedOS(required: String)
    case unavailableOnCurrentRuntime(required: String?)
    case notImplemented
    case onDemandOnly
    case notRequestable(String)
    case mappingMissing

    var objectType: HKObjectType? {
        if case .available(_, let objectType) = self { return objectType }
        return nil
    }

    var runtimeIdentifier: String? {
        if case .available(let runtimeIdentifier, _) = self { return runtimeIdentifier }
        return nil
    }
}

enum HealthKitTypeFactory {
    static func resolve(for entry: TypeRegistryEntry) -> HealthKitTypeResolution {
        resolve(for: entry, operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersion)
    }

    /// 具名类型全部走生成器产出的强类型 allow-list：每个 key 只对应公开 SDK 常量，
    /// 不再把注册表里的任意字符串直接送进 HK*Type 便利构造器。
    /// 未知 key、family 错配和特殊对象的未知 key 都返回 mappingMissing。
    static func resolve(
        for entry: TypeRegistryEntry,
        operatingSystemVersion version: OperatingSystemVersion
    ) -> HealthKitTypeResolution {
        guard entry.supports(operatingSystemVersion: version) else {
            return .unsupportedOS(required: entry.iosMin ?? "?")
        }
        guard entry.isImplemented else { return .notImplemented }
        if entry.key == "special.attachment" { return .onDemandOnly }
        if entry.key == "special.verifiableClinicalRecord" {
            return .notRequestable("credentialPath")
        }
        if entry.family == "special" {
            return resolveSpecialObject(for: entry)
        }

        switch HealthKitTypeCatalog.resolve(for: entry, operatingSystemVersion: version) {
        case .available(let runtimeIdentifier, let objectType):
            return .available(runtimeIdentifier: runtimeIdentifier, objectType: objectType)
        case .unsupportedOS(let required):
            return .unsupportedOS(required: required ?? entry.iosMin ?? "?")
        case .unavailableOnCurrentRuntime(let required):
            return .unavailableOnCurrentRuntime(required: required)
        case .unmapped:
            return .mappingMissing
        }
    }

    static func objectType(for entry: TypeRegistryEntry) -> HKObjectType? {
        objectType(for: entry, operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersion)
    }

    /// 先按注册表的整数版本门槛过滤，再构造类型；避免在旧系统上构造尚不存在的新类型。
    static func objectType(
        for entry: TypeRegistryEntry,
        operatingSystemVersion version: OperatingSystemVersion
    ) -> HKObjectType? {
        resolve(for: entry, operatingSystemVersion: version).objectType
    }

    static func runtimeIdentifier(for entry: TypeRegistryEntry) -> String? {
        resolve(for: entry).runtimeIdentifier
    }

    static func runtimeIdentifier(
        for entry: TypeRegistryEntry,
        operatingSystemVersion version: OperatingSystemVersion
    ) -> String? {
        resolve(for: entry, operatingSystemVersion: version).runtimeIdentifier
    }

    static func isRequestable(_ entry: TypeRegistryEntry) -> Bool {
        if case .available = resolve(for: entry) { return true }
        return false
    }

    private static func resolveSpecialObject(for entry: TypeRegistryEntry) -> HealthKitTypeResolution {
        switch entry.key {
        case "special.workout":
            return available(HKObjectType.workoutType())
        case "special.activitySummary":
            return available(HKObjectType.activitySummaryType())
        case "special.workoutRoute":
            return available(HKSeriesType.workoutRoute())
        case "special.heartbeatSeries":
            return available(HKSeriesType.heartbeat())
        case "special.electrocardiogram":
            return available(HKObjectType.electrocardiogramType())
        case "special.audiogram":
            return available(HKObjectType.audiogramSampleType())
        case "special.stateOfMind":
            if #available(iOS 18.0, *) {
                return available(HKObjectType.stateOfMindType())
            }
            return .unavailableOnCurrentRuntime(required: "18.0")
        case "special.visionPrescription":
            return available(HKObjectType.visionPrescriptionType())
        case "special.medicationDoseEvent":
            if #available(iOS 26.0, *) {
                return available(HKObjectType.medicationDoseEventType())
            }
            return .unavailableOnCurrentRuntime(required: "26.0")
        case "special.userAnnotatedMedication":
            if #available(iOS 26.0, *) {
                return available(HKObjectType.userAnnotatedMedicationType())
            }
            return .unavailableOnCurrentRuntime(required: "26.0")
        default:
            return .mappingMissing
        }
    }

    private static func available(_ type: HKObjectType) -> HealthKitTypeResolution {
        .available(runtimeIdentifier: type.identifier, objectType: type)
    }

    /// Apple 明确 correlation 不能作为授权类型直接请求，必须请求其成员类型。
    /// 参考 HKCorrelationQuery 文档与 HKHealthStore.requestAuthorization 的 readTypes 规则。
    static func authorizationChildren(for entry: TypeRegistryEntry) -> [String] {
        switch entry.identifier {
        case "HKCorrelationTypeIdentifierBloodPressure":
            return [
                "HKQuantityTypeIdentifierBloodPressureSystolic",
                "HKQuantityTypeIdentifierBloodPressureDiastolic",
            ]
        case "HKCorrelationTypeIdentifierFood":
            return [
                "HKQuantityTypeIdentifierDietaryEnergyConsumed",
                "HKQuantityTypeIdentifierDietaryProtein",
                "HKQuantityTypeIdentifierDietaryCarbohydrates",
                "HKQuantityTypeIdentifierDietaryFatTotal",
                "HKQuantityTypeIdentifierDietaryFiber",
                "HKQuantityTypeIdentifierDietarySugar",
                "HKQuantityTypeIdentifierDietarySodium",
            ]
        default:
            return []
        }
    }
}

struct AnchoredBatch {
    let samples: [HKSample]
    let deleted: [HKDeletedObject]
    let anchor: HKQueryAnchor?
}

struct AuthorizationOutcome {
    let requestedCount: Int
    let completed: Bool
    let errorDescription: String?
    /// HKError 原始码；用于区分锁屏导致的 databaseInaccessible 与真正的授权/配置失败。
    var errorCode: Int? = nil
}

/// 一次查询注册。把 execute/stop 包成闭包，便于在合成测试中验证取消与执行的先后次序；
/// 生产路径仍直接调用 HKHealthStore.execute/stop。
struct QueryRegistration {
    let execute: () -> Void
    let stop: () -> Void
    let willExecute: (() -> Void)?

    init(query: HKQuery, store: HKHealthStore) {
        self.execute = { store.execute(query) }
        self.stop = { store.stop(query) }
        self.willExecute = nil
    }

    init(execute: @escaping () -> Void, stop: @escaping () -> Void, willExecute: (() -> Void)? = nil) {
        self.execute = execute
        self.stop = stop
        self.willExecute = willExecute
    }
}

/// 让查询在 Task 取消时真正调用 HKHealthStore.stop，并保证 continuation 只恢复一次。
final class QueryCancellationBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var registration: QueryRegistration?
    private var continuation: CheckedContinuation<T, Error>?
    private var finished = false
    private var cancelled = false

    init() {}

    func attach(_ registration: QueryRegistration, _ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if cancelled || finished {
            lock.unlock()
            registration.stop()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.registration = registration
        self.continuation = continuation
        lock.unlock()

        registration.willExecute?()
        registration.execute()

        // cancel 可能夹在“登记”与 execute 之间：此时 cancel 看到 query 尚未启动，
        // stop 会是空操作。execute 返回后再检查一次，确保已取消的 query 一定被 stop，
        // 不能让它在取消后复活。continuation 已由 cancel 恢复，这里不再恢复。
        lock.lock()
        let stopAfterExecution = cancelled || finished
        if stopAfterExecution { self.registration = nil }
        lock.unlock()
        if stopAfterExecution {
            registration.stop()
        }
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished, !cancelled else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        self.registration = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func cancel() {
        lock.lock()
        guard !finished, !cancelled else { lock.unlock(); return }
        cancelled = true
        let registration = self.registration
        let continuation = self.continuation
        self.registration = nil
        self.continuation = nil
        lock.unlock()
        if let registration { registration.stop() }
        continuation?.resume(throwing: CancellationError())
    }
}

@MainActor
final class HealthKitService {
    let store = HKHealthStore()
    /// DEF-011-005：观察者专用串行后台队列；execute/stop/enable/disable 共用同一条队列，
    /// 保证实际 HKHealthStore 调用顺序与调度顺序一致。
    private let backgroundObserverWorkQueue = BackgroundObserverWorkQueue()
    private var preferredUnitCache: [String: HKUnit] = [:]
    /// 上一次 preferredUnits 查询的错误；成功时清空。仅用于诊断，不阻断映射。
    private(set) var preferredUnitsLastError: String?

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }
    var supportsHealthRecords: Bool { store.supportsHealthRecords() }

    /// Health Records entitlement 需要 Apple 审批。是否已配置用 Info.plist 中的
    /// 构建配置显式声明，不能把 supportsHealthRecords=true 当成已获授权。
    var healthRecordsEntitlementConfigured: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "HealthRecordsEntitlementEnabled") as? Bool) ?? false
    }

    func requestReadAuthorization(types: Set<HKObjectType>) async -> AuthorizationOutcome {
        guard !types.isEmpty else {
            return AuthorizationOutcome(requestedCount: 0, completed: false, errorDescription: "没有可请求的普通类型。")
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                store.requestAuthorization(toShare: [], read: types) { success, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if success {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: HealthKitError.authorizationNotCompleted)
                    }
                }
            }
            return AuthorizationOutcome(requestedCount: types.count, completed: true, errorDescription: nil)
        } catch {
            return AuthorizationOutcome(
                requestedCount: types.count,
                completed: false,
                errorDescription: error.localizedDescription,
                errorCode: (error as NSError).code
            )
        }
    }

    func requestPerObjectReadAuthorization(type: HKObjectType, predicate: NSPredicate?) async -> AuthorizationOutcome {
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                store.requestPerObjectReadAuthorization(for: type, predicate: predicate) { success, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if success {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: HealthKitError.authorizationNotCompleted)
                    }
                }
            }
            return AuthorizationOutcome(requestedCount: 1, completed: true, errorDescription: nil)
        } catch {
            return AuthorizationOutcome(
                requestedCount: 1,
                completed: false,
                errorDescription: error.localizedDescription,
                errorCode: (error as NSError).code
            )
        }
    }

    /// DEF-011-005：观察者 query 的 execute/stop 也离开主线程；只以 enqueue 顺序保证
    /// 先 execute 后 enable、先 stop 后 disable（同一串行队列）。
    func executeObserverQuery(_ query: HKQuery) {
        backgroundObserverWorkQueue.enqueue { [store] in
            store.execute(query)
        }
    }

    func stopObserverQuery(_ query: HKQuery) {
        backgroundObserverWorkQueue.enqueue { [store] in
            store.stop(query)
        }
    }

    /// enable/disable 的启动动作同样移到串行后台队列；回调仍可能来自任意队列，
    /// 由 continuation 桥回 async。授权/失败语义与原实现一致，不把未授权当成功。
    func enableBackgroundDelivery(for type: HKSampleType, frequency: HKUpdateFrequency) async -> AuthorizationOutcome {
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                backgroundObserverWorkQueue.enqueue { [store] in
                    store.enableBackgroundDelivery(for: type, frequency: frequency) { success, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if success {
                            continuation.resume()
                        } else {
                            continuation.resume(throwing: HealthKitError.authorizationNotCompleted)
                        }
                    }
                }
            }
            return AuthorizationOutcome(requestedCount: 1, completed: true, errorDescription: nil)
        } catch {
            return AuthorizationOutcome(
                requestedCount: 1,
                completed: false,
                errorDescription: error.localizedDescription,
                errorCode: (error as NSError).code
            )
        }
    }

    func disableBackgroundDelivery(for type: HKSampleType) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            backgroundObserverWorkQueue.enqueue { [store] in
                store.disableBackgroundDelivery(for: type) { _, _ in
                    continuation.resume()
                }
            }
        }
    }

    func preferredUnits(for quantityTypes: [HKQuantityType]) async -> [String: HKUnit] {
        let missing = quantityTypes.filter { preferredUnitCache[$0.identifier] == nil }
        if missing.isEmpty { return preferredUnitCache }
        // 冷启动时系统可能暂时不返回单位；旧实现吞掉 error、把空结果当已解析，
        // 会让整轮数量样本只能标 partial（2026-12-09 真机 47 条）。
        // 重试一次、不缓存空结果；仍失败时由 SampleMapper 用规范单位兜底。
        for attempt in 0..<2 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let (units, error): ([HKQuantityType: HKUnit], Error?) = await withCheckedContinuation { continuation in
                store.preferredUnits(for: Set(missing)) { units, error in
                    continuation.resume(returning: (units, error))
                }
            }
            if let error {
                preferredUnitsLastError = error.localizedDescription
                continue
            }
            guard !units.isEmpty else { continue }
            preferredUnitsLastError = nil
            for (type, unit) in units {
                preferredUnitCache[type.identifier] = unit
            }
            break
        }
        return preferredUnitCache
    }

    func anchoredBatch(
        type: HKSampleType,
        predicate: NSPredicate?,
        anchor: HKQueryAnchor?,
        limit: Int
    ) async throws -> AnchoredBatch {
        let box = QueryCancellationBox<AnchoredBatch>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let query = HKAnchoredObjectQuery(
                    type: type,
                    predicate: predicate,
                    anchor: anchor,
                    limit: limit
                ) { _, samples, deleted, newAnchor, error in
                    if let error {
                        box.finish(.failure(error))
                    } else {
                        box.finish(.success(AnchoredBatch(
                            samples: samples ?? [],
                            deleted: deleted ?? [],
                            anchor: newAnchor
                        )))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func samples(
        type: HKSampleType,
        predicate: NSPredicate?,
        limit: Int = HKObjectQueryNoLimit,
        sortDescriptors: [NSSortDescriptor]? = nil
    ) async throws -> [HKSample] {
        let box = QueryCancellationBox<[HKSample]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let query = HKSampleQuery(
                    sampleType: type,
                    predicate: predicate,
                    limit: limit,
                    sortDescriptors: sortDescriptors
                ) { _, samples, error in
                    if let error {
                        box.finish(.failure(error))
                    } else {
                        box.finish(.success(samples ?? []))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func sample(type: HKSampleType, uuid: UUID) async throws -> HKSample? {
        try await samples(type: type, predicate: HKQuery.predicateForObject(with: uuid), limit: 1).first
    }

    /// 按一批 UUID 一次回读同类型数量样本，供历史 partial 批量修复使用
    /// （逐条查询 3.5 万条不可行）。
    func quantitySamples(type: HKSampleType, uuids: [UUID]) async throws -> [UUID: HKQuantitySample] {
        guard !uuids.isEmpty else { return [:] }
        let fetched = try await samples(
            type: type,
            predicate: HKQuery.predicateForObjects(with: Set(uuids))
        )
        var map: [UUID: HKQuantitySample] = [:]
        for case let sample as HKQuantitySample in fetched {
            map[sample.uuid] = sample
        }
        return map
    }

    func activitySummaries(predicate: NSPredicate) async throws -> [HKActivitySummary] {
        let box = QueryCancellationBox<[HKActivitySummary]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let query = HKActivitySummaryQuery(predicate: predicate) { _, summaries, error in
                    if let error {
                        box.finish(.failure(error))
                    } else {
                        box.finish(.success(summaries ?? []))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func documentSamples(
        type: HKDocumentType,
        predicate: NSPredicate?,
        includeData: Bool
    ) async throws -> [HKDocumentSample] {
        let box = QueryCancellationBox<[HKDocumentSample]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var results: [HKDocumentSample] = []
                let query = HKDocumentQuery(
                    documentType: type,
                    predicate: predicate,
                    limit: HKObjectQueryNoLimit,
                    sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)],
                    includeDocumentData: includeData
                ) { _, documents, done, error in
                    if let error {
                        box.finish(.failure(error))
                        return
                    }
                    results.append(contentsOf: documents ?? [])
                    if done {
                        box.finish(.success(results))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func quantitySeries(for sample: HKQuantitySample) async throws -> [(date: Date, quantity: HKQuantity)] {
        let box = QueryCancellationBox<[(date: Date, quantity: HKQuantity)]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var points: [(Date, HKQuantity)] = []
                let query = HKQuantitySeriesSampleQuery(sample: sample) { _, quantity, date, done, error in
                    if let error {
                        box.finish(.failure(error))
                        return
                    }
                    if let quantity, let date {
                        points.append((date, quantity))
                    }
                    if done {
                        box.finish(.success(points))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func enumerateECG(
        _ sample: HKElectrocardiogram,
        onRecord: @escaping ([String: Any]) throws -> Void
    ) async throws -> Int {
        let box = QueryCancellationBox<Int>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var count = 0
                let query = HKElectrocardiogramQuery(sample) { _, result in
                    switch result {
                    case .measurement(let measurement):
                        guard let quantity = measurement.quantity(for: .appleWatchSimilarToLeadI) else { return }
                        do {
                            try onRecord([
                                "kind": "voltage",
                                "timeSeconds": measurement.timeSinceSampleStart,
                                "millivolts": quantity.doubleValue(for: HKUnit.voltUnit(with: .milli)),
                            ])
                            count += 1
                        } catch {
                            box.finish(.failure(error))
                        }
                    case .error(let error):
                        box.finish(.failure(error))
                    case .done:
                        box.finish(.success(count))
                    @unknown default:
                        box.finish(.failure(HealthKitError.unavailable("未知的 ECG 查询结果。")))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func enumerateHeartbeats(
        _ sample: HKHeartbeatSeriesSample,
        onRecord: @escaping ([String: Any]) throws -> Void
    ) async throws -> Int {
        let box = QueryCancellationBox<Int>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var count = 0
                let query = HKHeartbeatSeriesQuery(heartbeatSeries: sample) { _, time, precededByGap, done, error in
                    if let error {
                        box.finish(.failure(error))
                        return
                    }
                    do {
                        try onRecord([
                            "timeSinceSeriesStart": time,
                            "precededByGap": precededByGap,
                        ])
                        count += 1
                    } catch {
                        box.finish(.failure(error))
                        return
                    }
                    if done {
                        box.finish(.success(count))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func enumerateRoute(
        _ route: HKWorkoutRoute,
        onRecord: @escaping ([String: Any]) throws -> Void
    ) async throws -> Int {
        let box = QueryCancellationBox<Int>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var count = 0
                let query = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
                    if let error {
                        box.finish(.failure(error))
                        return
                    }
                    do {
                        for location in locations ?? [] {
                            var point: [String: Any] = [
                                "latitude": location.coordinate.latitude,
                                "longitude": location.coordinate.longitude,
                                "timestamp": ISO8601DateFormatter.healthCollector.string(from: location.timestamp),
                            ]
                            if location.altitude != 0 { point["altitudeMeters"] = location.altitude }
                            if location.horizontalAccuracy >= 0 { point["horizontalAccuracyMeters"] = location.horizontalAccuracy }
                            if location.verticalAccuracy >= 0 { point["verticalAccuracyMeters"] = location.verticalAccuracy }
                            if location.speed >= 0 { point["speedMetersPerSecond"] = location.speed }
                            if location.course >= 0 { point["courseDegrees"] = location.course }
                            try onRecord(point)
                            count += 1
                        }
                    } catch {
                        box.finish(.failure(error))
                        return
                    }
                    if done {
                        box.finish(.success(count))
                    }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    @available(iOS 26.0, *)
    func annotatedMedications(predicate: NSPredicate?) async throws -> [HKUserAnnotatedMedication] {
        let box = QueryCancellationBox<[HKUserAnnotatedMedication]>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var results: [HKUserAnnotatedMedication] = []
                let query = HKUserAnnotatedMedicationQuery(predicate: predicate, limit: HKObjectQueryNoLimit) { _, medication, done, error in
                    if let error {
                        box.finish(.failure(error))
                        return
                    }
                    if let medication { results.append(medication) }
                    if done { box.finish(.success(results)) }
                }
                box.attach(QueryRegistration(query: query, store: store), continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func attachments(for object: HKObject) async throws -> [HKAttachment] {
        try await withCheckedThrowingContinuation { continuation in
            let store = HKAttachmentStore(healthStore: self.store)
            store.getAttachments(for: object) { attachments, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: attachments ?? [])
                }
            }
        }
    }

    /// 附件按块写入临时文件，避免一次性把大附件读进内存。
    func streamAttachment(_ attachment: HKAttachment, to url: URL) async throws -> (bytes: Int, sha256: String) {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        guard fileManager.createFile(atPath: url.path, contents: nil) else {
            throw HealthKitError.unavailable("无法创建附件临时文件。")
        }
        let handle = try FileHandle(forWritingTo: url)
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            var bytes = 0
            let store = HKAttachmentStore(healthStore: self.store)
            _ = store.streamData(for: attachment) { chunk, error, done in
                guard !finished else { return }
                if let error {
                    finished = true
                    try? handle.close()
                    try? fileManager.removeItem(at: url)
                    continuation.resume(throwing: error)
                    return
                }
                if let chunk, !chunk.isEmpty {
                    do {
                        try handle.write(contentsOf: chunk)
                        bytes += chunk.count
                    } catch {
                        finished = true
                        try? handle.close()
                        try? fileManager.removeItem(at: url)
                        continuation.resume(throwing: error)
                        return
                    }
                }
                if done {
                    finished = true
                    try? handle.close()
                    let sha = (try? Hashing.sha256Hex(fileAt: url)) ?? ""
                    continuation.resume(returning: (bytes, sha))
                }
            }
        }
    }
}

enum HealthKitError: LocalizedError {
    case authorizationNotCompleted
    case emptyPayload
    case unsupportedOS(String)
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .authorizationNotCompleted: return "系统未完成读取授权请求。"
        case .emptyPayload: return "系统返回了空载荷。"
        case .unsupportedOS(let type): return "当前 iOS 版本不支持该类型：\(type)"
        case .unavailable(let reason): return reason
        }
    }
}
