import Foundation

/// 契约内日期的统一编码：UTC、ISO 8601、固定 3 位小数秒。
///
/// 固定格式是内容寻址 batchID 稳定的前提；解码时额外接受不带小数秒的
/// 标准 ISO 8601 字符串，便于诊断工具和旧数据阅读。
///
/// 不直接使用 Foundation 的 ISO8601FormatStyle 做往返：实测它在毫秒边界
/// 上不幂等（同一时刻 "编码→解码→编码" 可能从 .456 漂到 .455），会让
/// 内容寻址 batchID 在落盘解码后被误判为不匹配。这里改用整数毫秒 +
/// 纯算术的 UTC 日历换算，保证往返稳定。
public enum HealthSyncDate {
    private static let millisecondsPerDay: Int64 = 86_400_000

    /// 把 Date 规整到整数毫秒（四舍五入）。
    public static func milliseconds(from date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// 规整到整数毫秒后的 Date。
    public static func normalized(_ date: Date) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds(from: date)) / 1000)
    }

    /// 规范字符串：yyyy-MM-ddTHH:mm:ss.SSSZ，始终 UTC。
    public static func string(from date: Date) -> String {
        var totalMilliseconds = milliseconds(from: date)
        let days = floorDivide(totalMilliseconds, millisecondsPerDay)
        totalMilliseconds -= days * millisecondsPerDay
        let (year, month, day) = civilDate(fromDaysSinceEpoch: days)
        let hour = totalMilliseconds / 3_600_000
        let minute = (totalMilliseconds / 60_000) % 60
        let second = (totalMilliseconds / 1000) % 60
        let millisecond = totalMilliseconds % 1000
        return String(
            format: "%04lld-%02lld-%02lldT%02lld:%02lld:%02lld.%03lldZ",
            year, month, day, hour, minute, second, millisecond
        )
    }

    /// 解析规范字符串；兼容不带小数秒的形式。只接受 UTC（Z 结尾）。
    public static func date(from string: String) -> Date? {
        guard let milliseconds = parseMilliseconds(string) else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    // MARK: - 解析

    private static func parseMilliseconds(_ string: String) -> Int64? {
        let characters = Array(string.utf8)
        guard characters.count >= 19 else { return nil }
        guard characters[4] == UInt8(ascii: "-"),
              characters[7] == UInt8(ascii: "-"),
              characters[10] == UInt8(ascii: "T"),
              characters[13] == UInt8(ascii: ":"),
              characters[16] == UInt8(ascii: ":") else { return nil }
        guard let year = integer(characters, 0, 4),
              let month = integer(characters, 5, 2),
              let day = integer(characters, 8, 2),
              let hour = integer(characters, 11, 2),
              let minute = integer(characters, 14, 2),
              let second = integer(characters, 17, 2) else { return nil }
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return nil
        }

        var index = 19
        var fractionMilliseconds: Int64 = 0
        if index < characters.count, characters[index] == UInt8(ascii: ".") {
            index += 1
            let fractionStart = index
            while index < characters.count, isDigit(characters[index]) {
                index += 1
            }
            let digitCount = index - fractionStart
            guard (1...9).contains(digitCount) else { return nil }
            var value: Int64 = 0
            for offset in 0..<3 {
                let digitIndex = fractionStart + offset
                if digitIndex < index {
                    value = value * 10 + Int64(Int(characters[digitIndex]) - Int(UInt8(ascii: "0")))
                } else {
                    value *= 10
                }
            }
            fractionMilliseconds = value
        }
        guard index < characters.count, characters[index] == UInt8(ascii: "Z"), index == characters.count - 1 else {
            return nil
        }

        let days = daysSinceEpoch(year: year, month: month, day: day)
        let seconds = Int64(hour * 3600 + minute * 60 + second)
        return days * millisecondsPerDay + seconds * 1000 + fractionMilliseconds
    }

    private static func integer(_ bytes: [UInt8], _ start: Int, _ length: Int) -> Int? {
        var value = 0
        for offset in 0..<length {
            let byte = bytes[start + offset]
            guard isDigit(byte) else { return nil }
            value = value * 10 + (Int(byte) - Int(UInt8(ascii: "0")))
        }
        return value
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    // MARK: - 日历换算（Howard Hinnant 的 civil_from_days / days_from_civil）

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return (value % divisor != 0 && ((value < 0) != (divisor < 0))) ? quotient - 1 : quotient
    }

    private static func civilDate(fromDaysSinceEpoch days: Int64) -> (Int64, Int64, Int64) {
        let z = days + 719_468
        let era = floorDivide(z, 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let year = yearOfEra + era * 400
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthPrime = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthPrime + 2) / 5 + 1
        let month = monthPrime < 10 ? monthPrime + 3 : monthPrime - 9
        return (month <= 2 ? year + 1 : year, month, day)
    }

    private static func daysSinceEpoch(year: Int, month: Int, day: Int) -> Int64 {
        let adjustedYear = Int64(month <= 2 ? year - 1 : year)
        let era = floorDivide(adjustedYear, 400)
        let yearOfEra = adjustedYear - era * 400
        let monthPrime = Int64(month + (month > 2 ? -3 : 9))
        let dayOfYear = (153 * monthPrime + 2) / 5 + Int64(day) - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}
