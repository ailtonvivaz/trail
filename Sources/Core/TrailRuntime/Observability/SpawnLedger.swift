import Foundation
import Synchronization

/// What a host process spawn is, without the parts that differ on every call.
///
/// `adb -s emulator-5554 shell dumpsys fingerprint` and the same command for another serial are
/// one row in the ledger: the executable's base name plus the first words that name the work,
/// with device identifiers, paths, numbers and option flags dropped.
public struct SpawnSignature: Sendable, Hashable, Codable {
    /// The executable's last path component (`adb`, `xcrun`).
    public let executable: String
    /// Up to `maximumWords` words that say what the command does (`simctl spawn launchctl list`).
    public let subcommand: String

    public static let maximumWords = 4

    public init(executable: String, subcommand: String) {
        self.executable = executable
        self.subcommand = subcommand
    }

    public static func make(executable: String, arguments: [String]) -> SpawnSignature {
        let name = executable.split(separator: "/").last.map(String.init) ?? executable
        var words: [String] = []
        var skipNext = false
        var sawPayloadVerb = false
        for argument in arguments {
            if words.count >= maximumWords || sawPayloadVerb { break }
            if skipNext {
                skipNext = false
                continue
            }
            if argument.hasPrefix("-") {
                // An option that takes the device (`adb -s <serial>`, `--udid <udid>`) carries its
                // value in the next argument.
                if optionsWithValue.contains(argument) { skipNext = true }
                continue
            }
            // A whole shell line in one argument (`adb shell "dumpsys activity; ps -A"`): its
            // first words are the work.
            for word in argument.split(whereSeparator: { $0 == " " || $0 == ";" || $0 == "|" }) {
                if words.count >= maximumWords { break }
                let token = String(word)
                if isVariable(token) { continue }
                words.append(token)
                // What follows these verbs is the caller's data (typed text, a setting's value,
                // an intent's extras): the signature ends at the verb.
                if payloadVerbs.contains(token) {
                    sawPayloadVerb = true
                    break
                }
            }
        }
        return SpawnSignature(executable: name, subcommand: words.joined(separator: " "))
    }

    /// Verbs whose following arguments carry user data and never belong in a ledger row.
    private static let payloadVerbs: Set<String> = [
        "text", "put", "write", "set", "setprop", "echo", "start", "startservice", "broadcast",
        "openurl", "launch", "push", "pbcopy", "addmedia", "keyevent", "set-password", "set-pin",
        "set-pattern", "verify", "clear",
    ]

    private static let optionsWithValue: Set<String> = [
        "-s", "--udid", "--device", "-P", "-H", "-p", "--set", "-avd", "-grpc", "-port", "-v", "-b",
        "-t", "-n", "--user", "--pid",
    ]

    /// A device identifier, a path, a number or a `key=value`: true of this one call only.
    static func isVariable(_ token: String) -> Bool {
        if token.isEmpty || token.hasPrefix("-") || token.hasPrefix("/") || token.hasPrefix("~") {
            return true
        }
        if token.contains("=") || token.contains(":") { return true }
        if token.hasPrefix("emulator-") { return true }
        if token.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        if isUUID(token) { return true }
        return false
    }

    private static func isUUID(_ token: String) -> Bool {
        let groups = token.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }
}

/// How a spawn ended, as far as the ledger cares.
public enum SpawnOutcome: String, Sendable, Hashable, Codable {
    /// The process ran to the end and the caller got its result.
    case finished
    /// The caller threw: timeout, cancellation, or the process could not be started.
    case failed
    /// A process that stays up (a log follower, the emulator): counted when it starts, never timed.
    case started
}

/// One row of a ledger window.
public struct SpawnLedgerEntry: Sendable, Hashable, Codable {
    public let signature: SpawnSignature
    public var count: Int
    public var failures: Int
    /// Spawns counted at start only (`SpawnOutcome.started`); they add nothing to the durations.
    public var longRunning: Int
    public var totalNanoseconds: UInt64
    public var maximumNanoseconds: UInt64

    public init(signature: SpawnSignature) {
        self.signature = signature
        count = 0
        failures = 0
        longRunning = 0
        totalNanoseconds = 0
        maximumNanoseconds = 0
    }

    /// Mean of the timed spawns, or `nil` when every spawn in the window was long-running.
    public var meanNanoseconds: UInt64? {
        let timed = count - longRunning
        return timed > 0 ? totalNanoseconds / UInt64(timed) : nil
    }
}

/// Counts host process spawns per signature.
///
/// Off unless `TRAIL_SPAWN_LEDGER=1`: a disabled ledger costs one load of a constant per spawn
/// and records nothing. It is a measuring instrument, never product behaviour — nothing reads it
/// to decide what to do.
public final class SpawnLedger: Sendable {
    /// The process-wide ledger every executor reports to.
    public static let shared = SpawnLedger(
        isEnabled: ProcessInfo.processInfo.environment["TRAIL_SPAWN_LEDGER"] == "1"
    )

    public let isEnabled: Bool
    private let entries = Mutex<[SpawnSignature: SpawnLedgerEntry]>([:])

