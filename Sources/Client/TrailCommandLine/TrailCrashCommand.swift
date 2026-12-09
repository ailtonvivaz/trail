import ArgumentParser
import Foundation
import TrailClient

/// `trail crash`: the crash collection the daemon keeps, the same one the desktop
/// shows. Every value is what the evidence said; nothing is guessed.
struct CrashCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "crash",
        abstract: "List, show, export or clear the crashes Trail saw (and found in the system's reports).",
        discussion: "A crash is recorded the moment the process dies (provisional) and completes when the system's crash report arrives (seconds later). An action or wait that meets a crash fails with application_crashed and carries the crash id; `trail crash show <id> --wait 20` waits for the full report.",
        subcommands: [
            CrashListCommand.self,
            CrashShowCommand.self,
            CrashExportCommand.self,
            CrashClearCommand.self,
        ]
    )

    static let isoFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    /// One line per crash: id, kind, completeness, when, app, then its headline.
    static func describe(_ crash: CrashSummary) -> String {
        var first = "\(crash.id)  \(crash.kind.rawValue)  \(crash.completeness.rawValue)"
        if let reason = crash.pendingReason { first += " (\(reason.rawValue))" }
        first += "  \(crash.occurredAt.formatted(isoFormat))"
        var lines = [first]
        var process = "  \(crash.applicationID ?? crash.processName)"
        if let pid = crash.processID { process += "  pid \(pid)" }
        if crash.processRole == .system { process += "  system" }
        if crash.discovery == .history { process += "  history" }
        lines.append(process)
        lines.append("  \(crash.headline ?? "No message or exception was recorded.")")
        return lines.joined(separator: "\n")
    }

    /// The summary's frames as the report wrote them.
    static func describeFrames(_ frames: [CrashFrame]) -> [String] {
        frames.map { frame in
            var line = "  #\(frame.index)  \(frame.symbol ?? frame.raw ?? "?")"
            if let image = frame.image { line += "  \(image)" }
            if let location = frame.sourceLocation { line += "  (\(location))" }
            return line
        }
    }

    static func describe(_ result: CrashReadResult) -> String {
        var lines = [describe(result.summary)]
        if let exception = result.summary.exception {
            let parts = [exception.type, exception.signal, exception.subtype, exception.termination].compactMap { $0 }
            if !parts.isEmpty { lines.append("  exception: \(parts.joined(separator: "  "))") }
        }
        if let report = result.report {
            if let thread = report.crashedThread {
                var header = "stack trace"
                if let index = thread.index { header += " · thread \(index)" }
                if let name = thread.name ?? thread.queue { header += " · \(name)" }
                lines.append(header)
                lines += describeFrames(thread.frames)
            }
            if let frames = report.exceptionFrames, !frames.isEmpty {
                lines.append("exception backtrace")
                lines += describeFrames(frames)
            }
            if let frames = report.javascriptFrames, !frames.isEmpty {
                lines.append("JavaScript stack trace")
                lines += frames.map { frame in
                    var text = "  \(frame.functionName ?? "?")"
                    if let url = frame.url { text += "  \(url)" }
                    if let number = frame.line { text += ":\(number)" }
                    return text
                }
            }
            lines.append("sources  (\(result.path))")
            lines += report.sources.map { source in
                "  \(source.kind.rawValue)  \(source.file ?? source.reference ?? "")"
            }
        } else if !result.summary.frames.isEmpty {
            lines.append("stack trace (summary; --full for all)")
            lines += describeFrames(result.summary.frames)
        }
        return lines.joined(separator: "\n")
    }

    /// `10m`, `2h`, `30s`, `1d`, or an ISO 8601 instant (shared with the MCP tool).
    static func since(_ text: String, now: Date = Date()) throws -> Date {
        try CrashListQuery.since(parsing: text, now: now)
    }
}

