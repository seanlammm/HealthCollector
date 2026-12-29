import Foundation
import SwiftData

/// 详情页的浏览窗口。范围按样本 `startDate` 过滤；图表与文本都会明确写出这个口径。
enum DetailRange: String, CaseIterable, Identifiable, Hashable {
    case hour
    case day
    case week
    case month
    case ninetyDays
    case all

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hour: return "1 小时"
        case .day: return "1 天"
        case .week: return "1 周"
        case .month: return "1 月"
        case .ninetyDays: return "90 天"
        case .all: return "全部"
        }
    }

    var detail: String {
        switch self {
        case .hour: return "1 小时"
        case .day: return "24 小时"
        case .week: return "7 天"
        case .month: return "1 个日历月"
        case .ninetyDays: return "90 天"
        case .all: return "全部已存记录"
        }
    }

    func windowStart(reference: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .hour:
            return calendar.date(byAdding: .hour, value: -1, to: reference)
        case .day:
            return calendar.date(byAdding: .day, value: -1, to: reference)
        case .week:
            return calendar.date(byAdding: .day, value: -7, to: reference)
        case .month:
            return calendar.date(byAdding: .month, value: -1, to: reference)
        case .ninetyDays:
            return calendar.date(byAdding: .day, value: -90, to: reference)
        case .all:
            return nil
        }
    }
}

struct DetailWindow: Equatable {
    let range: DetailRange
    let reference: Date
    let start: Date?
    let end: Date

    init(range: DetailRange, reference: Date = .now, calendar: Calendar = .current) {
        self.range = range
        self.reference = reference
        self.start = range.windowStart(reference: reference, calendar: calendar)
        self.end = reference.addingTimeInterval(1)
    }

    var label: String {
        if let start {
            return "\(range.detail)；按开始时间：\(DisplayFormat.dateTimeSeconds.string(from: start)) → \(DisplayFormat.dateTimeSeconds.string(from: end))"
        }
        return "全部已存记录；按开始时间至 \(DisplayFormat.dateTimeSeconds.string(from: end))"
    }
}

/// 稳定来源标识。同名的不同 App、同一 App 的手机/手表副本不能只按显示名合并。
enum SampleSourceIdentity {
    static func key(
        sourceName: String?,
        bundleIdentifier: String?,
        productType: String?,
        deviceModel: String?,
        deviceName: String?
    ) -> String {
        let bundle = clean(bundleIdentifier)
        let product = clean(productType)
        let model = clean(deviceModel)
        let name = clean(sourceName)
        let device = clean(deviceName)
        if !bundle.isEmpty {
            return "bundle:\(bundle)|product:\(product)|device:\(model.isEmpty ? device : model)"
        }
        if !name.isEmpty {
            return "name:\(name)|product:\(product)|device:\(model.isEmpty ? device : model)"
        }
        if !model.isEmpty {
            return "device:\(model)"
        }
        if !device.isEmpty {
            return "device:\(device)"
        }
        return "unknown"
    }

    static func displayName(sourceName: String?, bundleIdentifier: String?) -> String {
        let name = clean(sourceName)
        if !name.isEmpty { return name }
        let bundle = clean(bundleIdentifier)
        return bundle.isEmpty ? "未知来源" : bundle
    }

    static func detail(
        bundleIdentifier: String?,
        productType: String?,
        deviceModel: String?,
        deviceName: String?
    ) -> String {
        var parts: [String] = []
        let bundle = clean(bundleIdentifier)
        let product = clean(productType)
        let model = clean(deviceModel)
        let device = clean(deviceName)
        if !bundle.isEmpty { parts.append(bundle) }
        if !product.isEmpty { parts.append(product) }
        if !model.isEmpty { parts.append(model) }
        if !device.isEmpty, device != model { parts.append(device) }
        return parts.isEmpty ? "未提供 bundle/设备标识" : parts.joined(separator: " · ")
    }

