import Foundation
import Testing
@testable import TrailClient
import TrailLogging

// Unpacks an archive the exporter wrote: `ditto` on the Mac, `unzip` elsewhere (the exporter's own
// archiver differs the same way).
#if canImport(Darwin)
    private let unzipTool = "/usr/bin/ditto"
    private func unzipArguments(_ archive: String, _ target: String) -> [String] { ["-x", "-k", archive, target] }
#else
    private let unzipTool = "/usr/bin/unzip"
    private func unzipArguments(_ archive: String, _ target: String) -> [String] { ["-q", archive, "-d", target] }
#endif

@Suite("Diagnostics export in a development build", .developmentLogging)
struct DiagnosticsExporterTests {
    @Test("with the daemon stopped the archive is still complete, and says what it left out")
    func daemonStopped() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeLog("daemon.log", """
            2026-11-20T12:00:00.000Z debug   daemon[1] daemon.bootstrap: step
            2026-11-20T12:00:01.000Z error   daemon[1] runtime.session: Session failed
            \tdetail on the next line
            2026-11-20T12:00:02.000Z notice  daemon[1] daemon.bootstrap: Daemon stopped

            """)
        let environment = fixture.environment(status: .stopped)

        let export = try await DiagnosticsExporter(environment: environment).export(to: fixture.output)

        #expect(export.path.hasSuffix(".zip"))
        #expect(FileManager.default.fileExists(atPath: export.path))
        let status = Dictionary(uniqueKeysWithValues: export.sections.map { ($0.name, $0.status) })
        #expect(status["logs"] == .collected)
        #expect(status["errors"] == .collected)
        #expect(status["host"] == .collected)
        #expect(status["oslog"] == .collected, "A cut-short unified log keeps what it printed.")
        #expect(status["daemon-status"] == .collected)
        #expect(status["doctor"] == .skipped)
        #expect(status["devices"] == .skipped)
        #expect(fixture.daemonCalls.value == 0, "The export must never reach a daemon it did not find running.")

