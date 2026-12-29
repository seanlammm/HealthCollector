import Foundation
import HealthKit
import HealthSyncCore
import Observation
import WatchKit

/// 手表端只读授权服务。
///
/// 设计约束：
/// - 只申请读取，不申请写入；
/// - 不可用类型标记 unsupported，不阻塞其余类型；
/// - HealthKit 不公开读取权限是否授予，因此请求完成后状态是 requested，
///   而不是伪造 granted/denied；是否真正有数据由采集阶段验证。
@MainActor
@Observable
final class WatchAuthorizationService {
    private let store: HKHealthStore
    private(set) var plan: WatchAuthorizationPlan?
    private(set) var isRequesting = false
    private(set) var lastError: String?

    init(store: HKHealthStore = HKHealthStore()) {
        self.store = store
    }

    /// 重新计算当前系统、型号与授权请求状态。
    func refresh() async {
        let healthDataAvailable = HKHealthStore.isHealthDataAvailable()
        let capabilities = WatchDeviceCapabilities(
            modelIdentifier: WKInterfaceDevice.current().model
        )
        let available = Set(
            WatchTypeSubset.requirements
                .filter { objectType(for: $0) != nil }
                .map(\.identifier)
        )

        var requestCompleted = false
        if healthDataAvailable {
            let readTypes = Set(
                WatchTypeSubset.requirements.compactMap { objectType(for: $0) }
            )
            if !readTypes.isEmpty {
                do {
                    let requestStatus = try await store.statusForAuthorizationRequest(
                        toShare: Set<HKSampleType>(),
                        read: readTypes
                    )
                    requestCompleted = requestStatus == .unnecessary
                } catch {
                    lastError = error.localizedDescription
                }
            }
        }

        plan = WatchAuthorizationPlanner.makePlan(
            systemVersion: ProcessInfo.processInfo.operatingSystemVersion,
            healthDataAvailable: healthDataAvailable,
            availableIdentifiers: available,
            capabilities: capabilities,
            authorizationRequestCompleted: requestCompleted
        )
    }

    /// 只对计划里 notDetermined 且可用的类型发起一次系统授权请求。
    func requestAuthorization() async {
        guard let plan, !plan.requestIdentifiers.isEmpty, !isRequesting else { return }
        isRequesting = true
        defer { isRequesting = false }

        let readTypes = Set(
            plan.requestIdentifiers.compactMap { identifier in
                WatchTypeSubset.requirements
                    .first { $0.identifier == identifier }
                    .flatMap { objectType(for: $0) }
            }
        )
        guard !readTypes.isEmpty else {
            lastError = "没有可请求的读取类型。"
            return
        }

        do {
            try await store.requestAuthorization(
                toShare: Set<HKSampleType>(),
                read: readTypes
            )
            lastError = nil
        } catch {
            lastError = "授权请求失败：" + error.localizedDescription
        }

        await refresh()
    }

    private func objectType(for requirement: WatchTypeRequirement) -> HKObjectType? {
        switch requirement.kind {
        case .quantity:
            return HKQuantityType.quantityType(
                forIdentifier: HKQuantityTypeIdentifier(rawValue: requirement.identifier)
            )
        case .category:
            return HKCategoryType.categoryType(
                forIdentifier: HKCategoryTypeIdentifier(rawValue: requirement.identifier)
            )
        case .workout:
            return HKObjectType.workoutType()
        }
    }
}