struct CrashListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "The crashes in the collection, newest first: the user's apps unless --all."
    )

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Only this app's crashes (bundle id / package).")
    var app: String?

    @Option(name: .long, help: "Only crashes since: a duration (30s, 10m, 2h, 1d) or an ISO 8601 instant.")
    var since: String?

    @Flag(name: .long, help: "System processes too.")
    var all = false

    @Option(name: .long, help: "At most this many (1–1000, default 50).")
    var limit: Int?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = device
        let app = app
        let sinceText = since
        let all = all
        let limit = limit
        let json = json
        try await runCommand(command: "crash.list", json: json) { environment, printer in
            let query = CrashListQuery(
                deviceID: device,
                applicationID: app,
                since: try sinceText.map { try CrashCommand.since($0) },
                includeSystem: all,
                limit: limit
            )
            let result = try await environment.listCrashes(query)
            try printer.success(
                command: "crash.list",
                payload: result,
                json: json,
                human: result.crashes.isEmpty
                    ? "No crashes."
                    : result.crashes.map(CrashCommand.describe).joined(separator: "\n\n")
            )
        }
    }
}

struct CrashShowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one crash: message, exception, stack trace and the raw sources it was built from."
    )

    @Argument(help: "A crash id, or a unique start of one.")
    var crash: String

    @Flag(name: .long, help: "The whole crashed thread, exception and JavaScript frames, and the sources.")
    var full = false

    @Option(name: .long, help: "Wait up to this many seconds (≤ 30) for a provisional crash's system report.")
    var wait: Int?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let reference = crash
        let detail: CrashDetail = full ? .full : .summary
        let wait = wait
        let json = json
        try await runCommand(command: "crash.show", json: json) { environment, printer in
            let result: CrashReadResult
            if let wait, wait > 0 {
                result = try await withTrailProgress(environment: environment, json: json, stage: "Waiting for the crash report…") {
                    try await environment.readCrash(reference, detail, .seconds(wait))
                }
            } else {
                result = try await environment.readCrash(reference, detail, nil)
            }
            try printer.success(
                command: "crash.show",
                payload: result,
                json: json,
                human: CrashCommand.describe(result)
            )
        }
    }
}

struct CrashExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Copy a crash's crash.json and its raw system reports into a new folder.",
        discussion: "The folder is named after the crash and created inside --output; an existing export is never overwritten."
    )

    @Argument(help: "A crash id, or a unique start of one.")
    var crash: String

    @Option(name: .long, help: "The folder to write the export into.")
    var output: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let reference = crash
        let output = output
        let json = json
        try await runCommand(command: "crash.export", json: json) { environment, printer in
            let directory = URL(fileURLWithPath: output, relativeTo: environment.currentDirectory).standardizedFileURL.path
            let result = try await environment.exportCrash(reference, directory)
            try printer.success(
                command: "crash.export",
                payload: result,
                json: json,
                human: ([result.path] + result.files.map { "  \($0)" }).joined(separator: "\n")
            )
        }
    }
}

struct CrashClearCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clear",
        abstract: "Delete crashes from the collection: the given ids, or every crash matching the filters.",
        discussion: "Without ids, every crash of the user's apps (narrowed by --device and --app) is deleted; --all includes system processes. The system keeps its own reports; Trail remembers them so they never come back."
    )

    @Argument(help: "Crash ids (or unique starts); none means every crash matching the filters.")
    var crashIDs: [String] = []

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Only this app's crashes (bundle id / package).")
    var app: String?

    @Flag(name: .long, help: "System processes too.")
    var all = false

    @Flag(name: .long, help: "Confirm the deletion.")
    var yes = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func validate() throws {
        guard yes else { throw ValidationError("Deleting crashes needs --yes.") }
        guard crashIDs.isEmpty || (device == nil && app == nil && !all) else {
            throw ValidationError("Give crash ids or filters (--device, --app, --all), not both.")
        }
    }

    mutating func run() async throws {
        let deletion: CrashDeletion = crashIDs.isEmpty
            ? .matching(deviceID: device, applicationID: app, includeSystem: all)
            : .ids(crashIDs)
        let json = json
        try await runCommand(command: "crash.clear", json: json) { environment, printer in
            let result = try await environment.deleteCrashes(deletion)
            try printer.success(
                command: "crash.clear",
                payload: result,
                json: json,
                human: result.deleted.isEmpty
                    ? "Nothing deleted."
                    : "Deleted \(result.deleted.count) crash\(result.deleted.count == 1 ? "" : "es")."
            )
        }
    }
}
