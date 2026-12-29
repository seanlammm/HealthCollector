import Foundation
import HealthSyncCore

private enum CLIError: Error { case arguments, input, output }

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

private func replayDecoder() -> JSONDecoder {
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let whole = ISO8601DateFormatter()
    whole.formatOptions = [.withInternetDateTime]
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        if let date = fractional.date(from: string) ?? whole.date(from: string) { return date }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid timestamp")
    }
    return decoder
}

private func run() throws {
    var timeZone: String?
    var inputPath: String?
    var outputPath: String?
    var rulesOverride: String?
    let arguments = Array(CommandLine.arguments.dropFirst())
    var index = 0
    while index < arguments.count {
        let flag = arguments[index]
        guard index + 1 < arguments.count else { throw CLIError.arguments }
        let value = arguments[index + 1]
        switch flag {
        case "--timezone":
            guard timeZone == nil else { throw CLIError.arguments }
            timeZone = value
        case "--input":
            guard inputPath == nil else { throw CLIError.arguments }
            inputPath = value
        case "--output":
            guard outputPath == nil else { throw CLIError.arguments }
            outputPath = value
        case "--rules-version":
            guard rulesOverride == nil else { throw CLIError.arguments }
            rulesOverride = value
        default:
            throw CLIError.arguments
        }
        index += 2
    }
    guard let inputPath else { throw CLIError.arguments }
    let data: Data
    if inputPath == "-" {
        data = FileHandle.standardInput.readDataToEndOfFile()
    } else {
        guard let read = FileManager.default.contents(atPath: inputPath) else { throw CLIError.input }
        data = read
    }
    let decoded: ShortTermReplayInput
    do {
        decoded = try replayDecoder().decode(ShortTermReplayInput.self, from: data)
    } catch {
        throw CLIError.input
    }
    let input = ShortTermReplayInput(
        schemaVersion: decoded.schemaVersion,
        timeZone: decoded.timeZone,
        rulesVersion: rulesOverride ?? decoded.rulesVersion,
        observations: decoded.observations,
        confirmedExclusions: decoded.confirmedExclusions,
        undecodableObservationCount: decoded.undecodableObservationCount
    )
    let report = try ShortTermReplayEngine.replay(input, timeZoneOverride: timeZone)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var output = try encoder.encode(report)
    output.append(0x0a)
    if let outputPath {
        guard FileManager.default.createFile(atPath: outputPath, contents: output) else { throw CLIError.output }
    } else {
        FileHandle.standardOutput.write(output)
    }
}

do {
    try run()
} catch CLIError.arguments {
    fail("health-replay: expected --input PATH_OR_- [--timezone IANA] [--rules-version VALUE] [--output PATH]")
} catch CLIError.input {
    fail("health-replay: could not read or decode replay input")
} catch CLIError.output {
    fail("health-replay: could not write replay output")
} catch {
    fail("health-replay: replay failed")
}