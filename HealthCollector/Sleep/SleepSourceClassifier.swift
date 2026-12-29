import Foundation

enum SleepSourceClassifier {
    static func classify(_ sample: SleepRawSample) -> SleepSourceClassification {
        let sourceName = sample.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = sample.sourceBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let productType = sample.sourceRevisionProductType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceModel = sample.deviceModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = sample.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)

        let watchByProduct = productType?.lowercased().hasPrefix("watch") == true
        let watchByModel = deviceModel?.lowercased().hasPrefix("watch") == true
        let watchByName = sourceName.caseInsensitiveCompare("Apple Watch") == .orderedSame
        let hasWatchSignal = watchByProduct || watchByModel || watchByName

        let autoSleepText = [sourceName, bundle, deviceModel ?? "", deviceName ?? ""].joined(separator: " ").lowercased()
        let hasAutoSleepSignal = autoSleepText.contains("autosleep")

        let iphoneByProduct = productType?.lowercased().hasPrefix("iphone") == true
        let iphoneByModel = deviceModel?.lowercased().hasPrefix("iphone") == true
        let hasIPhoneSignal = iphoneByProduct || iphoneByModel

        let category: SleepSourceCategory
        let hasConflict = hasWatchSignal && (hasAutoSleepSignal || hasIPhoneSignal)
        if hasConflict {
            category = .unknown
        } else if hasWatchSignal {
            category = .appleWatch
        } else if hasAutoSleepSignal {
            category = .autoSleep
        } else if hasIPhoneSignal {
            category = .iphone
        } else if !sourceName.isEmpty || !bundle.isEmpty || productType != nil || deviceModel != nil || deviceName != nil {
            category = .other
        } else {
            category = .unknown
        }

        let fallbackKey = [sourceName, bundle, productType ?? "", deviceModel ?? "", deviceName ?? ""]
            .joined(separator: "|")
        let key = sample.sourceKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? fallbackKey
            : sample.sourceKey

        return SleepSourceClassification(
            category: category,
            sourceKey: key,
            sourceName: sourceName.isEmpty ? category.label : sourceName,
            productType: productType,
            deviceModel: deviceModel,
            deviceName: deviceName,
            hasClassificationConflict: hasConflict
        )
    }

    static func diagnostics(samples: [SleepRawSample]) -> [SleepSourceDiagnostic] {
        var counts: [SleepSourceCategory: Int] = [:]
        var names: [SleepSourceCategory: Set<String>] = [:]
        var models: [SleepSourceCategory: Set<String>] = [:]
        var conflicts: [SleepSourceCategory: Int] = [:]

        for sample in samples {
            let classification = classify(sample)
            counts[classification.category, default: 0] += 1
            names[classification.category, default: []].insert(classification.sourceName)
            if let model = classification.deviceModel, !model.isEmpty {
                models[classification.category, default: []].insert(model)
            }
            if classification.hasClassificationConflict {
                conflicts[classification.category, default: 0] += 1
            }
        }

        return SleepSourceCategory.allCases.compactMap { category in
            guard let count = counts[category], count > 0 else { return nil }
            return SleepSourceDiagnostic(
                category: category,
                sampleCount: count,
                sourceNames: names[category, default: []].sorted(),
                deviceModels: models[category, default: []].sorted(),
                conflictCount: conflicts[category, default: 0]
            )
        }
    }
}
