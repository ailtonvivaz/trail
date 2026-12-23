import Foundation
import Testing

/// Keeps Trail on one logging front end.
///
/// A log line that does not go through `TrailLogger` does not reach the log file, carries its own
/// subsystem and has its own idea of what is private: exactly what made a colleague's logs
/// unreadable. These tests read the sources, so a new logger of another kind fails here and not
/// on someone's machine.
@Suite("Trail logs through one front end")
struct TrailLoggingBoundaryTests {
    /// Where each area's loggers may be declared. A module logs under its own area, so a
    /// category always says which layer wrote the line.
    private static let areaOwners: [(directory: String, areas: Set<String>)] = [
        ("Sources/Core/TrailRuntime", ["runtime"]),
        ("Sources/Server/TrailDaemon", ["daemon"]),
        ("Sources/Platforms/iOS/TrailIOSSimulator", ["ios"]),
        ("Sources/Platforms/iOS/TrailIOSSimulatorTools", ["ios"]),
        ("Sources/Platforms/iOS/TrailIOSDevice", ["ios"]),
        ("Sources/Platforms/iOS/TrailIOSDeviceFrame", ["ios"]),
        ("Sources/Platforms/iOS/TrailIOSDeviceIDevice", ["ios"]),
        ("Sources/Platforms/iOS/TrailIOSDeviceTools", ["ios"]),
        ("Sources/Platforms/iOS/TrailIOSShared", ["ios"]),
        ("Sources/Platforms/Android/TrailAndroidEmulator", ["android"]),
        ("Sources/Platforms/Android/TrailAndroidEmulatorControl", ["android"]),
        ("Sources/Platforms/Android/TrailAndroidEmulatorTools", ["android"]),
        ("Sources/Platforms/Android/TrailAndroidToolsShared", ["android"]),
        ("Sources/Platforms/Android/TrailAndroidShared", ["android"]),
        ("Sources/Platforms/Android/TrailAndroidDevice", ["android"]),
        ("Sources/Platforms/Android/TrailAndroidDeviceTools", ["android"]),
        ("Sources/Core/TrailTools", ["tools"]),
        ("Sources/Server/TrailLocationMapKit", ["tools"]),
        ("Sources/Core/TrailWorkspace", ["workspace"]),
        ("Sources/Media/TrailMedia", ["media"]),
        ("Sources/Media/TrailMicrophoneAudio", ["media"]),
        ("Sources/Media/TrailScreenRecording", ["media"]),
        ("Sources/Client/TrailMirror", ["media"]),
        ("Sources/Client/TrailAppUI", ["app"]),
        ("Sources/Media/TrailH264Encoding", ["media"]),
        ("Sources/Core/TrailInstallation", ["install"]),
        ("Sources/Client/TrailClient", ["client", "diagnostics"]),
        ("Sources/Client/TrailCommandLine", ["cli"]),
        ("Sources/Client/TrailMCP", ["mcp"]),
        ("Apps/TrailDesktop/Sources", ["desktop"]),
        ("Apps/TrailMobile/Sources", ["app"]),
    ]

    /// The front end itself, and the bridge that hands third-party swift-log lines to it.
    private static let frontEnd = ["Sources/Core/TrailLogging"]

    @Test("no platform or swift-log logger is declared outside the front end")
    func noOtherLogger() throws {
        // `Logging.Logger(label:)`, written with its module, is a logger handed to a third-party
        // library (Hummingbird, the MCP SDK); the bridge brings its lines in as `vendor.*`.
        let foreignLogger = try Regex(#"(^|[^\w.])Logger\(\s*(subsystem|label)\s*:"#)
        let standardErrorDebug = "[trail]" + "[debug]"
        var violations: [String] = []
        for (file, text) in try Self.sources() {
            // Cheap substring gate: the regex below only runs on the few files that can match.
            guard text.contains("Logger(") || text.contains(standardErrorDebug) else { continue }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if line.contains(foreignLogger) {
                    violations.append("\(file):\(index + 1) declares a logger that is not TrailLogger")
                }
                if line.contains(standardErrorDebug) {
                    violations.append("\(file):\(index + 1) writes a debug line straight to standard error")
                }
            }
        }
        #expect(violations.isEmpty, "Log through TrailLogger:\n\(violations.joined(separator: "\n"))")
    }