    private static func clean(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

/// 只做公开单位的兼容换算；未知单位保持原单位分组，绝不把不同单位直接相加。
struct NormalizedUnit: Equatable {
    let family: String
    let factor: Double
    let offset: Double
    let label: String

    var isKnown: Bool { !family.hasPrefix("raw:") }

    func convert(_ value: Double) -> Double {
        // HealthKit 的 percent 通常以 0...1 表示；兼容已经写成 0...100 的合成/旧数据。
        if family == "percent", abs(value) > 1.5 {
            return value
        }
        return (value + offset) * factor
    }
}

enum UnitNormalizer {
    private struct Rule {
        let family: String
        let factor: Double
        let offset: Double
        let label: String
    }

    static func normalize(rawUnit: String?, typeIdentifier: String? = nil) -> NormalizedUnit {
        let raw = rawUnit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            return NormalizedUnit(family: "raw:unknown", factor: 1, offset: 0, label: "单位未知")
        }
        if let rule = rules[raw] ?? rules[raw.lowercased()] {
            let label: String
            if rule.family == "count", typeIdentifier?.contains("StepCount") == true {
                label = "步"
            } else {
                label = rule.label
            }
            return NormalizedUnit(family: rule.family, factor: rule.factor, offset: rule.offset, label: label)
        }
        // HKUnit 偶尔输出 mm[Hg]、count/min 等写法；做有限别名归一。
        let lowered = raw.lowercased()
            .replacingOccurrences(of: "mm[hg]", with: "mmhg")
            .replacingOccurrences(of: "count/minute", with: "count/min")
        if lowered != raw.lowercased(), let rule = rules[lowered] {
            return NormalizedUnit(family: rule.family, factor: rule.factor, offset: rule.offset, label: rule.label)
        }
        return NormalizedUnit(family: "raw:\(raw)", factor: 1, offset: 0, label: raw)
    }

    private static let rules: [String: Rule] = [
        // 能量（统一到 kcal）
        "kcal": Rule(family: "energy", factor: 1, offset: 0, label: "kcal"),
        "Cal": Rule(family: "energy", factor: 1, offset: 0, label: "kcal"),
        "cal": Rule(family: "energy", factor: 0.001, offset: 0, label: "kcal"),
        "kJ": Rule(family: "energy", factor: 0.239005736, offset: 0, label: "kcal"),
        "J": Rule(family: "energy", factor: 0.000239005736, offset: 0, label: "kcal"),
        // 质量（统一到 g）
        "kg": Rule(family: "mass", factor: 1000, offset: 0, label: "g"),
        "g": Rule(family: "mass", factor: 1, offset: 0, label: "g"),
        "mg": Rule(family: "mass", factor: 0.001, offset: 0, label: "g"),
        "µg": Rule(family: "mass", factor: 0.000001, offset: 0, label: "g"),
        "ug": Rule(family: "mass", factor: 0.000001, offset: 0, label: "g"),
        "lb": Rule(family: "mass", factor: 453.59237, offset: 0, label: "g"),
        "oz": Rule(family: "mass", factor: 28.349523125, offset: 0, label: "g"),
        // 距离（统一到 m）
        "m": Rule(family: "distance", factor: 1, offset: 0, label: "m"),
        "km": Rule(family: "distance", factor: 1000, offset: 0, label: "m"),
        "cm": Rule(family: "distance", factor: 0.01, offset: 0, label: "m"),
        "mm": Rule(family: "distance", factor: 0.001, offset: 0, label: "m"),
        "mi": Rule(family: "distance", factor: 1609.344, offset: 0, label: "m"),
        "ft": Rule(family: "distance", factor: 0.3048, offset: 0, label: "m"),
        "yd": Rule(family: "distance", factor: 0.9144, offset: 0, label: "m"),
        "in": Rule(family: "distance", factor: 0.0254, offset: 0, label: "m"),
        // 时间（统一到秒）
        "s": Rule(family: "duration", factor: 1, offset: 0, label: "秒"),
        "sec": Rule(family: "duration", factor: 1, offset: 0, label: "秒"),
        "min": Rule(family: "duration", factor: 60, offset: 0, label: "秒"),
        "h": Rule(family: "duration", factor: 3600, offset: 0, label: "秒"),
        "hr": Rule(family: "duration", factor: 3600, offset: 0, label: "秒"),
        "ms": Rule(family: "duration", factor: 0.001, offset: 0, label: "秒"),
        // 心率（统一到 次/分）
        "count/min": Rule(family: "heartRate", factor: 1, offset: 0, label: "次/分"),
        "count/s": Rule(family: "heartRate", factor: 60, offset: 0, label: "次/分"),
        "1/min": Rule(family: "heartRate", factor: 1, offset: 0, label: "次/分"),
        "bpm": Rule(family: "heartRate", factor: 1, offset: 0, label: "次/分"),
        "次/分": Rule(family: "heartRate", factor: 1, offset: 0, label: "次/分"),
        // 百分比
        "%": Rule(family: "percent", factor: 100, offset: 0, label: "%"),
        "percent": Rule(family: "percent", factor: 100, offset: 0, label: "%"),
        // 血压
        "mmHg": Rule(family: "pressure", factor: 1, offset: 0, label: "mmHg"),
        "mmhg": Rule(family: "pressure", factor: 1, offset: 0, label: "mmHg"),
        "kPa": Rule(family: "pressure", factor: 7.500615, offset: 0, label: "mmHg"),
        // 温度（统一到 °C）
        "degC": Rule(family: "temperature", factor: 1, offset: 0, label: "°C"),
        "°C": Rule(family: "temperature", factor: 1, offset: 0, label: "°C"),
        "degF": Rule(family: "temperature", factor: 5.0 / 9.0, offset: -32, label: "°C"),
        "°F": Rule(family: "temperature", factor: 5.0 / 9.0, offset: -32, label: "°C"),
        // 体积（统一到 L）
        "L": Rule(family: "volume", factor: 1, offset: 0, label: "L"),
        "mL": Rule(family: "volume", factor: 0.001, offset: 0, label: "L"),
        "fl_oz_us": Rule(family: "volume", factor: 0.0295735295625, offset: 0, label: "L"),
        // 速度（统一到 m/s）
        "m/s": Rule(family: "speed", factor: 1, offset: 0, label: "m/s"),
        "km/h": Rule(family: "speed", factor: 1.0 / 3.6, offset: 0, label: "m/s"),
        "mph": Rule(family: "speed", factor: 0.44704, offset: 0, label: "m/s"),
        // 计数
        "count": Rule(family: "count", factor: 1, offset: 0, label: "次"),
        "次": Rule(family: "count", factor: 1, offset: 0, label: "次"),
        "步": Rule(family: "count", factor: 1, offset: 0, label: "步"),
        "个": Rule(family: "count", factor: 1, offset: 0, label: "个"),
    ]
}

struct DailyBucket: Identifiable, Equatable {
    let day: Date
    let sourceKey: String
    let sourceDisplay: String
    let unitFamily: String
    let unitLabel: String
    let value: Double
    let sampleCount: Int
    let crossingMidnightCount: Int

