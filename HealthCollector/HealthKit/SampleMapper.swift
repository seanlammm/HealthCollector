import Foundation
import HealthKit
import HealthSyncCore
import SwiftData

struct MappedSample {
    let entity: SampleEntity
    let relations: [SampleRelationEntity]
}

@MainActor
final class SampleMapper {
    private let service: HealthKitService
    private let payloadStore: PayloadStore
    private let environmentID: String?
    private let now = Date()

    init(service: HealthKitService, payloadStore: PayloadStore, environmentID: String?) {
        self.service = service
        self.payloadStore = payloadStore
        self.environmentID = environmentID
    }

    /// 优先用系统 preferred unit；冷启动阶段系统暂不返回单位时用规范单位兜底。
    /// 兜底表未收录的类型返回 nil，调用方继续按 partial 处理。
    struct ResolvedUnit {
        let unit: HKUnit
        let source: String
    }

    static func resolveUnit(preferred: HKUnit?, identifier: String) -> ResolvedUnit? {
        if let preferred { return ResolvedUnit(unit: preferred, source: "preferredUnit") }
        if let fallback = fallbackUnit(for: identifier) { return ResolvedUnit(unit: fallback, source: "fallbackUnit") }
        return nil
    }

    static func fallbackUnit(for typeIdentifier: String) -> HKUnit? {
        guard let unitString = HealthKitUnitFallbacks.unitString(for: typeIdentifier) else { return nil }
        return HKUnit(from: unitString)
    }

