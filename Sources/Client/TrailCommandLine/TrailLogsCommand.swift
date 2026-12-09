import ArgumentParser
import Foundation
import TrailClient

struct LogsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logs",
        abstract: "Read or follow logs from one device or application.",
        subcommands: [LogsExportCommand.self]
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Bundle identifier whose logs are read.")
    var app: String?

    @Option(name: .long, help: "Maximum number of log entries to return.")
    var limit = 200

    @Option(name: .long, help: "Look back this many seconds.")
    var seconds = 30

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    @Flag(name: .long, help: "Follow new log entries until interrupted.")
    var follow = false

    @Option(
        name: .long,
        help: "Only this source: system (the platform log) or js (a React Native app's console; needs --app)."
    )
    var source: LogSourceArgument?

    mutating func run() async throws {
        try await runCommand(command: "logs", json: json) { environment, output in
            let scope: LogBackfillScope
            let applicationID: String?
            if let app {
                scope = .application
                applicationID = app
            } else {
                scope = .device
                applicationID = nil
            }
            if follow {
                guard limit == 200, seconds == 30 else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "Log backfill bounds cannot be combined with --follow.",
                        details: [.init(key: "field", value: "limit_or_seconds")]
                    )
                }
            } else {
                try validateLogBackfillInput(limit: limit, seconds: seconds)
            }
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            if follow {
                try await runLogFollow(
                    deviceID: selected.deviceID,
                    scope: scope,
                    applicationID: applicationID,
                    source: source?.logSource,
                    json: json,
                    environment: environment,
                    output: output
                )
            } else {
                let result = try await environment.readLogBackfill(
                    selected.deviceID,
                    scope,
                    applicationID,
                    limit,
                    seconds,
                    source?.logSource
                )
                output.diagnostics(result.diagnostics)
                try output.success(
                    command: "logs",
                    payload: result,
                    json: json,
                    human: logBackfillDescription(result)
                )
            }
        }
    }
}

/// `trail logs export`: the device's own log archive (physical iPhone only), the explicit and slow companion of
/// `trail logs`, which only reports what Trail has already seen of a physical iPhone's log.
struct LogsExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Write the device's log archive (.logarchive) to a folder (physical iPhone only).",
        discussion: """
            The device builds the archive itself: it takes tens of seconds and can produce hundreds of MB. \
            Open the result with Console.app or `log show --archive`. Any other device answers \
            physical_unsupported.
            """
    )

    /// `--device` and `--json` belong to `trail logs`: the parser hands a name both levels declare to the parent, so
    /// this subcommand reads them from there instead of declaring its own (they would stay nil/false).
    @ParentCommand var logs: LogsCommand

    @Option(name: .long, help: "Folder to write the .logarchive into; created when it does not exist.")
    var archive: String

    @Option(name: .long, help: "Reach back this many seconds; default: everything the device keeps.")
    var lookback: Int?

    mutating func run() async throws {
        let device = logs.device
        let archive = archive
        let lookback = lookback
        let json = logs.json
        try await runCommand(command: "logs.export", json: json) { environment, output in
            guard !archive.isEmpty else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "--archive must not be empty.",
                    details: [.init(key: "field", value: "destinationDirectory")]
                )
            }
            if let lookback, lookback < 1 {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "--lookback must be at least one second.",
                    details: [.init(key: "field", value: "lookbackSeconds")]
                )
            }
            let selected = try await selectDevice(
                explicitDeviceID: device,
                environment: environment,
                output: output
            )
            let destination = URL(fileURLWithPath: archive, relativeTo: environment.currentDirectory)
                .absoluteURL
                .standardizedFileURL
            let result = try await environment.exportLogArchive(selected.deviceID, lookback, destination.path)
            try output.success(
                command: "logs.export",
                payload: result,
                json: json,
                human: logArchiveExportDescription(result)
            )
        }
    }
}

func logArchiveExportDescription(_ export: LogArchiveExport) -> String {
    let megabytes = Double(export.bytes) / 1_048_576
    let seconds = Double(export.durationMilliseconds) / 1_000
    return "\(export.path)\n  \(String(format: "%.1f", megabytes)) MB in \(String(format: "%.1f", seconds)) s"
}

enum LogSourceArgument: String, ExpressibleByArgument, CaseIterable {
    case system
    case js
    case javascript

    var logSource: LogSource {
        self == .system ? .system : .javascript
    }
}

private struct LogFollowJSONEvent<Payload: Encodable>: Encodable {
    let type: String
    let payload: Payload
}

private struct LogFollowDropJSON: Encodable {
    let sequence: UInt64
    let count: Int
    let reason: String
}

private struct LogFollowClosedJSON: Encodable {
    let sequence: UInt64
    let reason: String
}

