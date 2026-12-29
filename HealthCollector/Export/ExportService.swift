import Foundation
import Observation
import SwiftData

struct ExportResult: Sendable {
    let exportID: String
    let packageURL: URL
    let zipURL: URL
    let manifest: ExportManifest
    let manifestSHA256: String
}

/// 取消/失败的统一清理入口；单独抽成纯文件操作，便于合成回归验证。
enum ExportStaging {
    static func remove(staging: URL?, zip: URL?, finalPackage: URL?) {
        let fileManager = FileManager.default
        if let staging { try? fileManager.removeItem(at: staging) }
        if let zip { try? fileManager.removeItem(at: zip) }
        if let finalPackage { try? fileManager.removeItem(at: finalPackage) }
    }
}

struct ReceiptFile: Codable {
    let schemaVersion: String
    let exportID: String
    let datasetID: String
    let manifestSHA256: String
    let status: String
    let importedAt: String
    let databasePathHash: String?
    let counts: [String: Int]?
}

enum ExportOperationPhase: String, Sendable {
    case preparing
    case snapshot
    case packaging
    case finalizing
    case cleaning
}

/// 一次导出从 prepare、snapshot、ZIP、finalize 到 cleanup 的全局所有权。
/// 取消只置位并取消当前子任务，不提前释放所有权或清空身份；只有 export()
/// 真正退出（旧任务已 await 结束并完成清理）后才 finish。
@MainActor
final class ExportOperation {
    let tokenID = UUID()
    fileprivate(set) var phase: ExportOperationPhase = .preparing
    fileprivate(set) var cancelRequested = false
    fileprivate var snapshotTask: Task<ExportSnapshotReport, Error>?
    fileprivate var buildTask: Task<ExportBuildResult, Error>?

    func checkCancellation() throws {
        if cancelRequested || Task.isCancelled { throw CancellationError() }
    }
}

/// 应用级单一导出所有权。生产使用 .shared；测试可注入独立实例。
/// 第二份导出在任何阶段（包括 ZIP/finalize/cleanup）都只能得到 busy。
@MainActor
@Observable
final class ExportOperationRegistry {
    static let shared = ExportOperationRegistry()

    private(set) var active: ExportOperation?

    var isActive: Bool { active != nil }
    var activePhase: ExportOperationPhase? { active?.phase }
    var cancelRequested: Bool { active?.cancelRequested ?? false }

    func begin() -> ExportOperation? {
        guard active == nil else { return nil }
        let operation = ExportOperation()
        active = operation
        return operation
    }

    func update(_ operation: ExportOperation, phase: ExportOperationPhase) {
        guard active === operation else { return }
        operation.phase = phase
    }

    func attach(snapshotTask: Task<ExportSnapshotReport, Error>, to operation: ExportOperation) {
        guard active === operation else { return }
        operation.snapshotTask = snapshotTask
    }

    func attach(buildTask: Task<ExportBuildResult, Error>, to operation: ExportOperation) {
        guard active === operation else { return }
        operation.buildTask = buildTask
    }

    /// 只请求取消；active 保持不动，直到 export() 的 defer 调用 finish。
    @discardableResult
    func requestCancel() -> Bool {
        guard let operation = active else { return false }
        operation.cancelRequested = true
        operation.snapshotTask?.cancel()
        operation.buildTask?.cancel()
        return true
    }

    /// token 身份校验：旧任务的迟到 finish 不得释放新操作。
    @discardableResult
    func finish(_ operation: ExportOperation) -> Bool {
        guard let current = active, current.tokenID == operation.tokenID else { return false }
        current.snapshotTask = nil
        current.buildTask = nil
        active = nil
        return true
    }

    func isActive(_ operation: ExportOperation) -> Bool {
        active?.tokenID == operation.tokenID
    }
}

@MainActor
final class ExportService {
    private let app: AppState
    private let coordinator: CollectionCoordinator?
    private let operations: ExportOperationRegistry
    private let watchSyncSnapshotProvider: (@MainActor () async -> ExportWatchSyncSnapshot)?
    private static let datasetKey = "HealthCollector.datasetID"