    func map(
        _ sample: HKSample,
        entry: TypeRegistryEntry,
        units: [String: HKUnit],
        context: ModelContext
    ) async -> [MappedSample] {
        if let correlation = sample as? HKCorrelation {
            return mapCorrelation(correlation, entry: entry, units: units, context: context)
        }
        if let clinical = sample as? HKClinicalRecord {
            return [mapClinical(clinical, entry: entry, context: context)]
        }
        if let workout = sample as? HKWorkout {
            return [mapWorkout(workout, entry: entry, units: units)]
        }
        if #available(iOS 18.0, *), let state = sample as? HKStateOfMind {
            return [mapStateOfMind(state, entry: entry)]
        }
        if let vision = sample as? HKVisionPrescription {
            return [mapVision(vision, entry: entry)]
        }
        if #available(iOS 26.0, *), let dose = sample as? HKMedicationDoseEvent {
            return [mapMedicationDose(dose, entry: entry)]
        }
        if let audiogram = sample as? HKAudiogramSample {
            return [mapAudiogram(audiogram, entry: entry)]
        }
        if #available(iOS 18.0, *), let assessment = sample as? HKScoredAssessment {
            return [mapAssessment(assessment, entry: entry)]
        }
        if let quantity = sample as? HKQuantitySample {
            return [await mapQuantity(quantity, entry: entry, units: units, context: context)]
        }
        if let category = sample as? HKCategorySample {
            return [mapCategory(category, entry: entry)]
        }
        if let ecg = sample as? HKElectrocardiogram {
            return [await mapECG(ecg, entry: entry, context: context)]
        }
        if let heartbeat = sample as? HKHeartbeatSeriesSample {
            return [await mapHeartbeat(heartbeat, entry: entry, context: context)]
        }
        if let route = sample as? HKWorkoutRoute {
            return [await mapRoute(route, entry: entry, context: context)]
        }
        return [mapGeneric(sample, entry: entry, kind: "unknown")]
    }

    // MARK: - Generic

    private func baseEntity(
        _ sample: HKSample,
        entry: TypeRegistryEntry,
        kind: String,
        rawValue: Double? = nil,
        rawUnit: String? = nil,
        categoryCode: Int? = nil,
        categoryLabel: String? = nil,
        valueJSON: String? = nil,
        payloadStatus: PayloadStatus = .complete,
        uuid: String? = nil,
        startDate: Date? = nil,
        endDate: Date? = nil
    ) -> SampleEntity {
        let sourceRevision = sample.sourceRevision
        let source = sourceRevision.source
        let timeZone = sample.metadata?[HKMetadataKeyTimeZone] as? String
        let metadata = sample.metadata.map { JSONValue.string($0) }
        let os = sourceRevision.operatingSystemVersion
        let osString = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return SampleEntity(
            uuid: uuid ?? sample.uuid.uuidString,
            typeIdentifier: entry.identifier,
            family: entry.family,
            startDate: startDate ?? sample.startDate,
            endDate: endDate ?? sample.endDate,
            valueKind: kind,
            rawValue: rawValue,
            rawUnit: rawUnit,
            rawCategoryCode: categoryCode,
            rawStringValue: categoryLabel,
            valueJSON: valueJSON,
            sourceName: source.name,
            sourceBundleIdentifier: source.bundleIdentifier,
            sourceRevisionVersion: sourceRevision.version,
            sourceRevisionProductType: sourceRevision.productType,
            sourceRevisionOSVersion: osString,
            deviceName: sample.device?.name,
            deviceModel: sample.device?.model,
            deviceManufacturer: sample.device?.manufacturer,
            deviceHardwareVersion: sample.device?.hardwareVersion,
            deviceFirmwareVersion: sample.device?.firmwareVersion,
            deviceSoftwareVersion: sample.device?.softwareVersion,
            metadataJSON: metadata,
            sourceTimeZoneIdentifier: timeZone,
            observedAt: now,
            environmentID: environmentID,
            payloadStatus: payloadStatus.rawValue,
            isDemo: false
        )
    }

    private func mapGeneric(_ sample: HKSample, entry: TypeRegistryEntry, kind: String) -> MappedSample {
        MappedSample(entity: baseEntity(sample, entry: entry, kind: kind), relations: [])
    }

    private func mapQuantity(
        _ sample: HKQuantitySample,
        entry: TypeRegistryEntry,
        units: [String: HKUnit],
        context: ModelContext
    ) async -> MappedSample {
        let identifier = sample.sampleType.identifier
        let resolvedUnit = Self.resolveUnit(preferred: units[identifier], identifier: identifier)
        var value: Double?
        var unitString: String?
        var status = PayloadStatus.complete
        var unitJSON: [String: Any] = ["unitSource": "preferredUnit"]
        if let resolvedUnit {
            value = sample.quantity.doubleValue(for: resolvedUnit.unit)
            unitString = resolvedUnit.unit.unitString
            if resolvedUnit.source == "fallbackUnit" {
                unitJSON = ["unitSource": "fallbackUnit", "unitStatus": "preferredUnitUnavailable"]
            }
        } else {
            status = .partial
            unitJSON = ["unitSource": "unavailable", "unitStatus": "preferredUnitUnavailable"]
        }
        let kind = entry.aggregation == "Cumulative" ? "cumulative" : "quantity"
        let entity = baseEntity(
            sample,
            entry: entry,
            kind: kind,
            rawValue: value,
            rawUnit: unitString,
            valueJSON: JSONValue.string(unitJSON),
            payloadStatus: status
        )
        if sample.count > 1, let resolvedUnit {
            let seriesOK = await writeQuantitySeries(sample, entry: entry, unit: resolvedUnit.unit, context: context)
            if !seriesOK {
                status = .partial
                entity.payloadStatus = status.rawValue
                entity.payloadError = "数量序列载荷未完整写入，导出会标记 partial。"
                entity.modifiedAt = .now
            }
        }
        return MappedSample(entity: entity, relations: [])
    }

    private func writeQuantitySeries(
        _ sample: HKQuantitySample,
        entry: TypeRegistryEntry,
        unit: HKUnit,
        context: ModelContext
    ) async -> Bool {
        do {
            let points = try await service.quantitySeries(for: sample)
            let records = points.map { point -> [String: Any] in
                [
                    "date": ISO8601DateFormatter.healthCollectorWithFractional.string(from: point.date),
                    "value": point.quantity.doubleValue(for: unit),
                    "unit": unit.unitString,
                ]
            }
            let draft = PayloadDraft(
                payloadID: "quantity-series-\(sample.uuid.uuidString)",
                sampleUUID: sample.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "quantity_series",
                fileName: "\(sample.uuid.uuidString).jsonl",
                data: try JSONValue.lines(records),
                recordCount: records.count
            )
            let written = try payloadStore.write(draft, context: context)
            return written.status == PayloadStatus.complete.rawValue
        } catch {
            return false
        }
    }

    private func mapCategory(_ sample: HKCategorySample, entry: TypeRegistryEntry) -> MappedSample {
        let label = CategoryLabel.label(typeIdentifier: entry.identifier, valueClass: entry.valueClass, code: sample.value)
        let valueJSON = JSONValue.string([
            "categoryCode": sample.value,
            "categoryLabel": label,
            "valueClass": entry.valueClass ?? "",
        ])
        return MappedSample(
            entity: baseEntity(
                sample,
                entry: entry,
                kind: "category",
                categoryCode: sample.value,
                categoryLabel: label,
                valueJSON: valueJSON
            ),
            relations: []
        )
    }

    private func mapCorrelation(
        _ correlation: HKCorrelation,
        entry: TypeRegistryEntry,
        units: [String: HKUnit],
        context: ModelContext
    ) -> [MappedSample] {
        var mapped: [MappedSample] = []
        let objects = Array(correlation.objects)
        let parentJSON = JSONValue.string(["objectCount": objects.count])
        let parent = MappedSample(
            entity: baseEntity(correlation, entry: entry, kind: "correlation", valueJSON: parentJSON),
            relations: []
        )
        mapped.append(parent)
        for object in objects {
            var childMapped: [MappedSample] = []
            if let quantity = object as? HKQuantitySample {
                let childEntry = TypeRegistry.canonicalEntry(
                    forRuntimeIdentifier: quantity.sampleType.identifier
                ) ?? entry
                let identifier = quantity.sampleType.identifier
                let resolvedUnit = Self.resolveUnit(preferred: units[identifier], identifier: identifier)
                let value = resolvedUnit.map { quantity.quantity.doubleValue(for: $0.unit) }
                let valueJSON: String?
                if resolvedUnit?.source == "fallbackUnit" {
                    valueJSON = JSONValue.string(["unitSource": "fallbackUnit", "unitStatus": "preferredUnitUnavailable"])
                } else {
                    valueJSON = nil
                }
                let child = baseEntity(
                    quantity,
                    entry: childEntry,
                    kind: "quantity",
                    rawValue: value,
                    rawUnit: resolvedUnit?.unit.unitString,
                    valueJSON: valueJSON,
                    payloadStatus: resolvedUnit == nil ? .partial : .complete
                )
                childMapped = [MappedSample(entity: child, relations: [])]
            } else if let childCategory = object as? HKCategorySample {
                let childEntry = TypeRegistry.canonicalEntry(
                    forRuntimeIdentifier: childCategory.sampleType.identifier
                ) ?? entry
                childMapped = [MappedSample(
                    entity: baseEntity(
                        childCategory,
                        entry: childEntry,
                        kind: "category",
                        categoryCode: childCategory.value,
                        categoryLabel: CategoryLabel.label(
                            typeIdentifier: childCategory.sampleType.identifier,
                            valueClass: childEntry.valueClass,
                            code: childCategory.value
                        )
                    ),
                    relations: []
                )]
            }
            for child in childMapped {
                let role: String
                switch child.entity.typeIdentifier {
                case "HKQuantityTypeIdentifierBloodPressureSystolic": role = "systolic"
                case "HKQuantityTypeIdentifierBloodPressureDiastolic": role = "diastolic"
                default: role = "child"
                }
                let relation = SampleRelationEntity(
                    parentUUID: correlation.uuid.uuidString,
                    childUUID: child.entity.uuid,
                    role: role,
                    typeIdentifier: entry.identifier,
                    isDemo: false
                )
                mapped.append(MappedSample(entity: child.entity, relations: [relation]))
            }
        }
        return mapped
    }

    private func mapClinical(
        _ record: HKClinicalRecord,
        entry: TypeRegistryEntry,
        context: ModelContext
    ) -> MappedSample {
        var payloadStatus = PayloadStatus.missing
        var valueJSON: [String: Any] = [
            "displayName": record.displayName,
            "clinicalType": record.clinicalType.identifier,
        ]
        if let resource = record.fhirResource {
            let data = resource.data
            let draft = PayloadDraft(
                payloadID: "fhir-\(record.uuid.uuidString)",
                sampleUUID: record.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "fhir",
                fileName: "\(record.uuid.uuidString).json",
                data: data,
                recordCount: 1
            )
            do {
                let written = try payloadStore.write(draft, context: context)
                payloadStatus = written.status == PayloadStatus.complete.rawValue ? .complete : .failed
            } catch {
                payloadStatus = .failed
            }
            valueJSON["fhir"] = [
                "identifier": resource.identifier,
                "resourceType": "\(resource.resourceType)",
                "sourceURL": resource.sourceURL?.absoluteString ?? "",
                "byteCount": data.count,
            ]
        }
        return MappedSample(
            entity: baseEntity(
                record,
                entry: entry,
                kind: "clinical",
                valueJSON: JSONValue.string(valueJSON),
                payloadStatus: payloadStatus
            ),
            relations: []
        )
    }

    private func mapWorkout(_ workout: HKWorkout, entry: TypeRegistryEntry, units: [String: HKUnit]) -> MappedSample {
        var object: [String: Any] = [
            "activityType": String(describing: workout.workoutActivityType),
            "activityTypeRawValue": Int(workout.workoutActivityType.rawValue),
            "durationSeconds": workout.duration,
        ]
        if #available(iOS 16.0, *) {
            var activities: [[String: Any]] = []
            for activity in workout.workoutActivities {
                var activityObject: [String: Any] = [
                    "uuid": activity.uuid.uuidString,
                    "startDate": ISO8601DateFormatter.healthCollector.string(from: activity.startDate),
                    "durationSeconds": activity.duration,
                    "activityType": String(describing: activity.workoutConfiguration.activityType),
                ]
                if let end = activity.endDate {
                    activityObject["endDate"] = ISO8601DateFormatter.healthCollector.string(from: end)
                }
                if let metadata = activity.metadata {
                    activityObject["metadata"] = JSONValue.safe(metadata)
                }
                activities.append(activityObject)
            }
            object["activities"] = activities
            var statistics: [String: Any] = [:]
            for (type, statistic) in workout.allStatistics {
                guard let sum = statistic.sumQuantity() else { continue }
                if let unit = units[type.identifier] {
                    statistics[type.identifier] = [
                        "sum": sum.doubleValue(for: unit),
                        "unit": unit.unitString,
                    ]
                } else {
                    statistics[type.identifier] = [
                        "unit": "unavailable",
                        "unitStatus": "preferredUnitUnavailable",
                    ]
                }
            }
            if !statistics.isEmpty { object["statistics"] = statistics }
        }
        if let events = workout.workoutEvents {
            object["events"] = events.map { event in
                [
                    "type": String(describing: event.type),
                    "start": ISO8601DateFormatter.healthCollector.string(from: event.dateInterval.start),
                    "end": ISO8601DateFormatter.healthCollector.string(from: event.dateInterval.end),
                ]
            }
        }
        return MappedSample(
            entity: baseEntity(
                workout,
                entry: entry,
                kind: "workout",
                valueJSON: JSONValue.string(object)
            ),
            relations: []
        )
    }

    @available(iOS 18.0, *)
    private func mapStateOfMind(_ state: HKStateOfMind, entry: TypeRegistryEntry) -> MappedSample {
        let object: [String: Any] = [
            "kind": String(describing: state.kind),
            "valence": state.valence,
            "valenceClassification": String(describing: state.valenceClassification),
            "labels": state.labels.map { String(describing: $0) },
            "associations": state.associations.map { String(describing: $0) },
        ]
        return MappedSample(
            entity: baseEntity(
                state,
                entry: entry,
                kind: "stateOfMind",
                rawValue: state.valence,
                valueJSON: JSONValue.string(object)
            ),
            relations: []
        )
    }

    private func mapVision(_ vision: HKVisionPrescription, entry: TypeRegistryEntry) -> MappedSample {
        var object: [String: Any] = [
            "prescriptionType": String(describing: vision.prescriptionType),
            "dateIssued": ISO8601DateFormatter.healthCollector.string(from: vision.dateIssued),
        ]
        if let expiration = vision.expirationDate {
            object["expirationDate"] = ISO8601DateFormatter.healthCollector.string(from: expiration)
        }
        if let glasses = vision as? HKGlassesPrescription {
            object["glasses"] = [
                "rightEye": lensObject(glasses.rightEye),
                "leftEye": lensObject(glasses.leftEye),
            ]
        } else if let contacts = vision as? HKContactsPrescription {
            object["contacts"] = [
                "brand": contacts.brand,
                "rightEye": lensObject(contacts.rightEye),
                "leftEye": lensObject(contacts.leftEye),
            ]
        }
        return MappedSample(
            entity: baseEntity(
                vision,
                entry: entry,
                kind: "visionPrescription",
                valueJSON: JSONValue.string(object)
            ),
            relations: []
        )
    }

    private func lensObject(_ lens: HKLensSpecification?) -> Any {
        guard let lens else { return NSNull() }
        var object: [String: Any] = [
            "sphereDiopter": lens.sphere.doubleValue(for: HKUnit.diopter())
        ]
        if let cylinder = lens.cylinder {
            object["cylinderDiopter"] = cylinder.doubleValue(for: HKUnit.diopter())
        }
        if let axis = lens.axis {
            object["axisDegree"] = axis.doubleValue(for: HKUnit.degreeAngle())
        }
        if let addPower = lens.addPower {
            object["addPowerDiopter"] = addPower.doubleValue(for: HKUnit.diopter())
        }
        return object
    }

    @available(iOS 26.0, *)
    private func mapMedicationDose(_ dose: HKMedicationDoseEvent, entry: TypeRegistryEntry) -> MappedSample {
        var object: [String: Any] = [
            "scheduleType": String(describing: dose.scheduleType),
            "logStatus": String(describing: dose.logStatus),
            "unit": dose.unit.unitString,
            "medicationConceptDomain": dose.medicationConceptIdentifier.domain,
        ]
        if let quantity = dose.doseQuantity {
            object["doseQuantity"] = quantity
        }
        if let scheduled = dose.scheduledDoseQuantity {
            object["scheduledDoseQuantity"] = scheduled
        }
        if let scheduledDate = dose.scheduledDate {
            object["scheduledDate"] = ISO8601DateFormatter.healthCollector.string(from: scheduledDate)
        }
        return MappedSample(
            entity: baseEntity(
                dose,
                entry: entry,
                kind: "medicationDose",
                valueJSON: JSONValue.string(object)
            ),
            relations: []
        )
    }

    private func mapAudiogram(_ audiogram: HKAudiogramSample, entry: TypeRegistryEntry) -> MappedSample {
        var points: [[String: Any]] = []
        for point in audiogram.sensitivityPoints {
            var object: [String: Any] = [
                "frequencyHz": point.frequency.doubleValue(for: HKUnit.hertz()),
            ]
            if #available(iOS 18.1, *) {
                object["tests"] = point.tests.map { test in
                    var testObject: [String: Any] = [
                        "side": String(describing: test.side),
                        "conductionType": String(describing: test.type),
                        "masked": test.masked,
                        "sensitivityDB": test.sensitivity.doubleValue(for: HKUnit.decibelHearingLevel()),
                    ]
                    if let range = test.clampingRange {
                        if let lower = range.lowerBound {
                            testObject["clampLowerDB"] = lower.doubleValue(for: HKUnit.decibelHearingLevel())
                        }
                        if let upper = range.upperBound {
                            testObject["clampUpperDB"] = upper.doubleValue(for: HKUnit.decibelHearingLevel())
                        }
                    }
                    return testObject
                }
            } else {
                if let left = point.leftEarSensitivity {
                    object["leftEarDB"] = left.doubleValue(for: HKUnit.decibelHearingLevel())
                }
                if let right = point.rightEarSensitivity {
                    object["rightEarDB"] = right.doubleValue(for: HKUnit.decibelHearingLevel())
                }
            }
            points.append(object)
        }
        return MappedSample(
            entity: baseEntity(
                audiogram,
                entry: entry,
                kind: "audiogram",
                valueJSON: JSONValue.string(["sensitivityPoints": points])
            ),
            relations: []
        )
    }

    @available(iOS 18.0, *)
    private func mapAssessment(_ assessment: HKScoredAssessment, entry: TypeRegistryEntry) -> MappedSample {
        var object: [String: Any] = [
            "score": assessment.score,
            "instrument": entry.identifier,
        ]
        if let gad7 = assessment as? HKGAD7Assessment {
            object["answers"] = gad7.answers.map { String(describing: $0) }
            object["risk"] = String(describing: gad7.risk)
        } else if let phq9 = assessment as? HKPHQ9Assessment {
            object["answers"] = phq9.answers.map { String(describing: $0) }
            object["risk"] = String(describing: phq9.risk)
        }
        return MappedSample(
            entity: baseEntity(
                assessment,
                entry: entry,
                kind: "assessment",
                rawValue: Double(assessment.score),
                valueJSON: JSONValue.string(object)
            ),
            relations: []
        )
    }

    private func mapECG(
        _ ecg: HKElectrocardiogram,
        entry: TypeRegistryEntry,
        context: ModelContext
    ) async -> MappedSample {
        var status = PayloadStatus.failed
        var voltageCount = 0
        let incoming = StoragePaths.payloadsDirectory.appendingPathComponent(".incoming", isDirectory: true)
        let tempURL = incoming.appendingPathComponent("ecg-\(ecg.uuid.uuidString)-\(UUID().uuidString).part")
        var writer: JSONLWriter?
        do {
            let stream = try JSONLWriter(url: tempURL)
            writer = stream
            try stream.append([
                "kind": "metadata",
                "classification": String(describing: ecg.classification),
                "symptomsStatus": String(describing: ecg.symptomsStatus),
                "numberOfVoltageMeasurements": ecg.numberOfVoltageMeasurements,
                "samplingFrequencyHz": ecg.samplingFrequency?.doubleValue(for: HKUnit.hertz()) ?? NSNull(),
                "averageHeartRateBPM": ecg.averageHeartRate?.doubleValue(for: HKUnit.count().unitDivided(by: .minute())) ?? NSNull(),
            ])
            voltageCount = try await service.enumerateECG(ecg) { record in
                try stream.append(record)
            }
            try stream.close()
            let registered = try payloadStore.registerExistingFile(
                payloadID: "ecg-\(ecg.uuid.uuidString)",
                sampleUUID: ecg.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "ecg",
                fileName: "\(ecg.uuid.uuidString).jsonl",
                sourceURL: tempURL,
                recordCount: voltageCount,
                context: context
            )
            status = registered.status == PayloadStatus.complete.rawValue ? .complete : .failed
        } catch {
            try? writer?.close()
            try? FileManager.default.removeItem(at: tempURL)
            payloadStore.recordFailure(
                payloadID: "ecg-\(ecg.uuid.uuidString)",
                sampleUUID: ecg.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "ecg",
                relativePath: "ecg/\(ecg.uuid.uuidString).jsonl",
                errorMessage: error.localizedDescription,
                context: context
            )
            status = .failed
        }
        let summary: [String: Any] = [
            "classification": String(describing: ecg.classification),
            "symptomsStatus": String(describing: ecg.symptomsStatus),
            "numberOfVoltageMeasurements": ecg.numberOfVoltageMeasurements,
            "voltageRecordsStored": voltageCount,
        ]
        return MappedSample(
            entity: baseEntity(
                ecg,
                entry: entry,
                kind: "ecg",
                valueJSON: JSONValue.string(summary),
                payloadStatus: status
            ),
            relations: []
        )
    }

    private func mapHeartbeat(
        _ heartbeat: HKHeartbeatSeriesSample,
        entry: TypeRegistryEntry,
        context: ModelContext
    ) async -> MappedSample {
        var status = PayloadStatus.failed
        var count = 0
        let incoming = StoragePaths.payloadsDirectory.appendingPathComponent(".incoming", isDirectory: true)
        let tempURL = incoming.appendingPathComponent("heartbeat-\(heartbeat.uuid.uuidString)-\(UUID().uuidString).part")
        var writer: JSONLWriter?
        do {
            let stream = try JSONLWriter(url: tempURL)
            writer = stream
            count = try await service.enumerateHeartbeats(heartbeat) { record in
                try stream.append(record)
            }
            try stream.close()
            let registered = try payloadStore.registerExistingFile(
                payloadID: "heartbeat-\(heartbeat.uuid.uuidString)",
                sampleUUID: heartbeat.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "heartbeat_series",
                fileName: "\(heartbeat.uuid.uuidString).jsonl",
                sourceURL: tempURL,
                recordCount: count,
                context: context
            )
            status = registered.status == PayloadStatus.complete.rawValue ? .complete : .failed
        } catch {
            try? writer?.close()
            try? FileManager.default.removeItem(at: tempURL)
            payloadStore.recordFailure(
                payloadID: "heartbeat-\(heartbeat.uuid.uuidString)",
                sampleUUID: heartbeat.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "heartbeat_series",
                relativePath: "heartbeat_series/\(heartbeat.uuid.uuidString).jsonl",
                errorMessage: error.localizedDescription,
                context: context
            )
            status = .failed
        }
        return MappedSample(
            entity: baseEntity(
                heartbeat,
                entry: entry,
                kind: "heartbeatSeries",
                valueJSON: JSONValue.string(["heartbeatCount": count]),
                payloadStatus: status
            ),
            relations: []
        )
    }

    private func mapRoute(
        _ route: HKWorkoutRoute,
        entry: TypeRegistryEntry,
        context: ModelContext
    ) async -> MappedSample {
        var status = PayloadStatus.failed
        var count = 0
        let incoming = StoragePaths.payloadsDirectory.appendingPathComponent(".incoming", isDirectory: true)
        let tempURL = incoming.appendingPathComponent("route-\(route.uuid.uuidString)-\(UUID().uuidString).part")
        var writer: JSONLWriter?
        do {
            let stream = try JSONLWriter(url: tempURL)
            writer = stream
            count = try await service.enumerateRoute(route) { record in
                try stream.append(record)
            }
            try stream.close()
            let registered = try payloadStore.registerExistingFile(
                payloadID: "route-\(route.uuid.uuidString)",
                sampleUUID: route.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "workout_route",
                fileName: "\(route.uuid.uuidString).jsonl",
                sourceURL: tempURL,
                recordCount: count,
                context: context
            )
            status = registered.status == PayloadStatus.complete.rawValue ? .complete : .failed
        } catch {
            try? writer?.close()
            try? FileManager.default.removeItem(at: tempURL)
            payloadStore.recordFailure(
                payloadID: "route-\(route.uuid.uuidString)",
                sampleUUID: route.uuid.uuidString,
                ownerKey: entry.identifier,
                kind: "workout_route",
                relativePath: "workout_route/\(route.uuid.uuidString).jsonl",
                errorMessage: error.localizedDescription,
                context: context
            )
            status = .failed
        }
        return MappedSample(
            entity: baseEntity(
                route,
                entry: entry,
                kind: "workoutRoute",
                valueJSON: JSONValue.string(["locationPointCount": count]),
                payloadStatus: status
            ),
            relations: []
        )
    }

}

