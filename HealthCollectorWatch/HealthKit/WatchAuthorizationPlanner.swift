import Foundation
import HealthSyncCore

struct WatchTypeStatus: Equatable, Sendable {
    let requirement: WatchTypeRequirement
    let status: WatchAuthorizationStatus
    let detail: String?

    var identifier: String { requirement.identifier }
    var displayName: String { requirement.displayName }
}

struct WatchAuthorizationPlan: Equatable, Sendable {
    let statuses: [WatchTypeStatus]
    let requestIdentifiers: [String]

    var unsupportedStatuses: [WatchTypeStatus] {
        statuses.filter { $0.status == .unsupported }
    }

    var requestedStatuses: [WatchTypeStatus] {
        statuses.filter { $0.status == .requested }
    }

    var pendingRequestStatuses: [WatchTypeStatus] {
        statuses.filter { $0.status == .notDetermined }
    }

    func status(for identifier: String) -> WatchTypeStatus? {
        statuses.first { $0.identifier == identifier }
    }
}

/// 纯逻辑授权计划器：不依赖 HealthKit，便于在 watch 单元测试中覆盖
/// 系统版本、类型可用性、硬件能力与已请求状态。
enum WatchAuthorizationPlanner {
    static func makePlan(
        requirements: [WatchTypeRequirement] = WatchTypeSubset.requirements,
        systemVersion: OperatingSystemVersion,
        healthDataAvailable: Bool,
        availableIdentifiers: Set<String>,
        capabilities: WatchDeviceCapabilities,
        previous: [String: WatchAuthorizationStatus] = [:],
        authorizationRequestCompleted: Bool = false
    ) -> WatchAuthorizationPlan {
        var statuses: [WatchTypeStatus] = []
        var requestIdentifiers: [String] = []

        for requirement in requirements {
            let status: WatchAuthorizationStatus
            let detail: String?

            if !healthDataAvailable {
                status = .unsupported
                detail = "HealthKit 不可用"
            } else if !isAtLeast(systemVersion, requirement.minimumWatchOS) {
                status = .unsupported
                detail = "需要 watchOS " + versionText(requirement.minimumWatchOS) + " 或更高"
            } else if !availableIdentifiers.contains(requirement.identifier) {
                status = .unsupported
                detail = "当前系统没有该数据类型"
            } else if let capability = requirement.requiredCapability,
                      !capabilities.supports(capability) {
                status = .unsupported
                detail = "当前手表型号不支持"
            } else if let prior = previous[requirement.identifier], prior == .denied {
                status = .denied
                detail = "上次授权请求失败；可重新请求"
            } else if let prior = previous[requirement.identifier], prior == .granted {
                status = .granted
                detail = nil
            } else if authorizationRequestCompleted
                        || previous[requirement.identifier] == .requested {
                status = .requested
                detail = "已请求；HealthKit 不公开读取权限是否授予"
            } else {
                status = .notDetermined
                detail = nil
                requestIdentifiers.append(requirement.identifier)
            }

            statuses.append(
                WatchTypeStatus(requirement: requirement, status: status, detail: detail)
            )
        }

        return WatchAuthorizationPlan(statuses: statuses, requestIdentifiers: requestIdentifiers)
    }

    static func isAtLeast(
        _ current: OperatingSystemVersion,
        _ minimum: OperatingSystemVersion
    ) -> Bool {
        if current.majorVersion != minimum.majorVersion {
            return current.majorVersion > minimum.majorVersion
        }
        if current.minorVersion != minimum.minorVersion {
            return current.minorVersion > minimum.minorVersion
        }
        return current.patchVersion >= minimum.patchVersion
    }

    private static func versionText(_ version: OperatingSystemVersion) -> String {
        String(version.majorVersion) + "." + String(version.minorVersion)
    }
}
