import Foundation
import SwiftData

/// 总览/目录/导出中心使用的有界摘要。所有查询都走 SQL count、latest fetchLimit=1
/// 或固定批量扫描；不把全库 SampleEntity 交给 SwiftUI 常驻。
struct LatestSampleSummary: Sendable, Equatable {
    let uuid: String
    let typeIdentifier: String
    let observedAt: Date
    let startDate: Date
}

struct PayloadSummary: Sendable, Equatable {
    let count: Int
    let bytes: Int
}

struct DashboardSummary: Sendable, Equatable {
    let sampleCount: Int
    let latestSample: LatestSampleSummary?
    let payloadCount: Int
    let payloadBytes: Int
}

struct ExportHistorySummary: Sendable, Identifiable, Equatable {
    let exportID: String
    let datasetID: String
    let kind: String
    let parentExportID: String?
    let sequence: Int
    let createdAt: Date
    let status: String
    let sampleCount: Int
    let fileCount: Int
    let totalBytes: Int
    let macVerifiedAt: Date?
    let errorMessage: String?

    var id: String { exportID }
}

enum DataSummary {
    /// 导航摘要的分页大小。即使调用方误用，单次驻留也有固定上界。
    static let batchSize = 400

    static func sampleCount(container: ModelContainer, isDemo: Bool) throws -> Int {
        let context = ModelContext(container)
        return try context.fetchCount(FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.isDemo == isDemo }
        ))
    }

    static func latestSample(container: ModelContainer, isDemo: Bool) throws -> LatestSampleSummary? {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.isDemo == isDemo },
            sortBy: [SortDescriptor(\.observedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        guard let sample = try context.fetch(descriptor).first else { return nil }
        return LatestSampleSummary(
            uuid: sample.uuid,
            typeIdentifier: sample.typeIdentifier,
            observedAt: sample.observedAt,
            startDate: sample.startDate
        )
    }

    /// 载荷总大小没有公开的 SwiftData 聚合 API；按 payloadID 排序 + offset 固定批量扫描，
    /// 每批只保留字节数，不保留实体。不能用 payloadID keyset：SwiftData 的字符串
    /// 排序比较器与 SQL 的 > 谓词不一致，真实数据会重复/漏算。
    static func payloadSummary(container: ModelContainer, isDemo: Bool) throws -> PayloadSummary {
        var count = 0
        var bytes = 0
        var offset = 0
        while true {
            try Task.checkCancellation()
            let scanned: (count: Int, bytes: Int) = try autoreleasepool {
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<SpecialPayloadEntity>(
                    predicate: #Predicate { payload in
                        payload.isDemo == isDemo
                    },
                    sortBy: [SortDescriptor(\.payloadID, order: .forward)]
                )
                descriptor.fetchOffset = offset
                descriptor.fetchLimit = batchSize
                let page = try context.fetch(descriptor)
                guard !page.isEmpty else { return (0, 0) }
                return (page.count, page.reduce(0) { $0 + $1.byteCount })
            }
            if scanned.count == 0 { break }
            count += scanned.count
            bytes += scanned.bytes
            offset += scanned.count
            if scanned.count < batchSize { break }
        }
        return PayloadSummary(count: count, bytes: bytes)
    }

    /// 按类型 COUNT。类型数由注册表限定（225），不会把样本实体读入。
    static func typeCounts(
        container: ModelContainer,
        isDemo: Bool,
        identifiers: [String]
    ) throws -> [String: Int] {
        let context = ModelContext(container)
        var result: [String: Int] = [:]
        for identifier in identifiers {
            try Task.checkCancellation()
            result[identifier] = try context.fetchCount(FetchDescriptor<SampleEntity>(
                predicate: #Predicate { sample in
                    sample.isDemo == isDemo && sample.typeIdentifier == identifier
                }
            ))
        }
        return result
    }

    static func recentHistory(
        container: ModelContainer,
        isDemo: Bool,
        limit: Int = 30
    ) throws -> [ExportHistorySummary] {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<ExportHistoryEntity>(
            predicate: #Predicate { $0.isDemo == isDemo },
            sortBy: [SortDescriptor(\.sequence, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return try context.fetch(descriptor).map { history in
            ExportHistorySummary(
                exportID: history.exportID,
                datasetID: history.datasetID,
                kind: history.kind,
                parentExportID: history.parentExportID,
                sequence: history.sequence,
                createdAt: history.createdAt,
                status: history.status,
                sampleCount: history.sampleCount,
                fileCount: history.fileCount,
                totalBytes: history.totalBytes,
                macVerifiedAt: history.macVerifiedAt,
                errorMessage: history.errorMessage
            )
        }
    }

    static func dashboard(container: ModelContainer, isDemo: Bool) async throws -> DashboardSummary {
        async let countTask = sampleCount(container: container, isDemo: isDemo)
        async let latestTask = latestSample(container: container, isDemo: isDemo)
        async let payloadTask = payloadSummary(container: container, isDemo: isDemo)
        let count = try await countTask
        let latest = try await latestTask
        let payload = try await payloadTask
        return DashboardSummary(
            sampleCount: count,
            latestSample: latest,
            payloadCount: payload.count,
            payloadBytes: payload.bytes
        )
    }
}
