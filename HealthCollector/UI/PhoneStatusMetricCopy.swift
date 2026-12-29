import Foundation
import HealthSyncCore

/// 011q-4：状态页曲线卡的短文案。只决定展示，不改变判定或有效期。
enum PhoneStatusMetricCopy {
    static func comparisonResult(_ view: DeviationLookbackView) -> String {
        guard let band = view.band else { return "数据不足" }
        switch band.direction {
        case .within: return band.displayName
        case .lower: return "\(band.displayName)（偏低）"
        case .higher: return "\(band.displayName)（偏高）"
        }
    }

    static func freshnessLabel(for reading: PhoneTimelineMetricReading?) -> String {
        guard let reading else { return "无读数" }
        return reading.isFresh ? "有效" : "已过期"
    }

    static func readingCaption(selectedAt: Date, reading: PhoneTimelineMetricReading?, calendar: Calendar) -> String {
        let selected = PhoneStatusFormat.time(selectedAt, calendar: calendar)
        guard let reading else { return "所选时间 \(selected) · 无读数" }
        let sampled: String
        if calendar.isDate(reading.at, inSameDayAs: selectedAt) {
            sampled = PhoneStatusFormat.time(reading.at, calendar: calendar)
        } else {
            sampled = PhoneStatusFormat.dateTime(reading.at, calendar: calendar)
        }
        return "所选时间 \(selected) · 采样时间 \(sampled) · \(freshnessLabel(for: reading))"
    }

    static func bandLegend(_ curve: PhoneMetricCurve) -> String? {
        guard let band = curve.personalBand else { return nil }
        let lower = PhoneStatusFormat.number(band.range.lower)
        let upper = PhoneStatusFormat.number(band.range.upper)
        let unit = PhoneStatusFormat.unit(curve.metric.canonicalUnit)
        return "个人常见范围：\(band.context.displayName) · 下限 \(lower) · 上限 \(upper) \(unit)"
    }
}
