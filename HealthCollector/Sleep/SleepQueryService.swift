import Foundation
import SwiftData

/// 睡眠查询层：一次取窗口内睡眠样本与睡感标注，交给纯分析器。
/// 不在 SwiftData 实体上做逐条派生，也不把其他来源混入主睡眠。
enum SleepQueryService {
    static func load(
        container: ModelContainer,
        isDemo: Bool,
        windowDays: Int = 14,
        boundary: Date = Date()
    ) throws -> SleepDashboard {
        let context = ModelContext(container)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let lowerBound = calendar.date(
            byAdding: .day,
            value: -(max(1, windowDays) + 2),
            to: calendar.startOfDay(for: boundary)
        ) ?? boundary.addingTimeInterval(-Double(windowDays + 2) * 86_400)

        let sleepType = "HKCategoryTypeIdentifierSleepAnalysis"
        let sampleDescriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { sample in
                sample.isDemo == isDemo
                    && sample.typeIdentifier == sleepType
                    && sample.endDate >= lowerBound
            },
            sortBy: [SortDescriptor(\.startDate, order: .forward)]
        )
        let samples = try context.fetch(sampleDescriptor)
        let rawSamples = samples.map { sample in
            SleepRawSample(
                uuid: sample.uuid,
                startDate: sample.startDate,
                endDate: sample.endDate,
                categoryCode: sample.rawCategoryCode,
                sourceName: sample.sourceName ?? "",
                sourceBundleIdentifier: sample.sourceBundleIdentifier ?? "",
                sourceKey: sample.sourceKey,
                sourceRevisionProductType: sample.sourceRevisionProductType,
                deviceModel: sample.deviceModel,
                deviceName: sample.deviceName,
                sourceTimeZoneIdentifier: sample.sourceTimeZoneIdentifier
            )
        }

        let annotationDescriptor = FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { annotation in
                annotation.isDemo == isDemo
                    && annotation.kind == "sleepQuality"
                    && annotation.occurredAt >= lowerBound
            },
            sortBy: [SortDescriptor(\.occurredAt, order: .forward)]
        )
        let annotations = try context.fetch(annotationDescriptor).map { annotation in
            SleepAnnotationSummary(
                occurredAt: annotation.occurredAt,
                rating: annotation.rating,
                note: annotation.note
            )
        }
        let stored = try SleepAnnotationStore.load(
            context: context,
            isDemo: isDemo,
            lowerBound: lowerBound
        )

        return SleepAnalyzer(
            parameters: .v1,
            boundary: boundary,
            fallbackTimeZone: .current
        ).analyze(
            samples: rawSamples,
            annotations: annotations,
            windowDays: windowDays,
            overrides: stored.overrides,
            manualSegments: stored.manualSegments
        )
    }

    /// 导出使用：从最早一条睡眠样本开始重算，确保历史完整夜都能进入派生表。
    static func loadForExport(
        container: ModelContainer,
        boundary: Date = Date()
    ) throws -> SleepDashboard {
        let context = ModelContext(container)
        let sleepType = "HKCategoryTypeIdentifierSleepAnalysis"
        let descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { sample in
                sample.isDemo == false && sample.typeIdentifier == sleepType
            },
            sortBy: [SortDescriptor(\.startDate, order: .forward)]
        )
        let earliest = try context.fetch(descriptor).first?.startDate
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let startDay = calendar.startOfDay(for: earliest ?? boundary)
        let days = calendar.dateComponents([.day], from: startDay, to: calendar.startOfDay(for: boundary)).day ?? 0
        // 上限 10 年，避免异常样本把窗口拉得不可控；正常个人库远小于此。
        let windowDays = min(3_650, max(1, days + 2))
        return try load(
            container: container,
            isDemo: false,
            windowDays: windowDays,
            boundary: boundary
        )
    }
}