    var id: String {
        "\(day.timeIntervalSince1970)|\(sourceKey)|\(unitFamily)|\(unitLabel)"
    }
}

struct DailyAggregation: Equatable {
    var buckets: [DailyBucket] = []
    var scanned: Int = 0
    var skippedWithoutValue: Int = 0
    var crossingMidnight: Int = 0
}

/// 累计量按“来源 × 单位族 × 样本开始日”分组；跨午夜不拆分，避免伪造测量级日总计。
enum DailyAggregator {
    static func aggregate(samples: [SampleEntity], calendar: Calendar = .current) -> DailyAggregation {
        struct Key: Hashable {
            let day: Date
            let sourceKey: String
            let family: String
            let unitLabel: String
        }
        var totals: [Key: (sum: Double, count: Int, crossing: Int, display: String)] = [:]
        var result = DailyAggregation()
        for sample in samples {
            result.scanned += 1
            guard let rawValue = sample.rawValue else {
                result.skippedWithoutValue += 1
                continue
            }
            let unit = UnitNormalizer.normalize(rawUnit: sample.rawUnit, typeIdentifier: sample.typeIdentifier)
            let value = unit.convert(rawValue)
            let day = calendar.startOfDay(for: sample.startDate)
            let endDay = calendar.startOfDay(for: sample.endDate)
            let crosses = sample.endDate > sample.startDate && endDay != day
            if crosses { result.crossingMidnight += 1 }
            let display = SampleSourceIdentity.displayName(
                sourceName: sample.sourceName,
                bundleIdentifier: sample.sourceBundleIdentifier
            )
            let key = Key(day: day, sourceKey: sample.sourceKey, family: unit.family, unitLabel: unit.label)
            let current = totals[key] ?? (0, 0, 0, display)
            totals[key] = (current.sum + value, current.count + 1, current.crossing + (crosses ? 1 : 0), current.display)
        }
        result.buckets = totals.map { key, total in
            DailyBucket(
                day: key.day,
                sourceKey: key.sourceKey,
                sourceDisplay: total.display,
                unitFamily: key.family,
                unitLabel: key.unitLabel,
                value: total.sum,
                sampleCount: total.count,
                crossingMidnightCount: total.crossing
            )
        }.sorted {
            if $0.day != $1.day { return $0.day < $1.day }
            if $0.sourceDisplay != $1.sourceDisplay { return $0.sourceDisplay < $1.sourceDisplay }
            if $0.unitLabel != $1.unitLabel { return $0.unitLabel < $1.unitLabel }
            return $0.sourceKey < $1.sourceKey
        }
        return result
    }
}

/// 样本分页查询统一入口。所有页面都从数据库按 type/source/time 取，避免先 @Query 全库再内存筛选。
@MainActor
enum SamplePager {
    static func count(
        context: ModelContext,
        typeIdentifier: String,
        isDemo: Bool,
        window: DetailWindow,
        sourceKey: String?
    ) throws -> Int {
        var descriptor = try descriptor(
            typeIdentifier: typeIdentifier,
            isDemo: isDemo,
            window: window,
            sourceKey: sourceKey
        )
        descriptor.fetchLimit = nil
        descriptor.fetchOffset = nil
        return try context.fetchCount(descriptor)
    }