        let files = try fixture.unzip(export.path)
        #expect(files.keys.contains { $0.hasSuffix("/manifest.json") })
        #expect(files.keys.contains { $0.hasSuffix("/logs/daemon.log") })
        let errors = try #require(files.first { $0.key.hasSuffix("/errors.txt") }?.value)
        #expect(errors == "2026-11-20T12:00:01.000Z error   daemon[1] runtime.session: Session failed\n\tdetail on the next line\n")
        let manifest = try #require(files.first { $0.key.hasSuffix("/manifest.json") }?.value)
        #expect(manifest.contains("\"subsystem\" : \"app.vivaz.trail\""))
        #expect(manifest.contains("the export does not start it"))
    }

    @Test("a log file that is not valid UTF-8 still gives its errors; the Quick Look extension's crashes travel")
    func lenientLogsAndCrashNames() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var bytes = Data("2026-11-20T12:00:01.000Z error   daemon[1] daemon.transport: Listener failed\n".utf8)
        bytes.append(contentsOf: [0xE2, 0x82])
        bytes.append(Data("\n".utf8))
        let logs = fixture.data.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try bytes.write(to: logs.appendingPathComponent("daemon.log"))
        let reports = fixture.home.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: reports.appendingPathComponent("TrailQuickLookThumbnail-2026-11-20-120000.ips"))
        try Data("{}".utf8).write(to: reports.appendingPathComponent("Safari-2026-11-20-120000.ips"))

        let export = try await DiagnosticsExporter(environment: fixture.environment(status: .stopped))
            .export(to: fixture.output)

        let files = try fixture.unzip(export.path)
        #expect(files.first { $0.key.hasSuffix("/errors.txt") }?.value.contains("Listener failed") == true)
        #expect(files.keys.contains { $0.hasSuffix("/crashes/TrailQuickLookThumbnail-2026-11-20-120000.ips") })
        #expect(!files.keys.contains { $0.contains("Safari") })
    }

    @Test("the daemon's token and device credentials never travel")
    func noSecrets() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let token = "token-\(UUID().uuidString)"
        let runtime = fixture.data.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtime.appendingPathComponent("credentials"),
            withIntermediateDirectories: true
        )
        try Data(token.utf8).write(to: runtime.appendingPathComponent("credentials/token"))
        try Data(#"{"pid":42,"tokenRelativePath":"credentials/token"}"#.utf8)
            .write(to: runtime.appendingPathComponent("registry-v1.json"))
        try fixture.writeLog("cli.log", "2026-11-20T12:00:00.000Z notice  cli[2] cli: Command started\n")

        let export = try await DiagnosticsExporter(environment: fixture.environment(status: .stopped))
            .export(to: fixture.output)

        let files = try fixture.unzip(export.path)
        #expect(files.keys.contains { $0.hasSuffix("/trail/registry.json") })
        #expect(!files.values.contains { $0.contains(token) })
        #expect(!files.keys.contains { $0.contains("credentials") })
    }

    @Test("with the daemon running it asks it for health, doctor and devices")
    func daemonRunning() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let running = DaemonStatus.running(RunningDaemon(
            daemonBootID: "boot",
            processID: 42,
            baseURL: URL(string: "http://127.0.0.1:1")!,
            protocolVersion: TrailProtocolVersion(major: 0, minor: 1)
        ))

        let export = try await DiagnosticsExporter(environment: fixture.environment(status: running))
            .export(to: fixture.output)

        #expect(fixture.daemonCalls.value == 3)
        // The fakes answer nil, as a daemon that stopped between the status and the call does.
        let status = Dictionary(uniqueKeysWithValues: export.sections.map { ($0.name, $0.status) })
        #expect(status["daemon-health"] == .skipped)
        #expect(status["doctor"] == .skipped)
    }

    @Test("a destination folder gets a dated name; anything else must be a .zip in a folder that exists")
    func destination() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let date = Date(timeIntervalSince1970: 1_795_178_096)
        let inFolder = try DiagnosticsExporter.archiveURL(for: fixture.output, at: date)
        #expect(inFolder.lastPathComponent == "trail-diagnostics-20261120T123456Z.zip")

        let named = fixture.output.appendingPathComponent("for-support.zip")
        #expect(try DiagnosticsExporter.archiveURL(for: named, at: date) == named.standardizedFileURL)

        #expect(throws: TrailClientError.self) {
            try DiagnosticsExporter.archiveURL(for: fixture.output.appendingPathComponent("notes.txt"), at: date)
        }
        #expect(throws: TrailClientError.self) {
            try DiagnosticsExporter.archiveURL(for: fixture.output.appendingPathComponent("missing/x.zip"), at: date)
        }
        try Data().write(to: named)
        #expect(throws: TrailClientError.self, "An existing file is never replaced.") {
            try DiagnosticsExporter.archiveURL(for: named, at: date)
        }
    }

    @Test("the host summary reads the toolchain files that decide what Trail can do")
    func hostSummary() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let framework = fixture.system
            .appendingPathComponent("Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleShortVersionString": "1051.17",
            "CFBundleVersion": "1051.17.7",
            "DTPlatformVersion": "27.2",
            "DTXcode": "2720",
            "DTXcodeBuild": "27C50",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: framework.appendingPathComponent("Info.plist"))
        let guest = fixture.system.appendingPathComponent(
            "Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Platforms/iphoneos/usr/libexec"
        )
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        try Data().write(to: guest.appendingPathComponent("dtuhidd"))

        let lines = DiagnosticsHostFacts.read(systemRoot: fixture.system).summaryLines

        #expect(lines.contains("CoreSimulator: 1051.17 (1051.17.7) DTXcode=2720 DTXcodeBuild=27C50 DTPlatformVersion=27.2"))
        #expect(lines.contains("CoreDevice: absent"))
        #expect(lines.contains("guest dtuhidd: present"))
        #expect(lines.contains("guest dtpasteboardd: absent"))
        #expect(lines.contains("DeviceKit: absent"))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private struct Fixture {
    let root: URL
    var data: URL { root.appendingPathComponent("data", isDirectory: true) }
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    var system: URL { root.appendingPathComponent("system", isDirectory: true) }
    var output: URL { root.appendingPathComponent("out", isDirectory: true) }
    var temporary: URL { root.appendingPathComponent("tmp", isDirectory: true) }
    let daemonCalls = Counter()

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-diagnostics-tests-\(UUID().uuidString)", isDirectory: true)
        for folder in [data, home, system, output, temporary] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func writeLog(_ name: String, _ text: String) throws {
        let logs = data.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: logs.appendingPathComponent(name))
    }

    func environment(
        status: DaemonStatus,
        product: [String: String] = ["process": "tests"],
        answers: [String: String] = [:],
        health: DaemonHealth? = nil,
        readiness: HostReadinessReport? = nil,
        devices: DeviceList? = nil
    ) -> DiagnosticsExporter.Environment {
        let calls = daemonCalls
        return DiagnosticsExporter.Environment(
            dataDirectory: data,
            homeDirectory: home,
            systemRoot: system,
            temporaryDirectory: temporary,
            now: { Date(timeIntervalSince1970: 1_795_178_096) },
            product: product,
            run: { executable, arguments, _ in
                // What a host tool prints for this command line, or the command line itself.
                let command = ([executable] + arguments).joined(separator: " ")
                return .init(text: answers[command] ?? "\(command)\n", failure: nil)
            },
            runToFile: { executable, arguments, _, file in
                do {
                    try Data("\(executable) \(arguments.joined(separator: " "))\n".utf8).write(to: file)
                    // As `log show` does when it is cut short: what it printed stays.
                    return .init(text: "", failure: "did not finish in 45 seconds; kept what it printed")
                } catch {
                    return .init(text: "", failure: "could not write")
                }
            },
            daemonStatus: { status },
            daemonHealth: { calls.increment(); return health },
            hostReadiness: { calls.increment(); return readiness },
            devices: { calls.increment(); return devices },
            archive: { try await DiagnosticsExporter.archive(folder: $0, to: $1) }
        )
    }

    /// Every file of the archive, by its path inside it.
    func unzip(_ archive: String) throws -> [String: String] {
        let target = root.appendingPathComponent("unzipped-\(UUID().uuidString)", isDirectory: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: unzipTool)
        process.arguments = unzipArguments(archive, target.path)
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        var files: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(at: target, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let relative = String(url.standardizedFileURL.path.dropFirst(target.standardizedFileURL.path.count))
            files[relative] = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        }
        return files
    }
}

