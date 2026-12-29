# HealthKit 类型清单（全量注册表与默认采集范围）

> 本文件由脚本生成，不要手工编辑。
> 生成命令：`python3 scripts/generate_type_inventory.py`
> 一致性校验：`python3 scripts/generate_type_inventory.py --check`（CI/提交前使用）

- 注册表版本：`1.0.0+sdk27.2`（SDK 27.2）
- 注册表条目：225 项；默认采集范围：11 项（集合版本 2）
- 数据来源：`HealthCollector/Resources/TypeRegistry.json`、`HealthCollector/Resources/DefaultTypeSelection.json`

## 一、默认采集的 11 类

当前 iPhone 与 watchOS 默认只申请/采集以下 11 类（集合版本 2）；其余类型保留历史样本，但默认不新增采集。

| 序号 | 中文名 | key | 家族 |
| ---: | --- | --- | --- |
| 1 | 心率 | `HKQuantityTypeIdentifierHeartRate` | 数值指标 |
| 2 | 静息心率 | `HKQuantityTypeIdentifierRestingHeartRate` | 数值指标 |
| 3 | 心率变异性 SDNN | `HKQuantityTypeIdentifierHeartRateVariabilitySDNN` | 数值指标 |
| 4 | 心率变异性 RMSSD | `HKQuantityTypeIdentifierHeartRateVariabilityRMSSD` | 数值指标 |
| 5 | 训练 | `special.workout` | 特殊对象 |
| 6 | 活动能量消耗 | `HKQuantityTypeIdentifierActiveEnergyBurned` | 数值指标 |
| 7 | 步数 | `HKQuantityTypeIdentifierStepCount` | 数值指标 |
| 8 | 睡眠状态区间及分期 | `HKCategoryTypeIdentifierSleepAnalysis` | 分类、症状与事件 |
| 9 | 呼吸频率 | `HKQuantityTypeIdentifierRespiratoryRate` | 数值指标 |
| 10 | 睡眠腕温 | `HKQuantityTypeIdentifierAppleSleepingWristTemperature` | 数值指标 |
| 11 | 血氧饱和度 | `HKQuantityTypeIdentifierOxygenSaturation` | 数值指标 |

## 二、如何调整读取类别

1. **App 内逐项调整（最快，立即生效）**：类型目录 → 选中类型 → 打开/关闭“启用”。只有已启用的类型会进入下一次授权请求、observer 注册与采集；关闭不会删除已采集的历史样本。
2. **调整默认集合（影响新安装与旧库升级）**：修改 `HealthCollector/Resources/DefaultTypeSelection.json` 的 `keys`，并把 `version` 加 1；重跑本脚本更新文档；重新构建。旧库启动时检测到版本提升会按 `CollectionCoordinator` 的迁移规则升级：v1→v2 只补开新增的 HRV RMSSD 并保留此前手动启停；新库或更早旧库按当前集合重设一次，之后仍尊重用户手动启停。
3. **临时放开普通组（慎用）**：总览/类型目录/设置里的“启用普通组”需要二次确认，会启用全部普通类型（约 200 项），下一次“请求读取权限”会向系统申请这些类型的读取授权。临床、凭证、附件仍需单独启用。

说明：

- 本清单是注册表全量，不代表都会采集；“默认启用”列只标出当前默认集合。
- `watchOS 禁止` 为“是”的类型不会在手表端申请（手表端只申请手表可用子集）。
- 导出包 `samples/` 只包含实际采集到的类型；`type_catalog.json` 仍登记完整注册表。

## 三、全量类型清单（按家族分组）