private func runLogFollow(
    deviceID: String,
    scope: LogBackfillScope,
    applicationID: String?,
    source: LogSource?,
    json: Bool,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async throws {
    let follow = try await environment.followLogs(deviceID, scope, applicationID, source)
    do {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var sawTerminal = false
                for try await event in follow.events {
                    switch event {
                    case let .entry(_, entry):
                        if json {
                            try environment.writeStreamOutput(try logFollowJSONLine(
                                LogFollowJSONEvent(type: "logs.entry", payload: entry)
                            ))
                        } else {
                            try environment.writeStreamOutput(logEntryDescription(entry) + "\n")
                        }
                    case let .dropped(sequence, count, reason):
                        if json {
                            try environment.writeStreamOutput(try logFollowJSONLine(
                                LogFollowJSONEvent(
                                    type: "logs.dropped",
                                    payload: LogFollowDropJSON(
                                        sequence: sequence,
                                        count: count,
                                        reason: reason.rawValue
                                    )
                                )
                            ))
                        } else {
                            environment.writeStandardError(
                                "warning: dropped \(count) log event(s): \(reason.rawValue)\n"
                            )
                        }
                    case let .closed(sequence, reason):
                        sawTerminal = true
                        if json {
                            try environment.writeStreamOutput(try logFollowJSONLine(
                                LogFollowJSONEvent(
                                    type: "logs.closed",
                                    payload: LogFollowClosedJSON(sequence: sequence, reason: reason)
                                )
                            ))
                        }
                    }
                }
                guard sawTerminal else {
                    throw TrailClientError(
                        code: .daemonUnavailable,
                        message: "The log follow ended without a terminal event.",
                        retryable: true
                    )
                }
            }
            group.addTask {
                await environment.waitForInterrupt()
                try Task.checkCancellation()
                try await follow.close()
            }
            _ = try await group.next()
            group.cancelAll()
            while try await group.next() != nil {}
        }
    } catch {
        do {
            try await follow.close()
        } catch {
            output.cleanupFailure(error, operation: "Log follow close")
        }
        throw error
    }
}

private func logFollowJSONLine<Value: Encodable>(_ value: Value) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self) + "\n"
}

private func validateLogBackfillInput(limit: Int, seconds: Int) throws {
    guard (1 ... 2_000).contains(limit) else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "Log backfill limit must be within the supported range.",
            details: [
                .init(key: "field", value: "limit"),
                .init(key: "minimum", value: "1"),
                .init(key: "maximum", value: "2000"),
            ]
        )
    }
    guard (1 ... 300).contains(seconds) else {
        throw TrailClientError(
            code: .invalidArgument,
            message: "Log backfill lookback must be within the supported range.",
            details: [
                .init(key: "field", value: "lookbackSeconds"),
                .init(key: "minimum", value: "1"),
                .init(key: "maximum", value: "300"),
            ]
        )
    }
}

private func logBackfillDescription(_ result: LogBackfillResult) -> String {
    var lines = result.entries.isEmpty ? ["No log entries."] : result.entries.map(logEntryDescription)
    // A physical iPhone's backfill is what Trail has seen: say from when, so an empty or short answer is not read as
    // "nothing happened" (the `ios_device_log_backfill_partial` diagnostic says the same on stderr).
    if let coverageStart = result.coverageStart {
        lines.append("coverage_start=" + coverageStart.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
    return lines.joined(separator: "\n")
}

func logEntryDescription(_ entry: LogEntry) -> String {
    let timestamp = quotedLogValue(entry.sourceTimestamp)
    let level = quotedLogValue(entry.sourceLevel)
    let process = quotedLogValue(entry.process)
    let subsystem = quotedLogValue(entry.subsystem)
    let category = quotedLogValue(entry.category)
    let tag = quotedLogValue(entry.tag)
    let processID = entry.processID.map(String.init) ?? "-"
    let threadID = entry.threadID.map(String.init) ?? "-"
    // Spelled out rather than chained: Swift 6.2's type checker gives up on the one-expression
    // form ("unable to type-check this expression in reasonable time"), which stopped the CLI
    // from building under Xcode 26.
    let stack = entry.javascript?.stack
    let frame = stack?.first { !$0.isInternal } ?? stack?.first
    var origin = ""
    if let frame {
        let parts: [String?] = [frame.url, frame.line.map(String.init), frame.column.map(String.init)]
        origin = " at=" + quotedLogText(parts.compactMap { $0 }.joined(separator: ":"))
    }
    return "timestamp=\(timestamp) level=\(level) severity=\(entry.severity.rawValue) "
        + "source=\(entry.source.rawValue)\(origin) "
        + "process=\(process) pid=\(processID) thread=\(threadID) "
        + "subsystem=\(subsystem) category=\(category) tag=\(tag) "
        + "message=\(quotedLogText(entry.message)) raw=\(quotedLogText(entry.raw))"
}

private func quotedLogValue(_ value: String?) -> String {
    value.map(quotedLogText) ?? "-"
}

private func quotedLogText(_ value: String) -> String {
    "\"\(terminalSafeLogText(value))\""
}

/// Text from the device or app, safe to print: no control, bidi or line-breaking characters.
/// `literal` text is already a quoted literal (a JSON string): its quotes and backslashes stay.
func terminalSafeLogText(_ value: String, literal: Bool = false) -> String {
    var escaped = ""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22 where !literal:
            escaped += "\\\""
        case 0x5C where !literal:
            escaped += "\\\\"
        case 0x0A:
            escaped += "\\n"
        case 0x0D:
            escaped += "\\r"
        case 0x09:
            escaped += "\\t"
        case 0x00 ... 0x1F,
             0x7F ... 0x9F,
             0x2028,
             0x2029,
             0x202A ... 0x202E,
             0x2066 ... 0x2069:
            escaped += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
        default:
            escaped.unicodeScalars.append(scalar)
        }
    }
    return escaped
}