    init(
        app: AppState,
        coordinator: CollectionCoordinator? = nil,
        operations: ExportOperationRegistry? = nil,
        watchSyncSnapshotProvider: (@MainActor () async -> ExportWatchSyncSnapshot)? = nil
    ) {
        self.app = app
        self.coordinator = coordinator
        self.operations = operations ?? ExportOperationRegistry.shared
        self.watchSyncSnapshotProvider = watchSyncSnapshotProvider
    }

    var datasetID: String {
        if let value = AppPreferences.defaults.string(forKey: Self.datasetKey), !value.isEmpty {
            return value
        }
        let value = UUID().uuidString
        AppPreferences.defaults.set(value, forKey: Self.datasetKey)
        return value
    }

    func resetDatasetID() {
        AppPreferences.defaults.set(UUID().uuidString, forKey: Self.datasetKey)
    }

    /// 切换演示/真实模式前请求取消在跑的导出；所有权要等旧任务真正退出并清理完
    /// 才会释放，因此调用后不能立刻把“已请求取消”当成“可以清空/重开”。
    @MainActor
    static func cancelActiveExport() {
        _ = ExportOperationRegistry.shared.requestCancel()
    }

    /// 生产路径：先取得应用级导出所有权和采集互斥槽位，分批写 frozen snapshot；
    /// 快照完成后释放采集锁但继续持有导出所有权，再从文件组装 ZIP/finalize/cleanup。
    /// 任何失败/取消都只清理本次 staging/zip/final，且所有权直到清理结束才释放。
    func export(
        kind: ExportKind,
        boundary: Date,
        scopeMode: ExportScopeMode
    ) async throws -> ExportResult {
        guard !app.isDemo else { throw ExportError.demoMode }
        guard let container = app.realContainer, app.container === container else {
            throw ExportError.incomplete("数据库不可用或当前模式与真实数据库不一致")
        }
        // 生产 API 不允许省略 coordinator 来绕过快照一致性；测试也必须显式注入
        // 由测试持有的真实 CollectionCoordinator / jobGate。
        guard let coordinator else {
            throw ExportError.incomplete("导出服务缺少采集协调器；已拒绝以避免绕过快照一致性锁。")
        }
        guard let operation = operations.begin() else {
            throw ExportError.busy("已有导出任务在运行；请等待完成，或先取消并等待清理结束后再试。")
        }
        var plan: ExportSnapshotPlan?
        var staging: URL?
        var zipURL: URL?
        var finalPackage: URL?
        var report: ExportSnapshotReport?
        var snapshotLockHeld = false

        // 先注册的 defer 后执行：先释放快照槽位，最后才释放全局导出所有权。
        defer { operations.finish(operation) }
        defer { if snapshotLockHeld { coordinator.endExportSnapshot() } }

        do {
            try operation.checkCancellation()
            operations.update(operation, phase: .preparing)

            guard coordinator.beginExportSnapshot() else {
                throw ExportError.busy("采集、附件或载荷任务正在运行；请等待当前任务结束后再导出。")
            }
            snapshotLockHeld = true

            let watchSync = await currentWatchSyncSnapshot()
            let resolved = try makePlan(
                kind: kind,
                boundary: boundary,
                scopeMode: scopeMode,
                container: container,
                watchSync: watchSync
            )
            plan = resolved
            try operation.checkCancellation()

            let fileManager = FileManager.default
            try fileManager.createDirectory(at: StoragePaths.exportsDirectory, withIntermediateDirectories: true)
            // 只有拿到全局导出所有权后才清理旧 `.staging-*`；此时不存在第二个
            // 活任务，因此不会误删另一个导出正在使用的目录。
            if let old = try? fileManager.contentsOfDirectory(
                at: StoragePaths.exportsDirectory,
                includingPropertiesForKeys: nil
            ) {
                for url in old where url.lastPathComponent.hasPrefix(".staging-") {
                    try? fileManager.removeItem(at: url)
                }
            }
            let stagingURL = StoragePaths.exportsDirectory
                .appendingPathComponent(".staging-\(resolved.exportID)", isDirectory: true)
            let zip = StoragePaths.exportsDirectory
                .appendingPathComponent("HealthExport_\(resolved.exportID).zip")
            let final = StoragePaths.exportsDirectory
                .appendingPathComponent("HealthExport_\(resolved.exportID)", isDirectory: true)
            staging = stagingURL
            zipURL = zip
            finalPackage = final
            try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: true)
            try StoragePaths.applyProtection(to: stagingURL)

            operations.update(operation, phase: .snapshot)
            let snapshotTask = Task.detached(priority: .userInitiated) {
                try ExportSnapshotBuilder.build(
                    plan: resolved,
                    container: container,
                    stagingRoot: stagingURL
                )
            }
            operations.attach(snapshotTask: snapshotTask, to: operation)
            report = try await withTaskCancellationHandler {
                try await snapshotTask.value
            } onCancel: {
                snapshotTask.cancel()
            }
            try operation.checkCancellation()

            // 文件型快照已完成，采集可以恢复；后续 ZIP 只读 frozen snapshot，
            // 但应用级导出所有权继续持有到 cleanup 结束。
            if snapshotLockHeld {
                coordinator.endExportSnapshot()
                snapshotLockHeld = false
            }
            operations.update(operation, phase: .packaging)

            let buildTask = Task.detached(priority: .userInitiated) {
                try ExportSnapshotPackageBuilder.build(
                    stagingRoot: stagingURL,
                    zipURL: zip
                )
            }
            operations.attach(buildTask: buildTask, to: operation)
            let result = try await withTaskCancellationHandler {
                try await buildTask.value
            } onCancel: {
                buildTask.cancel()
            }
            try operation.checkCancellation()

            operations.update(operation, phase: .finalizing)
            if fileManager.fileExists(atPath: final.path) {
                try fileManager.removeItem(at: final)
            }
            try fileManager.moveItem(at: result.packageDirectory, to: final)
            // 保护/备份排除失败不能静默：删除本次产物并以失败收尾。
            try StoragePaths.applyProtectionRecursively(to: final)
            try StoragePaths.applyProtection(to: zip)
            try StoragePaths.excludeFromBackup(final)
            try StoragePaths.excludeFromBackup(zip)
            try? fileManager.removeItem(at: stagingURL)
            staging = nil
            try saveHistory(
                container: container,
                plan: resolved,
                result: result,
                status: result.manifest.status,
                packageRelativePath: final.lastPathComponent,
                errorMessage: nil,
                sampleCount: result.manifest.counts.samples
            )
            operations.update(operation, phase: .cleaning)
            return ExportResult(
                exportID: resolved.exportID,
                packageURL: final,
                zipURL: zip,
                manifest: result.manifest,
                manifestSHA256: result.manifestSHA256
            )
        } catch {
            operations.update(operation, phase: .cleaning)
            ExportStaging.remove(staging: staging, zip: zipURL, finalPackage: finalPackage)
            let isCancelled = error is CancellationError || operation.cancelRequested
            if let plan, canWriteHistory(container: container) {
                try? saveHistory(
                    container: container,
                    plan: plan,
                    result: nil,
                    status: .failed,
                    packageRelativePath: "",
                    errorMessage: isCancelled ? "导出已取消。" : error.localizedDescription,
                    sampleCount: report?.manifest.counts.samples ?? 0
                )
            }
            throw isCancelled ? ExportError.cancelled : error
        }
    }

    /// 只读取状态、父包、环境等小表并生成值类型计划；不读取全量样本。
    /// 只读取同步元数据（收件箱/状态/台账），不触发导入，也不读取健康数值。
    private func currentWatchSyncSnapshot() async -> ExportWatchSyncSnapshot {
        if let provider = watchSyncSnapshotProvider {
            return await provider()
        }
        return await WatchSyncRuntime.shared.exportSnapshot()
    }

    private func makePlan(
        kind: ExportKind,
        boundary: Date,
        scopeMode: ExportScopeMode,
        container: ModelContainer,
        watchSync: ExportWatchSyncSnapshot
    ) throws -> ExportSnapshotPlan {
        guard !app.isDemo else { throw ExportError.demoMode }
        let context = container.mainContext
        let allStates = try context.fetch(FetchDescriptor<TypeStateEntity>(
            predicate: #Predicate { $0.isDemo == false }
        ))
        let enabledStates = allStates.filter(\.enabled)
        let includedStates: [TypeStateEntity]
        switch scopeMode {
        case .enabledTypes:
            guard !enabledStates.isEmpty else { throw ExportError.noData }
            includedStates = enabledStates
        case .allLocalData:
            includedStates = allStates
        }
        let statesByID = Dictionary(uniqueKeysWithValues: allStates.map { ($0.identifier, $0) })

        var previous: ExportHistoryEntity?
        if kind == .incremental {
            var descriptor = FetchDescriptor<ExportHistoryEntity>(
                predicate: #Predicate { $0.isDemo == false && $0.status != "failed" },
                sortBy: [SortDescriptor(\.sequence, order: .reverse)]
            )
            descriptor.fetchLimit = 1
            previous = try context.fetch(descriptor).first
            guard let previous else {
                throw ExportError.incomplete("增量导出必须先有一次完整导出作为父包。")
            }
            if previous.status == "failed" {
                throw ExportError.incomplete("上一次导出失败，不能作为增量父包。")
            }
        }

        var diagnostics: [ExportDiagnostic] = []
        var collectionComplete = true
        for state in includedStates {
            guard let entry = TypeRegistry.entry(forIdentifier: state.identifier) else { continue }
            if !entry.isSupportedByCurrentOS {
                // unsupportedOS 只是信息，不应单独把支持范围判失败。
                diagnostics.append(ExportDiagnostic(
                    code: "typeUnsupportedOS",
                    severity: "info",
                    identifier: state.identifier,
                    message: "\(entry.chineseName) 在当前 iOS 上不可用。"
                ))
                continue
            }
            if !entry.isImplemented {
                diagnostics.append(ExportDiagnostic(
                    code: "typeNotImplemented",
                    severity: "warning",
                    identifier: state.identifier,
                    message: "\(entry.chineseName) 已启用但适配器未实现。"
                ))
                collectionComplete = false
                continue
            }
            if entry.key == "special.attachment" {
                diagnostics.append(ExportDiagnostic(
                    code: "attachmentOnDemandOnly",
                    severity: "info",
                    identifier: state.identifier,
                    message: "附件没有全库枚举 API，只能按对象读取；本次不声称附件全量。"
                ))
                collectionComplete = false
            }
            if entry.requiresSpecialAccess,
               state.lastAuthorizationResult?.hasPrefix("requiresSpecialAccess") == true {
                diagnostics.append(ExportDiagnostic(
                    code: "typeRequiresSpecialAccess",
                    severity: "warning",
                    identifier: state.identifier,
                    message: "\(entry.chineseName) 需要 Health Records entitlement；当前未配置或未获批。"
                ))
                collectionComplete = false
            }
            if state.checkpointStatus != "complete" || state.lastSuccessAt == nil {
                diagnostics.append(ExportDiagnostic(
                    code: "typeNotComplete",
                    severity: "warning",
                    identifier: state.identifier,
                    message: "\(entry.chineseName) 的采集检查点不是 complete。"
                ))
                collectionComplete = false
            }
            if let payload = PayloadStatus(rawValue: state.payloadStatus),
               [.partial, .failed, .missing, .notFetched, .fetching, .onDemandOnly].contains(payload) {
                diagnostics.append(ExportDiagnostic(
                    code: "typePayloadIncomplete",
                    severity: "warning",
                    identifier: state.identifier,
                    message: "\(entry.chineseName) 的载荷状态为 \(payload.rawValue)。"
                ))
                collectionComplete = false
            }
            if let error = state.lastError, !error.isEmpty {
                diagnostics.append(ExportDiagnostic(
                    code: "typeLastError",
                    severity: "warning",
                    identifier: state.identifier,
                    message: "\(entry.chineseName) 最近错误：\(error)"
                ))
                collectionComplete = false
            }
        }
        if scopeMode == .allLocalData {
            diagnostics.append(ExportDiagnostic(
                code: "exportAllLocalData",
                severity: "warning",
                identifier: nil,
                message: "用户显式选择了全部本地数据；这仍是本 App 已采集的本地副本，不代表设备全历史或所有 HealthKit 类型完整。"
            ))
            collectionComplete = false
        }
        // 手表同步诊断只登记元数据（批次/缺口/拒绝），不写健康明细；
        // 完整性状态由 ExportBoundaryStatus 与类型采集结果统一合并。
        diagnostics.append(contentsOf: watchSync.diagnostics)

        let environments = try context.fetch(FetchDescriptor<CollectionEnvironmentEntity>(
            predicate: #Predicate { $0.isDemo == false },
            sortBy: [SortDescriptor(\.effectiveFrom, order: .forward)]
        )).filter { $0.effectiveFrom <= boundary }

        let catalogSeeds = TypeRegistry.entries.map { entry in
            catalogSeed(entry: entry, state: statesByID[entry.identifier])
        }
        let includedTypes = includedStates.map { state in
            ExportIncludedType(
                identifier: state.identifier,
                family: TypeRegistry.entry(forIdentifier: state.identifier)?.family ?? "unknown"
            )
        }
        let now = Date()
        return ExportSnapshotPlan(
            exportID: UUID().uuidString,
            datasetID: datasetID,
            kind: kind,
            parentExportID: previous?.exportID,
            sequence: (previous?.sequence ?? 0) + 1,
            createdAt: now,
            boundary: boundary,
            previousBoundary: kind == .incremental ? previous?.boundary : nil,
            scopeMode: scopeMode,
            appVersion: DataContract.appVersion,
            registryVersion: TypeRegistry.shared.registryVersion,
            registrySHA256: TypeRegistry.shared.contentSHA256,
            includedTypes: includedTypes,
            catalogSeeds: catalogSeeds,
            environments: environments.map { environment in
                ExportEnvironmentRecord(
                    environmentID: environment.environmentID,
                    createdAt: environment.createdAt,
                    effectiveFrom: environment.effectiveFrom,
                    iphoneModel: environment.iphoneModel,
                    iosVersion: environment.iosVersion,
                    watchModel: environment.watchModel,
                    watchOSVersion: environment.watchOSVersion,
                    region: environment.region,
                    notes: environment.notes,
                    isUserEntered: environment.isUserEntered
                )
            },
            baseDiagnostics: diagnostics,
            collectionComplete: collectionComplete,
            note: kind == .incremental
                ? "增量包以 \(previous?.exportID ?? "?") 为父包；导入端必须已有父包。"
                : "完整快照，边界固定于 manifest.boundary；范围 \(scopeMode.rawValue)。",
            payloadRoot: StoragePaths.payloadsDirectory,
            batchSize: ExportSnapshotBuilder.defaultBatchSize,
            sampleChunkSize: ExportSnapshotBuilder.sampleChunkSize,
            watchSync: watchSync
        )
    }

    private func catalogSeed(
        entry: TypeRegistryEntry,
        state: TypeStateEntity?
    ) -> ExportCatalogSeed {
        ExportCatalogSeed(
            key: entry.key,
            identifier: entry.identifier,
            chineseName: entry.chineseName,
            family: entry.family,
            group: entry.group,
            iosMin: entry.iosMin,
            watchosMin: entry.watchosMin,
            watchosProhibited: entry.watchosProhibited,
            deprecated: entry.deprecated,
            replacedBy: entry.replacedBy,
            unit: entry.unit,
            aggregation: entry.aggregation,
            readRoute: entry.readRoute,
            specialPermission: entry.specialPermission,
            implementationStatus: entry.implementationStatus,
            evidence: entry.evidence,
            supportedByOS: entry.isSupportedByCurrentOS,
            enabled: state?.enabled ?? false,
            authorizationRequested: state?.authorizationRequested ?? false,
            authorizationResult: state?.lastAuthorizationResult,
            queryStart: state?.queryStart,
            queryEnd: state?.queryEnd,
            checkpointStatus: state?.checkpointStatus ?? "notStarted",
            fetchedCount: state?.fetchedCount ?? 0,
            storedCount: state?.storedCount ?? 0,
            deletedCount: state?.deletedCount ?? 0,
            lastSampleDate: state?.lastSampleDate,
            lastError: state?.lastError
        )
    }

    private func canWriteHistory(container: ModelContainer) -> Bool {
        app.mode == .real && app.realContainer === container
    }

    private func saveHistory(
        container: ModelContainer,
        plan: ExportSnapshotPlan,
        result: ExportBuildResult?,
        status: ExportStatus,
        packageRelativePath: String,
        errorMessage: String?,
        sampleCount: Int
    ) throws {
        guard canWriteHistory(container: container) else { return }
        let context = container.mainContext
        let history = ExportHistoryEntity(
            exportID: plan.exportID,
            datasetID: plan.datasetID,
            kind: plan.kind.rawValue,
            parentExportID: plan.parentExportID,
            sequence: plan.sequence,
            boundary: plan.boundary,
            status: status.rawValue,
            packageRelativePath: packageRelativePath,
            manifestSHA256: result?.manifestSHA256 ?? "",
            sampleCount: sampleCount,
            fileCount: result?.manifest.counts.files ?? 0,
            totalBytes: result?.manifest.counts.bytes ?? 0
        )
        history.errorMessage = errorMessage
        context.insert(history)
        try context.save()
    }

    @discardableResult
    func importReceipt(data: Data) throws -> String {
        guard !app.isDemo else { throw ExportError.demoMode }
        let receipt: ReceiptFile
        do {
            receipt = try ExportJSON.decoder.decode(ReceiptFile.self, from: data)
        } catch {
            throw ExportError.invalidPackage("回执 JSON 无法解析：\(error.localizedDescription)")
        }
        guard receipt.status == "valid" else {
            throw ExportError.invalidPackage("回执状态不是 valid。")
        }
        guard let context = app.container?.mainContext else {
            throw ExportError.incomplete("数据库不可用")
        }
        let exportID = receipt.exportID
        let descriptor = FetchDescriptor<ExportHistoryEntity>(
            predicate: #Predicate { $0.exportID == exportID && $0.isDemo == false }
        )
        guard let history = try context.fetch(descriptor).first else {
            throw ExportError.invalidPackage("本机没有该 exportID 的导出记录。")
        }
        if !history.manifestSHA256.isEmpty && history.manifestSHA256 != receipt.manifestSHA256 {
            throw ExportError.invalidPackage("回执的 manifest SHA-256 与本机记录不一致。")
        }
        history.macVerifiedAt = .now
        let receiptData = try ExportJSON.prettyEncoder.encode(receipt)
        history.receiptJSON = String(data: receiptData, encoding: .utf8)
        try context.save()
        return "已登记 Mac 校验回执：\(receipt.exportID)"
    }
}