    static func page(
        context: ModelContext,
        typeIdentifier: String,
        isDemo: Bool,
        window: DetailWindow,
        sourceKey: String?,
        offset: Int,
        limit: Int
    ) throws -> [SampleEntity] {
        var descriptor = try descriptor(
            typeIdentifier: typeIdentifier,
            isDemo: isDemo,
            window: window,
            sourceKey: sourceKey
        )
        descriptor.fetchOffset = max(0, offset)
        descriptor.fetchLimit = max(1, limit)
        return try context.fetch(descriptor)
    }

    private static func descriptor(
        typeIdentifier: String,
        isDemo: Bool,
        window: DetailWindow,
        sourceKey: String?
    ) throws -> FetchDescriptor<SampleEntity> {
        let start = window.start
        let end = window.end
        let source = sourceKey
        var descriptor: FetchDescriptor<SampleEntity>
        if let start {
            if let source {
                descriptor = FetchDescriptor(predicate: #Predicate<SampleEntity> { sample in
                    sample.typeIdentifier == typeIdentifier
                        && sample.isDemo == isDemo
                        && sample.startDate >= start
                        && sample.startDate < end
                        && sample.sourceKey == source
                })
            } else {
                descriptor = FetchDescriptor(predicate: #Predicate<SampleEntity> { sample in
                    sample.typeIdentifier == typeIdentifier
                        && sample.isDemo == isDemo
                        && sample.startDate >= start
                        && sample.startDate < end
                })
            }
        } else if let source {
            descriptor = FetchDescriptor(predicate: #Predicate<SampleEntity> { sample in
                sample.typeIdentifier == typeIdentifier
                    && sample.isDemo == isDemo
                    && sample.startDate < end
                    && sample.sourceKey == source
            })
        } else {
            descriptor = FetchDescriptor(predicate: #Predicate<SampleEntity> { sample in
                sample.typeIdentifier == typeIdentifier
                    && sample.isDemo == isDemo
                    && sample.startDate < end
            })
        }
        descriptor.sortBy = [
            SortDescriptor(\.startDate, order: .reverse),
            SortDescriptor(\.uuid, order: .forward),
        ]
        return descriptor
    }
}