/// What a release build's archive holds. The test build reveals private values, so each test
/// runs as a release process does.
@Suite("Diagnostics export in a release build", .releaseLogging)
struct DiagnosticsReleaseArchiveTests {
    private static let project = "AcmeBank"
    private let simulatorID = UUID().uuidString
    private let imageUUID = UUID().uuidString

    @Test("nothing of the user's project travels, wherever the exporter reads it")
    func nothingOfTheProject() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try plantProject(in: fixture)

        let export = try await DiagnosticsExporter(environment: releaseEnvironment(fixture, status: running))
            .export(to: fixture.output, note: "\(Self.project) crashes on login")
        let files = try fixture.unzip(export.path)

        try expectOnlyTrail(files)
        #expect(files.keys.contains { $0.hasSuffix("/description.txt") }, "The user's own note travels as written.")
        #expect(files.keys.contains { $0.hasSuffix("/logs/daemon.log") })
        #expect(!files.keys.contains { $0.contains(".dev.log") }, "A revealing process's log never travels.")
        #expect(!files.keys.contains { $0.hasSuffix("/oslog.txt") })
        #expect(files.keys.filter { $0.contains("/host/") }.map { $0.components(separatedBy: "/").last } == ["facts.json"])
        #expect(files.keys.filter { $0.contains("/crashes/") }.map { $0.components(separatedBy: "/").last } == ["summary.json"])
        #expect(files.first { $0.key.hasSuffix("/errors.txt") }?.value.contains("Listener failed") == true)
        let status = Dictionary(uniqueKeysWithValues: export.sections.map { ($0.name, $0.status) })
        #expect(status["oslog"] == .skipped)
        #expect(status["devices"] == .collected)
        #expect(status["crashes"] == .collected)