### 数值指标（121 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | NikeFuel 活动点数 | `HKQuantityTypeIdentifierNikeFuel` | `HKQuantityTypeIdentifierNikeFuel` | Fitness | 8.0 | 2.0 | 否 | 已实现 |  |
| 2 | 一分钟心率恢复 | `HKQuantityTypeIdentifierHeartRateRecoveryOneMinute` | `HKQuantityTypeIdentifierHeartRateRecoveryOneMinute` | Heart | 16.0 | 9.0 | 否 | 已实现 |  |
| 3 | 上楼速度 | `HKQuantityTypeIdentifierStairAscentSpeed` | `HKQuantityTypeIdentifierStairAscentSpeed` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 4 | 下楼速度 | `HKQuantityTypeIdentifierStairDescentSpeed` | `HKQuantityTypeIdentifierStairDescentSpeed` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 5 | 估算训练用力评分 | `HKQuantityTypeIdentifierEstimatedWorkoutEffortScore` | `HKQuantityTypeIdentifierEstimatedWorkoutEffortScore` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 6 | 体温 | `HKQuantityTypeIdentifierBodyTemperature` | `HKQuantityTypeIdentifierBodyTemperature` | Vital Signs | 8.0 | 2.0 | 否 | 已实现 |  |
| 7 | 体脂率 | `HKQuantityTypeIdentifierBodyFatPercentage` | `HKQuantityTypeIdentifierBodyFatPercentage` | Body Measurements | 8.0 | 2.0 | 否 | 已实现 |  |
| 8 | 体重 | `HKQuantityTypeIdentifierBodyMass` | `HKQuantityTypeIdentifierBodyMass` | Body Measurements | 8.0 | 2.0 | 否 | 已实现 |  |
| 9 | 全身活动时间 | `HKQuantityTypeIdentifierAppleMoveTime` | `HKQuantityTypeIdentifierAppleMoveTime` | Fitness | 14.5 | 7.4 | 否 | 已实现 |  |
| 10 | 六分钟步行测试距离 | `HKQuantityTypeIdentifierSixMinuteWalkTestDistance` | `HKQuantityTypeIdentifierSixMinuteWalkTestDistance` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 11 | 划船距离 | `HKQuantityTypeIdentifierDistanceRowing` | `HKQuantityTypeIdentifierDistanceRowing` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 12 | 划船速度 | `HKQuantityTypeIdentifierRowingSpeed` | `HKQuantityTypeIdentifierRowingSpeed` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 13 | 单不饱和脂肪摄入量 | `HKQuantityTypeIdentifierDietaryFatMonounsaturated` | `HKQuantityTypeIdentifierDietaryFatMonounsaturated` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 14 | 叶酸摄入量 | `HKQuantityTypeIdentifierDietaryFolate` | `HKQuantityTypeIdentifierDietaryFolate` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 15 | 吸入器使用次数 | `HKQuantityTypeIdentifierInhalerUsage` | `HKQuantityTypeIdentifierInhalerUsage` | Respiratory | 8.0 | 2.0 | 否 | 已实现 |  |
| 16 | 呼吸频率 | `HKQuantityTypeIdentifierRespiratoryRate` | `HKQuantityTypeIdentifierRespiratoryRate` | Respiratory | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 17 | 呼气峰值流量 | `HKQuantityTypeIdentifierPeakExpiratoryFlowRate` | `HKQuantityTypeIdentifierPeakExpiratoryFlowRate` | Respiratory | 8.0 | 2.0 | 否 | 已实现 |  |
| 18 | 咖啡因摄入量 | `HKQuantityTypeIdentifierDietaryCaffeine` | `HKQuantityTypeIdentifierDietaryCaffeine` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 19 | 基础体温 | `HKQuantityTypeIdentifierBasalBodyTemperature` | `HKQuantityTypeIdentifierBasalBodyTemperature` | Reproductive Health | 9.0 | 2.0 | 否 | 已实现 |  |
| 20 | 外周灌注指数 | `HKQuantityTypeIdentifierPeripheralPerfusionIndex` | `HKQuantityTypeIdentifierPeripheralPerfusionIndex` | Heart | 8.0 | 2.0 | 否 | 已实现 |  |
| 21 | 多不饱和脂肪摄入量 | `HKQuantityTypeIdentifierDietaryFatPolyunsaturated` | `HKQuantityTypeIdentifierDietaryFatPolyunsaturated` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 22 | 心率 | `HKQuantityTypeIdentifierHeartRate` | `HKQuantityTypeIdentifierHeartRate` | Heart | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 23 | 心率变异性 RMSSD | `HKQuantityTypeIdentifierHeartRateVariabilityRMSSD` | `HKQuantityTypeIdentifierHeartRateVariabilityRMSSD` | Heart | 27.0 | 27.0 | 否 | 已实现 | ✓ |
| 24 | 心率变异性 SDNN | `HKQuantityTypeIdentifierHeartRateVariabilitySDNN` | `HKQuantityTypeIdentifierHeartRateVariabilitySDNN` | Heart | 11.0 | 4.0 | 否 | 已实现 | ✓ |
| 25 | 总脂肪摄入量 | `HKQuantityTypeIdentifierDietaryFatTotal` | `HKQuantityTypeIdentifierDietaryFatTotal` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 26 | 房颤负荷 | `HKQuantityTypeIdentifierAtrialFibrillationBurden` | `HKQuantityTypeIdentifierAtrialFibrillationBurden` | Heart | 16.0 | 9.0 | 否 | 已实现 |  |
| 27 | 攀爬楼层数 | `HKQuantityTypeIdentifierFlightsClimbed` | `HKQuantityTypeIdentifierFlightsClimbed` | Fitness | 8.0 | 2.0 | 否 | 已实现 |  |
| 28 | 收缩压 | `HKQuantityTypeIdentifierBloodPressureSystolic` | `HKQuantityTypeIdentifierBloodPressureSystolic` | Other | 8.0 | 2.0 | 否 | 已实现 |  |
| 29 | 日光下时间 | `HKQuantityTypeIdentifierTimeInDaylight` | `HKQuantityTypeIdentifierTimeInDaylight` | Other | 17.0 | 10.0 | 否 | 已实现 |  |
| 30 | 最大摄氧量 | `HKQuantityTypeIdentifierVO2Max` | `HKQuantityTypeIdentifierVO2Max` | Heart | 11.0 | 4.0 | 否 | 已实现 |  |
| 31 | 核黄素 B2 摄入量 | `HKQuantityTypeIdentifierDietaryRiboflavin` | `HKQuantityTypeIdentifierDietaryRiboflavin` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 32 | 桨类运动距离 | `HKQuantityTypeIdentifierDistancePaddleSports` | `HKQuantityTypeIdentifierDistancePaddleSports` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 33 | 桨类运动速度 | `HKQuantityTypeIdentifierPaddleSportsSpeed` | `HKQuantityTypeIdentifierPaddleSportsSpeed` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 34 | 步数 | `HKQuantityTypeIdentifierStepCount` | `HKQuantityTypeIdentifierStepCount` | Fitness | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 35 | 步行不对称百分比 | `HKQuantityTypeIdentifierWalkingAsymmetryPercentage` | `HKQuantityTypeIdentifierWalkingAsymmetryPercentage` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 36 | 步行与跑步距离 | `HKQuantityTypeIdentifierDistanceWalkingRunning` | `HKQuantityTypeIdentifierDistanceWalkingRunning` | Fitness | 8.0 | 2.0 | 否 | 已实现 |  |
| 37 | 步行双脚支撑时间百分比 | `HKQuantityTypeIdentifierWalkingDoubleSupportPercentage` | `HKQuantityTypeIdentifierWalkingDoubleSupportPercentage` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 38 | 步行平均心率 | `HKQuantityTypeIdentifierWalkingHeartRateAverage` | `HKQuantityTypeIdentifierWalkingHeartRateAverage` | Heart | 11.0 | 4.0 | 否 | 已实现 |  |
| 39 | 步行步长 | `HKQuantityTypeIdentifierWalkingStepLength` | `HKQuantityTypeIdentifierWalkingStepLength` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 40 | 步行稳定性 | `HKQuantityTypeIdentifierAppleWalkingSteadiness` | `HKQuantityTypeIdentifierAppleWalkingSteadiness` | Mobility | 15.0 | 8.0 | 否 | 已实现 |  |
| 41 | 步行速度 | `HKQuantityTypeIdentifierWalkingSpeed` | `HKQuantityTypeIdentifierWalkingSpeed` | Mobility | 14.0 | 7.0 | 否 | 已实现 |  |
| 42 | 氯化物摄入量 | `HKQuantityTypeIdentifierDietaryChloride` | `HKQuantityTypeIdentifierDietaryChloride` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 43 | 水下深度 | `HKQuantityTypeIdentifierUnderwaterDepth` | `HKQuantityTypeIdentifierUnderwaterDepth` | Fitness | 16.0 | 9.0 | 否 | 已实现 |  |
| 44 | 水温 | `HKQuantityTypeIdentifierWaterTemperature` | `HKQuantityTypeIdentifierWaterTemperature` | Other | 16.0 | 9.0 | 否 | 已实现 |  |
| 45 | 泛酸 B5 摄入量 | `HKQuantityTypeIdentifierDietaryPantothenicAcid` | `HKQuantityTypeIdentifierDietaryPantothenicAcid` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 46 | 活动能量消耗 | `HKQuantityTypeIdentifierActiveEnergyBurned` | `HKQuantityTypeIdentifierActiveEnergyBurned` | Fitness | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 47 | 游泳划水次数 | `HKQuantityTypeIdentifierSwimmingStrokeCount` | `HKQuantityTypeIdentifierSwimmingStrokeCount` | Fitness | 10.0 | 3.0 | 否 | 已实现 |  |
| 48 | 游泳距离 | `HKQuantityTypeIdentifierDistanceSwimming` | `HKQuantityTypeIdentifierDistanceSwimming` | Fitness | 10.0 | 3.0 | 否 | 已实现 |  |
| 49 | 滑冰类运动距离 | `HKQuantityTypeIdentifierDistanceSkatingSports` | `HKQuantityTypeIdentifierDistanceSkatingSports` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 50 | 烟酸 B3 摄入量 | `HKQuantityTypeIdentifierDietaryNiacin` | `HKQuantityTypeIdentifierDietaryNiacin` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 51 | 环境声音暴露 | `HKQuantityTypeIdentifierEnvironmentalAudioExposure` | `HKQuantityTypeIdentifierEnvironmentalAudioExposure` | Hearing Health | 13.0 | 6.0 | 否 | 已实现 |  |
| 52 | 环境声音降低量 | `HKQuantityTypeIdentifierEnvironmentalSoundReduction` | `HKQuantityTypeIdentifierEnvironmentalSoundReduction` | Hearing Health | 16.0 | 9.0 | 否 | 已实现 |  |
| 53 | 生物素 B7 摄入量 | `HKQuantityTypeIdentifierDietaryBiotin` | `HKQuantityTypeIdentifierDietaryBiotin` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 54 | 用力肺活量 FVC | `HKQuantityTypeIdentifierForcedVitalCapacity` | `HKQuantityTypeIdentifierForcedVitalCapacity` | Respiratory | 8.0 | 2.0 | 否 | 已实现 |  |
| 55 | 瘦体重 | `HKQuantityTypeIdentifierLeanBodyMass` | `HKQuantityTypeIdentifierLeanBodyMass` | Body Measurements | 8.0 | 2.0 | 否 | 已实现 |  |
| 56 | 皮肤电活动 | `HKQuantityTypeIdentifierElectrodermalActivity` | `HKQuantityTypeIdentifierElectrodermalActivity` | Body Measurements | 8.0 | 2.0 | 否 | 已实现 |  |
| 57 | 睡眠呼吸紊乱指标 | `HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances` | `HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances` | Respiratory | 18.0 | 11.0 | 否 | 已实现 |  |
| 58 | 睡眠腕温 | `HKQuantityTypeIdentifierAppleSleepingWristTemperature` | `HKQuantityTypeIdentifierAppleSleepingWristTemperature` | Body Measurements | 16.0 | 9.0 | 否 | 已实现 | ✓ |
| 59 | 硒摄入量 | `HKQuantityTypeIdentifierDietarySelenium` | `HKQuantityTypeIdentifierDietarySelenium` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 60 | 硫胺素 B1 摄入量 | `HKQuantityTypeIdentifierDietaryThiamin` | `HKQuantityTypeIdentifierDietaryThiamin` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 61 | 碘摄入量 | `HKQuantityTypeIdentifierDietaryIodine` | `HKQuantityTypeIdentifierDietaryIodine` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 62 | 碳水化合物摄入量 | `HKQuantityTypeIdentifierDietaryCarbohydrates` | `HKQuantityTypeIdentifierDietaryCarbohydrates` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 63 | 磷摄入量 | `HKQuantityTypeIdentifierDietaryPhosphorus` | `HKQuantityTypeIdentifierDietaryPhosphorus` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 64 | 站立时间 | `HKQuantityTypeIdentifierAppleStandTime` | `HKQuantityTypeIdentifierAppleStandTime` | Fitness | 13.0 | 6.0 | 否 | 已实现 |  |
| 65 | 第一秒用力呼气容积 FEV1 | `HKQuantityTypeIdentifierForcedExpiratoryVolume1` | `HKQuantityTypeIdentifierForcedExpiratoryVolume1` | Respiratory | 8.0 | 2.0 | 否 | 已实现 |  |
| 66 | 糖摄入量 | `HKQuantityTypeIdentifierDietarySugar` | `HKQuantityTypeIdentifierDietarySugar` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 67 | 紫外线暴露 | `HKQuantityTypeIdentifierUVExposure` | `HKQuantityTypeIdentifierUVExposure` | Other | 9.0 | 2.0 | 否 | 已实现 |  |
| 68 | 维生素 A 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminA` | `HKQuantityTypeIdentifierDietaryVitaminA` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 69 | 维生素 B12 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminB12` | `HKQuantityTypeIdentifierDietaryVitaminB12` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 70 | 维生素 B6 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminB6` | `HKQuantityTypeIdentifierDietaryVitaminB6` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 71 | 维生素 C 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminC` | `HKQuantityTypeIdentifierDietaryVitaminC` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 72 | 维生素 D 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminD` | `HKQuantityTypeIdentifierDietaryVitaminD` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 73 | 维生素 E 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminE` | `HKQuantityTypeIdentifierDietaryVitaminE` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 74 | 维生素 K 摄入量 | `HKQuantityTypeIdentifierDietaryVitaminK` | `HKQuantityTypeIdentifierDietaryVitaminK` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 75 | 耳机声音暴露 | `HKQuantityTypeIdentifierHeadphoneAudioExposure` | `HKQuantityTypeIdentifierHeadphoneAudioExposure` | Hearing Health | 13.0 | 6.0 | 否 | 已实现 |  |
| 76 | 胆固醇摄入量 | `HKQuantityTypeIdentifierDietaryCholesterol` | `HKQuantityTypeIdentifierDietaryCholesterol` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 77 | 胰岛素给药量 | `HKQuantityTypeIdentifierInsulinDelivery` | `HKQuantityTypeIdentifierInsulinDelivery` | Other | 11.0 | 4.0 | 否 | 已实现 |  |
| 78 | 腰围 | `HKQuantityTypeIdentifierWaistCircumference` | `HKQuantityTypeIdentifierWaistCircumference` | Body Measurements | 11.0 | 4.0 | 否 | 已实现 |  |
| 79 | 膳食纤维摄入量 | `HKQuantityTypeIdentifierDietaryFiber` | `HKQuantityTypeIdentifierDietaryFiber` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 80 | 膳食能量摄入 | `HKQuantityTypeIdentifierDietaryEnergyConsumed` | `HKQuantityTypeIdentifierDietaryEnergyConsumed` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 81 | 舒张压 | `HKQuantityTypeIdentifierBloodPressureDiastolic` | `HKQuantityTypeIdentifierBloodPressureDiastolic` | Other | 8.0 | 2.0 | 否 | 已实现 |  |
| 82 | 蛋白质摄入量 | `HKQuantityTypeIdentifierDietaryProtein` | `HKQuantityTypeIdentifierDietaryProtein` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 83 | 血氧饱和度 | `HKQuantityTypeIdentifierOxygenSaturation` | `HKQuantityTypeIdentifierOxygenSaturation` | Respiratory | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 84 | 血液酒精含量 | `HKQuantityTypeIdentifierBloodAlcoholContent` | `HKQuantityTypeIdentifierBloodAlcoholContent` | Other | 8.0 | 2.0 | 否 | 已实现 |  |
| 85 | 血糖 | `HKQuantityTypeIdentifierBloodGlucose` | `HKQuantityTypeIdentifierBloodGlucose` | Vital Signs | 8.0 | 2.0 | 否 | 已实现 |  |
| 86 | 训练用力评分 | `HKQuantityTypeIdentifierWorkoutEffortScore` | `HKQuantityTypeIdentifierWorkoutEffortScore` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 87 | 越野滑雪距离 | `HKQuantityTypeIdentifierDistanceCrossCountrySkiing` | `HKQuantityTypeIdentifierDistanceCrossCountrySkiing` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 88 | 越野滑雪速度 | `HKQuantityTypeIdentifierCrossCountrySkiingSpeed` | `HKQuantityTypeIdentifierCrossCountrySkiingSpeed` | Fitness | 18.0 | 11.0 | 否 | 已实现 |  |
| 89 | 跌倒次数 | `HKQuantityTypeIdentifierNumberOfTimesFallen` | `HKQuantityTypeIdentifierNumberOfTimesFallen` | Other | 8.0 | 2.0 | 否 | 已实现 |  |
| 90 | 跑步功率 | `HKQuantityTypeIdentifierRunningPower` | `HKQuantityTypeIdentifierRunningPower` | Fitness | 16.0 | 9.0 | 否 | 已实现 |  |
| 91 | 跑步垂直振幅 | `HKQuantityTypeIdentifierRunningVerticalOscillation` | `HKQuantityTypeIdentifierRunningVerticalOscillation` | Mobility | 16.0 | 9.0 | 否 | 已实现 |  |
| 92 | 跑步步幅 | `HKQuantityTypeIdentifierRunningStrideLength` | `HKQuantityTypeIdentifierRunningStrideLength` | Mobility | 16.0 | 9.0 | 否 | 已实现 |  |
| 93 | 跑步触地时间 | `HKQuantityTypeIdentifierRunningGroundContactTime` | `HKQuantityTypeIdentifierRunningGroundContactTime` | Mobility | 16.0 | 9.0 | 否 | 已实现 |  |
| 94 | 跑步速度 | `HKQuantityTypeIdentifierRunningSpeed` | `HKQuantityTypeIdentifierRunningSpeed` | Fitness | 16.0 | 9.0 | 否 | 已实现 |  |
| 95 | 身体用力程度 | `HKQuantityTypeIdentifierPhysicalEffort` | `HKQuantityTypeIdentifierPhysicalEffort` | Fitness | 17.0 | 10.0 | 否 | 已实现 |  |
| 96 | 身体质量指数 BMI | `HKQuantityTypeIdentifierBodyMassIndex` | `HKQuantityTypeIdentifierBodyMassIndex` | Body Measurements | 8.0 | 2.0 | 否 | 已实现 |  |
| 97 | 身高 | `HKQuantityTypeIdentifierHeight` | `HKQuantityTypeIdentifierHeight` | Body Measurements | 8.0 | 2.0 | 否 | 已实现 |  |
| 98 | 轮椅推动次数 | `HKQuantityTypeIdentifierPushCount` | `HKQuantityTypeIdentifierPushCount` | Fitness | 10.0 | 3.0 | 否 | 已实现 |  |
| 99 | 轮椅距离 | `HKQuantityTypeIdentifierDistanceWheelchair` | `HKQuantityTypeIdentifierDistanceWheelchair` | Fitness | 10.0 | 3.0 | 否 | 已实现 |  |
| 100 | 酒精饮品份数 | `HKQuantityTypeIdentifierNumberOfAlcoholicBeverages` | `HKQuantityTypeIdentifierNumberOfAlcoholicBeverages` | Other | 15.0 | 8.0 | 否 | 已实现 |  |
| 101 | 钙摄入量 | `HKQuantityTypeIdentifierDietaryCalcium` | `HKQuantityTypeIdentifierDietaryCalcium` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 102 | 钠摄入量 | `HKQuantityTypeIdentifierDietarySodium` | `HKQuantityTypeIdentifierDietarySodium` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 103 | 钼摄入量 | `HKQuantityTypeIdentifierDietaryMolybdenum` | `HKQuantityTypeIdentifierDietaryMolybdenum` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 104 | 钾摄入量 | `HKQuantityTypeIdentifierDietaryPotassium` | `HKQuantityTypeIdentifierDietaryPotassium` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 105 | 铁摄入量 | `HKQuantityTypeIdentifierDietaryIron` | `HKQuantityTypeIdentifierDietaryIron` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 106 | 铜摄入量 | `HKQuantityTypeIdentifierDietaryCopper` | `HKQuantityTypeIdentifierDietaryCopper` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 107 | 铬摄入量 | `HKQuantityTypeIdentifierDietaryChromium` | `HKQuantityTypeIdentifierDietaryChromium` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 108 | 锌摄入量 | `HKQuantityTypeIdentifierDietaryZinc` | `HKQuantityTypeIdentifierDietaryZinc` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 109 | 锰摄入量 | `HKQuantityTypeIdentifierDietaryManganese` | `HKQuantityTypeIdentifierDietaryManganese` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 110 | 锻炼时间 | `HKQuantityTypeIdentifierAppleExerciseTime` | `HKQuantityTypeIdentifierAppleExerciseTime` | Fitness | 9.3 | 2.2 | 否 | 已实现 |  |
| 111 | 镁摄入量 | `HKQuantityTypeIdentifierDietaryMagnesium` | `HKQuantityTypeIdentifierDietaryMagnesium` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 112 | 静息心率 | `HKQuantityTypeIdentifierRestingHeartRate` | `HKQuantityTypeIdentifierRestingHeartRate` | Heart | 11.0 | 4.0 | 否 | 已实现 | ✓ |
| 113 | 静息能量消耗 | `HKQuantityTypeIdentifierBasalEnergyBurned` | `HKQuantityTypeIdentifierBasalEnergyBurned` | Fitness | 8.0 | 2.0 | 否 | 已实现 |  |
| 114 | 饮水摄入量 | `HKQuantityTypeIdentifierDietaryWater` | `HKQuantityTypeIdentifierDietaryWater` | Nutrition | 9.0 | 2.0 | 否 | 已实现 |  |
| 115 | 饱和脂肪摄入量 | `HKQuantityTypeIdentifierDietaryFatSaturated` | `HKQuantityTypeIdentifierDietaryFatSaturated` | Nutrition | 8.0 | 2.0 | 否 | 已实现 |  |
| 116 | 骑行功率 | `HKQuantityTypeIdentifierCyclingPower` | `HKQuantityTypeIdentifierCyclingPower` | Fitness | 17.0 | 10.0 | 否 | 已实现 |  |
| 117 | 骑行功能性阈值功率 FTP | `HKQuantityTypeIdentifierCyclingFunctionalThresholdPower` | `HKQuantityTypeIdentifierCyclingFunctionalThresholdPower` | Fitness | 17.0 | 10.0 | 否 | 已实现 |  |
| 118 | 骑行距离 | `HKQuantityTypeIdentifierDistanceCycling` | `HKQuantityTypeIdentifierDistanceCycling` | Fitness | 8.0 | 2.0 | 否 | 已实现 |  |
| 119 | 骑行踏频 | `HKQuantityTypeIdentifierCyclingCadence` | `HKQuantityTypeIdentifierCyclingCadence` | Fitness | 17.0 | 10.0 | 否 | 已实现 |  |
| 120 | 骑行速度 | `HKQuantityTypeIdentifierCyclingSpeed` | `HKQuantityTypeIdentifierCyclingSpeed` | Fitness | 17.0 | 10.0 | 否 | 已实现 |  |
| 121 | 高山滑雪及单板等下坡雪上运动距离 | `HKQuantityTypeIdentifierDistanceDownhillSnowSports` | `HKQuantityTypeIdentifierDistanceDownhillSnowSports` | Fitness | 11.2 | 4.2 | 否 | 已实现 |  |

