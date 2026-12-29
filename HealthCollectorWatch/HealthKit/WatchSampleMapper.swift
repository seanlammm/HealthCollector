import Foundation
import HealthKit
import HealthSyncCore

/// HKSample → WatchSampleDTO。字段口径与 iPhone 端 SampleEntity 对齐；
/// 手表只做传输形态映射，不做聚合、睡眠合并或长期存储。
enum WatchSampleMapper {
    static func map(
        _ sample: HKSample,
        requirement: WatchTypeRequirement,
        units: [String: HKUnit],
        observedAt: Date
    ) -> WatchSampleDTO? {
        switch sample {
        case let quantity as HKQuantitySample:
            return mapQuantity(quantity, requirement: requirement, units: units, observedAt: observedAt)
        case let category as HKCategorySample:
            return mapCategory(category, requirement: requirement, observedAt: observedAt)
        case let workout as HKWorkout:
            return mapWorkout(workout, requirement: requirement, observedAt: observedAt)
        default:
            return nil
        }
    }

    private static func mapQuantity(
        _ sample: HKQuantitySample,
        requirement: WatchTypeRequirement,
        units: [String: HKUnit],
        observedAt: Date
    ) -> WatchSampleDTO {
        let preferredUnit = units[sample.sampleType.identifier]
        var value: Double?
        var unitString: String?
        var payloadStatus = "complete"
        var valueObject: [String: Any] = ["unitSource": "preferredUnit"]
        if let preferredUnit {
            value = sample.quantity.doubleValue(for: preferredUnit)
            unitString = preferredUnit.unitString
        } else if let fallbackUnit = Self.fallbackUnit(for: sample.sampleType.identifier) {
            // preferredUnits 冷启动时可能暂时不可用；HKQuantitySample 本身就带 quantity，
            // 用规范单位换算后仍是可信数值，标记来源避免与系统 preferred unit 混淆。
            value = sample.quantity.doubleValue(for: fallbackUnit)
            unitString = fallbackUnit.unitString
            valueObject = ["unitSource": "fallbackUnit", "unitStatus": "preferredUnitUnavailable"]
        } else {
            payloadStatus = "partial"
            valueObject = ["unitSource": "unavailable", "unitStatus": "preferredUnitUnavailable"]
        }
        let kind = requirement.aggregation == "Cumulative" ? "cumulative" : "quantity"
        return baseDTO(
            sample,
            requirement: requirement,
            valueKind: kind,
            observedAt: observedAt,
            rawValue: value,
            rawUnit: unitString,
            valueJSON: jsonString(valueObject),
            payloadStatus: payloadStatus
        )
    }

    /// preferredUnits 暂不可用时的规范单位兜底；未收录的类型返回 nil，继续按 partial 处理。
    static func fallbackUnit(for typeIdentifier: String) -> HKUnit? {
        guard let unitString = HealthKitUnitFallbacks.unitString(for: typeIdentifier) else { return nil }
        return HKUnit(from: unitString)
    }

    private static func mapCategory(
        _ sample: HKCategorySample,
        requirement: WatchTypeRequirement,
        observedAt: Date
    ) -> WatchSampleDTO {
        baseDTO(
            sample,
            requirement: requirement,
            valueKind: "category",
            observedAt: observedAt,
            categoryCode: sample.value,
            rawStringValue: categoryLabel(typeIdentifier: requirement.identifier, code: sample.value)
        )
    }

