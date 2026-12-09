// Diagnostics export collects the Mac's logs, crash reports and daemon state: a host feature,
// absent where the client has no subprocesses (Trail Remote on iPhone and iPad).
#if canImport(Subprocess)
import Foundation
import Subprocess
#if canImport(System)
import System
#endif
import TrailInstallation
import TrailLogging

/// What a diagnostics export wrote: the archive and, section by section, what is in it.
public struct DiagnosticsExport: Codable, Hashable, Sendable {
    public struct Section: Codable, Hashable, Sendable {
        public enum Status: String, Codable, Sendable, CaseIterable {
            /// The section is in the archive.
            case collected
            /// There was nothing to collect (no daemon running, no crash report).
            case skipped
            /// Collecting it failed; `detail` says why. The archive is still valid.
            case failed
        }

        public let name: String
        public let status: Status
        public let detail: String?

        public init(name: String, status: Status, detail: String? = nil) {
            self.name = name
            self.status = status
            self.detail = detail
        }
    }

    /// The archive, a `.zip`.
    public let path: String
    public let sizeBytes: Int64
    public let sections: [Section]

    public init(path: String, sizeBytes: Int64, sections: [Section]) {
        self.path = path
        self.sizeBytes = sizeBytes
        self.sections = sections
    }
}

public extension TrailClient {
    /// Writes one `.zip` with what is needed to understand a problem on this Mac: Trail's log
    /// files, the unified log's Trail lines, the host's toolchain facts, what the daemon says
    /// about itself and its devices, the recent error lines and Trail's own crash reports.
    ///
    /// It is the thing to send when Trail misbehaves, so it works when Trail is broken: it never
    /// starts the daemon, and a section that cannot be collected is recorded as such in
    /// `manifest.json` instead of failing the export.
    ///
    /// In a release build the archive carries only Trail, by construction: Trail's
    /// log files of processes that do not reveal private values, the error lines among them, and
    /// JSON built as a `DiagnosticsFact` tree, whose text is always one of the log's typed values.
    /// No tool output, unified log, raw crash report or raw registry travels. A development build
    /// writes everything. `note` is the user's own words about the problem, written as they are
    /// to `description.txt`.
    ///
    /// `destination` is the archive's file, or a folder to put it in under a dated name.
    /// Without a destination the archive goes to `<data folder>/diagnostics/`. An existing file is
    /// never replaced.
    func exportDiagnostics(to destination: URL? = nil, note: String? = nil) async throws -> DiagnosticsExport {
        let target: URL
        if let destination {
            target = destination
        } else {
            target = TrailPaths(dataHome: configuration.dataDirectory).diagnostics
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        }
        return try await DiagnosticsExporter(environment: .live(client: self)).export(to: target, note: note)
    }

    /// The name an archive gets when its caller names only a folder: `trail-diagnostics-<UTC>.zip`.
    static func diagnosticsArchiveName(at date: Date = Date()) -> String {
        "trail-diagnostics-\(DiagnosticsExporter.stamp(date)).zip"
    }
}

/// Builds the diagnostics archive. One implementation for the CLI, the MCP tool and the desktop.
struct DiagnosticsExporter: Sendable {
    struct CommandOutcome: Sendable {
        var text: String
        /// `nil` when the command ran and exited 0.
        var failure: String?
    }

    /// Everything the exporter reads from the machine, so a test can stand in for it.
    struct Environment: Sendable {
        var dataDirectory: URL
        var homeDirectory: URL
        /// The root the host's toolchain files are read under (`/`).
        var systemRoot: URL
        var temporaryDirectory: URL
        var now: @Sendable () -> Date
        var product: [String: String]
        var run: @Sendable (_ executable: String, _ arguments: [String], _ timeout: Duration) async -> CommandOutcome
        /// Like `run`, with standard output going straight into `file`: for output with no useful
        /// upper bound (the unified log), so a long hour keeps everything it printed.
        var runToFile: @Sendable (
            _ executable: String, _ arguments: [String], _ timeout: Duration, _ file: URL
        ) async -> CommandOutcome
        var daemonStatus: @Sendable () async -> DaemonStatus
        var daemonHealth: @Sendable () async throws -> DaemonHealth?
        var hostReadiness: @Sendable () async throws -> HostReadinessReport?
        var devices: @Sendable () async throws -> DeviceList?
        /// Folder in, archive out.
        var archive: @Sendable (_ folder: URL, _ archive: URL) async throws -> Void
    }