### 分类、症状与事件（72 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | 下背痛 | `HKCategoryTypeIdentifierLowerBackPain` | `HKCategoryTypeIdentifierLowerBackPain` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 2 | 乳房疼痛 | `HKCategoryTypeIdentifierBreastPain` | `HKCategoryTypeIdentifierBreastPain` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 3 | 低心率事件 | `HKCategoryTypeIdentifierLowHeartRateEvent` | `HKCategoryTypeIdentifierLowHeartRateEvent` | Heart | 12.2 | 5.2 | 否 | 已实现 |  |
| 4 | 低心肺适能事件 | `HKCategoryTypeIdentifierLowCardioFitnessEvent` | `HKCategoryTypeIdentifierLowCardioFitnessEvent` | Heart | 14.3 | 7.2 | 否 | 已实现 |  |
| 5 | 便秘 | `HKCategoryTypeIdentifierConstipation` | `HKCategoryTypeIdentifierConstipation` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 6 | 全身疼痛 | `HKCategoryTypeIdentifierGeneralizedBodyAche` | `HKCategoryTypeIdentifierGeneralizedBodyAche` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 7 | 刷牙事件 | `HKCategoryTypeIdentifierToothbrushingEvent` | `HKCategoryTypeIdentifierToothbrushingEvent` | Other | 13.0 | 6.0 | 否 | 已实现 |  |
| 8 | 发热 | `HKCategoryTypeIdentifierFever` | `HKCategoryTypeIdentifierFever` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 9 | 呕吐 | `HKCategoryTypeIdentifierVomiting` | `HKCategoryTypeIdentifierVomiting` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 10 | 味觉丧失 | `HKCategoryTypeIdentifierLossOfTaste` | `HKCategoryTypeIdentifierLossOfTaste` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 11 | 咳嗽 | `HKCategoryTypeIdentifierCoughing` | `HKCategoryTypeIdentifierCoughing` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 12 | 咽痛 | `HKCategoryTypeIdentifierSoreThroat` | `HKCategoryTypeIdentifierSoreThroat` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 13 | 哺乳记录 | `HKCategoryTypeIdentifierLactation` | `HKCategoryTypeIdentifierLactation` | Reproductive Health | 14.3 | 7.2 | 否 | 已实现 |  |
| 14 | 喘鸣 | `HKCategoryTypeIdentifierWheezing` | `HKCategoryTypeIdentifierWheezing` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 15 | 嗅觉丧失 | `HKCategoryTypeIdentifierLossOfSmell` | `HKCategoryTypeIdentifierLossOfSmell` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 16 | 头晕 | `HKCategoryTypeIdentifierDizziness` | `HKCategoryTypeIdentifierDizziness` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 17 | 头痛 | `HKCategoryTypeIdentifierHeadache` | `HKCategoryTypeIdentifierHeadache` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 18 | 妊娠后出血 | `HKCategoryTypeIdentifierBleedingAfterPregnancy` | `HKCategoryTypeIdentifierBleedingAfterPregnancy` | Reproductive Health | 18.0 | 11.0 | 否 | 已实现 |  |
| 19 | 妊娠期出血 | `HKCategoryTypeIdentifierBleedingDuringPregnancy` | `HKCategoryTypeIdentifierBleedingDuringPregnancy` | Reproductive Health | 18.0 | 11.0 | 否 | 已实现 |  |
| 20 | 妊娠测试结果 | `HKCategoryTypeIdentifierPregnancyTestResult` | `HKCategoryTypeIdentifierPregnancyTestResult` | Reproductive Health | 15.0 | 8.0 | 否 | 已实现 |  |
| 21 | 妊娠记录 | `HKCategoryTypeIdentifierPregnancy` | `HKCategoryTypeIdentifierPregnancy` | Reproductive Health | 14.3 | 7.2 | 否 | 已实现 |  |
| 22 | 孕酮测试结果 | `HKCategoryTypeIdentifierProgesteroneTestResult` | `HKCategoryTypeIdentifierProgesteroneTestResult` | Reproductive Health | 15.0 | 8.0 | 否 | 已实现 |  |
| 23 | 宫颈黏液质量 | `HKCategoryTypeIdentifierCervicalMucusQuality` | `HKCategoryTypeIdentifierCervicalMucusQuality` | Reproductive Health | 9.0 | 2.0 | 否 | 已实现 |  |
| 24 | 寒战 | `HKCategoryTypeIdentifierChills` | `HKCategoryTypeIdentifierChills` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 25 | 尿失禁 | `HKCategoryTypeIdentifierBladderIncontinence` | `HKCategoryTypeIdentifierBladderIncontinence` | Symptoms | 14.0 | 7.0 | 否 | 已实现 |  |
| 26 | 心律不齐事件 | `HKCategoryTypeIdentifierIrregularHeartRhythmEvent` | `HKCategoryTypeIdentifierIrregularHeartRhythmEvent` | Heart | 12.2 | 5.2 | 否 | 已实现 |  |
| 27 | 心跳加速 强烈心搏或心悸 | `HKCategoryTypeIdentifierRapidPoundingOrFlutteringHeartbeat` | `HKCategoryTypeIdentifierRapidPoundingOrFlutteringHeartbeat` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 28 | 性活动记录 | `HKCategoryTypeIdentifierSexualActivity` | `HKCategoryTypeIdentifierSexualActivity` | Reproductive Health | 9.0 | 2.0 | 否 | 已实现 |  |
| 29 | 恶心 | `HKCategoryTypeIdentifierNausea` | `HKCategoryTypeIdentifierNausea` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 30 | 情绪变化 | `HKCategoryTypeIdentifierMoodChanges` | `HKCategoryTypeIdentifierMoodChanges` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 31 | 持续经间期出血 | `HKCategoryTypeIdentifierPersistentIntermenstrualBleeding` | `HKCategoryTypeIdentifierPersistentIntermenstrualBleeding` | Reproductive Health | 16.0 | 9.0 | 否 | 已实现 |  |
| 32 | 排卵测试结果 | `HKCategoryTypeIdentifierOvulationTestResult` | `HKCategoryTypeIdentifierOvulationTestResult` | Reproductive Health | 9.0 | 2.0 | 否 | 已实现 |  |
| 33 | 旧版声音暴露事件 已弃用 | `HKCategoryTypeIdentifierAudioExposureEvent` | `HKCategoryTypeIdentifierAudioExposureEvent` | Medication Tracking | 13.0 | 6.0 | 否 | 已实现 |  |
| 34 | 晕厥 | `HKCategoryTypeIdentifierFainting` | `HKCategoryTypeIdentifierFainting` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 35 | 月经周期不规律 | `HKCategoryTypeIdentifierIrregularMenstrualCycles` | `HKCategoryTypeIdentifierIrregularMenstrualCycles` | Reproductive Health | 16.0 | 9.0 | 否 | 已实现 |  |
| 36 | 月经周期稀发 | `HKCategoryTypeIdentifierInfrequentMenstrualCycles` | `HKCategoryTypeIdentifierInfrequentMenstrualCycles` | Reproductive Health | 16.0 | 9.0 | 否 | 已实现 |  |
| 37 | 正念练习时段 | `HKCategoryTypeIdentifierMindfulSession` | `HKCategoryTypeIdentifierMindfulSession` | Mental Wellbeing | 10.0 | 3.0 | 否 | 已实现 |  |
| 38 | 步行稳定性事件 | `HKCategoryTypeIdentifierAppleWalkingSteadinessEvent` | `HKCategoryTypeIdentifierAppleWalkingSteadinessEvent` | Mobility | 15.0 | 8.0 | 否 | 已实现 |  |
| 39 | 气短 | `HKCategoryTypeIdentifierShortnessOfBreath` | `HKCategoryTypeIdentifierShortnessOfBreath` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 40 | 洗手事件 | `HKCategoryTypeIdentifierHandwashingEvent` | `HKCategoryTypeIdentifierHandwashingEvent` | Other | 14.0 | 7.0 | 否 | 已实现 |  |
| 41 | 流鼻涕 | `HKCategoryTypeIdentifierRunnyNose` | `HKCategoryTypeIdentifierRunnyNose` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 42 | 漏搏感 | `HKCategoryTypeIdentifierSkippedHeartbeat` | `HKCategoryTypeIdentifierSkippedHeartbeat` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 43 | 潮热 | `HKCategoryTypeIdentifierHotFlashes` | `HKCategoryTypeIdentifierHotFlashes` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 44 | 烧心 | `HKCategoryTypeIdentifierHeartburn` | `HKCategoryTypeIdentifierHeartburn` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 45 | 环境声音暴露事件 | `HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent` | `HKCategoryTypeIdentifierEnvironmentalAudioExposureEvent` | Hearing Health | 14.0 | 7.0 | 否 | 已实现 |  |
| 46 | 疲劳 | `HKCategoryTypeIdentifierFatigue` | `HKCategoryTypeIdentifierFatigue` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 47 | 痤疮 | `HKCategoryTypeIdentifierAcne` | `HKCategoryTypeIdentifierAcne` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 48 | 皮肤干燥 | `HKCategoryTypeIdentifierDrySkin` | `HKCategoryTypeIdentifierDrySkin` | Symptoms | 14.0 | 7.0 | 否 | 已实现 |  |
| 49 | 盆腔疼痛 | `HKCategoryTypeIdentifierPelvicPain` | `HKCategoryTypeIdentifierPelvicPain` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 50 | 盗汗 | `HKCategoryTypeIdentifierNightSweats` | `HKCategoryTypeIdentifierNightSweats` | Symptoms | 14.0 | 7.0 | 否 | 已实现 |  |
| 51 | 睡眠变化 | `HKCategoryTypeIdentifierSleepChanges` | `HKCategoryTypeIdentifierSleepChanges` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 52 | 睡眠呼吸暂停通知事件 | `HKCategoryTypeIdentifierSleepApneaEvent` | `HKCategoryTypeIdentifierSleepApneaEvent` | Respiratory | 18.0 | 11.0 | 否 | 已实现 |  |
| 53 | 睡眠状态区间及分期 | `HKCategoryTypeIdentifierSleepAnalysis` | `HKCategoryTypeIdentifierSleepAnalysis` | Sleep | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 54 | 经期延长 | `HKCategoryTypeIdentifierProlongedMenstrualPeriods` | `HKCategoryTypeIdentifierProlongedMenstrualPeriods` | Reproductive Health | 16.0 | 9.0 | 否 | 已实现 |  |
| 55 | 经量 | `HKCategoryTypeIdentifierMenstrualFlow` | `HKCategoryTypeIdentifierMenstrualFlow` | Reproductive Health | 9.0 | 2.0 | 否 | 已实现 |  |
| 56 | 经间期出血 | `HKCategoryTypeIdentifierIntermenstrualBleeding` | `HKCategoryTypeIdentifierIntermenstrualBleeding` | Reproductive Health | 9.0 | 2.0 | 否 | 已实现 |  |
| 57 | 绝经后出血 | `HKCategoryTypeIdentifierBleedingAfterMenopause` | `HKCategoryTypeIdentifierBleedingAfterMenopause` | Reproductive Health | 27.0 | 27.0 | 否 | 已实现 |  |
| 58 | 绝经状态 | `HKCategoryTypeIdentifierMenopausalState` | `HKCategoryTypeIdentifierMenopausalState` | Reproductive Health | 27.0 | 27.0 | 否 | 已实现 |  |
| 59 | 耳机声音暴露事件 | `HKCategoryTypeIdentifierHeadphoneAudioExposureEvent` | `HKCategoryTypeIdentifierHeadphoneAudioExposureEvent` | Hearing Health | 14.2 | 7.1 | 否 | 已实现 |  |
| 60 | 胸闷或胸痛 | `HKCategoryTypeIdentifierChestTightnessOrPain` | `HKCategoryTypeIdentifierChestTightnessOrPain` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 61 | 脱发 | `HKCategoryTypeIdentifierHairLoss` | `HKCategoryTypeIdentifierHairLoss` | Symptoms | 14.0 | 7.0 | 否 | 已实现 |  |
| 62 | 腹泻 | `HKCategoryTypeIdentifierDiarrhea` | `HKCategoryTypeIdentifierDiarrhea` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 63 | 腹胀 | `HKCategoryTypeIdentifierBloating` | `HKCategoryTypeIdentifierBloating` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 64 | 腹部绞痛 | `HKCategoryTypeIdentifierAbdominalCramps` | `HKCategoryTypeIdentifierAbdominalCramps` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 65 | 记忆疏漏 | `HKCategoryTypeIdentifierMemoryLapse` | `HKCategoryTypeIdentifierMemoryLapse` | Symptoms | 14.0 | 7.0 | 否 | 已实现 |  |
| 66 | 达标站立小时记录 | `HKCategoryTypeIdentifierAppleStandHour` | `HKCategoryTypeIdentifierAppleStandHour` | Fitness | 9.0 | 2.0 | 否 | 已实现 |  |
| 67 | 避孕方式使用记录 | `HKCategoryTypeIdentifierContraceptive` | `HKCategoryTypeIdentifierContraceptive` | Reproductive Health | 14.3 | 7.2 | 否 | 已实现 |  |
| 68 | 阴道干燥 | `HKCategoryTypeIdentifierVaginalDryness` | `HKCategoryTypeIdentifierVaginalDryness` | Symptoms | 14.0 | 7.0 | 否 | 已实现 |  |
| 69 | 食欲变化 | `HKCategoryTypeIdentifierAppetiteChanges` | `HKCategoryTypeIdentifierAppetiteChanges` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |
| 70 | 高心率事件 | `HKCategoryTypeIdentifierHighHeartRateEvent` | `HKCategoryTypeIdentifierHighHeartRateEvent` | Heart | 12.2 | 5.2 | 否 | 已实现 |  |
| 71 | 高血压通知事件 | `HKCategoryTypeIdentifierHypertensionEvent` | `HKCategoryTypeIdentifierHypertensionEvent` | Heart | 26.2 | 26.2 | 否 | 已实现 |  |
| 72 | 鼻窦充血 | `HKCategoryTypeIdentifierSinusCongestion` | `HKCategoryTypeIdentifierSinusCongestion` | Symptoms | 13.6 | 7.0 | 否 | 已实现 |  |

