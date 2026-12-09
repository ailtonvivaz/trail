// Part of the Mac's diagnostics export (see DiagnosticsExporter.swift).
#if canImport(Subprocess)
import Foundation
import TrailLogging

#if canImport(Darwin)
import Darwin
#endif

/// The only writer of a release diagnostics archive.
///
/// It takes a `DiagnosticsFact`, whose text leaves come only through the log's type gate, or a
/// Trail log file that a process which does not reveal private values wrote. It has no way to
/// write a `String`, copy another file or save a tool's output, so the release path cannot reach
/// for one by mistake.
struct DiagnosticsReleaseArchive {
    /// A log file that may travel: not `<process>.dev.log`, the file of a process that reveals
    /// private values. Only `travelling(_:)` makes one.
    struct LogFile {
        let url: URL
        fileprivate init(url: URL) { self.url = url }
    }

    private let root: URL

    init(root: URL) {
        self.root = root
    }

    static func travelling(_ files: [URL]) -> [LogFile] {
        files
            .filter { !TrailFileLogSink.isRevealing(fileName: $0.lastPathComponent) }
            .map(LogFile.init(url:))
    }

    func write(_ fact: DiagnosticsFact, to path: StaticString) throws {
        let file = root.appendingPathComponent("\(path)", isDirectory: false)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fact.json().write(to: file)
    }

    func copy(_ logs: [LogFile]) throws {
        let folder = root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for log in logs {
            try FileManager.default.copyItem(at: log.url, to: folder.appendingPathComponent(log.url.lastPathComponent))
        }
    }

    /// `errors.txt`, from the same files that travel. Returns how many entries it holds.
    func writeRecentErrors(of logs: [LogFile]) throws -> Int {
        let recent = DiagnosticsExporter.recentErrors(in: logs.map(\.url))
        guard !recent.isEmpty else { return 0 }
        try Data((recent.joined(separator: "\n") + "\n").utf8).write(to: root.appendingPathComponent("errors.txt"))
        return recent.count
    }
}

// MARK: - Release sections

extension DiagnosticsExporter {
    static let sectionNames: [StaticString] = [
        "logs", "errors", "oslog", "host", "daemon", "daemon-status", "daemon-registry",
        "daemon-health", "doctor", "devices", "crashes",
    ]

    func collectRelease(into archive: DiagnosticsReleaseArchive, now: Date) async -> [DiagnosticsExport.Section] {
        var sections: [DiagnosticsExport.Section] = []
        let logs = DiagnosticsReleaseArchive.travelling(logFiles())
        if logs.isEmpty {
            sections.append(.init(name: "logs", status: .skipped, detail: "No release log file under \(logsDirectory.path)."))
        } else {
            do {
                try archive.copy(logs)
                sections.append(.init(name: "logs", status: .collected, detail: "\(logs.count) files"))
            } catch {
                sections.append(failed("logs", error))
            }
        }
        do {
            let count = try archive.writeRecentErrors(of: logs)
            sections.append(count == 0
                ? .init(name: "errors", status: .skipped, detail: "No error line in the log files.")
                : .init(name: "errors", status: .collected, detail: "\(count) lines"))
        } catch {
            sections.append(failed("errors", error))
        }
        // The unified log holds the lines of every Trail process, a revealing one's too.
        sections.append(.init(name: "oslog", status: .skipped, detail: "The unified log is left out of a release archive."))
        sections.append(await releaseSection("host", file: "host/facts.json", into: archive) { await hostFact() })
        sections.append(contentsOf: await collectReleaseDaemon(into: archive))
        sections.append(collectReleaseCrashes(into: archive, now: now))
        return sections
    }

    private func releaseSection(
        _ name: String,
        file: StaticString,
        into archive: DiagnosticsReleaseArchive,
        fact: () async -> DiagnosticsFact
    ) async -> DiagnosticsExport.Section {
        do {
            try archive.write(await fact(), to: file)
            return .init(name: name, status: .collected)
        } catch {
            return failed(name, error)
        }
    }

    // MARK: Host