    static let logger = TrailLogger(.diagnostics, "export")

    /// How far back the unified log is read.
    static let unifiedLogWindow = "1h"
    /// How old a crash report may be and still be collected.
    static let crashReportAge: TimeInterval = 7 * 24 * 60 * 60
    /// The most error lines `errors.txt` keeps: the newest.
    static let recentErrorLimit = 500
    /// The executables whose crash reports are Trail's own: daemon, CLI (and `trail mcp`), the app
    /// (its executable is TrailDesktop inside Trail.app) and its Quick Look extension.
    static let crashProcessPrefixes = ["traild", "trail", "TrailDesktop", "TrailQuickLookThumbnail"]

    let environment: Environment

    /// The user's description of the problem, in their own words.
    static let noteFile = "description.txt"

    func export(to destination: URL, note: String? = nil) async throws -> DiagnosticsExport {
        let date = environment.now()
        let archiveURL = try Self.archiveURL(for: destination, at: date)
        let name = "trail-diagnostics-\(Self.stamp(date))"
        let workspace = environment.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        let staging = workspace.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: workspace)
            } catch {
                Self.logger.debug(
                    "Diagnostics staging folder left behind",
                    ["path": .private(workspace.path), "error.type": .type(of: error)]
                )
            }
        }

        // Read once, from the same flag that renders every typed value of the archive: the
        // archive's mode and what its facts reveal can never disagree.
        let carriesOnlyTrail = !TrailLog.revealsPrivateValues
        let sections: [DiagnosticsExport.Section]
        if carriesOnlyTrail {
            let archive = DiagnosticsReleaseArchive(root: staging)
            sections = await collectRelease(into: archive, now: date)
            try archive.write(releaseManifest(sections, date: date), to: "manifest.json")
        } else {
            sections = await collectDevelopment(into: staging, now: date)
            try writeManifest(sections, date: date, into: staging)
        }
        // The user wrote it and chose to send it.
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            try Data((note + "\n").utf8).write(to: staging.appendingPathComponent(Self.noteFile))
        }

        let packed = workspace.appendingPathComponent("\(name).zip", isDirectory: false)
        do {
            try await environment.archive(staging, packed)
            // Fails when the file appeared meanwhile: an export never replaces a file.
            try FileManager.default.moveItem(at: packed, to: archiveURL)
        } catch {
            // The error repeats the destination the user chose: private.
            Self.logger.error(
                "Diagnostics archive could not be written",
                ["error.type": .type(of: error), "error": .private(error)]
            )
            throw TrailClientError(
                code: .internal,
                message: "The diagnostics archive could not be written.",
                details: [.init(key: "reason", value: "diagnostics_archive_failed")]
            )
        }
        let size: Int64
        do {
            size = (try FileManager.default.attributesOfItem(atPath: archiveURL.path)[.size] as? NSNumber)?
                .int64Value ?? 0
        } catch {
            Self.logger.debug("Diagnostics archive size unreadable", ["error.type": .type(of: error)])
            size = 0
        }
        Self.logger.notice("Diagnostics exported", [
            "bytes": .public(size),
            "collected": .public(sections.count { $0.status == .collected }),
            "failed": .public(sections.count { $0.status == .failed }),
        ])
        return DiagnosticsExport(path: archiveURL.path, sizeBytes: size, sections: sections)
    }

    /// Everything, as it is: the archive of a development build.
    private func collectDevelopment(into staging: URL, now: Date) async -> [DiagnosticsExport.Section] {
        var sections: [DiagnosticsExport.Section] = []
        sections.append(collectLogs(into: staging))
        sections.append(collectRecentErrors(into: staging))
        sections.append(await collectUnifiedLog(into: staging))
        sections.append(await collectHost(into: staging))
        sections.append(contentsOf: await collectDaemon(into: staging))
        sections.append(collectCrashReports(into: staging, now: now))
        return sections
    }

    // MARK: - Destination

    /// The archive's file: `destination` itself, or a dated name inside it when it is a folder.
    static func archiveURL(for destination: URL, at date: Date) throws -> URL {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory)
        if exists, isDirectory.boolValue {
            return destination
                .appendingPathComponent(TrailClient.diagnosticsArchiveName(at: date), isDirectory: false)
                .standardizedFileURL
        }
        guard !exists else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "A file already exists where the diagnostics archive would go; choose another name.",
                details: [.init(key: "field", value: "path")]
            )
        }
        guard destination.pathExtension.lowercased() == "zip" else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The diagnostics archive must be a .zip file or an existing folder.",
                details: [.init(key: "field", value: "path")]
            )
        }
        var parentIsDirectory: ObjCBool = false
        let parent = destination.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory),
              parentIsDirectory.boolValue
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The folder for the diagnostics archive does not exist.",
                details: [.init(key: "field", value: "path")]
            )
        }
        return destination.standardizedFileURL
    }

    /// `20261120T123456Z`.
    static func stamp(_ date: Date) -> String {
        TrailLogLine.format(
            TrailLogEntry(date: date, level: .debug, category: "", message: ""),
            process: "",
            processID: 0
        )
        .prefix(19)
        .filter { $0 != "-" && $0 != ":" } + "Z"
    }

    // MARK: - Logs

    var logsDirectory: URL { TrailPaths(dataHome: environment.dataDirectory).logs }

    /// Every log file, a revealing process's `.dev.log` too.
    func logFiles() -> [URL] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: logsDirectory, includingPropertiesForKeys: nil)
        } catch {
            // No folder yet is the common case on a fresh machine; `collectLogs` says so.
            Self.logger.debug(
                "No log folder to read",
                ["folder": .private(logsDirectory.path), "error.type": .type(of: error)]
            )
            return []
        }
        return files
            .filter { $0.pathExtension == "log" || $0.lastPathComponent.hasSuffix(".log.1") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func collectLogs(into staging: URL) -> DiagnosticsExport.Section {
        let files = logFiles()
        guard !files.isEmpty else {
            return .init(name: "logs", status: .skipped, detail: "No log file under \(logsDirectory.path).")
        }
        do {
            let folder = staging.appendingPathComponent("logs", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in files {
                try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
            }
            return .init(name: "logs", status: .collected, detail: "\(files.count) files")
        } catch {
            return failed("logs", error)
        }
    }

    /// The `error` and `fault` entries of every log file, oldest first, with their continuation
    /// lines: the first thing to read.
    private func collectRecentErrors(into staging: URL) -> DiagnosticsExport.Section {
        let recent = Self.recentErrors(in: logFiles())
        guard !recent.isEmpty else {
            return .init(name: "errors", status: .skipped, detail: "No error line in the log files.")
        }
        do {
            try Data((recent.joined(separator: "\n") + "\n").utf8)
                .write(to: staging.appendingPathComponent("errors.txt"))
            return .init(name: "errors", status: .collected, detail: "\(recent.count) lines")
        } catch {
            return failed("errors", error)
        }
    }

    /// The newest `recentErrorLimit` error and fault entries of `files`, oldest first.
    static func recentErrors(in files: [URL]) -> [String] {
        var entries: [String] = []
        for file in files {
            let text: String
            do {
                // Leniently: a line cut short by a killed process must not hide the file's errors.
                text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            } catch {
                logger.debug(
                    "Log file unreadable for errors.txt",
                    ["file": .private(file.lastPathComponent), "error.type": .type(of: error)]
                )
                continue
            }
            var keeping = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if let level = TrailLogLine.level(of: line) {
                    keeping = level >= .error
                    if keeping { entries.append(String(line)) }
                } else if keeping, !line.isEmpty, !entries.isEmpty {
                    entries[entries.count - 1] += "\n" + line
                }
            }
        }
        // Every entry starts with its UTC timestamp, so sorting the text sorts by time.
        return Array(entries.sorted().suffix(recentErrorLimit))
    }

    private func collectUnifiedLog(into staging: URL) async -> DiagnosticsExport.Section {
        let file = staging.appendingPathComponent("oslog.txt")
        let outcome = await environment.runToFile(
            "/usr/bin/log",
            [
                "show", "--last", Self.unifiedLogWindow, "--style", "compact", "--info", "--debug",
                "--predicate", "subsystem == \"\(TrailLog.subsystem)\"",
            ],
            .seconds(45),
            file
        )
        let size: Int64
        do {
            size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            // `log show` could not even start: there is no file.
            Self.logger.debug("Unified log file missing", ["error.type": .type(of: error)])
            size = 0
        }
        if size == 0 {
            if FileManager.default.fileExists(atPath: file.path) {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch {
                    Self.logger.debug("Empty unified log file left in the archive", ["error.type": .type(of: error)])
                }
            }
            return .init(name: "oslog", status: outcome.failure == nil ? .skipped : .failed,
                         detail: outcome.failure ?? "No Trail line in the unified log.")
        }
        // What was written stays, even when `log show` was cut short.
        return .init(name: "oslog", status: .collected, detail: outcome.failure)
    }

    // MARK: - Host

    private func collectHost(into staging: URL) async -> DiagnosticsExport.Section {
        let folder = staging.appendingPathComponent("host", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return failed("host", error)
        }
        let commands: [(file: String, executable: String, arguments: [String])] = [
            ("sw_vers.txt", "/usr/bin/sw_vers", []),
            // Not `-a`: it names the Mac, often after its owner.
            ("uname.txt", "/usr/bin/uname", ["-srm"]),
            ("xcode-select.txt", "/usr/bin/xcode-select", ["-p"]),
            ("xcodebuild-version.txt", "/usr/bin/xcodebuild", ["-version"]),
            ("xcode-system-resources.txt", "/usr/sbin/pkgutil", ["--pkg-info", "com.apple.pkg.XcodeSystemResources"]),
            ("simctl-runtimes.txt", "/usr/bin/xcrun", ["simctl", "list", "runtimes"]),
            // JSON, so the export can leave out the names users give their simulators.
            ("simctl-devices.json", "/usr/bin/xcrun", ["simctl", "list", "devices", "available", "-j"]),
        ]
        var failures: [String] = []
        for command in commands {
            let outcome = await environment.run(command.executable, command.arguments, .seconds(20))
            var text = outcome.text
            if let failure = outcome.failure {
                failures.append(command.file)
                text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "[\(failure)]\n"
            }
            do {
                try Data(text.utf8).write(to: folder.appendingPathComponent(command.file))
            } catch {
                failures.append(command.file)
            }
        }
        do {
            try Data((DiagnosticsHostFacts.read(systemRoot: environment.systemRoot).summaryLines.joined(separator: "\n") + "\n").utf8)
                .write(to: folder.appendingPathComponent("summary.txt"))
        } catch {
            failures.append("summary.txt")
        }
        return failures.isEmpty
            ? .init(name: "host", status: .collected)
            : .init(name: "host", status: .collected, detail: "Without: \(failures.joined(separator: ", ")).")
    }

    // MARK: - Daemon

    private func collectDaemon(into staging: URL) async -> [DiagnosticsExport.Section] {
        let folder = staging.appendingPathComponent("trail", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return [failed("daemon", error)]
        }

        var sections: [DiagnosticsExport.Section] = []
        let status = await environment.daemonStatus()
        sections.append(writeJSON(status, to: folder.appendingPathComponent("daemon-status.json"), section: "daemon-status"))

        // The registry names the daemon (pid, port, build, when it came up). It holds no secret:
        // the token is another file, which is never copied.
        let registry = environment.dataDirectory.appendingPathComponent("runtime/registry-v1.json")
        if FileManager.default.fileExists(atPath: registry.path) {
            do {
                try FileManager.default.copyItem(at: registry, to: folder.appendingPathComponent("registry.json"))
                sections.append(.init(name: "daemon-registry", status: .collected))
            } catch {
                sections.append(failed("daemon-registry", error))
            }
        } else {
            sections.append(.init(name: "daemon-registry", status: .skipped, detail: "No daemon registered."))
        }

        guard case .running = status else {
            let why = "The daemon is not running; the export does not start it."
            for name in ["daemon-health", "doctor", "devices"] {
                sections.append(.init(name: name, status: .skipped, detail: why))
            }
            return sections
        }
        sections.append(await daemonSection("daemon-health", limit: .seconds(5)) {
            try await environment.daemonHealth()
        } store: { try Self.encoder.encode($0).write(to: folder.appendingPathComponent("daemon-health.json")) })
        sections.append(await daemonSection("doctor", limit: .seconds(30)) {
            try await environment.hostReadiness()
        } store: { try Self.encoder.encode($0).write(to: folder.appendingPathComponent("doctor.json")) })
        sections.append(await daemonSection("devices", limit: .seconds(15)) {
            try await environment.devices()
        } store: { try Self.encoder.encode($0).write(to: folder.appendingPathComponent("devices.json")) })
        return sections
    }

    /// Asks the daemon within `limit` and hands the answer to `store`.
    func daemonSection<Value: Sendable>(
        _ name: String,
        limit: Duration,
        read: @escaping @Sendable () async throws -> Value?,
        store: (Value) throws -> Void
    ) async -> DiagnosticsExport.Section {
        do {
            let value = try await Self.withDeadline(limit, operation: read)
            guard let value else {
                return .init(name: name, status: .skipped, detail: "The daemon stopped before it answered.")
            }
            try store(value)
            return .init(name: name, status: .collected)
        } catch {
            return failed(name, error)
        }
    }

    // MARK: - Crash reports

    /// Trail's own crash reports of the last 7 days; `nil` when there is no report folder.
    func recentCrashReports(now: Date) -> [URL]? {
        let reports = environment.homeDirectory
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        guard FileManager.default.fileExists(atPath: reports.path) else { return nil }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: reports,
                includingPropertiesForKeys: [.contentModificationDateKey]
            )
        } catch {
            Self.logger.debug("Crash report folder unreadable", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
        return files.filter { file in
            let name = file.lastPathComponent
            guard ["ips", "crash", "diag"].contains(file.pathExtension),
                  Self.crashProcessPrefixes.contains(where: { name.hasPrefix($0 + "-") || name.hasPrefix($0 + "_") })
            else { return false }
            do {
                let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                return modified.map { now.timeIntervalSince($0) <= Self.crashReportAge } ?? false
            } catch {
                Self.logger.debug("Crash report date unreadable", ["error.type": .type(of: error)])
                return false
            }
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func collectCrashReports(into staging: URL, now: Date) -> DiagnosticsExport.Section {
        guard let recent = recentCrashReports(now: now) else {
            return .init(name: "crashes", status: .skipped, detail: "No crash report folder.")
        }
        guard !recent.isEmpty else {
            return .init(name: "crashes", status: .skipped, detail: "No Trail crash report in the last 7 days.")
        }
        do {
            let folder = staging.appendingPathComponent("crashes", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in recent {
                try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
            }
            return .init(name: "crashes", status: .collected, detail: "\(recent.count) reports")
        } catch {
            return failed("crashes", error)
        }
    }

    // MARK: - Manifest

    private struct Manifest: Encodable {
        let createdAt: String
        let subsystem: String
        let dataDirectory: String
        let product: [String: String]
        let limits: [String: String]
        let sections: [DiagnosticsExport.Section]
    }

    private func writeManifest(_ sections: [DiagnosticsExport.Section], date: Date, into staging: URL) throws {
        let manifest = Manifest(
            createdAt: ISO8601DateFormatter().string(from: date),
            subsystem: TrailLog.subsystem,
            dataDirectory: environment.dataDirectory.path,
            product: environment.product,
            limits: [
                "unifiedLog": "last \(Self.unifiedLogWindow)",
                "crashReports": "last 7 days",
                "recentErrors": "\(Self.recentErrorLimit) lines",
            ],
            sections: sections
        )
        try Self.encoder.encode(manifest).write(to: staging.appendingPathComponent("manifest.json"))
    }

    // MARK: - Support

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private func writeJSON(_ value: some Encodable, to file: URL, section: String) -> DiagnosticsExport.Section {
        do {
            try Self.encoder.encode(value).write(to: file)
            return .init(name: section, status: .collected)
        } catch {
            return failed(section, error)
        }
    }

    func failed(_ name: String, _ error: any Error) -> DiagnosticsExport.Section {
        Self.logger.debug(
            "Diagnostics section failed",
            ["section": .private(name), "error.type": .type(of: error), "error": .private(error)]
        )
        let text = (error as? TrailClientError).map { "\($0.code.rawValue): \($0.message)" }
            ?? String(describing: error)
        return .init(name: name, status: .failed, detail: text)
    }

    /// Runs `operation` and gives up after `limit`, so one section that hangs cannot hold the
    /// whole export.
    static func withDeadline<Value: Sendable>(
        _ limit: Duration,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await withTaskDeadline(limit, reason: "diagnostics_section_timed_out", operation: operation)
    }
}

// MARK: - The real machine

extension DiagnosticsExporter.Environment {
    static func live(client: TrailClient) -> Self {
        let executable = TrailExecutable.current
        let info = Bundle.main.infoDictionary
        var product: [String: String] = [
            "process": ProcessInfo.processInfo.processName,
            "client": client.clientKind.rawValue,
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "build": TrailBuildIdentity.current ?? "unknown",
            "version": TrailProductVersion.current.description,
        ]
        if let executable { product["executable"] = executable.path }
        if let bundleBuild = info?["CFBundleVersion"] as? String { product["bundleVersion"] = bundleBuild }
        if let traild = TrailDaemonExecutable.resolve(configured: client.configuration.daemonExecutable) {
            product["traild"] = traild.path
            product["traildBuild"] = TrailBuildIdentity.of(executableAt: traild) ?? "unreadable"
        }
        return Self(
            dataDirectory: client.configuration.dataDirectory,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            systemRoot: URL(fileURLWithPath: "/", isDirectory: true),
            temporaryDirectory: FileManager.default.temporaryDirectory,
            now: { Date() },
            product: product,
            run: { await DiagnosticsExporter.run($0, $1, timeout: $2) },
            runToFile: { await DiagnosticsExporter.run($0, $1, timeout: $2, into: $3) },
            daemonStatus: { await client.daemonStatus() },
            daemonHealth: { try await client.daemonHealth() },
            hostReadiness: { try await client.existingDaemonHostReadiness() },
            devices: { try await client.existingDaemonDevices() },
            archive: { try await DiagnosticsExporter.archive(folder: $0, to: $1) }
        )
    }
}

extension DiagnosticsExporter {
    /// Runs a host tool and returns what it printed. It never throws: a tool that is missing,
    /// fails or hangs is a fact for the report.
    static func run(_ executable: String, _ arguments: [String], timeout: Duration) async -> CommandOutcome {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return CommandOutcome(text: "", failure: "\(executable) is not on this host")
        }
        do {
            return try await withDeadline(timeout) {
                let record = try await Subprocess.run(
                    .path(.init(executable)),
                    arguments: Arguments(arguments),
                    output: .string(limit: 16 * 1_024 * 1_024),
                    error: .string(limit: 256 * 1_024)
                )
                let output = record.standardOutput ?? ""
                let errors = record.standardError ?? ""
                let text = errors.isEmpty ? output : output + (output.hasSuffix("\n") || output.isEmpty ? "" : "\n") + errors
                switch record.terminationStatus {
                case .exited(0):
                    return CommandOutcome(text: text, failure: nil)
                case let .exited(code):
                    return CommandOutcome(text: text, failure: "exited \(code)")
                case let .signaled(signal):
                    return CommandOutcome(text: text, failure: "ended by signal \(signal)")
                }
            }
        } catch let error as TrailClientError where error.code == .timeout {
            return CommandOutcome(text: "", failure: "did not finish in \(timeout)")
        } catch {
            logger.debug(
                "Diagnostics host command failed",
                ["executable": .private(executable), "error.type": .type(of: error), "error": .error(error)]
            )
            return CommandOutcome(text: "", failure: "could not run: \(error)")
        }
    }

    /// `run`, with standard output written straight into `file` as it comes.
    static func run(
        _ executable: String,
        _ arguments: [String],
        timeout: Duration,
        into file: URL
    ) async -> CommandOutcome {
        #if canImport(System)
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return CommandOutcome(text: "", failure: "\(executable) is not on this host")
        }
        do {
            let descriptor = try FileDescriptor.open(
                FilePath(file.path),
                .writeOnly,
                options: [.create, .truncate],
                permissions: [.ownerReadWrite]
            )
            return try await withDeadline(timeout) {
                let record = try await Subprocess.run(
                    .path(.init(executable)),
                    arguments: Arguments(arguments),
                    output: .fileDescriptor(descriptor, closeAfterSpawningProcess: true),
                    error: .string(limit: 256 * 1_024)
                )
                switch record.terminationStatus {
                case .exited(0):
                    return CommandOutcome(text: "", failure: nil)
                case let .exited(code):
                    return CommandOutcome(text: "", failure: "exited \(code): \(record.standardError ?? "")")
                case let .signaled(signal):
                    return CommandOutcome(text: "", failure: "ended by signal \(signal)")
                }
            }
        } catch let error as TrailClientError where error.code == .timeout {
            return CommandOutcome(text: "", failure: "did not finish in \(timeout); kept what it printed")
        } catch {
            logger.debug(
                "Diagnostics host command failed",
                ["executable": .private(executable), "error.type": .type(of: error), "error": .error(error)]
            )
            return CommandOutcome(text: "", failure: "could not run: \(error)")
        }
        #else
        // Off the Mac there is no unified log to read; the bounded runner is enough.
        var outcome = await run(executable, arguments, timeout: timeout)
        do {
            try Data(outcome.text.utf8).write(to: file)
        } catch {
            outcome.failure = "could not write \(file.lastPathComponent)"
        }
        outcome.text = ""
        return outcome
        #endif
    }

    /// `ditto`, macOS's own archiver: it keeps the folder as the archive's root. Without resource
    /// forks and extended attributes, so a quarantine mark of this Mac does not travel.
    static func archive(folder: URL, to archive: URL) async throws {
        let outcome = await run(
            "/usr/bin/ditto",
            ["-c", "-k", "--norsrc", "--noextattr", "--keepParent", folder.path, archive.path],
            timeout: .seconds(120)
        )
        guard outcome.failure == nil, FileManager.default.fileExists(atPath: archive.path) else {
            throw TrailClientError(
                code: .internal,
                message: "The diagnostics archive could not be written.",
                details: [.init(key: "reason", value: outcome.failure ?? "archive_missing")]
            )
        }
    }
}
#endif
