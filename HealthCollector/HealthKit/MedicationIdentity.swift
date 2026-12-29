import Foundation
import HealthKit
import SwiftData

/// 药物概念身份的抽象。生产实现包装公开的 HKHealthConceptIdentifier；
/// 测试用纯 Swift fake，不构造真实 HealthKit 对象。
protocol MedicationConceptIdentity: AnyObject {
    var domain: String { get }
    func isSameConcept(as other: MedicationConceptIdentity) -> Bool
}

/// 安全归档/解码由调用方注入，便于在无 HealthKit 的合成测试中验证
/// “同名不同 ID 保持两条、改名同 ID 保持同键、解码失败不覆盖已有记录”。
struct MedicationIdentityCodec {
    let archive: (MedicationConceptIdentity) throws -> Data
    let unarchive: (Data) throws -> MedicationConceptIdentity
}

enum MedicationIdentityError: LocalizedError {
    case unavailableOS
    case encodeFailed(String)
    case storedIdentifierDecodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailableOS:
            return "当前 iOS 版本不支持 HKHealthConceptIdentifier 安全归档。"
        case .encodeFailed(let reason):
            return "药物概念 identifier 安全归档失败：\(reason)"
        case .storedIdentifierDecodeFailed(let reason):
            return "本地药物身份映射中的 identifier 归档解码失败：\(reason)。未覆盖已有记录。"
        }
    }
}

@available(iOS 26.0, *)
final class HealthKitMedicationConceptIdentity: MedicationConceptIdentity {
    let value: HKHealthConceptIdentifier

    init(_ value: HKHealthConceptIdentifier) {
        self.value = value
    }

    var domain: String { value.domain.rawValue }

    func isSameConcept(as other: MedicationConceptIdentity) -> Bool {
        guard let other = other as? HealthKitMedicationConceptIdentity else { return false }
        return value.isEqual(other.value)
    }
}

@available(iOS 26.0, *)
enum HealthKitMedicationIdentityCodec {
    /// 只使用公开 NSSecureCoding/NSCopying 能力；不使用私有 KVC 或私有 API。
    static let codec = MedicationIdentityCodec(
        archive: { identity in
            guard let identity = identity as? HealthKitMedicationConceptIdentity else {
                throw MedicationIdentityError.encodeFailed("身份类型不匹配")
            }
            return try NSKeyedArchiver.archivedData(
                withRootObject: identity.value,
                requiringSecureCoding: true
            )
        },
        unarchive: { data in
            let value = try NSKeyedUnarchiver.unarchivedObject(
                ofClass: HKHealthConceptIdentifier.self,
                from: data
            )
            guard let value else {
                throw MedicationIdentityError.storedIdentifierDecodeFailed("系统未返回 identifier")
            }
            return HealthKitMedicationConceptIdentity(value)
        }
    )
}

struct MedicationIdentityResolution {
    let appUUID: String
    let identifierArchiveBase64: String
    let domain: String
    let isNew: Bool
}

/// 本地身份映射：把公开、可安全归档的 identifier 与稳定的 App 内 UUID 关联。
/// 匹配用 isSameConcept（生产为 NSObject.isEqual），不以显示名或 relatedCodings
/// 作为身份；归档字节不要求跨次一致。
@MainActor
struct MedicationIdentityResolver {
    let codec: MedicationIdentityCodec

    func resolve(
        identity: MedicationConceptIdentity,
        displayText: String,
        relatedCodingsJSON: String?,
        isDemo: Bool,
        context: ModelContext
    ) throws -> MedicationIdentityResolution {
        let archive: Data
        do {
            archive = try codec.archive(identity)
        } catch let error as MedicationIdentityError {
            throw error
        } catch {
            throw MedicationIdentityError.encodeFailed(error.localizedDescription)
        }
        let archiveBase64 = archive.base64EncodedString()

        let entities: [MedicationIdentityEntity]
        do {
            entities = try context.fetch(FetchDescriptor<MedicationIdentityEntity>(
                predicate: #Predicate { $0.isDemo == isDemo }
            ))
        } catch {
            // 映射读取失败时不能当作“没有旧记录”而分配新 UUID，否则会重复。
            throw MedicationIdentityError.storedIdentifierDecodeFailed(
                "无法读取本地身份映射：\(error.localizedDescription)"
            )
        }
        for entity in entities.sorted(by: { $0.appUUID < $1.appUUID }) {
            guard let storedData = Data(base64Encoded: entity.identifierArchiveBase64) else {
                throw MedicationIdentityError.storedIdentifierDecodeFailed(
                    "\(entity.appUUID)：归档不是有效 Base64"
                )
            }
            let storedIdentity: MedicationConceptIdentity
            do {
                storedIdentity = try codec.unarchive(storedData)
            } catch let error as MedicationIdentityError {
                throw error
            } catch {
                throw MedicationIdentityError.storedIdentifierDecodeFailed(
                    "\(entity.appUUID)：\(error.localizedDescription)"
                )
            }
            guard identity.isSameConcept(as: storedIdentity) else { continue }

            // 同一概念：刷新安全归档与显示文本，但 App 内 UUID 不变。
            // 显示名只用于展示，不参与身份比较。
            entity.identifierArchiveBase64 = archiveBase64
            entity.lastDisplayText = displayText
            entity.updatedAt = .now
            if let relatedCodingsJSON {
                entity.relatedCodingsJSON = relatedCodingsJSON
            }
            try context.save()
            return MedicationIdentityResolution(
                appUUID: entity.appUUID,
                identifierArchiveBase64: archiveBase64,
                domain: identity.domain,
                isNew: false
            )
        }

        let appUUID = UUID().uuidString
        let entity = MedicationIdentityEntity(
            appUUID: appUUID,
            identifierArchiveBase64: archiveBase64,
            identifierDomain: identity.domain,
            firstDisplayText: displayText,
            lastDisplayText: displayText,
            relatedCodingsJSON: relatedCodingsJSON,
            isDemo: isDemo
        )
        context.insert(entity)
        try context.save()
        return MedicationIdentityResolution(
            appUUID: appUUID,
            identifierArchiveBase64: archiveBase64,
            domain: identity.domain,
            isNew: true
        )
    }
}