    func hostFact() async -> DiagnosticsFact {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let selected = await environment.run("/usr/bin/xcode-select", ["-p"], .seconds(20))
        let selectedPath = selected.failure == nil
            ? selected.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let selectedWhere: StaticString = selectedPath.isEmpty
            ? "none" : selectedPath.hasPrefix("/Applications/") ? "applications" : "elsewhere"
        // `.../Xcode.app/Contents/Developer` → `.../Xcode.app/Contents/Info.plist`. The path is
        // read, never written.
        let selectedInfo = selectedPath.isEmpty ? nil : DiagnosticsHostFacts.plist(
            at: URL(fileURLWithPath: selectedPath, isDirectory: true)
                .deletingLastPathComponent()
                .appendingPathComponent("Info.plist")
        ).map(DiagnosticsHostFacts.BundleInfo.init)

        let package = await environment.run(
            "/usr/sbin/pkgutil", ["--pkg-info", "com.apple.pkg.XcodeSystemResources"], .seconds(20)
        )
        let packageVersion = package.failure != nil ? nil : package.text
            .split(separator: "\n")
            .first { $0.hasPrefix("version: ") }
            .map { String($0.dropFirst("version: ".count)).trimmingCharacters(in: .whitespaces) }

        let runtimes = await simulatorRuntimes()
        return .object([
            ("macOS", .object([
                ("major", .integer(os.majorVersion)),
                ("minor", .integer(os.minorVersion)),
                ("patch", .integer(os.patchVersion)),
                ("build", .version(Self.sysctlString("kern.osversion"))),
            ])),
            ("architecture", .oneOf(Self.sysctlString("hw.machine"), ["arm64", "x86_64"])),
            ("selectedXcode", .object([
                ("location", .text(.public(selectedWhere))),
                ("version", .version(selectedInfo?.shortVersion)),
                ("xcode", .version(selectedInfo?.xcode)),
                ("build", .version(selectedInfo?.xcodeBuild)),
            ])),
            ("xcodeSystemResources", .version(packageVersion)),
            ("toolchain", DiagnosticsHostFacts.read(systemRoot: environment.systemRoot).fact),
            ("simulatorRuntimes", .list(runtimes.map(\.fact))),
            ("simulators", await simulatorDevices(runtimes: runtimes)),
        ])
    }

    private struct SimulatorRuntime {
        static let platforms: [StaticString] = ["iOS", "tvOS", "watchOS", "xrOS", "visionOS"]
        var identifier: String?
        var platform: String?
        var version: String?
        var build: String?
        var isAvailable: Bool?

        var fact: DiagnosticsFact {
            .object([
                ("platform", .oneOf(platform, Self.platforms)),
                ("version", .version(version)),
                ("build", .version(build)),
                ("isAvailable", .flag(ifPresent: isAvailable)),
            ])
        }
    }

    private func simulatorRuntimes() async -> [SimulatorRuntime] {
        guard let document = await simctlJSON(["simctl", "list", "runtimes", "-j"]) else { return [] }
        return (document["runtimes"]?.array ?? []).map { runtime in
            SimulatorRuntime(
                identifier: runtime["identifier"]?.string,
                platform: runtime["platform"]?.string,
                version: runtime["version"]?.string,
                build: runtime["buildversion"]?.string,
                isAvailable: runtime["isAvailable"]?.bool
            )
        }
    }

    /// Each simulator by its UDID and state, and its runtime as platform and version. Never its
    /// name, which users choose, nor its folders.
    private func simulatorDevices(runtimes: [SimulatorRuntime]) async -> DiagnosticsFact {
        guard let document = await simctlJSON(["simctl", "list", "devices", "available", "-j"]),
              let byRuntime = document["devices"]?.object
        else { return .absent }
        var devices: [DiagnosticsFact] = []
        for identifier in byRuntime.keys.sorted() {
            let runtime = runtimes.first { $0.identifier == identifier }
            for device in byRuntime[identifier]?.array ?? [] {
                devices.append(.object([
                    ("udid", .id(device["udid"]?.string)),
                    ("state", .oneOf(device["state"]?.string, ["Booted", "Shutdown", "Booting", "ShuttingDown", "Creating"])),
                    ("platform", runtime.map { .oneOf($0.platform, SimulatorRuntime.platforms) } ?? .absent),
                    ("runtimeVersion", .version(runtime?.version)),
                ]))
            }
        }
        return .list(devices)
    }

