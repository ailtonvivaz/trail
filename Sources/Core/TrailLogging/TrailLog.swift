import Foundation
import Synchronization

/// Trail's one logging front end.
///
/// Every Trail process logs through `TrailLogger`: the daemon, the CLI, the MCP server and the
/// desktop app. A line has one subsystem (`TrailLog.subsystem`), a category of the form
/// `area.topic`, a level and a message whose interpolated values each state their privacy
/// (an unmarked value does not compile). Where the line goes is decided by the sinks the process installs, each with its
/// own minimum level: the log file takes everything from `debug`, the platform log from `notice`.
///
/// This target depends only on swift-log (for the bridge of third-party libraries) and compiles on
/// every host Trail builds for, so the portable layer (`TrailRuntime`) and the client side
/// (`TrailClient`, `TrailInstallation`) share it.
///
/// ## Levels
///
/// - `debug`: step by step, and the context of an error that was caught and tolerated.
/// - `info`: expected lifecycle detail.
/// - `notice`: a state change support needs to see (daemon started, session opened or retired,
///   device connected, build matched or not).
/// - `warning`: degraded and recovered (fallback taken, retry, a deadline missed and worked around).
/// - `error`: the operation failed and the caller got an error.
/// - `fault`: an invariant broke. It is a bug in Trail.
///
/// ## Privacy
///
/// Every interpolation states its privacy. Mark a value `.public` when it is Trail's own: an error code, a reason, a device, session or
/// correlation id, a path inside Trail's data folder or bundle, a version, a capability name, a
/// duration or a count. Leave it private when it belongs to the app under test or to the user:
/// text on screen, clipboard, a network URL or body, a credential, app data, a path outside Trail.
public enum TrailLogLevel: Int, Sendable, Comparable, CaseIterable {
    case debug
    case info
    case notice
    case warning
    case error
    case fault

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// `debug`, `info`, `notice`, `warning`, `error`, `fault`.
    public init?(name: String) {
        guard let match = Self.allCases.first(where: { $0.name == name.lowercased() })
        else { return nil }
        self = match
    }

    public var name: String {
        switch self {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .warning: "warning"
        case .error: "error"
        case .fault: "fault"
        }
    }
}

/// A value Trail may write out in a release log, because its text is Trail's own by construction:
/// a number, a boolean, a literal, a closed enum, an id Trail generates.
///
/// This is the whole privacy rule: a release log carries only Trail. `privacy:
/// .public` compiles only for these types, so text that came from outside (a `String`, a path, a
/// URL, an error's description, a tool's output) cannot be marked public by mistake: it is
/// `<private>`, a hash or a checked id. A development build writes every value as it is.
///
/// Conform a type only when no instance can carry the user's project. The conformances are pinned
/// by `TrailLoggingBoundaryTests`.
public protocol TrailLogSafe {
    /// How the value is written in a log.
    var trailLogText: String { get }
}

extension TrailLogSafe where Self: BinaryInteger {
    public var trailLogText: String { String(self) }
}

extension TrailLogSafe where Self: BinaryFloatingPoint {
    public var trailLogText: String { "\(self)" }
}

extension Int: TrailLogSafe {}
extension Int8: TrailLogSafe {}
extension Int16: TrailLogSafe {}
extension Int32: TrailLogSafe {}
extension Int64: TrailLogSafe {}
extension UInt: TrailLogSafe {}
extension UInt8: TrailLogSafe {}
extension UInt16: TrailLogSafe {}
extension UInt32: TrailLogSafe {}
extension UInt64: TrailLogSafe {}
extension Double: TrailLogSafe {}
extension Float: TrailLogSafe {}
extension CGFloat: TrailLogSafe {}

extension Bool: TrailLogSafe {
    public var trailLogText: String { self ? "true" : "false" }
}

/// Text written in the source, never built at run time.
extension StaticString: TrailLogSafe {
    public var trailLogText: String { description }
}

extension Duration: TrailLogSafe {
    public var trailLogText: String { description }
}

/// Random by construction.
extension UUID: TrailLogSafe {
    public var trailLogText: String { uuidString }
}

extension Date: TrailLogSafe {
    public var trailLogText: String { String(format: "%.3f", timeIntervalSince1970) }
}

extension Optional: TrailLogSafe where Wrapped: TrailLogSafe {
    public var trailLogText: String { self?.trailLogText ?? "nil" }
}

extension Array: TrailLogSafe where Element: TrailLogSafe {
    public var trailLogText: String { "[" + map(\.trailLogText).joined(separator: ",") + "]" }
}

