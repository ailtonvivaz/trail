import Foundation
import Logging
import TrailLogging

/// The logging setup every Trail process does first thing: the same destinations, the same format.
///
/// - the platform log (the unified log on a Mac) from `TRAIL_LOG_LEVEL`, `notice` by default;
/// - Trail's own file, `<data folder>/logs/<process>.log`, from `debug` (`<process>.dev.log` in a
///   process that reveals private values, which a release diagnostics archive never carries);
/// - third-party libraries that log through swift-log, forwarded into the two above.
public enum TrailProcessLogging {
    /// The Trail process a log file belongs to. The raw value is the file's name.
    public enum Process: String, Sendable, CaseIterable {
        case daemon
        case desktop
        case cli
        case mcp
    }

    /// Installs the platform log only. A process that does not know its data folder yet calls
    /// this first, so nothing it logs while finding out is lost.
    public static func installPlatformLog(alsoStandardErrorFrom standardErrorLevel: TrailLogLevel? = nil) {
        var destinations = [
            TrailLogDestination(TrailLog.platformSink(), from: TrailLog.platformMinimumLevel),
        ]
        #if canImport(OSLog)
        // Where the platform log is not standard error, a terminal process still tells its user.
        if let standardErrorLevel {
            destinations.append(TrailLogDestination(TrailStandardErrorLogSink(), from: standardErrorLevel))
        }
        #endif
        TrailLog.install(destinations)
        bridgeLibraries()
    }

    /// Adds Trail's log file for `process` in `logsDirectory`.
    public static func addLogFile(process: Process, dataDirectory: URL, logsDirectory: URL) {
        // Every process of this installation hashes the user's values the same way. The key sits
        // beside `logs/`, never in it, so the diagnostics export never carries it.
        TrailLogHash.useInstallationKey(at: dataDirectory.appendingPathComponent("log-hash-key"))
        TrailLog.add(
            TrailLogDestination(
                TrailFileLogSink(
                    logsDirectory: logsDirectory,
                    process: process.rawValue,
                    revealing: TrailLog.revealsPrivateValues
                ),
                from: .debug
            )
        )
    }

    private static let bridged = BridgeOnce()

    /// swift-log allows one bootstrap per process.
    private static func bridgeLibraries() {
        bridged.run {
            LoggingSystem.bootstrap { label in TrailLibraryLogHandler(label: label) }
        }
    }
}

private final class BridgeOnce: Sendable {
    private let done = NSLock()
    private nonisolated(unsafe) var ran = false

    func run(_ body: () -> Void) {
        done.lock()
        defer { done.unlock() }
        guard !ran else { return }
        ran = true
        body()
    }
}

/// Forwards a third-party library's swift-log lines into Trail's log, as `vendor.<label>`.
///
/// Trail's own code does not log through swift-log: it has no notion of a private value. A
/// library's message is text Trail did not write (it can name a route, a host, a path), so a
/// release build hides it and keeps the level, the library and the line it came from; a
/// development build writes it out. From `notice`: what a library says below that is its
/// internals. Its errors arrive as warnings: the failure that matters is the one Trail reports.
struct TrailLibraryLogHandler: LogHandler {
    private let logger: TrailLogger

    var metadata: Logging.Logger.Metadata = [:]
    var logLevel: Logging.Logger.Level = .notice

    init(label: String) {
        // A closed set: a label is a library's text, never part of a category as it comes.
        switch label {
        case "hummingbird": logger = TrailLogger(.vendor, "hummingbird")
        case "mcp": logger = TrailLogger(.vendor, "mcp")
        default: logger = TrailLogger(.vendor, "other")
        }
    }

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        let merged = event.metadata.map { metadata.merging($0) { _, new in new } } ?? metadata
        var text = event.message.description
        for (key, value) in merged.sorted(by: { $0.key < $1.key }) {
            text += " \(key)=\(value)"
        }
        if let error = event.error {
            text += " error=\(error)"
        }
        logger.log(Self.level(event.level), "\(text, privacy: .private)", ["line": .public(event.line)])
    }

    private static func level(_ level: Logging.Logger.Level) -> TrailLogLevel {
        switch level {
        case .trace, .debug: .debug
        case .info: .info
        case .notice: .notice
        case .warning: .warning
        // A library's error is how it saw a failure Trail already handles and reports (a
        // listener closed twice at shutdown): at most a warning, so `errors.txt` holds Trail's own.
        case .error, .critical: .warning
        }
    }
}