    private static func mapWorkout(
        _ workout: HKWorkout,
        requirement: WatchTypeRequirement,
        observedAt: Date
    ) -> WatchSampleDTO {
        var object: [String: Any] = [
            "activityType": String(describing: workout.workoutActivityType),
            "activityTypeRawValue": Int(workout.workoutActivityType.rawValue),
            "durationSeconds": workout.duration,
        ]
        if let energy = workout.totalEnergyBurned {
            object["totalEnergyBurned"] = energy.doubleValue(for: .kilocalorie())
            object["totalEnergyBurnedUnit"] = "kcal"
        }
        if let distance = workout.totalDistance {
            object["totalDistance"] = distance.doubleValue(for: .meter())
            object["totalDistanceUnit"] = "m"
        }
        if let events = workout.workoutEvents, !events.isEmpty {
            object["events"] = events.map { event in
                [
                    "type": String(describing: event.type),
                    "start": ISO8601DateFormatter().string(from: event.dateInterval.start),
                    "end": ISO8601DateFormatter().string(from: event.dateInterval.end),
                ]
            }
        }
        return baseDTO(
            workout,
            requirement: requirement,
            valueKind: "workout",
            observedAt: observedAt,
            valueJSON: jsonString(object)
        )
    }

    private static func baseDTO(
        _ sample: HKSample,
        requirement: WatchTypeRequirement,
        valueKind: String,
        observedAt: Date,
        rawValue: Double? = nil,
        rawUnit: String? = nil,
        categoryCode: Int? = nil,
        rawStringValue: String? = nil,
        valueJSON: String? = nil,
        payloadStatus: String = "complete"
    ) -> WatchSampleDTO {
        let sourceRevision = sample.sourceRevision
        let source = sourceRevision.source
        let os = sourceRevision.operatingSystemVersion
        return WatchSampleDTO(
            id: sample.uuid.uuidString,
            typeIdentifier: requirement.identifier,
            family: requirement.family,
            valueKind: valueKind,
            startDate: sample.startDate,
            endDate: sample.endDate,
            observedAt: observedAt,
            rawValue: rawValue,
            rawUnit: rawUnit,
            categoryCode: categoryCode,
            rawStringValue: rawStringValue,
            valueJSON: valueJSON,
            metadataJSON: metadataJSON(sample.metadata),
            sourceName: source.name,
            sourceBundleIdentifier: source.bundleIdentifier,
            sourceRevisionVersion: sourceRevision.version,
            sourceRevisionProductType: sourceRevision.productType,
            sourceRevisionOSVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            deviceName: sample.device?.name,
            deviceModel: sample.device?.model,
            deviceManufacturer: sample.device?.manufacturer,
            deviceHardwareVersion: sample.device?.hardwareVersion,
            deviceFirmwareVersion: sample.device?.firmwareVersion,
            deviceSoftwareVersion: sample.device?.softwareVersion,
            sourceTimeZoneIdentifier: sample.metadata?[HKMetadataKeyTimeZone] as? String,
            payloadStatus: payloadStatus,
            schemaVersion: HealthSyncContract.version
        )
    }

    /// 睡眠分类值的可读标签；手表只采集睡眠分析，其他分类暂不收录。
    static func categoryLabel(typeIdentifier: String, code: Int) -> String? {
        guard typeIdentifier == "HKCategoryTypeIdentifierSleepAnalysis" else { return nil }
        switch code {
        case 0: return "inBed"
        case 1: return "asleepUnspecified"
        case 2: return "awake"
        case 3: return "asleepCore"
        case 4: return "asleepDeep"
        case 5: return "asleepREM"
        default: return "sleepValue\(code)"
        }
    }

    /// HealthKit metadata 是 property-list 值，先递归转成 JSON 安全类型再序列化。
    static func metadataJSON(_ metadata: [String: Any]?) -> String? {
        guard let metadata, !metadata.isEmpty else { return nil }
        return jsonString(metadata.mapValues(jsonSafe))
    }

    private static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let date as Date:
            return ISO8601DateFormatter().string(from: date)
        case let data as Data:
            return data.base64EncodedString()
        case let number as NSNumber:
            return number
        case let string as String:
            return string
        case let array as [Any]:
            return array.map(jsonSafe)
        case let dictionary as [String: Any]:
            return dictionary.mapValues(jsonSafe)
        case is NSNull:
            return NSNull()
        default:
            return String(describing: value)
        }
    }

    private static func jsonString(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