### 基本特征（6 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | Fitzpatrick 皮肤分型 | `HKCharacteristicTypeIdentifierFitzpatrickSkinType` | `HKCharacteristicTypeIdentifierFitzpatrickSkinType` | Me | 9.0 | 2.0 | 否 | 已实现 |  |
| 2 | 出生日期 | `HKCharacteristicTypeIdentifierDateOfBirth` | `HKCharacteristicTypeIdentifierDateOfBirth` | Me | 8.0 | 2.0 | 否 | 已实现 |  |
| 3 | 活动目标模式 | `HKCharacteristicTypeIdentifierActivityMoveMode` | `HKCharacteristicTypeIdentifierActivityMoveMode` | Me | 14.0 | 7.0 | 否 | 已实现 |  |
| 4 | 生理性别 | `HKCharacteristicTypeIdentifierBiologicalSex` | `HKCharacteristicTypeIdentifierBiologicalSex` | Me | 8.0 | 2.0 | 否 | 已实现 |  |
| 5 | 血型 | `HKCharacteristicTypeIdentifierBloodType` | `HKCharacteristicTypeIdentifierBloodType` | Me | 8.0 | 2.0 | 否 | 已实现 |  |
| 6 | 轮椅使用情况 | `HKCharacteristicTypeIdentifierWheelchairUse` | `HKCharacteristicTypeIdentifierWheelchairUse` | Me | 10.0 | 3.0 | 否 | 已实现 |  |

