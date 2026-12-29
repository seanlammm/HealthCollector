import Foundation
import HealthSyncCore

/// 把采集页累积成不超过契约上限的批次内容。
///
/// 引擎按页回调（默认每页最多 500 条），这里负责在样本条数或估算字节数
/// 接近上限时切批，交给运行时逐批写入待发队列。
struct WatchBatchBuffer {
    struct Content: Equatable {
        let samples: [WatchSampleDTO]
        let deletions: [WatchDeletionDTO]
        let rangeStart: Date
        let rangeEnd: Date
    }

    private(set) var samples: [WatchSampleDTO] = []
    private(set) var deletions: [WatchDeletionDTO] = []
    private(set) var rangeStart: Date?
    private(set) var rangeEnd: Date?
    private(set) var estimatedBytes = 0
    let maxSamples: Int
    let maxBytes: Int

    init(
        maxSamples: Int = HealthSyncContract.maxSamplesPerBatch,
        maxBytes: Int = 900_000
    ) {
        self.maxSamples = maxSamples
        self.maxBytes = maxBytes
    }

    var isEmpty: Bool { samples.isEmpty && deletions.isEmpty }

    var isFull: Bool {
        samples.count >= maxSamples || estimatedBytes >= maxBytes
    }

    mutating func reset() {
        samples.removeAll()
        deletions.removeAll()
        rangeStart = nil
        rangeEnd = nil
        estimatedBytes = 0
    }

    /// 追加一页。返回 false 表示当前缓冲已放不下这一页，调用方应先冲刷再重试。
    mutating func append(_ page: WatchCollectionPage) -> Bool {
        // 每个样本只编码一次：先算本页字节并缓存，避免 reduce 与 append 循环
        // 各调用一次 HealthSyncJSON.encode（大页时是明显的 CPU 热点）。
        var pageBytes = 0
        var sampleBytes: [Int] = []
        sampleBytes.reserveCapacity(page.samples.count)
        for sample in page.samples {
            let bytes = Self.estimate(sample)
            sampleBytes.append(bytes)
            pageBytes += bytes
        }
        if !isEmpty,
           samples.count + page.samples.count > maxSamples || estimatedBytes + pageBytes > maxBytes {
            return false
        }

        for (sample, bytes) in zip(page.samples, sampleBytes) {
            samples.append(sample)
            estimatedBytes += bytes
        }
        deletions.append(contentsOf: page.deletions)
        if rangeStart == nil || page.rangeStart < rangeStart! {
            rangeStart = page.rangeStart
        }
        if rangeEnd == nil || page.rangeEnd > rangeEnd! {
            rangeEnd = page.rangeEnd
        }
        return true
    }

    /// 取走当前内容并清空缓冲；内容为空或缺少区间时返回 nil。
    mutating func take() -> Content? {
        guard !isEmpty, let start = rangeStart, let end = rangeEnd else { return nil }
        let content = Content(
            samples: samples,
            deletions: deletions,
            rangeStart: start,
            rangeEnd: end
        )
        reset()
        return content
    }

    private static func estimate(_ sample: WatchSampleDTO) -> Int {
        (try? HealthSyncJSON.encode(sample).count) ?? 512
    }
}