enum SampleSourceCatalog {
    static func sources(
        context: ModelContext,
        typeIdentifier: String,
        isDemo: Bool
    ) throws -> [SampleSourceEntity] {
        let descriptor = FetchDescriptor<SampleSourceEntity>(
            predicate: #Predicate { source in
                source.typeIdentifier == typeIdentifier && source.isDemo == isDemo
            },
            sortBy: [SortDescriptor(\.displayName, order: .forward)]
        )
        return try context.fetch(descriptor)
    }

    /// 旧库没有 sourceKey：按类型分批回填一次，页面不会为了来源列表加载全库样本。
    @discardableResult
    static func backfillIfNeeded(
        context: ModelContext,
        typeIdentifier: String,
        isDemo: Bool
    ) throws -> Int {
        let probe = FetchDescriptor<SampleEntity>(predicate: #Predicate { sample in
            sample.typeIdentifier == typeIdentifier
                && sample.isDemo == isDemo
                && sample.sourceKey == ""
        })
        guard try context.fetchCount(probe) > 0 else { return 0 }
        var total = 0
        while true {
            var descriptor = FetchDescriptor<SampleEntity>(predicate: #Predicate { sample in
                sample.typeIdentifier == typeIdentifier
                    && sample.isDemo == isDemo
                    && sample.sourceKey == ""
            })
            descriptor.fetchLimit = 400
            let page = try context.fetch(descriptor)
            if page.isEmpty { break }
            for sample in page {
                sample.sourceKey = SampleSourceIdentity.key(
                    sourceName: sample.sourceName,
                    bundleIdentifier: sample.sourceBundleIdentifier,
                    productType: sample.sourceRevisionProductType,
                    deviceModel: sample.deviceModel,
                    deviceName: sample.deviceName
                )
            }
            try upsert(samples: page, context: context)
            try context.save()
            total += page.count
            if page.count < 400 { break }
        }
        return total
    }

    /// 采集落盘时同步维护来源目录；重复来源只更新最后出现时间。
    static func upsert(samples: [SampleEntity], context: ModelContext) throws {
        guard !samples.isEmpty else { return }
        let existing = try context.fetch(FetchDescriptor<SampleSourceEntity>())
        var byKey: [String: SampleSourceEntity] = [:]
        for source in existing { byKey[source.key] = source }
        for sample in samples {
            let cleanKey = sample.sourceKey.isEmpty
                ? SampleSourceIdentity.key(
                    sourceName: sample.sourceName,
                    bundleIdentifier: sample.sourceBundleIdentifier,
                    productType: sample.sourceRevisionProductType,
                    deviceModel: sample.deviceModel,
                    deviceName: sample.deviceName
                )
                : sample.sourceKey
            if sample.sourceKey.isEmpty { sample.sourceKey = cleanKey }
            let key = "\(sample.isDemo ? "demo" : "real")|\(sample.typeIdentifier)|\(cleanKey)"
            let display = SampleSourceIdentity.displayName(
                sourceName: sample.sourceName,
                bundleIdentifier: sample.sourceBundleIdentifier
            )
            let detail = SampleSourceIdentity.detail(
                bundleIdentifier: sample.sourceBundleIdentifier,
                productType: sample.sourceRevisionProductType,
                deviceModel: sample.deviceModel,
                deviceName: sample.deviceName
            )
            if let source = byKey[key] {
                source.displayName = display
                source.detail = detail
                source.lastSeenAt = max(source.lastSeenAt, sample.startDate)
            } else {
                let source = SampleSourceEntity(
                    typeIdentifier: sample.typeIdentifier,
                    sourceKey: cleanKey,
                    displayName: display,
                    detail: detail,
                    bundleIdentifier: sample.sourceBundleIdentifier,
                    productType: sample.sourceRevisionProductType,
                    deviceModel: sample.deviceModel,
                    isDemo: sample.isDemo,
                    seenAt: sample.startDate
                )
                context.insert(source)
                byKey[key] = source
            }
        }
    }
}
