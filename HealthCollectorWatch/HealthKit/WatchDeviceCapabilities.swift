import Foundation

/// 手表型号能力判断。
///
/// HealthKit 没有公开“本机是否有某传感器”的 API，这里只对已知型号做保守
/// 过滤：明确低于门槛的型号标记不支持；无法识别的型号一律放行，避免把
/// 新型号误判为不支持。真正的可用性仍以 HKObjectType 是否存在为准。
struct WatchDeviceCapabilities: Equatable, Sendable {
    let modelIdentifier: String?

    init(modelIdentifier: String?) {
        self.modelIdentifier = modelIdentifier
    }

    func supports(_ capability: WatchDeviceCapability) -> Bool {
        switch capability {
        case .wristTemperature:
            return supportsWristTemperature
        }
    }

    /// 睡眠腕温需要 Series 8 / Ultra 及以后。
    var supportsWristTemperature: Bool {
        guard let code = Self.parse(modelIdentifier) else {
            return true
        }
        if code.generation >= 7 {
            return true
        }
        if code.generation == 6 && code.variant >= 14 {
            return true
        }
        return false
    }

    private struct ModelCode {
        let generation: Int
        let variant: Int
    }

    private static func parse(_ identifier: String?) -> ModelCode? {
        guard let identifier else { return nil }
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ",")
        guard parts.count == 2 else { return nil }
        guard let generation = Int(parts[0].replacingOccurrences(of: "Watch", with: "")) else {
            return nil
        }
        guard let variant = Int(parts[1]) else { return nil }
        return ModelCode(generation: generation, variant: variant)
    }
}
