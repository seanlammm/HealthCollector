# HealthCollector

一个实验性的 iPhone 与 Apple Watch 健康数据工具。它从 HealthKit 读取已授权的样本，展示个人基线、状态变化和主观记录，支持本地导出。状态提示仅供个人观察，不用于诊断或治疗。

## 运行

1. 在装有 iOS 17、watchOS 10 或更新 SDK 的 Mac 上，用 Xcode 打开 HealthCollector.xcodeproj。共享逻辑位于 Packages/HealthSyncCore，使用本地 Swift Package。
2. 选择 HealthCollector scheme 和 iPhone 模拟器，运行应用。手表端使用 HealthCollectorWatch scheme。模拟器无法证明真实采集、后台刷新或通知送达正常。
3. 真机运行前，在本地将 com.example.HealthCollector 前缀统一改为自己的唯一标识。检查工程、config、Swift 源码及共享包，确保手表的配套应用标识与手机一致，后台任务标识与 Info.plist 一致，手表和组件的 App Group 相同。为各目标选择自己的 Team，并核对 HealthKit、后台交付和 App Groups 权限。个人签名改动请留在本机。
4. 仅授权愿意分享给应用的类型。默认范围见 [采集清单](docs/healthkit-type-inventory.md)。缺失数据不能解释为健康状态正常。

## 开发和反馈

共享包测试可在终端运行 `swift test --package-path Packages/HealthSyncCore`。应用测试通过 Xcode 的 Test 执行，先选模拟器，排除需要真机的 UI 测试。测试注释中的设备和团队标识是占位符。

请用合成数据复现问题。Issue 只写系统版本、操作步骤、预期和实际表现。导出包、诊断报告和截图可能包含时间、设备名称、健康数值或自由文本，请勿公开上传。提交 PR 前检查暂存差异和提交邮箱。

## 开源范围

按 [MIT 许可证](LICENSE) 发布源码快照，允许修改、再分发和商用，分发时须保留版权和许可声明。Apple SDK、签名材料和个人健康数据不在授权范围内。

本仓库包含手机端、手表端、表盘组件、共享包、相关 Swift 测试和生成好的类型注册表。内部研究资料、依赖它们的注册表生成脚本、历史协作记录及设备报告未随附。代码注释中的内部编号仅用于追溯设计。可用 `python3 scripts/generate_type_inventory.py` 从现有注册表更新采集清单。
