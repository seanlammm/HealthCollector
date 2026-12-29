import Foundation

/// HealthKit 数量类型在系统暂时不返回 preferred unit 时的规范单位兜底表。
///
/// 背景：2026-12-09 真机排查发现，App 冷启动（尤其手表被后台拉起）后的第一轮
/// `preferredUnits(for:)` 可能暂时返回空结果。若直接按「无单位」处理，整轮数量
/// 样本会被标成 partial 且拿不到数值（原始 HKQuantitySample 本身一定带 quantity，
/// 只是没拿到换算单位）。
///
/// 设计约束：
/// - 纯字符串表，不依赖 HealthKit，契约层可在任意平台测试；
/// - 只收录默认单位明确、跨 iOS/watchOS 版本稳定的类型；
/// - 表里没有的类型继续保持 partial，不猜单位，避免把错误单位写进原始值。
public enum HealthKitUnitFallbacks {
    /// runtime identifier → 该类型在 HealthKit 中的规范单位字符串。
    public static let unitStrings: [String: String] = [
        // 心率与循环
        "HKQuantityTypeIdentifierHeartRate": "count/min",
        "HKQuantityTypeIdentifierRestingHeartRate": "count/min",
        "HKQuantityTypeIdentifierHeartRateRecoveryOneMinute": "count/min",
        "HKQuantityTypeIdentifierWalkingHeartRateAverage": "count/min",
        "HKQuantityTypeIdentifierHeartRateVariabilitySDNN": "ms",
        "HKQuantityTypeIdentifierBloodPressureSystolic": "mmHg",
        "HKQuantityTypeIdentifierBloodPressureDiastolic": "mmHg",
        "HKQuantityTypeIdentifierPeripheralPerfusionIndex": "%",
        // 呼吸与体温
        "HKQuantityTypeIdentifierRespiratoryRate": "count/min",
        "HKQuantityTypeIdentifierOxygenSaturation": "%",
        "HKQuantityTypeIdentifierAppleSleepingWristTemperature": "degC",
        "HKQuantityTypeIdentifierBodyTemperature": "degC",
        "HKQuantityTypeIdentifierBasalBodyTemperature": "degC",
        "HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances": "count",
        "HKQuantityTypeIdentifierForcedVitalCapacity": "L",
        "HKQuantityTypeIdentifierForcedExpiratoryVolume1": "L",
        "HKQuantityTypeIdentifierPeakExpiratoryFlowRate": "L/min",
        "HKQuantityTypeIdentifierInhalerUsage": "count",
        // 活动与能量
        "HKQuantityTypeIdentifierActiveEnergyBurned": "kcal",
        "HKQuantityTypeIdentifierBasalEnergyBurned": "kcal",
        "HKQuantityTypeIdentifierStepCount": "count",
        "HKQuantityTypeIdentifierFlightsClimbed": "count",
        "HKQuantityTypeIdentifierNumberOfTimesFallen": "count",
        "HKQuantityTypeIdentifierAppleExerciseTime": "min",
        "HKQuantityTypeIdentifierAppleStandTime": "min",
        "HKQuantityTypeIdentifierAppleMoveTime": "min",
        "HKQuantityTypeIdentifierTimeInDaylight": "min",
        "HKQuantityTypeIdentifierVO2Max": "mL/kg*min",
        "HKQuantityTypeIdentifierUVExposure": "count",
        // 距离与移动能力
        "HKQuantityTypeIdentifierDistanceWalkingRunning": "m",
        "HKQuantityTypeIdentifierDistanceCycling": "m",
        "HKQuantityTypeIdentifierDistanceSwimming": "m",
        "HKQuantityTypeIdentifierDistanceWheelchair": "m",
        "HKQuantityTypeIdentifierSixMinuteWalkTestDistance": "m",
        "HKQuantityTypeIdentifierWalkingStepLength": "m",
        "HKQuantityTypeIdentifierWalkingSpeed": "m/s",
        "HKQuantityTypeIdentifierRunningSpeed": "m/s",
        "HKQuantityTypeIdentifierStairAscentSpeed": "m/s",
        "HKQuantityTypeIdentifierStairDescentSpeed": "m/s",
        "HKQuantityTypeIdentifierWalkingAsymmetryPercentage": "%",
        "HKQuantityTypeIdentifierWalkingDoubleSupportPercentage": "%",
        "HKQuantityTypeIdentifierAppleWalkingSteadiness": "%",
        "HKQuantityTypeIdentifierCyclingCadence": "count/min",
        "HKQuantityTypeIdentifierCyclingFunctionalThresholdPower": "count",
        // 身体成分
        "HKQuantityTypeIdentifierBodyMass": "kg",
        "HKQuantityTypeIdentifierLeanBodyMass": "kg",
        "HKQuantityTypeIdentifierHeight": "m",
        "HKQuantityTypeIdentifierBodyMassIndex": "count",
        // 血糖与用药
        "HKQuantityTypeIdentifierBloodGlucose": "mg/dL",
        "HKQuantityTypeIdentifierInsulinDelivery": "IU",
        // 营养摄入
        "HKQuantityTypeIdentifierDietaryEnergyConsumed": "kcal",
        "HKQuantityTypeIdentifierDietaryProtein": "g",
        "HKQuantityTypeIdentifierDietaryCarbohydrates": "g",
        "HKQuantityTypeIdentifierDietaryFatTotal": "g",
        "HKQuantityTypeIdentifierDietaryFiber": "g",
        "HKQuantityTypeIdentifierDietarySugar": "g",
        "HKQuantityTypeIdentifierDietaryWater": "L",
        "HKQuantityTypeIdentifierDietaryCholesterol": "mg",
        "HKQuantityTypeIdentifierDietarySodium": "mg",
        "HKQuantityTypeIdentifierDietaryPotassium": "mg",
        "HKQuantityTypeIdentifierDietaryCalcium": "mg",
        "HKQuantityTypeIdentifierDietaryIron": "mg",
        "HKQuantityTypeIdentifierDietaryVitaminC": "mg",
        "HKQuantityTypeIdentifierDietaryCaffeine": "mg",
    ]

    public static func unitString(for typeIdentifier: String) -> String? {
        unitStrings[typeIdentifier]
    }

    public static var typeIdentifiers: [String] {
        unitStrings.keys.sorted()
    }
}