    private func simctlJSON(_ arguments: [String]) async -> DiagnosticsJSON? {
        let outcome = await environment.run("/usr/bin/xcrun", arguments, .seconds(20))
        guard outcome.failure == nil else {
            Self.logger.debug("simctl gave no list for the diagnostics", ["arguments.count": .public(arguments.count)])
            return nil
        }
        do {
            return try DiagnosticsJSON(parsing: Data(outcome.text.utf8))
        } catch {
            Self.logger.debug("simctl list is not JSON", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
    }

    static func sysctlString(_ name: String) -> String? {
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        return nil
        #endif
    }

    // MARK: Daemon

    private func collectReleaseDaemon(into archive: DiagnosticsReleaseArchive) async -> [DiagnosticsExport.Section] {
        var sections: [DiagnosticsExport.Section] = []
        let status = await environment.daemonStatus()
        sections.append(await releaseSection("daemon-status", file: "trail/daemon-status.json", into: archive) {
            Self.fact(status)
        })

        let registry = environment.dataDirectory.appendingPathComponent("runtime/registry-v1.json")
        if FileManager.default.fileExists(atPath: registry.path) {
            do {
                let document = try DiagnosticsJSON(parsing: try Data(contentsOf: registry))
                try archive.write(Self.registryFact(document), to: "trail/registry.json")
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
        } store: { try archive.write(Self.fact($0), to: "trail/daemon-health.json") })
        sections.append(await daemonSection("doctor", limit: .seconds(30)) {
            try await environment.hostReadiness()
        } store: { try archive.write(Self.fact($0), to: "trail/doctor.json") })
        sections.append(await daemonSection("devices", limit: .seconds(15)) {
            try await environment.devices()
        } store: { try archive.write(Self.fact($0), to: "trail/devices.json") })
        return sections
    }

    static let adapterIDs: [StaticString] = ["ios-simulator", "android-emulator"]

    static func fact(_ status: DaemonStatus) -> DiagnosticsFact {
        switch status {
        case .stopped:
            return .object([("state", .text(.public("stopped")))])
        case .indeterminate:
            // Its reason is free text: left out.
            return .object([("state", .text(.public("indeterminate")))])
        case let .running(daemon):
            return .object([
                ("state", .text(.public("running"))),
                ("pid", .integer(daemon.processID)),
                ("port", .integer(daemon.baseURL.port)),
                ("daemonBootId", .id(daemon.daemonBootID)),
                ("protocolVersion", fact(daemon.protocolVersion)),
            ])
        }
    }

    static func fact(_ version: TrailProtocolVersion) -> DiagnosticsFact {
        .object([("major", .integer(version.major)), ("minor", .integer(version.minor))])
    }

    static func fact(_ metadata: ResponseMetadata) -> DiagnosticsFact {
        .object([
            ("protocolVersion", fact(metadata.protocolVersion)),
            ("correlationId", .id(metadata.correlationID)),
        ])
    }

    /// Its code, when it is one of Trail's; never its message or fields.
    static func fact(_ diagnostic: SafeDiagnostic?) -> DiagnosticsFact {
        guard let diagnostic else { return .absent }
        return .object([
            ("code", TrailClientErrorCode(rawValue: diagnostic.code).map { .value($0) } ?? .text(.public("other"))),
        ])
    }

    static func fact(_ health: DaemonHealth) -> DiagnosticsFact {
        .object([
            ("daemonBootId", .id(health.daemonBootID)),
            ("adapters", .list(health.adapters.map { adapter in
                .object([
                    ("adapterId", .oneOf(adapter.adapterID, adapterIDs)),
                    ("status", .value(adapter.status)),
                    ("diagnostic", fact(adapter.diagnostic)),
                ])
            })),
            ("metadata", fact(health.metadata)),
        ])
    }

    static func fact(_ report: HostReadinessReport) -> DiagnosticsFact {
        .object([
            ("canUseTrail", .flag(report.canUseTrail)),
            ("configurationRequired", .flag(report.configurationRequired)),
            ("probes", .list(report.probes.map { probe in
                .object([
                    ("adapterId", .oneOf(probe.adapterID, adapterIDs)),
                    ("platform", .value(probe.platform)),
                    ("status", .value(probe.status)),
                    ("availableDeviceCount", .integer(probe.availableDeviceCount)),
                    ("diagnostic", fact(probe.diagnostic)),
                    ("setupReason", .value(probe.setupReason)),
                    // Never its path or how it was picked: versions only.
                    ("toolchain", probe.toolchain.map { toolchain in
                        .object([
                            ("version", .version(toolchain.version)),
                            ("build", .version(toolchain.build)),
                            ("payloadSkew", .flag(toolchain.payloadSkew != nil)),
                        ])
                    } ?? .absent),
                ])
            })),
            ("metadata", fact(report.metadata)),
        ])
    }

    /// Never a device's name, reference, runtime or hardware model.
    static func fact(_ list: DeviceList) -> DiagnosticsFact {
        .object([
            ("devices", .list(list.devices.map { device in
                .object([
                    ("deviceId", .id(device.deviceID)),
                    ("platform", .value(device.platform)),
                    ("environment", .value(device.environment)),
                    ("observedState", .value(device.observedState)),
                    ("bootIdentity", .id(device.bootIdentity)),
                    ("sessionReadiness", .value(device.sessionReadiness)),
                    ("diagnostic", fact(device.diagnostic)),
                    ("observedMonotonicNanoseconds", .integer(device.observedMonotonicNanoseconds)),
                ])
            })),
            ("diagnostics", .list(list.diagnostics.map { fact($0) })),
            ("notConfigured", .list(list.notConfigured.map { setup in
                .object([
                    ("adapterId", .oneOf(setup.adapterID, adapterIDs)),
                    ("platform", .value(setup.platform)),
                    ("reason", .value(setup.reason)),
                ])
            })),
            ("configurationRequired", .flag(list.configurationRequired)),
            ("metadata", fact(list.metadata)),
        ])
    }

    /// The registry's numbers and ids; never its URL, host or token path.
    static func registryFact(_ document: DiagnosticsJSON) -> DiagnosticsFact {
        func time(_ value: DiagnosticsJSON?) -> DiagnosticsFact {
            if let seconds = value?.integer { return .number(seconds) }
            // The daemon writes its dates as ISO 8601: kept as a number, never as the text.
            if let text = value?.string, let date = ISO8601DateFormatter().date(from: text) {
                return .number(Int64(date.timeIntervalSince1970))
            }
            return .absent
        }
        return .object([
            ("schemaVersion", .integer(document["schemaVersion"]?.integer)),
            ("pid", .integer(document["pid"]?.integer)),
            ("protocolVersion", document["protocolVersion"].map { version in
                .object([
                    ("major", .integer(version["major"]?.integer)),
                    ("minor", .integer(version["minor"]?.integer)),
                ])
            } ?? .absent),
            ("daemonBootId", .id(document["daemonBootId"]?.string)),
            ("buildIdentity", .id(document["buildIdentity"]?.string)),
            ("createdAt", time(document["createdAt"])),
            ("readyAt", time(document["readyAt"])),
        ])
    }

    // MARK: Crash reports

    static let crashProcesses: [StaticString] = ["traild", "trail", "TrailDesktop", "TrailQuickLookThumbnail"]
    static let exceptionTypes: [StaticString] = [
        "EXC_CRASH", "EXC_BAD_ACCESS", "EXC_BREAKPOINT", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC",
        "EXC_GUARD", "EXC_RESOURCE",
    ]
    static let signals: [StaticString] = [
        "SIGABRT", "SIGSEGV", "SIGBUS", "SIGTRAP", "SIGILL", "SIGKILL", "SIGFPE",
    ]
    /// The most frames of the crashed thread a summary keeps.
    static let crashFrameLimit = 64

    private func collectReleaseCrashes(into archive: DiagnosticsReleaseArchive, now: Date) -> DiagnosticsExport.Section {
        guard let recent = recentCrashReports(now: now) else {
            return .init(name: "crashes", status: .skipped, detail: "No crash report folder.")
        }
        guard !recent.isEmpty else {
            return .init(name: "crashes", status: .skipped, detail: "No Trail crash report in the last 7 days.")
        }
        var reports: [DiagnosticsFact] = []
        var unparsed = 0
        var otherFormats = 0
        for file in recent {
            guard file.pathExtension == "ips" else {
                otherFormats += 1
                continue
            }
            if let report = Self.crashFact(file) {
                reports.append(report)
            } else {
                unparsed += 1
            }
        }
        do {
            try archive.write(.object([
                ("reports", .list(reports)),
                ("unparsed", .integer(unparsed)),
                ("otherFormats", .integer(otherFormats)),
            ]), to: "crashes/summary.json")
            return .init(name: "crashes", status: .collected, detail: "\(recent.count) reports")
        } catch {
            return failed("crashes", error)
        }
    }

    /// What a Trail `.ips` report says in numbers and closed sets: which process, when, the
    /// exception, and the crashed thread as image and offset pairs with the images' UUIDs. Never a
    /// symbol, a path, the application specific text, or a thread or queue name. `nil` when the
    /// report cannot be read as one.
    static func crashFact(_ file: URL) -> DiagnosticsFact? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            logger.debug("Crash report unreadable", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
        // One header line, then the body.
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        let header: DiagnosticsJSON
        let body: DiagnosticsJSON
        do {
            header = try DiagnosticsJSON(parsing: data[..<newline])
            body = try DiagnosticsJSON(parsing: data[data.index(after: newline)...])
        } catch {
            logger.debug("Crash report is not an .ips pair", ["error.type": .type(of: error), "error": .error(error)])
            return nil
        }
        let name = file.lastPathComponent
        let process = crashProcesses.first { prefix in
            name.hasPrefix("\(prefix)-") || name.hasPrefix("\(prefix)_")
        }
        var modified: Int64?
        do {
            modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                .map { Int64($0.timeIntervalSince1970) }
        } catch {
            logger.debug("Crash report date unreadable", ["error.type": .type(of: error)])
        }

        let threads = body["threads"]?.array ?? []
        let crashed = threads.first { $0["triggered"]?.bool == true }
            ?? body["faultingThread"]?.integer.flatMap { index in
                threads.indices.contains(Int(index)) ? threads[Int(index)] : nil
            }
        let frames = Array((crashed?["frames"]?.array ?? []).prefix(crashFrameLimit))
        let images = body["usedImages"]?.array ?? []
        let referenced = Set(frames.compactMap { $0["imageIndex"]?.integer }).sorted()
        let exception = body["exception"]

        return .object([
            ("process", process.map { .text(.public($0)) } ?? .text(.public("other"))),
            ("modifiedAt", .integer(modified)),
            ("bugType", .version(header["bug_type"]?.string ?? body["bug_type"]?.string)),
            ("exceptionType", .oneOf(exception?["type"]?.string, exceptionTypes)),
            ("signal", .oneOf(exception?["signal"]?.string, signals)),
            ("frames", .list(frames.map { frame in
                .object([
                    ("image", .integer(frame["imageIndex"]?.integer)),
                    ("offset", .integer(frame["imageOffset"]?.integer)),
                ])
            })),
            ("images", .list(referenced.map { index in
                let image = images.indices.contains(Int(index)) ? images[Int(index)] : nil
                return .object([
                    ("index", .number(index)),
                    ("uuid", .id(image?["uuid"]?.string)),
                    ("kind", imageKind(image)),
                ])
            })),
        ])
    }

    private static func imageKind(_ image: DiagnosticsJSON?) -> DiagnosticsFact {
        let path = image?["path"]?.string
        let name = image?["name"]?.string ?? path.map { URL(fileURLWithPath: $0).lastPathComponent }
        if let name, let trail = crashProcesses.first(where: { $0.description == name }) {
            return .text(.public(trail))
        }
        if let path, path.hasPrefix("/usr/lib/") || path.hasPrefix("/System/") {
            return .text(.public("system"))
        }
        return .text(.public("other"))
    }

    // MARK: Manifest

    func releaseManifest(_ sections: [DiagnosticsExport.Section], date: Date) -> DiagnosticsFact {
        let product = environment.product
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return .object([
            ("createdAt", .number(Int64(date.timeIntervalSince1970))),
            ("subsystem", .text(.public("app.vivaz.trail"))),
            ("carriesOnlyTrail", .flag(true)),
            ("product", .object([
                ("process", .oneOf(product["process"], ["trail", "traild", "TrailDesktop"])),
                ("client", .value(product["client"].flatMap(TrailClientKind.init(rawValue:)))),
                ("build", .id(product["build"])),
                ("traildBuild", .id(product["traildBuild"])),
                ("version", .version(product["version"])),
                ("bundleVersion", .version(product["bundleVersion"])),
                ("os", .object([
                    ("major", .integer(os.majorVersion)),
                    ("minor", .integer(os.minorVersion)),
                    ("patch", .integer(os.patchVersion)),
                ])),
            ])),
            ("limits", .object([
                ("crashReportDays", .integer(Int(Self.crashReportAge / (24 * 60 * 60)))),
                ("recentErrorLines", .integer(Self.recentErrorLimit)),
            ])),
            // No detail: it can repeat an error's words.
            ("sections", .list(sections.map { section in
                .object([
                    ("name", .oneOf(section.name, Self.sectionNames)),
                    ("status", .value(section.status)),
                ])
            })),
        ])
    }
}
#endif