### 组合记录（2 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | 血压组合记录 | `HKCorrelationTypeIdentifierBloodPressure` | `HKCorrelationTypeIdentifierBloodPressure` | Heart | 8.0 | 2.0 | 否 | 已实现（随父对象授权） |  |
| 2 | 食物组合记录 | `HKCorrelationTypeIdentifierFood` | `HKCorrelationTypeIdentifierFood` | Other | 8.0 | 2.0 | 否 | 已实现（随父对象授权） |  |

### 临床文档（1 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | CDA 临床文档 | `HKDocumentTypeIdentifierCDA` | `HKDocumentTypeIdentifierCDA` | Clinical Documents | 10.0 | 3.0 | 是 | 已实现（需特殊权限） |  |

### 心理量表（2 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | GAD7 焦虑量表结果 | `HKScoredAssessmentTypeIdentifierGAD7` | `HKScoredAssessmentTypeIdentifierGAD7` | Mental Wellbeing | 18.0 | 11.0 | 否 | 已实现 |  |
| 2 | PHQ9 抑郁量表结果 | `HKScoredAssessmentTypeIdentifierPHQ9` | `HKScoredAssessmentTypeIdentifierPHQ9` | Mental Wellbeing | 18.0 | 11.0 | 否 | 已实现 |  |

