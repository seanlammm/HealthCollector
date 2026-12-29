import Foundation
import HealthKit

/// 授权前台账记录。attempted 表示是否真的进入了某个系统授权请求组，
/// result 保留逐类型原因；不把“未发起”写成 readDenied。
struct AuthorizationLedgerRecord: Equatable {
    var attempted = false
    var result = "notRequested"
}

struct PerObjectAuthorizationRequest {
    let entry: TypeRegistryEntry
    let runtimeIdentifier: String
    let type: HKObjectType
}

/// 纯规划结果：只组装类型、分流和台账，不调用 HKHealthStore，不弹权限。
struct AuthorizationPlan {
    var standardTypes: [HKObjectType] = []
    var standardDirectOwnerKeys: [String] = []
    var standardChildOwnerKeys: [String] = []
    var correlationChildOwners: [String: [String]] = [:]
    var perObjectRequests: [PerObjectAuthorizationRequest] = []
    var clinicalTypes: [HKObjectType] = []
    var clinicalOwnerKeys: [String] = []
    var ledger: [String: AuthorizationLedgerRecord] = [:]

    var requestedTargetCount: Int {
        standardTypes.count + perObjectRequests.count + clinicalTypes.count
    }
}

/// 授权分流只依赖注册表、编译期 SDK 常量和公开能力开关。测试可以注入旧系统
/// 版本与 Health Records 能力，不创建 HKHealthStore、不弹真实权限弹窗。
enum AuthorizationPlanner {
    static func makePlan(
        entries: [TypeRegistryEntry],
        operatingSystemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        supportsHealthRecords: Bool,
        entitlementConfigured: Bool
    ) -> AuthorizationPlan {
        var plan = AuthorizationPlan()
        var standardByRuntimeIdentifier: [String: HKObjectType] = [:]
        var clinicalByRuntimeIdentifier: [String: HKObjectType] = [:]
        var directOwners = Set<String>()
        var childOwners = Set<String>()
        var correlationChildOwners: [String: [String]] = [:]
        var perObjectByRuntimeIdentifier: [String: PerObjectAuthorizationRequest] = [:]
        var ledger: [String: AuthorizationLedgerRecord] = [:]

        func record(_ entry: TypeRegistryEntry, attempted: Bool, result: String) {
            ledger[entry.key] = AuthorizationLedgerRecord(attempted: attempted, result: result)
        }

        for entry in entries {
            // 附件没有全库枚举 API；可验证凭证走单独凭证路径，两者都不混入普通读取组。
            if entry.key == "special.attachment" {
                record(entry, attempted: false, result: "onDemandOnly（无全库枚举 API）")
                continue
            }
            if entry.key == "special.verifiableClinicalRecord" {
                if !supportsHealthRecords {
                    record(entry, attempted: false, result: "requiresHealthRecordsUnavailable")
                } else if !entitlementConfigured {
                    record(entry, attempted: false, result: "requiresSpecialAccess（未配置 Health Records entitlement）")
                } else {
                    record(entry, attempted: false, result: "credentialPath（凭证查询单独请求，未混入普通授权）")
                }
                continue
            }

            switch HealthKitTypeFactory.resolve(for: entry, operatingSystemVersion: operatingSystemVersion) {
            case .unsupportedOS(let required):
                record(entry, attempted: false, result: "unsupportedOS（需要 iOS \(required)）")
            case .notImplemented:
                record(entry, attempted: false, result: "notImplemented")
            case .onDemandOnly:
                record(entry, attempted: false, result: "onDemandOnly（无全库枚举 API）")
            case .notRequestable(let reason):
                record(entry, attempted: false, result: "notRequestable（\(reason)）")
            case .mappingMissing:
                record(entry, attempted: false, result: "mappingMissing（注册表 key 与公开 SDK 常量不匹配）")
            case .unavailableOnCurrentRuntime(let required):
                record(entry, attempted: false, result: "unavailableOnCurrentRuntime（需要 iOS \(required ?? "?")）")
            case .available(let runtimeIdentifier, let type):
                if entry.family == "correlation" {
                    planCorrelation(
                        entry,
                        version: operatingSystemVersion,
                        standardByRuntimeIdentifier: &standardByRuntimeIdentifier,
                        childOwners: &childOwners,
                        correlationChildOwners: &correlationChildOwners,
                        record: record
                    )
                } else if entry.requiresSpecialAccess {
                    if !supportsHealthRecords {
                        record(entry, attempted: false, result: "requiresHealthRecordsUnavailable")
                    } else if !entitlementConfigured {
                        record(entry, attempted: false, result: "requiresSpecialAccess（未配置 Health Records entitlement）")
                    } else {
                        clinicalByRuntimeIdentifier[runtimeIdentifier] = type
                        plan.clinicalOwnerKeys.append(entry.key)
                    }
                } else if type.requiresPerObjectAuthorization() {
                    if perObjectByRuntimeIdentifier[runtimeIdentifier] == nil {
                        perObjectByRuntimeIdentifier[runtimeIdentifier] = PerObjectAuthorizationRequest(
                            entry: entry,
                            runtimeIdentifier: runtimeIdentifier,
                            type: type
                        )
                    }
                } else {
                    standardByRuntimeIdentifier[runtimeIdentifier] = type
                    directOwners.insert(entry.key)
                }
            }
        }

        plan.standardTypes = standardByRuntimeIdentifier.keys.sorted().compactMap {
            standardByRuntimeIdentifier[$0]
        }
        plan.standardDirectOwnerKeys = directOwners.sorted()
        plan.standardChildOwnerKeys = childOwners.sorted()
        plan.correlationChildOwners = correlationChildOwners
        plan.perObjectRequests = perObjectByRuntimeIdentifier.keys.sorted().compactMap {
            perObjectByRuntimeIdentifier[$0]
        }
        plan.clinicalTypes = clinicalByRuntimeIdentifier.keys.sorted().compactMap {
            clinicalByRuntimeIdentifier[$0]
        }
        plan.clinicalOwnerKeys = plan.clinicalOwnerKeys.sorted()
        plan.ledger = ledger
        return plan
    }

    private static func planCorrelation(
        _ entry: TypeRegistryEntry,
        version: OperatingSystemVersion,
        standardByRuntimeIdentifier: inout [String: HKObjectType],
        childOwners: inout Set<String>,
        correlationChildOwners: inout [String: [String]],
        record: (TypeRegistryEntry, Bool, String) -> Void
    ) {
        var childNames: [String] = []
        for identifier in HealthKitTypeFactory.authorizationChildren(for: entry) {
            guard let child = TypeRegistry.entry(forKey: identifier) else { continue }
            guard case .available(let childRuntimeIdentifier, let childType) =
                HealthKitTypeFactory.resolve(for: child, operatingSystemVersion: version)
            else { continue }
            standardByRuntimeIdentifier[childRuntimeIdentifier] = childType
            childOwners.insert(child.key)
            correlationChildOwners[child.key, default: []].append(entry.key)
            childNames.append(child.key)
        }
        if childNames.isEmpty {
            record(entry, false, "correlationChildrenUnavailable（不直接请求 correlation）")
        } else {
            record(entry, false, "correlationChildrenRequested: \(childNames.joined(separator: ","))")
        }
    }
}