enum CategoryLabel {
    static func label(typeIdentifier: String, valueClass: String?, code: Int) -> String {
        switch valueClass {
        case "HKCategoryValueSleepAnalysis":
            switch code {
            case 0: return "在床"
            case 1: return "睡眠（未分期）"
            case 2: return "清醒"
            case 3: return "核心睡眠"
            case 4: return "深度睡眠"
            case 5: return "REM 睡眠"
            default: return "睡眠编码 \(code)"
            }
        case "HKCategoryValueAppleStandHour":
            switch code {
            case 0: return "已站立"
            case 1: return "未站立"
            default: return "站立编码 \(code)"
            }
        case "HKCategoryValueSeverity":
            switch code {
            case 0: return "未指定"
            case 1: return "轻度"
            case 2: return "中度"
            case 3: return "重度"
            default: return "严重程度编码 \(code)"
            }
        case "HKCategoryValuePresence":
            switch code {
            case 0: return "未指定"
            case 1: return "出现"
            case 2: return "未出现"
            default: return "出现状态编码 \(code)"
            }
        case "HKCategoryValueMenstrualFlow":
            switch code {
            case 1: return "未指定"
            case 2: return "少量"
            case 3: return "中等"
            case 4: return "大量"
            case 5: return "无"
            default: return "经量编码 \(code)"
            }
        case "HKCategoryValueCervicalMucusQuality":
            switch code {
            case 1: return "干燥"
            case 2: return "粘稠"
            case 3: return "乳霜状"
            case 4: return "水样"
            case 5: return "蛋清状"
            default: return "宫颈黏液编码 \(code)"
            }
        case "HKCategoryValueOvulationTestResult":
            switch code {
            case 1: return "阴性"
            case 2: return "黄体生成素上升"
            case 3: return "阳性"
            case 4: return "不确定"
            default: return "排卵测试编码 \(code)"
            }
        case "HKCategoryValuePregnancyTestResult":
            switch code {
            case 1: return "阴性"
            case 2: return "阳性"
            case 3: return "不确定"
            default: return "妊娠测试编码 \(code)"
            }
        case "HKCategoryValueProgesteroneTestResult":
            switch code {
            case 1: return "阴性"
            case 2: return "阳性"
            case 3: return "不确定"
            default: return "孕酮测试编码 \(code)"
            }
        case "HKCategoryValueContraceptive":
            return "避孕方式编码 \(code)"
        case "HKCategoryValueEnvironmentalAudioExposureEvent",
             "HKCategoryValueHeadphoneAudioExposureEvent":
            return "声音暴露事件编码 \(code)"
        default:
            if typeIdentifier == "HKCategoryTypeIdentifierSleepAnalysis" {
                return "睡眠编码 \(code)"
            }
            return "分类编码 \(code)"
        }
    }
}
