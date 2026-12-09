import Foundation
import Synchronization

/// What one change touched, stable across daemon runs: "clipboard.text", "location.simulation",
/// "accessibility.<setting>" (iPhone), "android.accessibility.<setting>" (Android),
/// "screenReader.voiceOver", "screenReader.talkback". A platform defines the keys it records next
/// to its own restorer; a key nothing records does not belong here. The raw value is stable wire
/// and on-disk format.
public struct DeviceRestoreKey: RawRepresentable, Codable, Sendable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let clipboardText = DeviceRestoreKey(rawValue: "clipboard.text")
    public static let locationSimulation = DeviceRestoreKey(rawValue: "location.simulation")
    public static let accessibilityReduceMotion = DeviceRestoreKey(rawValue: "accessibility.reduceMotion")
    public static let screenReaderVoiceOver = DeviceRestoreKey(rawValue: "screenReader.voiceOver")
    public static let screenReaderTalkBack = DeviceRestoreKey(rawValue: "screenReader.talkback")
}

public enum DeviceRestoreLifetime: String, Codable, Sendable {
    /// Undone when the Session that changed it ends (the default).
    case session
    /// Kept across Sessions of this daemon; undone when the daemon stops (TalkBack the user turned on).
    case daemon
}

/// The value the device had before Trail changed it, written BEFORE the change.
public struct DeviceRestoreEntry: Codable, Sendable, Hashable {
    public let key: DeviceRestoreKey
    /// The platform's own Codable value (e.g. `AndroidTalkBackSettings`) as JSON; the core never reads it.
    public let original: Data
    public let lifetime: DeviceRestoreLifetime
    /// `DeviceRestoreProcess.owner` of the daemon that made the change.
    public let owner: String
    public let sessionID: String
    public let recordedAt: Date

    public init(
        key: DeviceRestoreKey,
        original: Data,
        lifetime: DeviceRestoreLifetime,
        owner: String,
        sessionID: String,
        recordedAt: Date
    ) {
        self.key = key
        self.original = original
        self.lifetime = lifetime
        self.owner = owner
        self.sessionID = sessionID
        self.recordedAt = recordedAt
    }
}

public enum DeviceRestoreProcess {
    /// This daemon process (UUID, lower-cased).
    public static let owner = UUID().uuidString.lowercased()
}

public enum DeviceRestoreMoment: Sendable {
    /// A new Session is ready: entries of another process (dead daemon) and `.session` entries of an
    /// earlier Session of this process (its undo failed or the device vanished).
    case acquisition(sessionID: String)
    /// The Session ends: its `.session` entries.
    case sessionEnd(sessionID: String)
    /// The daemon stops: every entry of this process.
    case runtimeShutdown

    public func applies(to entry: DeviceRestoreEntry) -> Bool {
        applies(to: entry, processOwner: DeviceRestoreProcess.owner)
    }

    /// The same rule with the process identity given, so a test can play a dead daemon's entries.
    func applies(to entry: DeviceRestoreEntry, processOwner: String) -> Bool {
        let ours = entry.owner == processOwner
        switch self {
        case let .acquisition(sessionID):
            return !ours || (entry.lifetime == .session && entry.sessionID != sessionID)
        case let .sessionEnd(sessionID):
            return ours && entry.lifetime == .session && entry.sessionID == sessionID
        case .runtimeShutdown:
            return ours
        }
    }
}

public protocol DeviceRestoreLedger: Sendable {
    /// Keeps the FIRST original when the key already has an entry: a second change never overwrites
    /// what the device had.
    func record(_ entry: DeviceRestoreEntry, for deviceID: DeviceID) throws
    func entries(for deviceID: DeviceID) throws -> [DeviceRestoreEntry]
    func remove(_ key: DeviceRestoreKey, for deviceID: DeviceID) throws
}

/// Conformed by a `DeviceSessionConnection` that can undo what its platform changes.
public protocol DeviceRestoring: DeviceSessionConnection {
    /// Writes `entry.original` back. Throws when it could not; the entry then stays.
    func restore(_ entry: DeviceRestoreEntry) async throws
}

public struct DeviceRestoreReport: Sendable, Equatable {
    public var restored: [DeviceRestoreKey]
    /// Left in the ledger; surfaced as `restore_pending` in the device diagnostic.
    public var pending: [DeviceRestoreKey: SafeDiagnostic]

    public init(restored: [DeviceRestoreKey] = [], pending: [DeviceRestoreKey: SafeDiagnostic] = [:]) {
        self.restored = restored
        self.pending = pending
    }
}

/// A ledger that lives as long as the process: tests, and a daemon without a data directory.
public final class InMemoryDeviceRestoreLedger: DeviceRestoreLedger {
    private let state = Mutex<[DeviceID: [DeviceRestoreEntry]]>([:])

    public init() {}

    public func record(_ entry: DeviceRestoreEntry, for deviceID: DeviceID) throws {
        state.withLock { state in
            var entries = state[deviceID] ?? []
            guard !entries.contains(where: { $0.key == entry.key }) else { return }
            entries.append(entry)
            state[deviceID] = entries
        }
    }

    public func entries(for deviceID: DeviceID) throws -> [DeviceRestoreEntry] {
        state.withLock { $0[deviceID] ?? [] }
    }

    public func remove(_ key: DeviceRestoreKey, for deviceID: DeviceID) throws {
        state.withLock { state in
            guard var entries = state[deviceID] else { return }
            entries.removeAll { $0.key == key }
            state[deviceID] = entries.isEmpty ? nil : entries
        }
    }
}

