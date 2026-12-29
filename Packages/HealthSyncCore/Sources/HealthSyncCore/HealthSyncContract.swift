import Foundation

/// Watch 与 iPhone 之间同步契约的版本与硬性上限。
///
/// 该契约独立于导出 schema 版本：导出包升级不影响设备间传输，
/// 反之亦然。任何不兼容变更都必须提升 version，旧版本整批拒绝。
public enum HealthSyncContract {
    /// 当前契约版本。
    public static let version = 1

    /// 单批样本上限，先到先算（与字节上限一起约束）。
    public static let maxSamplesPerBatch = 500

    /// 单批编码后 JSON 字节上限（1 MiB）。
    public static let maxBatchBytes = 1_048_576

    /// 内容寻址 batchID 的前缀，后接小写 SHA-256 十六进制。
    public static let batchIDPrefix = "sha256:"
}
