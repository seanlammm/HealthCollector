import Foundation

public enum DiagnosticExperimentStoreError: Error, Equatable, LocalizedError {
    case unsupportedSchema(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            return "诊断实验参数文件版本 \(version) 高于当前支持的版本 1，未覆盖原文件。"
        }
    }
}

/// 011i 的实验参数账本。保存的是明确标记为实验的候选参数；原 published 判定不用改。
/// 文件损坏或 schema 未知时抛出，绝不悄悄用默认值覆盖。
public struct DiagnosticExperimentStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() throws -> DiagnosticExperimentLedger? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        let ledger = try HealthSyncJSON.decode(DiagnosticExperimentLedger.self, from: data)
        guard ledger.schemaVersion == 1 else { throw DiagnosticExperimentStoreError.unsupportedSchema(ledger.schemaVersion) }
        return ledger
    }

    /// 首次使用无文件时返回内存中的默认账本（不写入除非实际保存）。
    public func currentLedger(at: Date = Date()) throws -> DiagnosticExperimentLedger {
        try load() ?? DiagnosticExperimentLedger(updatedAt: at)
    }

    @discardableResult
    public func update(parameters: DiagnosticExperimentParameters, at: Date) throws -> DiagnosticExperimentLedger {
        var ledger = try currentLedger(at: at)
        guard parameters != ledger.parameters else { return ledger }
        ledger.revision += 1
        ledger.updatedAt = at
        ledger.parameters = parameters
        ledger.history.append(DiagnosticExperimentHistoryEntry(
            revision: ledger.revision,
            changedAt: at,
            action: .saved,
            parameters: parameters
        ))
        try write(ledger)
        return ledger
    }

    @discardableResult
    public func restoreDefaults(at: Date) throws -> DiagnosticExperimentLedger {
        let defaults = DiagnosticExperimentParameters.candidateDefaults
        var ledger = try currentLedger(at: at)
        guard ledger.parameters != defaults else { return ledger }
        ledger.revision += 1
        ledger.updatedAt = at
        ledger.parameters = defaults
        ledger.history.append(DiagnosticExperimentHistoryEntry(
            revision: ledger.revision,
            changedAt: at,
            action: .restoredDefaults,
            parameters: defaults
        ))
        try write(ledger)
        return ledger
    }

    private func write(_ ledger: DiagnosticExperimentLedger) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try HealthSyncJSON.encode(ledger)
        try data.write(to: fileURL, options: .atomic)
    }
}
