import Foundation
import SwiftData

/// 010b 睡眠标注存储：复用 AnnotationEntity，不新增 SwiftData 模型。
/// 保留 kind：sleep.mainOverride（确认/改选）、sleep.manual（手动补记）。
enum SleepAnnotationStore {
    static let overrideKind = "sleep.mainOverride"
    static let manualKind = "sleep.manual"
    static let qualityKind = "sleepQuality"

    struct OverridePayload: Codable, Equatable {
        let candidateID: String
        let confirmedAt: String
        let ruleVersion: String
    }

    struct ManualPayload: Codable, Equatable {
        let end: String
        let timeZoneIdentifier: String
        let note: String
    }

    struct Loaded {
        let overrides: [SleepNightOverride]
        let manualSegments: [SleepManualSegment]
    }

    private static func makeFormatter(fractional: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractional
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }

    static func string(from date: Date) -> String {
        makeFormatter(fractional: true).string(from: date)
    }

    static func date(from string: String) -> Date? {
        makeFormatter(fractional: true).date(from: string) ?? makeFormatter(fractional: false).date(from: string)
    }

    static func decodeOverride(note: String) -> OverridePayload? {
        guard let data = note.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OverridePayload.self, from: data)
    }

    static func decodeManual(note: String) -> ManualPayload? {
        guard let data = note.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ManualPayload.self, from: data)
    }

    static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func load(
        context: ModelContext,
        isDemo: Bool,
        lowerBound: Date
    ) throws -> Loaded {
        let overrideDescriptor = FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { annotation in
                annotation.isDemo == isDemo
                    && annotation.kind == "sleep.mainOverride"
                    && annotation.occurredAt >= lowerBound
            },
            sortBy: [SortDescriptor(\.occurredAt, order: .forward)]
        )
        let manualDescriptor = FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { annotation in
                annotation.isDemo == isDemo
                    && annotation.kind == "sleep.manual"
                    && annotation.occurredAt >= lowerBound
            },
            sortBy: [SortDescriptor(\.occurredAt, order: .forward)]
        )

        var overrides: [SleepNightOverride] = []
        for annotation in try context.fetch(overrideDescriptor) {
            guard let payload = decodeOverride(note: annotation.note),
                  let confirmedAt = date(from: payload.confirmedAt) else { continue }
            overrides.append(SleepNightOverride(
                nightID: annotation.title,
                candidateID: payload.candidateID,
                confirmedAt: confirmedAt,
                ruleVersion: payload.ruleVersion
            ))
        }

        var manualSegments: [SleepManualSegment] = []
        for annotation in try context.fetch(manualDescriptor) {
            guard let payload = decodeManual(note: annotation.note),
                  let end = date(from: payload.end),
                  end > annotation.occurredAt else { continue }
            manualSegments.append(SleepManualSegment(
                annotationID: annotation.annotationID,
                startDate: annotation.occurredAt,
                endDate: end,
                timeZoneIdentifier: payload.timeZoneIdentifier,
                note: payload.note
            ))
        }
        return Loaded(overrides: overrides, manualSegments: manualSegments)
    }

    @discardableResult
    static func saveOverride(
        context: ModelContext,
        night: SleepNight,
        candidateID: String,
        isDemo: Bool,
        confirmedAt: Date = Date()
    ) throws -> AnnotationEntity {
        let nightID = night.nightID
        let descriptor = FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { annotation in
                annotation.isDemo == isDemo
                    && annotation.kind == "sleep.mainOverride"
                    && annotation.title == nightID
            },
            sortBy: [SortDescriptor(\.createdAt, order: .forward)]
        )
        let existing = try context.fetch(descriptor).first
        let payload = OverridePayload(
            candidateID: candidateID,
            confirmedAt: string(from: confirmedAt),
            ruleVersion: SleepRules.version
        )
        let occurredAt = wakeNoon(for: night.wakeDateKey, timeZoneIdentifier: night.timeZoneIdentifier)
        if let existing {
            existing.note = encode(payload)
            existing.occurredAt = occurredAt
            existing.rating = nil
            try context.save()
            return existing
        }
        let annotation = AnnotationEntity(
            occurredAt: occurredAt,
            kind: overrideKind,
            title: nightID,
            note: encode(payload),
            rating: nil,
            isDemo: isDemo
        )
        context.insert(annotation)
        try context.save()
        return annotation
    }

    @discardableResult
    static func saveManual(
        context: ModelContext,
        startDate: Date,
        endDate: Date,
        timeZoneIdentifier: String,
        note: String,
        isDemo: Bool
    ) throws -> AnnotationEntity {
        let payload = ManualPayload(
            end: string(from: endDate),
            timeZoneIdentifier: timeZoneIdentifier,
            note: note
        )
        let annotation = AnnotationEntity(
            occurredAt: startDate,
            kind: manualKind,
            title: "手动补记",
            note: encode(payload),
            rating: nil,
            isDemo: isDemo
        )
        context.insert(annotation)
        try context.save()
        return annotation
    }

    @discardableResult
    static func saveQuality(
        context: ModelContext,
        night: SleepNight,
        rating: Int?,
        note: String,
        isDemo: Bool
    ) throws -> AnnotationEntity {
        let occurredAt = wakeNoon(for: night.wakeDateKey, timeZoneIdentifier: night.timeZoneIdentifier)
        let descriptor = FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { annotation in
                annotation.isDemo == isDemo
                    && annotation.kind == qualityKind
                    && annotation.occurredAt == occurredAt
            }
        )
        if let existing = try context.fetch(descriptor).first {
            existing.title = "睡感自评"
            existing.note = note
            existing.rating = rating
            try context.save()
            return existing
        }
        let annotation = AnnotationEntity(
            occurredAt: occurredAt,
            kind: qualityKind,
            title: "睡感自评",
            note: note,
            rating: rating,
            isDemo: isDemo
        )
        context.insert(annotation)
        try context.save()
        return annotation
    }

    static func delete(context: ModelContext, annotationID: String, isDemo: Bool) throws {
        let descriptor = FetchDescriptor<AnnotationEntity>(
            predicate: #Predicate { annotation in
                annotation.annotationID == annotationID && annotation.isDemo == isDemo
            }
        )
        for annotation in try context.fetch(descriptor) {
            context.delete(annotation)
        }
        try context.save()
    }

    private static func wakeNoon(for wakeDateKey: String, timeZoneIdentifier: String) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? .current
        let parts = wakeDateKey.split(separator: "-").compactMap { Int($0) }
        var components = DateComponents()
        if parts.count == 3 {
            components.year = parts[0]
            components.month = parts[1]
            components.day = parts[2]
            components.hour = 12
            if let date = calendar.date(from: components) { return date }
        }
        return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()
    }
}