        // A status whose reason is free text says only its state.
        let indeterminate = try await DiagnosticsExporter(environment: releaseEnvironment(
            fixture,
            status: .indeterminate("registry at /Users/someone/\(Self.project) unreadable")
        )).export(to: fixture.output.appendingPathComponent("indeterminate.zip"))
        let second = try fixture.unzip(indeterminate.path)
        try expectOnlyTrail(second)
        #expect(second.first { $0.key.hasSuffix("/trail/daemon-status.json") }?.value.contains("\"indeterminate\"") == true)
    }

    @Test("the typed files say what support needs: ids, states, frames and sections")
    func typedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try plantProject(in: fixture)

        let export = try await DiagnosticsExporter(environment: releaseEnvironment(fixture, status: running))
            .export(to: fixture.output)
        let files = try fixture.unzip(export.path)
        func json(_ suffix: String) throws -> [String: Any] {
            let text = try #require(files.first { $0.key.hasSuffix(suffix) }?.value)
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        let devices = try #require(try json("/trail/devices.json")["devices"] as? [[String: Any]])
        #expect(devices.first?["deviceId"] as? String == "ios-simulator:\(simulatorID)")
        #expect(devices.first?["observedState"] as? String == "started")
        #expect((devices.last?["deviceId"] as? String)?.hasPrefix("android-emulator:<hash:") == true)
        #expect(devices.allSatisfy { $0["name"] == nil && $0["reference"] == nil && $0["runtime"] == nil })
        #expect((devices.first?["diagnostic"] as? [String: Any])?["code"] as? String == "device_not_ready")

        let host = try json("/host/facts.json")
        let simulators = try #require(host["simulators"] as? [[String: Any]])
        #expect(simulators.first?["udid"] as? String == simulatorID)
        #expect(simulators.first?["state"] as? String == "Booted")
        #expect(simulators.first?["platform"] as? String == "iOS")
        #expect(simulators.first?["runtimeVersion"] as? String == "26.2")
        #expect(host["xcodeSystemResources"] as? String == "27.0.0.0.1")
        #expect((host["selectedXcode"] as? [String: Any])?["location"] as? String == "elsewhere")
        let xcodes = try #require((host["toolchain"] as? [String: Any])?["xcodesInApplications"] as? [[String: Any]])
        #expect(xcodes.first?["version"] as? String == "27.2")

        let crashes = try json("/crashes/summary.json")
        let report = try #require((crashes["reports"] as? [[String: Any]])?.first)
        #expect(report["process"] as? String == "traild")
        #expect(report["exceptionType"] as? String == "EXC_CRASH")
        #expect(report["signal"] as? String == "SIGABRT")
        let frames = try #require(report["frames"] as? [[String: Any]])
        #expect(frames.first?["offset"] as? Int == 1234)
        let images = try #require(report["images"] as? [[String: Any]])
        #expect(images.first?["uuid"] as? String == imageUUID)
        #expect(images.first?["kind"] as? String == "traild")
        #expect(images.last?["kind"] as? String == "system")
        #expect(crashes["unparsed"] as? Int == 1)
        #expect(crashes["otherFormats"] as? Int == 1)

        let registry = try json("/trail/registry.json")
        #expect(registry["pid"] as? Int == 42)
        #expect(registry["createdAt"] as? Int == 1_795_176_000)
        #expect(Set(registry.keys) == ["schemaVersion", "pid", "protocolVersion", "daemonBootId", "buildIdentity", "createdAt", "readyAt"])

        let manifest = try json("/manifest.json")
        #expect(manifest["subsystem"] as? String == TrailLog.subsystem)
        let sections = try #require(manifest["sections"] as? [[String: Any]])
        #expect(sections.contains { $0["name"] as? String == "oslog" && $0["status"] as? String == "skipped" })
        #expect(sections.contains { $0["name"] as? String == "devices" && $0["status"] as? String == "collected" })
        #expect(sections.allSatisfy { Set($0.keys) == ["name", "status"] }, "A release section carries no free text.")
        #expect((manifest["product"] as? [String: Any])?["client"] as? String == "cli")
    }

    @Test("a fact tree writes sorted JSON and leaves absent values out")
    func factSerialization() throws {
        let fact = DiagnosticsFact.object([
            ("b", .number(1)),
            ("a", .absent),
            ("c", .list([.flag(true), .text(.public("x")), .absent])),
            ("d", .object([("e", .absent), ("f", .oneOf(Self.project, ["iOS"]))])),
        ])
        let text = String(decoding: try fact.json(), as: UTF8.self)
        #expect(text == """
            {
              "b" : 1,
              "c" : [
                true,
                "x",
                null
              ],
              "d" : {
                "f" : "other"
              }
            }

            """)
    }

    // MARK: - The planted project

    private var running: DaemonStatus {
        .running(RunningDaemon(
            daemonBootID: UUID().uuidString,
            processID: 42,
            baseURL: URL(string: "http://127.0.0.1:4242")!,
            protocolVersion: TrailProtocolVersion(major: 0, minor: 1)
        ))
    }

    /// The user's project in every file and tool output the exporter reads.
    private func plantProject(in fixture: Fixture) throws {
        let user = NSUserName()
        let home = NSHomeDirectory()
        try fixture.writeLog("daemon.dev.log", """
            2026-11-20T12:00:00.000Z error   daemon[1] ios.app: Launch failed bundle=com.\(Self.project.lowercased()).app path=\(home)/\(Self.project)/App.app user=\(user)

            """)
        try fixture.writeLog("daemon.dev.log.1", "2026-11-20T11:00:00.000Z debug   daemon[1] ios.app: \(Self.project)\n")
        try fixture.writeLog("daemon.log", """
            2026-11-20T12:00:01.000Z error   daemon[2] daemon.transport: Listener failed bundle=<hash:0011aabb>
            2026-11-20T12:00:02.000Z notice  daemon[2] daemon.bootstrap: Daemon started

            """)

        let runtime = fixture.data.appendingPathComponent("runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try Data("""
            {"schemaVersion":1,"pid":42,"protocolVersion":{"major":0,"minor":1},
             "processStartIdentity":"\(Self.project)","daemonBootId":"\(UUID().uuidString)",
             "baseUrl":"http://\(Self.project).local:4242","canonicalHost":"\(Self.project).local",
             "tokenRelativePath":"credentials/\(Self.project)","createdAt":"2026-11-20T12:00:00Z",
             "readyAt":"2026-11-20T12:00:01Z","buildIdentity":"\(Self.project)-build",
             "project":"\(home)/\(Self.project)"}
            """.utf8).write(to: runtime.appendingPathComponent("registry-v1.json"))

        // A renamed Xcode: its version travels, its file name does not.
        let xcode = fixture.system.appendingPathComponent("Applications/Xcode-\(Self.project).app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: xcode, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": "27.2", "DTXcode": "2720", "DTXcodeBuild": "27C50"],
            format: .xml,
            options: 0
        ).write(to: xcode.appendingPathComponent("Info.plist"))

        let reports = fixture.home.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let header = #"{"app_name":"traild","bug_type":"309","name":"traild","procPath":"\#(home)/\#(Self.project)/traild"}"#
        let body = """
            {"procPath":"\(home)/\(Self.project)/traild","asi":{"\(Self.project)":["\(Self.project) said no"]},
             "exception":{"type":"EXC_CRASH","signal":"SIGABRT"},"faultingThread":0,
             "threads":[{"triggered":true,"name":"\(Self.project) worker","queue":"com.\(Self.project).queue",
               "frames":[{"imageOffset":1234,"imageIndex":0,"symbol":"\(Self.project).login()"},
                         {"imageOffset":99,"imageIndex":1,"symbol":"abort"}]}],
             "usedImages":[{"uuid":"\(imageUUID)","path":"\(home)/\(Self.project)/traild","name":"traild"},
                           {"uuid":"\(UUID().uuidString)","path":"/usr/lib/system/libsystem_c.dylib","name":"libsystem_c.dylib"}]}
            """
        try Data((header + "\n" + body).utf8).write(to: reports.appendingPathComponent("traild-2026-11-20-120000.ips"))
        try Data("not a report \(Self.project)".utf8).write(to: reports.appendingPathComponent("traild-2026-11-20-110000.ips"))
        try Data("Process: \(Self.project)".utf8).write(to: reports.appendingPathComponent("trail-2026-11-20-100000.crash"))
    }

    private func releaseEnvironment(_ fixture: Fixture, status: DaemonStatus) -> DiagnosticsExporter.Environment {
        let home = NSHomeDirectory()
        let project = Self.project
        let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "\(project)-request")
        let leak = SafeDiagnostic(
            code: "\(project)_code",
            message: "\(project) failed at \(home)/\(project)",
            fields: [.init(key: "bundle", value: "com.\(project).app")]
        )
        let runtimeID = "com.apple.CoreSimulator.SimRuntime.iOS-26-2"
        return fixture.environment(
            status: status,
            product: [
                "process": "trail", "client": "cli", "build": "\(project)-build",
                "executable": "\(home)/\(project)/trail", "traild": "\(home)/\(project)/traild",
                "os": "Version 27.2 (\(project))", "version": "1.0",
            ],
            answers: [
                "/usr/bin/xcode-select -p": "\(home)/\(project)/Xcode.app/Contents/Developer\n",
                "/usr/sbin/pkgutil --pkg-info com.apple.pkg.XcodeSystemResources":
                    "package-id: com.apple.pkg.XcodeSystemResources\nversion: 27.0.0.0.1\nvolume: /\nlocation: \(project)\n",
                "/usr/bin/xcrun simctl list runtimes -j": """
                    {"runtimes":[{"platform":"iOS","version":"26.2","buildversion":"23C54","isAvailable":true,
                      "identifier":"\(runtimeID)","name":"iOS 26.2","bundlePath":"\(home)/\(project)/iOS.simruntime"}]}
                    """,
                "/usr/bin/xcrun simctl list devices available -j": """
                    {"devices":{"\(runtimeID)":[{"udid":"\(simulatorID)","state":"Booted","name":"\(project) QA iPhone",
                      "dataPath":"\(home)/Library/Developer/CoreSimulator/Devices/\(simulatorID)/data",
                      "logPath":"\(home)/Library/Logs/\(project)","deviceTypeIdentifier":"com.\(project).phone"}]}}
                    """,
            ],
            health: DaemonHealth(
                daemonBootID: "\(project)-boot",
                adapters: [AdapterHealth(adapterID: "\(project)-adapter", status: .degraded, diagnostic: leak)],
                metadata: metadata
            ),
            readiness: HostReadinessReport(
                canUseTrail: true,
                probes: [HostReadinessProbe(
                    adapterID: "ios-simulator",
                    platform: .ios,
                    status: .ready,
                    availableDeviceCount: 1,
                    diagnostic: leak,
                    toolchain: HostToolchainEvidence(
                        selection: project,
                        path: "\(home)/\(project)/Xcode.app",
                        version: "27.2",
                        build: "\(project) build",
                        payloadSkew: HostToolchainPayloadSkew(installedVersion: project, repairCommand: "sudo \(project)")
                    )
                )],
                metadata: metadata
            ),
            devices: DeviceList(
                devices: [
                    DeviceDescriptor(
                        deviceID: "ios-simulator:\(simulatorID)", reference: project, platform: .ios,
                        environment: .simulator, name: "\(project) QA iPhone", runtime: "\(project) OS",
                        hardwareModel: project, observedState: .started, bootIdentity: UUID().uuidString,
                        sessionReadiness: .ready,
                        diagnostic: SafeDiagnostic(code: "device_not_ready", message: project, fields: []),
                        observedMonotonicNanoseconds: 7
                    ),
                    DeviceDescriptor(
                        deviceID: "android-emulator:Pixel_\(project)", reference: "emulator-5554",
                        platform: .android, environment: .emulator, name: "Pixel \(project)",
                        runtime: "Android \(project)", observedState: .stopped, bootIdentity: nil,
                        sessionReadiness: .notProbed, diagnostic: nil, observedMonotonicNanoseconds: 8
                    ),
                ],
                diagnostics: [leak],
                notConfigured: [HostPlatformSetup(adapterID: project, platform: .android, reason: .androidSDKNotFound)],
                metadata: metadata
            )
        )
    }

    /// No file but the user's own note names the project, the user or their home folder.
    private func expectOnlyTrail(_ files: [String: String]) throws {
        let forbidden = [Self.project.lowercased(), NSUserName().lowercased(), NSHomeDirectory().lowercased()]
        #expect(!files.isEmpty)
        for (path, text) in files where !path.hasSuffix("/description.txt") {
            let lowered = text.lowercased()
            for word in forbidden {
                #expect(!lowered.contains(word), "\(path) carries \(word)")
            }
            #expect(!path.lowercased().contains(Self.project.lowercased()), "\(path) is named after the project")
        }
    }
}
