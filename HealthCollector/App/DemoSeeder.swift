import Foundation
import SwiftData

/// 演示数据只写入内存 SwiftData 容器与临时目录。它不会调用 HealthKit，
/// 不会写系统健康库，也不会出现在真实模式导出中。
enum DemoSeeder {
    static let environmentID = "demo-environment"

    static func seedIfNeeded(_ context: ModelContext) {
        let descriptor = FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.isDemo == true })
        if (try? context.fetchCount(descriptor)) ?? 0 > 0 { return }
        seed(context)
    }

    private static func seed(_ context: ModelContext) {
        let now = Date()
        let calendar = Calendar(identifier: .gregorian)
        let environment = CollectionEnvironmentEntity(
            environmentID: environmentID,
            iphoneModel: "iPhone（演示）",
            iosVersion: "演示环境",
            watchModel: "Apple Watch（演示）",
            watchOSVersion: "演示环境",
            region: "演示",
            notes: "仅用于界面和导出格式演示的合成数据。",
            isUserEntered: true,
            isDemo: true
        )
        context.insert(environment)

        // 这里只需要标识符；旧的字典字面量会把循环元素推断成 (key:value:)，
        // 不能再嵌套解构成 (identifier, family, _)。显式数组避免该类型错误。
        let identifiers = [
            "HKQuantityTypeIdentifierHeartRate",
            "HKQuantityTypeIdentifierRestingHeartRate",
            "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "HKQuantityTypeIdentifierStepCount",
            "HKQuantityTypeIdentifierActiveEnergyBurned",
            "HKQuantityTypeIdentifierOxygenSaturation",
            "HKCategoryTypeIdentifierSleepAnalysis",
            "HKCorrelationTypeIdentifierBloodPressure",
            "HKScoredAssessmentTypeIdentifierGAD7",
            "HKDataTypeIdentifierStateOfMind",
            "HKWorkoutTypeIdentifier",
            "special.electrocardiogram",
            "HKCharacteristicTypeIdentifierBiologicalSex",
        ]
        for identifier in identifiers {
            let state = TypeStateEntity(identifier: identifier, isDemo: true, enabled: true)
            state.authorizationRequested = true
            state.authorizationRequestedAt = now
            state.lastAuthorizationResult = "demo"
            state.lastSuccessAt = now
            state.lastAttemptAt = now
            state.checkpointStatus = "complete"
            state.fetchedCount = 0
            state.storedCount = 0
            context.insert(state)
        }

        // 用完整的历史自然日生成合成数据，避免“今天尚未到来的小时”产生未来样本；
        // 这样“全部”时间窗口仍能读到完整的 168 条心率，台账最新时间也不会晚于 now。
        let todayStart = calendar.startOfDay(for: now)
        for day in 0..<14 {
            let dayStart = calendar.date(byAdding: .day, value: -(day + 1), to: todayStart) ?? todayStart
            for hour in stride(from: 0, through: 22, by: 2) {
                guard let date = calendar.date(byAdding: .hour, value: hour, to: dayStart) else { continue }
                let value = 58.0 + Double((day * 7 + hour) % 24) + Double((day + hour) % 5) * 1.7
                insertSample(
                    context,
                    uuid: "demo-hr-\(day)-\(hour)",
                    type: "HKQuantityTypeIdentifierHeartRate",
                    family: "quantity",
                    start: date,
                    end: date,
                    value: value,
                    unit: "次/分",
                    kind: "quantity",
                    environmentID: environmentID
                )
            }

            let resting = 58.0 + Double(day % 4)
            insertSample(
                context,
                uuid: "demo-resting-\(day)",
                type: "HKQuantityTypeIdentifierRestingHeartRate",
                family: "quantity",
                start: dayStart.addingTimeInterval(7 * 3600),
                end: dayStart.addingTimeInterval(7 * 3600),
                value: resting,
                unit: "次/分",
                kind: "quantity",
                environmentID: environmentID
            )
            insertSample(
                context,
                uuid: "demo-sdnn-\(day)",
                type: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
                family: "quantity",
                start: dayStart.addingTimeInterval(7.2 * 3600),
                end: dayStart.addingTimeInterval(7.2 * 3600),
                value: 32.0 + Double((day * 3) % 19),
                unit: "毫秒",
                kind: "quantity",
                environmentID: environmentID
            )
            insertSample(
                context,
                uuid: "demo-steps-\(day)",
                type: "HKQuantityTypeIdentifierStepCount",
                family: "quantity",
                start: dayStart,
                end: dayStart.addingTimeInterval(86_399),
                value: Double(3200 + (day * 791) % 8000),
                unit: "步",
                kind: "cumulative",
                environmentID: environmentID
            )
            insertSample(
                context,
                uuid: "demo-energy-\(day)",
                type: "HKQuantityTypeIdentifierActiveEnergyBurned",
                family: "quantity",
                start: dayStart,
                end: dayStart.addingTimeInterval(86_399),
                value: Double(220 + (day * 37) % 320),
                unit: "千卡",
                kind: "cumulative",
                environmentID: environmentID
            )
            insertSample(
                context,
                uuid: "demo-oxygen-\(day)",
                type: "HKQuantityTypeIdentifierOxygenSaturation",
                family: "quantity",
                start: dayStart.addingTimeInterval(8 * 3600),
                end: dayStart.addingTimeInterval(8 * 3600),
                value: 0.96 + Double(day % 3) * 0.008,
                unit: "%",
                kind: "quantity",
                environmentID: environmentID
            )

            // 一段连续、跨午夜的 Apple Watch 演示夜：22:50 上床，23:00 入睡，
            // 07:00 醒来，07:10 离床。所有阶段首尾相接，方便在演示模式验证
            // 主睡眠选择、分期条、10 分钟清醒段和“卧床不加总”的口径。
            let sleepSegments: [(code: String, startHour: Double, durationHours: Double)] = [
                ("inBed", 22.0 + 50.0 / 60.0, 8.0 + 20.0 / 60.0),
                ("asleepCore", 23.0, 2.0),
                ("asleepDeep", 25.0, 1.0),
                ("asleepCore", 26.0, 1.5),
                ("asleepREM", 27.5, 1.0),
                ("awake", 28.5, 10.0 / 60.0),
                ("asleepCore", 28.0 + 40.0 / 60.0, 1.0 + 20.0 / 60.0),
                ("asleepREM", 30.0, 1.0),
            ]
            let demoSleepSource = (
                name: "Apple Watch",
                bundle: "com.apple.Health",
                productType: "Watch7,1",
                deviceName: "Apple Watch（演示）",
                deviceModel: "Watch7,1"
            )
            // 午夜到 07:10 之间，按 22:50–07:10 原刻度生成的最新一夜会落在未来，被
            // SleepAnalyzer 的 futureData 规则排除，最近夜晚便成“无效”。此时把这一夜
            // 压缩到边界 now 之前（阶段仍首尾相接），07:10 之后仍使用原刻度。
            // 这样无论几点启动演示，14 夜窗口和最近夜晚的完整分期都有确定结果。
            let sleepStartHour = 22.0 + 50.0 / 60.0
            let sleepStart = dayStart.addingTimeInterval(sleepStartHour * 3600)
            let sleepScheduledEnd = dayStart.addingTimeInterval((31.0 + 10.0 / 60.0) * 3600)
            let sleepScale = sleepScheduledEnd > now
                ? max(0.05, now.timeIntervalSince(sleepStart) / sleepScheduledEnd.timeIntervalSince(sleepStart))
                : 1
            for (index, segment) in sleepSegments.enumerated() {
                let start = sleepStart.addingTimeInterval((segment.startHour - sleepStartHour) * 3600 * sleepScale)
                insertSample(
                    context,
                    uuid: "demo-sleep-\(day)-\(index)-\(segment.code)",
                    type: "HKCategoryTypeIdentifierSleepAnalysis",
                    family: "category",
                    start: start,
                    end: start.addingTimeInterval(segment.durationHours * 3600 * sleepScale),
                    value: nil,
                    unit: nil,
                    kind: "category",
                    categoryCode: sleepCode(segment.code),
                    categoryLabel: sleepLabel(segment.code),
                    sourceName: demoSleepSource.name,
                    sourceBundleIdentifier: demoSleepSource.bundle,
                    sourceRevisionProductType: demoSleepSource.productType,
                    deviceName: demoSleepSource.deviceName,
                    deviceModel: demoSleepSource.deviceModel,
                    environmentID: environmentID
                )
            }
        }

        // 血压组合：父记录 + 收缩压/舒张压子样本，演示关系与去重。
        for day in 0..<5 {
            let start = (calendar.date(byAdding: .day, value: -(day + 1), to: todayStart) ?? todayStart)
                .addingTimeInterval(9 * 3600)
            let parentUUID = "demo-bp-parent-\(day)"
            insertSample(
                context,
                uuid: parentUUID,
                type: "HKCorrelationTypeIdentifierBloodPressure",
                family: "correlation",
                start: start,
                end: start,
                value: nil,
                unit: nil,
                kind: "correlation",
                environmentID: environmentID
            )
            let systolicUUID = "demo-bp-sys-\(day)"
            let diastolicUUID = "demo-bp-dia-\(day)"
            insertSample(
                context, uuid: systolicUUID,
                type: "HKQuantityTypeIdentifierBloodPressureSystolic",
                family: "quantity", start: start, end: start,
                value: Double(112 + day * 2), unit: "毫米汞柱", kind: "quantity",
                environmentID: environmentID
            )
            insertSample(
                context, uuid: diastolicUUID,
                type: "HKQuantityTypeIdentifierBloodPressureDiastolic",
                family: "quantity", start: start, end: start,
                value: Double(72 + day), unit: "毫米汞柱", kind: "quantity",
                environmentID: environmentID
            )
            for (child, role) in [(systolicUUID, "systolic"), (diastolicUUID, "diastolic")] {
                context.insert(
                    SampleRelationEntity(
                        parentUUID: parentUUID,
                        childUUID: child,
                        role: role,
                        typeIdentifier: "HKCorrelationTypeIdentifierBloodPressure",
                        isDemo: true
                    )
                )
            }
        }

        let assessmentDate = calendar.startOfDay(for: now.addingTimeInterval(-2 * 86_400))
        let assessmentJSON = """
        {"totalScore":7,"risk":"轻度","answers":[1,1,2,1,1,1,0],"instrument":"GAD-7"}
        """
        insertSample(
            context,
            uuid: "demo-gad7-1",
            type: "HKScoredAssessmentTypeIdentifierGAD7",
            family: "scoredAssessment",
            start: assessmentDate,
            end: assessmentDate,
            value: 7,
            unit: nil,
            kind: "assessment",
            valueJSON: assessmentJSON,
            environmentID: environmentID
        )

        let stateJSON = """
        {"kind":"daily","valence":0.6,"labels":["calm"],"associations":["work"]}
        """
        insertSample(
            context,
            uuid: "demo-mood-1",
            type: "HKDataTypeIdentifierStateOfMind",
            family: "special",
            start: now.addingTimeInterval(-3600 * 5),
            end: now.addingTimeInterval(-3600 * 5),
            value: 0.6,
            unit: nil,
            kind: "stateOfMind",
            valueJSON: stateJSON,
            environmentID: environmentID
        )

        let workoutStart = calendar.startOfDay(for: now.addingTimeInterval(-86_400)).addingTimeInterval(18 * 3600)
        let workoutPayload = """
        {"activityType":"running","durationSeconds":2400,"energyKcal":280,"distanceMeters":4200,"activities":[{"start":"\(iso(workoutStart))","duration":2400}]}
        """
        insertSample(
            context,
            uuid: "demo-workout-1",
            type: "HKWorkoutTypeIdentifier",
            family: "special",
            start: workoutStart,
            end: workoutStart.addingTimeInterval(2400),
            value: nil,
            unit: nil,
            kind: "workout",
            valueJSON: workoutPayload,
            environmentID: environmentID
        )

        for (type, display, json) in [
            ("HKCharacteristicTypeIdentifierBiologicalSex", "女性", "{\"biologicalSex\":\"female\"}"),
            ("HKCharacteristicTypeIdentifierBloodType", "A 型", "{\"bloodType\":\"A\"}"),
            ("HKCharacteristicTypeIdentifierDateOfBirth", "1990-01-01", "{\"dateOfBirth\":\"1990-01-01\"}"),
        ] {
            context.insert(
                CharacteristicSnapshotEntity(
                    typeIdentifier: type,
                    observedAt: now,
                    valueJSON: json,
                    displayValue: display,
                    isDemo: true
                )
            )
        }

        for (index, rating) in [2, 4, 5].enumerated() {
            context.insert(
                AnnotationEntity(
                    annotationID: "demo-annotation-\(index)",
                    occurredAt: now.addingTimeInterval(-Double(index + 1) * 86_400),
                    kind: index == 1 ? "stress" : "sleepiness",
                    title: index == 1 ? "压力自评" : "困倦自评",
                    note: "演示标注，不代表任何自动评分。",
                    rating: rating,
                    isDemo: true
                )
            )
        }

        let demoPayload = """
        {"voltageMeasurements":[{"t":0.0,"mV":0.12},{"t":0.004,"mV":0.18},{"t":0.008,"mV":0.06}],"samplingFrequencyHz":250,"classification":"sinusRhythm","averageHeartRateBPM":62}
        """
        writeDemoPayload(name: "ecg-demo.json", contents: demoPayload)
        context.insert(
            SpecialPayloadEntity(
                payloadID: "demo-payload-ecg",
                sampleUUID: "demo-ecg-1",
                ownerKey: "special.electrocardiogram",
                kind: "ecg",
                relativePath: "ecg-demo.json",
                byteCount: demoPayload.utf8.count,
                sha256: Hashing.sha256Hex(Data(demoPayload.utf8)),
                recordCount: 3,
                status: PayloadStatus.complete.rawValue,
                isDemo: true
            )
        )

        let demoSamples = (try? context.fetch(
            FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.isDemo == true })
        )) ?? []

        // 台账计数来自实际插入的合成样本/快照，而不是初始化时的 0。
        // 仅演示模式执行；真实采集仍由 CollectionCoordinator 按实际读取结果累加。
        var totals: [String: (count: Int, latest: Date)] = [:]
        for sample in demoSamples {
            let latest = max(sample.startDate, sample.endDate)
            let previous = totals[sample.typeIdentifier]
            totals[sample.typeIdentifier] = (
                (previous?.count ?? 0) + 1,
                max(previous?.latest ?? latest, latest)
            )
        }
        let demoSnapshots = (try? context.fetch(
            FetchDescriptor<CharacteristicSnapshotEntity>(predicate: #Predicate { $0.isDemo == true })
        )) ?? []
        for snapshot in demoSnapshots {
            let previous = totals[snapshot.typeIdentifier]
            totals[snapshot.typeIdentifier] = (
                (previous?.count ?? 0) + 1,
                max(previous?.latest ?? snapshot.observedAt, snapshot.observedAt)
            )
        }

        let demoStates = (try? context.fetch(
            FetchDescriptor<TypeStateEntity>(predicate: #Predicate { $0.isDemo == true })
        )) ?? []
        let demoPayloads = (try? context.fetch(
            FetchDescriptor<SpecialPayloadEntity>(predicate: #Predicate { $0.isDemo == true })
        )) ?? []
        for state in demoStates {
            if let total = totals[state.identifier] {
                state.fetchedCount = total.count
                state.storedCount = total.count
                state.lastSampleDate = total.latest
            }
            if let payload = demoPayloads.first(where: { $0.ownerKey == state.identifier }) {
                state.payloadStatus = payload.status
            }
        }

        try? SampleSourceCatalog.upsert(samples: demoSamples, context: context)
        try? context.save()
    }

    private static func insertSample(
        _ context: ModelContext,
        uuid: String,
        type: String,
        family: String,
        start: Date,
        end: Date,
        value: Double?,
        unit: String?,
        kind: String,
        categoryCode: Int? = nil,
        categoryLabel: String? = nil,
        valueJSON: String? = nil,
        sourceName: String = "演示数据",
        sourceBundleIdentifier: String = "com.example.HealthCollector.demo",
        sourceRevisionProductType: String? = nil,
        deviceName: String = "演示设备",
        deviceModel: String = "Synthetic",
        environmentID: String
    ) {
        let sample = SampleEntity(
            uuid: uuid,
            typeIdentifier: type,
            family: family,
            startDate: start,
            endDate: end,
            valueKind: kind,
            rawValue: value,
            rawUnit: unit,
            rawCategoryCode: categoryCode,
            rawStringValue: categoryLabel,
            valueJSON: valueJSON,
            sourceName: sourceName,
            sourceBundleIdentifier: sourceBundleIdentifier,
            sourceRevisionProductType: sourceRevisionProductType,
            deviceName: deviceName,
            deviceModel: deviceModel,
            metadataJSON: "{\"demo\":true}",
            sourceTimeZoneIdentifier: TimeZone.current.identifier,
            environmentID: environmentID,
            isDemo: true
        )
        context.insert(sample)
    }

    private static func sleepCode(_ name: String) -> Int {
        switch name {
        case "inBed": return 0
        case "asleepUnspecified": return 1
        case "awake": return 2
        case "asleepCore": return 3
        case "asleepDeep": return 4
        case "asleepREM": return 5
        default: return 1
        }
    }

    private static func sleepLabel(_ name: String) -> String {
        switch name {
        case "inBed": return "在床"
        case "asleepUnspecified": return "睡眠（未分期）"
        case "awake": return "清醒"
        case "asleepCore": return "核心睡眠"
        case "asleepDeep": return "深度睡眠"
        case "asleepREM": return "REM 睡眠"
        default: return "未知"
        }
    }

    private static func iso(_ date: Date) -> String {
        ISO8601DateFormatter.healthCollector.string(from: date)
    }

    private static func writeDemoPayload(name: String, contents: String) {
        let directory = StoragePaths.demoPayloadsDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? contents.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}
