import CryptoKit
import Foundation

/// 契约的 JSON 编解码入口。
///
/// 规范形式固定为：键排序、无多余空白、不转义斜杠、UTC 毫秒日期。
/// 未知字段由 Codable 默认忽略（向前兼容）；缺必填字段直接解码失败。
public enum HealthSyncJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(HealthSyncDate.string(from: date))
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = HealthSyncDate.date(from: string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "不是合法的 ISO 8601 时间：" + string
                )
            }
            return date
        }
        return decoder
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder().encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder().decode(type, from: data)
    }

    /// 内容寻址等场景使用的规范字节串。
    public static func canonicalData<T: Encodable>(_ value: T) throws -> Data {
        try encode(value)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