/// Runs the ledger of one device at the three moments the Runtime owns (acquisition, end of the
/// Session, daemon shutdown), the same for every platform. The platform decides what is recorded
/// and how it is undone (`DeviceRestoring`); this only walks the ledger. Best effort and bounded:
/// a failure is logged and the entry stays for the next moment.
final class DeviceRestoreCoordinator: Sendable {
    let deviceID: DeviceID
    let ledger: any DeviceRestoreLedger
    private let clock: any RuntimeClock
    private let entryDeadlineNanoseconds: UInt64
    private let processOwner: String
    private let pendingState = Mutex<[DeviceRestoreKey: SafeDiagnostic]>([:])

    init(
        deviceID: DeviceID,
        ledger: any DeviceRestoreLedger,
        clock: any RuntimeClock,
        entryDeadlineNanoseconds: UInt64,
        processOwner: String = DeviceRestoreProcess.owner
    ) {
        self.deviceID = deviceID
        self.ledger = ledger
        self.clock = clock
        self.entryDeadlineNanoseconds = entryDeadlineNanoseconds
        self.processOwner = processOwner
    }

    /// What is left in the ledger after the last run (`restore_pending`), most recent state only.
    var pendingDiagnostics: [SafeDiagnostic] {
        pendingState.withLock { state in
            state.keys.sorted { $0.rawValue < $1.rawValue }.compactMap { state[$0] }
        }
    }

    @discardableResult
    func apply(_ moment: DeviceRestoreMoment, to connection: any DeviceRestoring) async -> DeviceRestoreReport {
        let entries: [DeviceRestoreEntry]
        do {
            entries = try ledger.entries(for: deviceID)
        } catch {
            RuntimeLog.debug(
                category: "device-restore",
                "ledger_read_failed device=\(deviceID, privacy: .public) error=\(error: error)"
            )
            return DeviceRestoreReport()
        }

        var report = DeviceRestoreReport()
        // The newest change is undone first.
        let due = entries
            .filter { moment.applies(to: $0, processOwner: processOwner) }
            .sorted { $0.recordedAt > $1.recordedAt }
        for entry in due {
            let deadline = runtimeDeadline(after: entryDeadlineNanoseconds, clock: clock)
            let outcome = await withRuntimeDeadline(until: deadline, clock: clock) {
                do {
                    try await connection.restore(entry)
                    return Result<Void, any Error>.success(())
                } catch {
                    return Result<Void, any Error>.failure(error)
                }
            }
            switch outcome {
            case .completed(.success):
                do {
                    try ledger.remove(entry.key, for: deviceID)
                    report.restored.append(entry.key)
                } catch {
                    // Undone on the device; the entry would be undone again, which is harmless.
                    RuntimeLog.debug(
                        category: "device-restore",
                        "ledger_remove_failed device=\(deviceID, privacy: .public) key=\(entry.key.rawValue, privacy: .private) error=\(error: error)"
                    )
                    report.pending[entry.key] = Self.pendingDiagnostic(for: entry.key, deviceID: deviceID, reason: "ledger_remove_failed")
                }
            case let .completed(.failure(error)):
                RuntimeLog.debug(
                    category: "device-restore",
                    "restore_failed device=\(deviceID, privacy: .public) key=\(entry.key.rawValue, privacy: .private) error=\(error: error)"
                )
                report.pending[entry.key] = Self.pendingDiagnostic(
                    for: entry.key,
                    deviceID: deviceID,
                    reason: (error as? TrailError)?.code.rawValue ?? "restore_failed"
                )
            case .timedOut:
                RuntimeLog.debug(
                    category: "device-restore",
                    "restore_timed_out device=\(deviceID, privacy: .public) key=\(entry.key.rawValue, privacy: .private)"
                )
                report.pending[entry.key] = Self.pendingDiagnostic(for: entry.key, deviceID: deviceID, reason: "timeout")
            }
        }

        pendingState.withLock { state in
            for key in report.restored { state[key] = nil }
            for (key, diagnostic) in report.pending { state[key] = diagnostic }
        }
        return report
    }

    /// Writes before the change; keeps the first original of the key.
    func record(
        key: DeviceRestoreKey,
        original: Data,
        lifetime: DeviceRestoreLifetime,
        sessionID: String
    ) throws {
        try ledger.record(
            DeviceRestoreEntry(
                key: key,
                original: original,
                lifetime: lifetime,
                owner: processOwner,
                sessionID: sessionID,
                recordedAt: Date()
            ),
            for: deviceID
        )
    }

    func forget(_ key: DeviceRestoreKey) throws {
        try ledger.remove(key, for: deviceID)
        pendingState.withLock { $0[key] = nil }
    }

    /// The diagnostic never carries the saved value (a clipboard text, a proxy host).
    static func pendingDiagnostic(for key: DeviceRestoreKey, deviceID: DeviceID, reason: String) -> SafeDiagnostic {
        // A simulated location survives the channel that set it: name it, so a wrong GPS is not a mystery.
        let simulation = key == .locationSimulation
        return SafeDiagnostic(
            code: simulation ? "ios_device_location_simulation_active" : "restore_pending",
            message: simulation
                ? "A simulated location is still active on this device; Trail will clear it on the next attempt."
                : "Trail could not put back what it changed on this device; it will try again.",
            fields: [
                DiagnosticField(key: "deviceId", value: deviceID.rawValue),
                DiagnosticField(key: "restoreKey", value: key.rawValue),
                DiagnosticField(key: "reason", value: reason),
            ]
        )
    }
}