    @Test("a module logs under its own area, with a well-formed topic")
    func areaOwnership() throws {
        let logger = try Regex(#"TrailLogger\(\s*\.([a-z]+)\s*(?:,\s*"([^"]*)")?\s*\)"#)
        let topic = try Regex(#"^[a-z0-9]+(-[a-z0-9]+)*(\.[a-z0-9]+(-[a-z0-9]+)*)*$"#)
        var violations: [String] = []
        var declared = 0
        for (file, text) in try Self.sources() {
            guard text.contains("TrailLogger(") else { continue }
            guard let owner = Self.areaOwners.first(where: { file.hasPrefix($0.directory + "/") }) else {
                if text.contains("TrailLogger(") {
                    violations.append("\(file) logs but its module has no area in this test")
                }
                continue
            }
            for match in text.matches(of: logger) {
                declared += 1
                let area = match.output[1].substring.map(String.init) ?? ""
                if !owner.areas.contains(area) {
                    violations.append("\(file) logs under .\(area); \(owner.directory) owns \(owner.areas.sorted())")
                }
                if let written = match.output[2].substring, !String(written).contains(topic) {
                    violations.append("\(file) has the topic \"\(written)\": lowercase words, hyphens, dots")
                }
            }
        }
        #expect(declared > 50, "The scan found too few loggers to be reading the sources.")
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
    }

    /// Trail Mobile's loggers write what a phone knows about its Macs and devices: a host or device
    /// id, a name, an address. None of that is Trail's own, so it is hashed or private, never `.public`;
    /// a failure is written as `error:` (its type and code), never as the error's description.
    @Test("Trail Mobile writes no host, device, name or address as public, and no raw error text")
    func mobileLogsKeepIdentityOut() throws {
        let identity = try Regex(
            #"\\\(\s*[^,()]*(?:[hH]ost|[dD]evice|[dD]aemon|[aA]ddress|[nN]ame|[mM]ac\b|\.id\b|ID\b|stringValue)[^,()]*,\s*privacy:\s*\.public\s*\)"#
        )
        let rawError = try Regex(#"String(?:ing)?\((?:describing|reflecting):\s*(?:error|failure|cause)\w*\)\s*,\s*privacy:"#)
        let osLog = try Regex(#"import\s+OSLog|\bos_log\b|\bOSLogMessage\b"#)
        var violations: [String] = []
        var scanned = 0
        for (file, text) in try Self.sources() where file.hasPrefix("Apps/TrailMobile/Sources/") {
            scanned += 1
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if line.contains(identity) {
                    violations.append("\(file):\(index + 1) writes an id, name or address as public")
                }
                if line.contains(rawError) {
                    violations.append("\(file):\(index + 1) writes an error's text; use \\(error: error)")
                }
                if line.contains(osLog) {
                    violations.append("\(file):\(index + 1) logs outside TrailLogger")
                }
            }
        }
        #expect(scanned > 20, "The scan found too few Trail Mobile sources to be reading them.")
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
    }

    /// Every type that may be written in a release log as Trail's own. A new conformance must be
    /// a deliberate edit here: it is the one place a reviewer sees the privacy boundary move.
    private static let safeTypes = [
        "Array", "Bool", "CGFloat", "Date", "DeviceID", "Double", "Duration", "Float", "Int", "Int16",
        "Int32", "Int64", "Int8", "MirrorHiddenReason", "Optional", "Reason", "StaticString", "StopReason", "UInt", "UInt16", "UInt32", "UInt64",
        "UInt8", "UUID",
    ]

    @Test("only the pinned types conform to TrailLogSafe or TrailLogCase")
    func safeConformancesArePinned() throws {
        let marker = #"(?:TrailLogSafe|TrailLogCase)"#
        let patterns = [
            try Regex("extension\\s+([A-Za-z0-9_.]+)\\s*:[^{]*\\b\(marker)\\b"),
            try Regex("(?:struct|enum|class|actor)\\s+([A-Za-z0-9_]+)\\s*(?:<[^>]*>)?\\s*:[^{]*\\b\(marker)\\b"),
        ]
        var found = Set<String>()
        for (_, text) in try Self.sources(includingFrontEnd: true) {
            guard text.contains("TrailLogSafe") || text.contains("TrailLogCase") else { continue }
            for pattern in patterns {
                for match in text.matches(of: pattern) {
                    if let name = match.output[1].substring { found.insert(String(name)) }
                }
            }
        }
        #expect(found.sorted() == Self.safeTypes.sorted(), "A new TrailLogSafe/TrailLogCase conformance needs a deliberate edit of safeTypes: \(found.sorted())")
    }

    /// Every Swift source of Trail's own code, as a path relative to the package root, minus the front end
    /// (unless asked) and generated code.
    private static func sources(includingFrontEnd: Bool = false) throws -> [(file: String, text: String)] {
        let all = try allSources.get()
        return includingFrontEnd ? all : all.filter { entry in
            !frontEnd.contains(where: { entry.file.hasPrefix($0 + "/") })
        }
    }

    /// The source tree is read once per process and shared by the three scans (each used to walk and
    /// read every file again).
    private static let allSources: Result<[(file: String, text: String)], any Error> = Result {
        try readSources()
    }

    private static func readSources() throws -> [(file: String, text: String)] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
        var found: [(String, String)] = []
        for directory in ["Sources", "Apps/TrailDesktop/Sources", "Apps/TrailMobile/Sources"] {
            let base = root.appendingPathComponent(directory)
            guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
            else { continue }
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                let relative = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
                if relative.contains("/GeneratedSources/") || relative.contains("/Generated/") { continue }
                found.append((relative, try String(contentsOf: url, encoding: .utf8)))
            }
        }
        try #require(found.count > 500, "The scan did not find Trail's sources.")
        return found
    }
}
