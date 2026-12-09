import Foundation
import Synchronization

/// What macOS says about "System Audio Recording" for Trail's process (the responsible app).
public enum SystemAudioPermission: String, Codable, Sendable, Hashable {
    case granted
    case denied
    case notDetermined
}

/// Whether the user asked for the device's sound, the only thing that lets Trail create a Core Audio process
/// tap (which makes macOS ask for System Audio Recording). The single gate every tap-creating code path asks
/// first (a system permission is never asked by Trail on its own).
///
/// Only the gesture "turn the device-sound setting on" runs `grant()`: it creates and destroys an empty private
/// tap so the prompt appears right then, and reads the outcome. Opening the app, starting the daemon or
/// recording with the setting off never create a tap. At startup `restore` only re-opens the gate for a user
/// whose setting is already on; it does not probe, so no prompt can appear without a gesture.
public final class SystemAudioRecordingIntent: Sendable {
    private struct State {
        var isAllowed: Bool
        var permission: SystemAudioPermission
    }

    private let state: Mutex<State>
    private let signal = SystemAudioChangeFanout()
    private let probe: @Sendable () -> SystemAudioPermission

    /// `probe` creates and destroys an empty tap to trigger the macOS prompt and reports the outcome; the
    /// platform provider that owns Core Audio supplies it (`SystemAudioTapProbe.run`).
    public init(
        isAllowed: Bool = false,
        permission: SystemAudioPermission = .notDetermined,
        probe: @escaping @Sendable () -> SystemAudioPermission
    ) {
        state = Mutex(State(isAllowed: isAllowed, permission: permission))
        self.probe = probe
    }

    /// True once a gesture turned the setting on (or `restore` re-opened it): tap-creating code may run.
    public var isAllowed: Bool { state.withLock { $0.isAllowed } }

    /// The last outcome: from the gesture's probe, or reported by a recording that used a tap.
    public var permission: SystemAudioPermission { state.withLock { $0.permission } }

    /// The check tap-creating code must pass before it creates a tap.
    public func assertAllowed() throws {
        guard isAllowed else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Recording the device's sound is off. Turn it on first.",
                details: [.init(key: "reason", value: "sound_not_requested")]
            )
        }
    }

    /// The user's gesture: opens the gate and creates an empty tap to trigger the macOS prompt now.
    /// Returns the outcome (also kept in `permission`).
    @discardableResult
    public func grant() async -> SystemAudioPermission {
        setAllowed(true)
        // The probe blocks on the prompt's answer; keep it off the cooperative pool.
        let probe = probe
        let outcome = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: probe()) }
        }
        report(outcome)
        return outcome
    }

    /// The setting was turned off: no tap until the next gesture. The last outcome stays (macOS keeps it).
    public func revoke() {
        setAllowed(false)
    }

    /// The persisted setting at startup. Not a gesture and not a probe: it only re-opens the gate for a user
    /// whose setting is already on.
    public func restore(isAllowed: Bool) {
        if isAllowed { setAllowed(true) }
    }

    /// A recording that created a tap tells what it saw (a tap that failed for permission is `denied`).
    public func report(_ outcome: SystemAudioPermission) {
        let changed = state.withLock { state -> Bool in
            guard state.permission != outcome else { return false }
            state.permission = outcome
            return true
        }
        if changed { signal.notify() }
    }

    /// Yields after each change of the gate or the outcome (latest-only), for the settings topic.
    public func changes() -> AsyncStream<Void> {
        signal.changes()
    }

    private func setAllowed(_ value: Bool) {
        let changed = state.withLock { state -> Bool in
            guard state.isAllowed != value else { return false }
            state.isAllowed = value
            return true
        }
        if changed { signal.notify() }
    }
}

/// What providers that create taps ask. The daemon binds its intent once at startup; nothing bound means
/// not allowed, so a process that never bound it (the CLI, tests) never creates a tap.
public enum SystemAudioRecordingEnvironment {
    private static let intent = Mutex<SystemAudioRecordingIntent?>(nil)

    public static func bind(_ systemAudio: SystemAudioRecordingIntent) {
        intent.withLock { $0 = systemAudio }
    }

    public static var current: SystemAudioRecordingIntent? { intent.withLock { $0 } }

    public static func assertAllowed() throws {
        guard let current else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Recording the device's sound is off. Turn it on first.",
                details: [.init(key: "reason", value: "sound_not_requested")]
            )
        }
        try current.assertAllowed()
    }
}

/// Fan-out of "something changed" to any number of latest-only observers.
private final class SystemAudioChangeFanout: Sendable {
    private struct State {
        var next = 0
        var observers: [Int: AsyncStream<Void>.Continuation] = [:]
    }

    private let state = Mutex(State())

    func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = state.withLock { state -> Int in
            state.next += 1
            state.observers[state.next] = continuation
            return state.next
        }
        continuation.onTermination = { @Sendable [weak self] _ in
            self?.state.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
        return stream
    }

    func notify() {
        let observers = state.withLock { Array($0.observers.values) }
        for continuation in observers { continuation.yield() }
    }
}