/// An enum without payloads: one of a closed set of cases, written by its case name.
public protocol TrailLogCase: TrailLogSafe, CaseIterable, Equatable {}

extension TrailLogCase {
    public var trailLogText: String {
        Self.allCases.contains(self) ? String(describing: self) : "<unknown>"
    }
}

/// An error that carries a code of Trail's own.
public protocol TrailLogCodedError: Error {
    var trailLogCode: TrailLogValue { get }
}

/// Marks a value Trail may write out. Only a `TrailLogSafe` value or a closed enum takes it.
public struct TrailLogPublic: Sendable {
    public static let `public` = TrailLogPublic()
}

/// How a value that is not Trail's own is written in a release build.
public enum TrailLogHidden: Sendable, Hashable {
    /// `<private>`.
    case `private`
    /// `<hash:xxxxxxxx>`: the same value gives the same hash on this installation, so a reader
    /// can follow one app across lines without learning which app it is.
    case hash
    /// An id held in a `String`: written only when it is exactly one of Trail's id shapes (see
    /// `TrailLogID`); anything else is hashed.
    case id
}

/// Ids Trail generates, held in a `String`.
///
/// The check is a closed grammar, not a guess: an optional prefix from a fixed list, then a UUID,
/// a ULID, a long hexadecimal number or a decimal number. Nothing a user names can have that
/// shape and say something. Anything else is hashed, keeping a known prefix.
public enum TrailLogID {
    static let prefixes = ["ios-simulator:", "android-emulator:", "emulator-", "corr-", "uuid:"]

    public static func render(_ text: String) -> String {
        let prefix = prefixes.first { text.hasPrefix($0) } ?? ""
        let body = text.dropFirst(prefix.count)
        return prefix + (isGenerated(body) ? String(body) : "<hash:\(TrailLogHash.digest(String(body)))>")
    }

    static func isGenerated(_ body: Substring) -> Bool {
        let bytes = Array(body.utf8)
        guard !bytes.isEmpty, bytes.count <= 64 else { return false }
        func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
        func isHex(_ byte: UInt8) -> Bool {
            isDigit(byte) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
        }
        if bytes.allSatisfy(isDigit) { return true }
        if bytes.count == 36 {
            return bytes.enumerated().allSatisfy { index, byte in
                [8, 13, 18, 23].contains(index) ? byte == 0x2D : isHex(byte)
            }
        }
        if bytes.count >= 16, bytes.allSatisfy(isHex) { return true }
        // ULID: 26 characters of Crockford base 32, with at least one digit.
        if bytes.count == 26, bytes.contains(where: isDigit) {
            return bytes.allSatisfy { isDigit($0) || ($0 >= 0x41 && $0 <= 0x5A) }
        }
        return false
    }
}