enum DataMaintenance {
    @MainActor
    static func clearRealData(
        app: AppState,
        isExportingSnapshot: Bool = false,
        operations: ExportOperationRegistry? = nil
    ) throws {
        let registry = operations ?? ExportOperationRegistry.shared
        // 清空会删除数据库、载荷目录和整个导出目录（含 staging）；必须等整个
        // 导出操作真正退出，而不是看到 cancelRequested 就当成安全。
        if let reason = SnapshotWritePolicy.clearDataBlockedReason(
            exportOperationActive: registry.isActive,
            isExportingSnapshot: isExportingSnapshot
        ) {
            throw ExportError.incomplete(reason)
        }
        // 明确只清真实容器；避免模式切换后误清演示内存库或写错 container。
        guard app.mode == .real, let container = app.realContainer else {
            throw ExportError.incomplete("当前不是真实采集模式；未清空任何数据。")
        }
        let context = container.mainContext
        try context.delete(model: SampleEntity.self)
        try context.delete(model: SampleSourceEntity.self)
        try context.delete(model: MedicationIdentityEntity.self)
        try context.delete(model: SampleRelationEntity.self)
        try context.delete(model: TypeStateEntity.self)
        try context.delete(model: SyncCheckpointEntity.self)
        try context.delete(model: DeletionEntity.self)
        try context.delete(model: CharacteristicSnapshotEntity.self)
        try context.delete(model: SpecialPayloadEntity.self)
        try context.delete(model: AnnotationEntity.self)
        try context.delete(model: ExportHistoryEntity.self)
        try context.save()
        let fm = FileManager.default
        if fm.fileExists(atPath: StoragePaths.payloadsDirectory.path) {
            try fm.removeItem(at: StoragePaths.payloadsDirectory)
        }
        if fm.fileExists(atPath: StoragePaths.exportsDirectory.path) {
            try fm.removeItem(at: StoragePaths.exportsDirectory)
        }
        try StoragePaths.prepare()
        AppPreferences.defaults.removeObject(forKey: "HealthCollector.datasetID")
    }
}