    public init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    public func record(
        executable: String,
        arguments: [String],
        durationNanoseconds: UInt64,
        outcome: SpawnOutcome
    ) {
        guard isEnabled else { return }
        let signature = SpawnSignature.make(executable: executable, arguments: arguments)
        entries.withLock { entries in
            var entry = entries[signature] ?? SpawnLedgerEntry(signature: signature)
            entry.count += 1
            switch outcome {
            case .finished:
                break
            case .failed:
                entry.failures += 1
            case .started:
                entry.longRunning += 1
            }
            if outcome != .started {
                entry.totalNanoseconds += durationNanoseconds
                entry.maximumNanoseconds = max(entry.maximumNanoseconds, durationNanoseconds)
            }
            entries[signature] = entry
        }
    }

    /// Runs `body` as one spawn and records how long it took and whether it threw.
    public func measure<Value>(
        executable: String,
        arguments: [String],
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        guard isEnabled else { return try await body() }
        let start = ContinuousClock.now
        do {
            let value = try await body()
            record(
                executable: executable,
                arguments: arguments,
                durationNanoseconds: Self.nanoseconds(since: start),
                outcome: .finished
            )
            return value
        } catch {
            record(
                executable: executable,
                arguments: arguments,
                durationNanoseconds: Self.nanoseconds(since: start),
                outcome: .failed
            )
            throw error
        }
    }

    /// Counts a process that stays up. Its lifetime is not a cost per call, so it is not timed.
    public func recordStart(executable: String, arguments: [String]) {
        record(executable: executable, arguments: arguments, durationNanoseconds: 0, outcome: .started)
    }

    /// The current window, busiest signature first, without resetting it.
    public func snapshot() -> [SpawnLedgerEntry] {
        Self.sorted(entries.withLock { Array($0.values) })
    }

    /// The current window, busiest signature first; the next window starts empty.
    public func drain() -> [SpawnLedgerEntry] {
        let window = entries.withLock { entries in
            defer { entries.removeAll(keepingCapacity: true) }
            return Array(entries.values)
        }
        return Self.sorted(window)
    }

    private static func sorted(_ entries: [SpawnLedgerEntry]) -> [SpawnLedgerEntry] {
        entries.sorted { left, right in
            if left.count != right.count { return left.count > right.count }
            if left.signature.executable != right.signature.executable {
                return left.signature.executable < right.signature.executable
            }
            return left.signature.subcommand < right.signature.subcommand
        }
    }

    private static func nanoseconds(since start: ContinuousClock.Instant) -> UInt64 {
        let elapsed = ContinuousClock.now - start
        let (seconds, attoseconds) = elapsed.components
        let total = seconds * 1_000_000_000 + attoseconds / 1_000_000_000
        return total > 0 ? UInt64(total) : 0
    }
}

/// One ledger window as written to disk: one JSON object per line.
public struct SpawnLedgerWindow: Sendable, Hashable, Codable {
    public let endedAt: Date
    public let windowSeconds: Double
    public let totalSpawns: Int
    public let entries: [SpawnLedgerEntry]

    public init(endedAt: Date, windowSeconds: Double, entries: [SpawnLedgerEntry]) {
        self.endedAt = endedAt
        self.windowSeconds = windowSeconds
        totalSpawns = entries.reduce(0) { $0 + $1.count }
        self.entries = entries
    }

    /// `"<count> <executable> <subcommand>"` for the busiest signatures, for one log line.
    public func summary(limit: Int = 8) -> String {
        entries.prefix(limit)
            .map { "\($0.count) \($0.signature.executable) \($0.signature.subcommand)" }
            .joined(separator: ", ")
    }
}

/// Closes a ledger window on an interval: one debug log line and one NDJSON line per window.
public struct SpawnLedgerReporter: Sendable {
    public static let defaultWindowSeconds: Double = 60
    public static let fileName = "spawn-ledger.ndjson"

    private static let log = RuntimeLog.logger(category: "spawn")

    private let ledger: SpawnLedger
    private let file: URL
    private let windowSeconds: Double

    public init(
        ledger: SpawnLedger = .shared,
        directory: URL,
        windowSeconds: Double = SpawnLedgerReporter.defaultWindowSeconds
    ) {
        self.ledger = ledger
        file = directory.appendingPathComponent(Self.fileName)
        self.windowSeconds = windowSeconds
    }

    /// Reports until cancelled. Returns at once when the ledger is off.
    public func run() async {
        guard ledger.isEnabled else { return }
        Self.log.notice("Spawn ledger on: \(file.path, privacy: .private)")
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(windowSeconds))
            } catch {
                // Cancelled: close the window that was open so its spawns are not lost.
                flush()
                return
            }
            flush()
        }
    }

    /// Closes the current window now. An empty window is still written: "no spawns" is a result.
    public func flush(now: Date = Date()) {
        let window = SpawnLedgerWindow(
            endedAt: now,
            windowSeconds: windowSeconds,
            entries: ledger.drain()
        )
        Self.log.debug(
            "Spawn window: \(window.totalSpawns, privacy: .public) spawns in \(Int(windowSeconds), privacy: .public) s: \(window.summary(), privacy: .private)"
        )
        do {
            try Self.append(window, to: file)
        } catch {
            Self.log.debug(
                "Spawn ledger write failed: \(error: error)"
            )
        }
    }

    static func append(_ window: SpawnLedgerWindow, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(window)
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try line.write(to: file, options: .atomic)
            // Owner-only: the ledger names what the daemon ran on this machine.
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
            return
        }
        let handle = try FileHandle(forWritingTo: file)
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } catch {
            closeAfterFailure(handle)
            throw error
        }
        try handle.close()
    }

    private static func closeAfterFailure(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {
            log.debug("Spawn ledger close failed: \(error: error)")
        }
    }
}