/// One log message, built from the interpolated literal at the call site.
///
/// The literal parts are written in the source. An interpolated value is written out only when
/// its type is `TrailLogSafe` or a closed enum; any other value is hidden as the message is
/// built, so a sink can never leak one: the file and the platform log get the same text. A
/// development build keeps every value (`TrailLog.revealsPrivateValues`).
public struct TrailLogMessage: Sendable, ExpressibleByStringLiteral,
    ExpressibleByStringInterpolation, CustomStringConvertible
{
    public static let redaction = "<private>"

    public struct StringInterpolation: StringInterpolationProtocol {
        var text: String

        public init(literalCapacity: Int, interpolationCount: Int) {
            text = ""
            text.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        public mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        /// Trail's own value: written out.
        public mutating func appendInterpolation<Value: TrailLogSafe>(
            _ value: @autoclosure () -> Value,
            privacy: TrailLogPublic
        ) {
            text += value().trailLogText
        }

        /// A closed enum with text raw values: written by its raw value.
        public mutating func appendInterpolation<Value: RawRepresentable & CaseIterable>(
            _ value: @autoclosure () -> Value,
            privacy: TrailLogPublic
        ) where Value.RawValue == String {
            text += TrailLog.render(closed: value())
        }

        /// Every interpolation states its privacy: an unmarked value does not compile.
        @available(*, unavailable, message: "State the privacy: .public (Trail's own value), .private, .hash, .id, or error:")
        public mutating func appendInterpolation<Value>(_ value: @autoclosure () -> Value) {
            text += TrailLog.render(String(describing: value()), .private)
        }

        public mutating func appendInterpolation<Value>(
            _ value: @autoclosure () -> Value,
            privacy: TrailLogHidden
        ) {
            text += TrailLog.render(String(describing: value()), privacy)
        }

        public mutating func appendInterpolation<Value>(
            _ value: @autoclosure () -> Value?,
            privacy: TrailLogHidden
        ) {
            text += value().map { TrailLog.render(String(describing: $0), privacy) } ?? "nil"
        }

        /// An error: its type, its case and its Trail code in a release build; all of it in a
        /// development build.
        public mutating func appendInterpolation(error: @autoclosure () -> any Error) {
            text += TrailLog.render(error: error())
        }
    }

    public let description: String

    public init(stringLiteral value: String) {
        description = value
    }

    public init(stringInterpolation: StringInterpolation) {
        description = stringInterpolation.text
    }
}

/// The value of a named field of a log line: `logger.debug("Capture saved", ["capture": .id(id)])`.
///
/// Fields are written after the message as `key=value`, in the order given, so every line names
/// a device, a session or an error code the same way and a search for `device=<id>` finds them all.
/// It can only be built from a value Trail may write, or hidden.
public struct TrailLogValue: Sendable {
    let text: String

    /// A value that is Trail's own.
    public static func `public`<Value: TrailLogSafe>(_ value: Value) -> Self {
        Self(text: value.trailLogText)
    }

    /// Text written in the source.
    public static func `public`(_ value: StaticString) -> Self {
        Self(text: value.description)
    }

    /// A closed enum with text raw values.
    public static func `public`<Value: RawRepresentable & CaseIterable>(_ value: Value) -> Self
    where Value.RawValue == String {
        Self(text: TrailLog.render(closed: value))
    }

    /// A value of the app under test or of the user: `<private>` in a release build.
    public static func `private`<Value>(_ value: @autoclosure () -> Value) -> Self {
        Self(text: TrailLog.revealsPrivateValues ? String(describing: value()) : TrailLogMessage.redaction)
    }

    /// A value of the user's that a reader needs to follow across lines (which app, which
    /// project): `<hash:xxxxxxxx>` in a release build.
    public static func hash<Value>(_ value: Value) -> Self {
        Self(text: TrailLog.render(String(describing: value), .hash))
    }

    /// An id held in a `String`: written when it is one of Trail's id shapes, hashed otherwise.
    public static func id<Value>(_ value: Value) -> Self {
        Self(text: TrailLog.render(String(describing: value), .id))
    }

    public static func id<Value>(_ value: Value?) -> Self {
        value.map { id($0) } ?? Self(text: "nil")
    }

    /// A version or build number read from the system or a toolchain (`27.2`, `26B118`,
    /// `1051.17.7`): written only when it starts with a digit and holds nothing but digits,
    /// letters and dots, at most 24 characters. Anything else is `<not-a-version>`.
    public static func version(_ value: String) -> Self {
        let bytes = Array(value.utf8)
        let isVersion = !bytes.isEmpty && bytes.count <= 24
            && bytes[0] >= 0x30 && bytes[0] <= 0x39
            && bytes.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E }
        return Self(text: isVersion || TrailLog.revealsPrivateValues ? value : "<not-a-version>")
    }

    /// The type of an error, which is always safe to write and usually enough to tell what failed.
    public static func type(of error: any Error) -> Self {
        Self(text: String(reflecting: Swift.type(of: error)))
    }

    /// An error: its type, its case and its Trail code in a release build; all of it in a
    /// development build.
    public static func error(_ error: any Error) -> Self {
        Self(text: TrailLog.render(error: error))
    }
}

extension TrailLogValue: CustomStringConvertible {
    /// The value as a log writes it: already hidden where it has to be.
    public var description: String { text }
}

/// The named fields of a log line, in the order they are written. Usually a literal at the call
/// site; built up with `append` where the set depends on what happened. Keys are written in the
/// source.
public struct TrailLogFields: Sendable, ExpressibleByDictionaryLiteral {
    private(set) var entries: [(key: String, value: TrailLogValue)]