### 临床记录（FHIR）（9 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | 临床生命体征记录 | `HKClinicalTypeIdentifierVitalSignRecord` | `HKClinicalTypeIdentifierVitalSignRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |
| 2 | 临床用药记录 | `HKClinicalTypeIdentifierMedicationRecord` | `HKClinicalTypeIdentifierMedicationRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |
| 3 | 临床笔记 | `HKClinicalTypeIdentifierClinicalNoteRecord` | `HKClinicalTypeIdentifierClinicalNoteRecord` | Clinical Records | 16.4 | 9.4 | 是 | 已实现（需特殊权限） |  |
| 4 | 医疗保险覆盖记录 | `HKClinicalTypeIdentifierCoverageRecord` | `HKClinicalTypeIdentifierCoverageRecord` | Clinical Records | 14.0 | 7.0 | 是 | 已实现（需特殊权限） |  |
| 5 | 医疗操作记录 | `HKClinicalTypeIdentifierProcedureRecord` | `HKClinicalTypeIdentifierProcedureRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |
| 6 | 检验检查结果 | `HKClinicalTypeIdentifierLabResultRecord` | `HKClinicalTypeIdentifierLabResultRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |
| 7 | 疫苗接种记录 | `HKClinicalTypeIdentifierImmunizationRecord` | `HKClinicalTypeIdentifierImmunizationRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |
| 8 | 疾病 问题及诊断记录 | `HKClinicalTypeIdentifierConditionRecord` | `HKClinicalTypeIdentifierConditionRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |
| 9 | 过敏及不耐受记录 | `HKClinicalTypeIdentifierAllergyRecord` | `HKClinicalTypeIdentifierAllergyRecord` | Clinical Records | 12.0 | 5.0 | 是 | 已实现（需特殊权限） |  |

### 特殊对象（12 项）

| 序号 | 中文名 | key | identifier | 分组 | iOS 最低 | watchOS 最低 | watchOS 禁止 | 实现状态 | 默认启用 |
| ---: | --- | --- | --- | --- | --- | --- | --- | --- | :---: |
| 1 | 健康样本附件 | `special.attachment` | `special.attachment` | 特殊对象 | 16.0 | 9.0 | 否 | 已实现（按需） |  |
| 2 | 可验证临床凭证 | `special.verifiableClinicalRecord` | `special.verifiableClinicalRecord` | 特殊对象 | 15.0 | — | 是 | 已实现（需特殊权限） |  |
| 3 | 听力图 | `special.audiogram` | `special.audiogram` | 特殊对象 | 13.0 | 6.0 | 否 | 已实现 |  |
| 4 | 心搏序列 | `special.heartbeatSeries` | `HKDataTypeIdentifierHeartbeatSeries` | 特殊对象 | 13.0 | 6.0 | 否 | 已实现 |  |
| 5 | 心理状态 | `special.stateOfMind` | `HKDataTypeIdentifierStateOfMind` | 特殊对象 | 18.0 | 11.0 | 否 | 已实现 |  |
| 6 | 心电图 ECG | `special.electrocardiogram` | `special.electrocardiogram` | 特殊对象 | 14.0 | 7.0 | 否 | 已实现 |  |
| 7 | 每日活动摘要 | `special.activitySummary` | `special.activitySummary` | 特殊对象 | 9.3 | 2.2 | 否 | 已实现 |  |
| 8 | 用户药物记录 | `special.userAnnotatedMedication` | `HKDataTypeIdentifierUserAnnotatedMedicationConcept` | 特殊对象 | 26.0 | 26.0 | 否 | 已实现（需新系统） |  |
| 9 | 用药给药事件 | `special.medicationDoseEvent` | `HKMedicationDoseEventTypeIdentifierMedicationDoseEvent` | 特殊对象 | 26.0 | 26.0 | 否 | 已实现（需新系统） |  |
| 10 | 视力处方 | `special.visionPrescription` | `HKVisionPrescriptionTypeIdentifier` | 特殊对象 | 16.0 | 9.0 | 否 | 已实现（逐对象授权） |  |
| 11 | 训练 | `special.workout` | `HKWorkoutTypeIdentifier` | 特殊对象 | 8.0 | 2.0 | 否 | 已实现 | ✓ |
| 12 | 训练路线 | `special.workoutRoute` | `HKWorkoutRouteTypeIdentifier` | 特殊对象 | 11.0 | 4.0 | 否 | 已实现 |  |

## 四、家族汇总

| 家族 | 条目数 | 默认启用 |
| --- | ---: | ---: |
| 数值指标 | 121 | 9 |
| 分类、症状与事件 | 72 | 1 |
| 基本特征 | 6 | 0 |
| 组合记录 | 2 | 0 |
| 临床文档 | 1 | 0 |
| 心理量表 | 2 | 0 |
| 临床记录（FHIR） | 9 | 0 |
| 特殊对象 | 12 | 1 |
| **合计** | **225** | **11** |
