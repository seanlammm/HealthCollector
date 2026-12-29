import Foundation

// 011h 独立每日回顾导出副本的公开契约。写入与哈希在 App 的 DailyReviewExportService。
public enum DailyReviewExportStatus: String, Codable, Equatable, Sendable {
    case complete
    case partial
}

public struct DailyReviewExportFileEntry: Codable, Equatable, Sendable {
    public let path: String
    public let bytes: Int
    public let sha256: String
    public init(path: String, bytes: Int, sha256: String) {
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// 只记录 iPhone 在本导出副本生成时已知的手表同步元数据，不是对全网数据完整性的保证。
public struct DailyReviewExportWatchSync: Codable, Equatable, Sendable {
    public let isComplete: Bool
    public let status: String
    public let pendingBatchCount: Int
    public let pendingSampleCount: Int
    public let pendingBytes: Int
    public let gapCount: Int
    public let gapSamples: Int
    public let rejectedBatchCount: Int
    public let statusReasons: [String]
    public let notice: String
    public init(isComplete: Bool, status: String, pendingBatchCount: Int, pendingSampleCount: Int, pendingBytes: Int, gapCount: Int, gapSamples: Int, rejectedBatchCount: Int, statusReasons: [String], notice: String) {
        self.isComplete = isComplete
        self.status = status
        self.pendingBatchCount = pendingBatchCount
        self.pendingSampleCount = pendingSampleCount
        self.pendingBytes = pendingBytes
        self.gapCount = gapCount
        self.gapSamples = gapSamples
        self.rejectedBatchCount = rejectedBatchCount
        self.statusReasons = statusReasons
        self.notice = notice
    }
}

public struct DailyReviewExportPayload: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generatedAt: Date
    public let timeZoneIdentifier: String
    public let reviews: [DailyReviewSnapshot]
    public init(schemaVersion: Int = 1, generatedAt: Date, timeZoneIdentifier: String, reviews: [DailyReviewSnapshot]) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.timeZoneIdentifier = timeZoneIdentifier
        self.reviews = reviews
    }
}

public struct DailyReviewExportManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let exportKind: String
    public let exportID: String
    public let generatedAt: Date
    public let appVersion: String
    public let timeZoneIdentifier: String
    public let status: DailyReviewExportStatus
    public let statusReasons: [String]
    public let reviewCount: Int
    public let containsFixtureData: Bool
    public let watchSync: DailyReviewExportWatchSync
    public let files: [DailyReviewExportFileEntry]
    public init(schemaVersion: Int = 1, exportKind: String = "dailyReview", exportID: String, generatedAt: Date, appVersion: String, timeZoneIdentifier: String, status: DailyReviewExportStatus, statusReasons: [String], reviewCount: Int, containsFixtureData: Bool, watchSync: DailyReviewExportWatchSync, files: [DailyReviewExportFileEntry]) {
        self.schemaVersion = schemaVersion
        self.exportKind = exportKind
        self.exportID = exportID
        self.generatedAt = generatedAt
        self.appVersion = appVersion
        self.timeZoneIdentifier = timeZoneIdentifier
        self.status = status
        self.statusReasons = statusReasons
        self.reviewCount = reviewCount
        self.containsFixtureData = containsFixtureData
        self.watchSync = watchSync
        self.files = files
    }
}