    public init(dictionaryLiteral elements: (StaticString, TrailLogValue)...) {
        entries = elements.map { (key: $0.0.description, value: $0.1) }
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var keys: [String] { entries.map(\.key) }

    public mutating func append(_ key: StaticString, _ value: TrailLogValue) {
        entries.append((key: key.description, value: value))
    }

    /// ` key=value` for each field; a value with a space or a quote is quoted.
    func render(onto message: String) -> String {
        guard !entries.isEmpty else { return message }
        var line = message
        for (key, value) in entries {
            line += " \(key)="
            let text = value.text
            if text.isEmpty || text.unicodeScalars.contains(where: { $0 == " " || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
                line += "\""
                // By scalar: "\r\n" is one Character and would match neither case.
                for scalar in text.unicodeScalars {
                    switch scalar {
                    case "\"": line += "\\\""
                    case "\\": line += "\\\\"
                    case "\n": line += "\\n"
                    case "\r": line += "\\r"
                    default: line.unicodeScalars.append(scalar)
                    }
                }
                line += "\""
            } else {
                line += text
            }
        }
        return line
    }
}

/// The part of Trail a category belongs to. A category is always `area.topic`, so one predicate
/// on the area finds everything a layer said.
public enum TrailLogArea: String, Sendable, Hashable, CaseIterable {
    /// `TrailRuntime`: sessions, slots, actions, synchronization.
    case runtime
    /// `TrailDaemon`: bootstrap, transport, wire, stores.
    case daemon
    /// `TrailIOSSimulator` and its tools.
    case ios
    /// The Android adapter, its control channel and its tools.
    case android
    /// `TrailTools`: platform-neutral tool support.
    case tools
    /// `TrailWorkspace`: Scenario files and their Runs.
    case workspace
    /// `TrailMedia` and `TrailH264Encoding`.
    case media
    /// `TrailInstallation`: build identity and the data folder.
    case install
    /// `TrailClient`: daemon lifecycle and the wire client.
    case client
    /// `TrailCLI`.
    case cli
    /// `TrailMCP`.
    case mcp
    /// The desktop app.
    case desktop
    /// `TrailAppUI`: the client UI the desktop and the mobile app share.
    case app
    /// Diagnostics export.
    case diagnostics
    /// A third-party library that logs through swift-log.
    case vendor
}

/// One line on its way to the sinks.
public struct TrailLogEntry: Sendable {
    public let date: Date
    public let level: TrailLogLevel
    public let category: String
    /// Already redacted.
    public let message: String

    public init(date: Date, level: TrailLogLevel, category: String, message: String) {
        self.date = date
        self.level = level
        self.category = category
        self.message = message
    }
}

/// Where a built log line goes.
public protocol TrailLogSink: Sendable {
    func write(_ entry: TrailLogEntry)
}

/// A sink and the lowest level it takes.
public struct TrailLogDestination: Sendable {
    public let sink: any TrailLogSink
    public let minimumLevel: TrailLogLevel

    public init(_ sink: any TrailLogSink, from minimumLevel: TrailLogLevel) {
        self.sink = sink
        self.minimumLevel = minimumLevel
    }
}

/// The portable platform backend: `notice [category] message` on standard error. Every host Trail
/// builds for has one, and a terminal and CI both capture it.
public struct TrailStandardErrorLogSink: TrailLogSink {
    public init() {}

    public func write(_ entry: TrailLogEntry) {
        FileHandle.standardError.write(
            Data("\(entry.level.name) [\(entry.category)] \(entry.message)\n".utf8)
        )
    }
}

/// Process-wide logging configuration.
///
/// Until a process installs its destinations nothing is written and no message is even built: a
/// test run, a benchmark or a tool that links Trail does not start printing because something
/// deep inside logged.
public enum TrailLog {
    /// The one subsystem of every Trail log line. Lowercase on purpose: the predicates and greps
    /// that read it are case sensitive.
    public static let subsystem = "app.vivaz.trail"

    /// Whether values are written as they are: in a development build (`DEBUG`), so the developer
    /// can read everything; never in a release build, which logs only Trail.
    /// `TRAIL_LOG_PRIVATE=0` gives a development build the release behaviour; `=1` the reverse.
    public static var revealsPrivateValues: Bool { revealsOverride ?? revealsByDefault }

    /// The process's mode, fixed at launch: nothing changes it afterwards.
    private static let revealsByDefault: Bool = {
        switch ProcessInfo.processInfo.environment["TRAIL_LOG_PRIVATE"] {
        case "1": return true
        case "0": return false
        default:
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
    }()

    /// For tests that check what a release build writes, or what a development build writes:
    /// `TrailLog.$revealsOverride.withValue(false) { ... }`. Scoped to the task and its children,
    /// so tests running side by side never see each other's mode.
    @TaskLocal package static var revealsOverride: Bool?

    /// A value that is not Trail's own, as the log writes it.
    static func render(_ text: String, _ privacy: TrailLogHidden, reveals: Bool = revealsPrivateValues) -> String {
        if reveals { return text }
        switch privacy {
        case .private: return TrailLogMessage.redaction
        case .hash: return "<hash:\(TrailLogHash.digest(text))>"
        case .id: return TrailLogID.render(text)
        }
    }

    /// A closed enum: its raw value when it is one of the type's cases, which is always.
    static func render<Value: RawRepresentable & CaseIterable>(closed value: Value) -> String
    where Value.RawValue == String {
        let raw = value.rawValue
        return Value.allCases.contains(where: { $0.rawValue == raw }) ? raw : "<unknown>"
    }

    /// What an error says without its words: its type, the case of an enum that has no
    /// description of its own, its Trail code, a POSIX or Cocoa error number.
    static func render(error: any Error, reveals: Bool = revealsPrivateValues) -> String {
        if reveals { return String(reflecting: error) }
        var text = String(reflecting: Swift.type(of: error))
        if let caseName = caseName(of: error) {
            text += ".\(caseName)"
        }
        if let coded = error as? any TrailLogCodedError {
            text += "[\(coded.trailLogCode.text)]"
        } else if Swift.type(of: error) is NSError.Type {
            let bridged = error as NSError
            if knownErrorDomains.contains(bridged.domain) {
                text += "[\(bridged.domain) \(bridged.code)]"
            } else {
                text += "[\(bridged.code)]"
            }
        }
        return text
    }

    /// Domains whose names are Apple's constants.
    private static let knownErrorDomains: Set<String> = [
        NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain, NSOSStatusErrorDomain, NSMachErrorDomain,
    ]

    /// The case of an enum error. Only for a type that does not describe itself: then the name
    /// comes from the compiler, never from a value.
    private static func caseName(of error: any Error) -> String? {
        if error is any CustomStringConvertible || error is any CustomDebugStringConvertible { return nil }
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else { return nil }
        if let label = mirror.children.first?.label { return label }
        return mirror.children.isEmpty ? String(describing: error) : nil
    }

    /// The lowest level the platform log (the unified log, or standard error) takes:
    /// `TRAIL_LOG_LEVEL`, or `notice`. The log file does not follow it: it always takes `debug`.
    public static let platformMinimumLevel: TrailLogLevel =
        ProcessInfo.processInfo.environment["TRAIL_LOG_LEVEL"]
            .flatMap(TrailLogLevel.init(name:)) ?? .notice

    private static let silent = Int.max
    private static let destinations = Mutex<[TrailLogDestination]>([])
    /// The lowest minimum of the installed destinations, read on every log call without a lock.
    private static let threshold = Atomic<Int>(silent)

    /// Installs this process's destinations, replacing any installed before.
    public static func install(_ installed: [TrailLogDestination]) {
        destinations.withLock { current in
            current = installed
            storeThreshold(of: current)
        }
    }

    /// Adds a destination to the ones already installed.
    public static func add(_ destination: TrailLogDestination) {
        destinations.withLock { current in
            current.append(destination)
            storeThreshold(of: current)
        }
    }

    /// Under the destinations' lock, so two concurrent changes cannot store their thresholds in
    /// the wrong order and leave one that is too high.
    private static func storeThreshold(of current: [TrailLogDestination]) {
        threshold.store(current.map(\.minimumLevel.rawValue).min() ?? silent, ordering: .relaxed)
    }

    /// Whether a line at `level` would reach any destination. A call site that has to do real work
    /// to describe something asks first.
    public static func isEnabled(_ level: TrailLogLevel) -> Bool {
        level.rawValue >= threshold.load(ordering: .relaxed)
    }

    static func write(level: TrailLogLevel, category: String, message: String) {
        let entry = TrailLogEntry(date: Date(), level: level, category: category, message: message)
        let current = destinations.withLock { $0 }
        for destination in current where level >= destination.minimumLevel {
            destination.sink.write(entry)
        }
    }
}

/// A named logger. Build one per category and keep it in a `static let`.
public struct TrailLogger: Sendable, Hashable {
    /// `area.topic`.
    public let category: String

    /// `topic` is lowercase words joined by hyphens; a dot nests it (`network.proxy`).
    public init(_ area: TrailLogArea, _ topic: StaticString) {
        category = "\(area.rawValue).\(topic)"
    }

    /// The logger of an area with nothing finer to say.
    public init(_ area: TrailLogArea) {
        category = area.rawValue
    }

    public func debug(
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        log(.debug, message(), fields())
    }

    public func info(
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        log(.info, message(), fields())
    }

    public func notice(
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        log(.notice, message(), fields())
    }

    public func warning(
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        log(.warning, message(), fields())
    }

    public func error(
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        log(.error, message(), fields())
    }

    public func fault(
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        log(.fault, message(), fields())
    }

    public func log(
        _ level: TrailLogLevel,
        _ message: @autoclosure () -> TrailLogMessage,
        _ fields: @autoclosure () -> TrailLogFields = [:]
    ) {
        guard TrailLog.isEnabled(level) else { return }
        TrailLog.write(
            level: level,
            category: category,
            message: fields().render(onto: message().description)
        )
    }
}
