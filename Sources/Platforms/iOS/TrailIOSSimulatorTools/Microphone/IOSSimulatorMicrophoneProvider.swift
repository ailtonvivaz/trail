import CoreAudio
import Foundation
import Synchronization
import TrailIOSSimulator
import TrailLogging
import TrailMicrophoneAudio
import TrailRuntime
import TrailTools

/// The simulator owns its audio route. The application ID scopes activity reporting only.
///
/// Every source routes the simulator to Trail Microphone, a virtual device whose input returns what
/// Trail plays into its output, so the simulator never opens one of the Mac's inputs itself. `file`
/// and `speech` play the prepared audio each time the app starts recording; `host` plays the Mac's
/// microphone, which Trail opens only while the app records; `silence` plays nothing. Every source
/// needs Trail Microphone installed, and a simulator that still has sound: one booted before Core Audio
/// last restarted has none until it restarts.
public actor IOSSimulatorMicrophoneProvider: MicrophoneProvider {
    struct Route: Sendable {
        let select: @Sendable (IOSSimulatorAudioRoute.Input, @escaping @Sendable () -> Void) async throws -> Void
        let owns: @Sendable () async throws -> Bool
        let restore: @Sendable () async throws -> Void

        static func simulator(_ udid: String) -> Self {
            let route = IOSSimulatorAudioRoute(udid: udid)
            return Self(
                select: { _ = try await route.select($0, onChange: $1) },
                owns: { try await route.ownsSelection() },
                restore: { _ = try await route.restore() }
            )
        }
    }

    protocol Playback: Sendable {
        func start() throws
        func stop()
        var duration: Double { get }
    }

    typealias Close = @Sendable () -> Void
    typealias Observe = @Sendable (
        String, String, SimulatorMicrophoneActivity.Input, @escaping @Sendable (Bool) -> Void
    ) throws -> Close
    typealias Prepare = @Sendable (MicrophoneSelection) async throws -> Data
    typealias Play = @Sendable (Data, Bool) -> any Playback
    /// Plays the Mac's input (nil: its default one), reporting its level and a capture that stops on its own.
    typealias PlayLive = @Sendable (HostMicrophone, String?, @escaping @Sendable (MicrophoneProviderEvent) -> Void) -> any Playback

    private struct Input {
        let token: UUID
        let route: Route
        let close: Close
        let playback: (any Playback)?
        let onEvent: @Sendable (MicrophoneProviderEvent) -> Void
    }

    static let simulatedSources = ["file", "speech", "silence"]
    static let driverRemediation = "trail microphone driver install"
    static let restartRequired = "restartRequired"
    private static let logger = TrailLogger(.ios, "microphone")
    private let makeRoute: @Sendable (String) -> Route
    private let observe: Observe
    private let virtualDevice: @Sendable () -> AudioDeviceID?
    private let lostSound: @Sendable (String) -> Bool
    private let prepare: Prepare
    private let play: Play
    private let host: HostMicrophone?
    private let playLive: PlayLive?
    private var inputs: [DeviceID: Input] = [:]
    private var pendingRestores: [DeviceID: Route] = [:]

    /// `host` is the Mac's microphone the `host` source plays; without it that source is not offered.
    public init(host: HostMicrophone?) {
        makeRoute = Route.simulator
        observe = { udid, app, input, changed in
            let activity = try SimulatorMicrophoneActivity(
                nativeIdentifier: udid, applicationID: app, input: input, onChange: changed
            )
            return { activity.close() }
        }
        // An older driver without the feed asks for an update: Trail never plays into the input itself.
        virtualDevice = { TrailMicrophoneDriver.feedDevice() == nil ? nil : TrailMicrophoneDriver.device() }
        lostSound = IOSSimulatorSound.lostSound(udid:)
        prepare = MicrophoneAudio.prepare
        play = { TrailMicrophonePlayback(device: { TrailMicrophoneDriver.feedDevice() }, pcm: $0, loop: $1) }
        self.host = host
        playLive = { TrailMicrophonePlayback(device: { TrailMicrophoneDriver.feedDevice() }, host: $0, input: $1, onEvent: $2) }
    }

    init(
        makeRoute: @escaping @Sendable (String) -> Route,
        observe: @escaping Observe,
        virtualDevice: @escaping @Sendable () -> AudioDeviceID? = { nil },
        lostSound: @escaping @Sendable (String) -> Bool = { _ in false },
        prepare: @escaping Prepare = { _ in Data() },
        play: @escaping Play,
        host: HostMicrophone? = nil,
        playLive: PlayLive? = nil
    ) {
        self.makeRoute = makeRoute
        self.observe = observe
        self.virtualDevice = virtualDevice
        self.lostSound = lostSound
        self.prepare = prepare
        self.play = play
        self.host = host
        self.playLive = playLive
    }

    /// The Mac's microphone authorization, which only `host` needs.
    public nonisolated var permission: String { host?.permission() ?? "unavailable" }

    public nonisolated var hostInputs: [MicrophoneInput] { host?.inputs() ?? [] }
    public nonisolated var defaultHostInput: String? { host?.defaultInput() }
    public nonisolated func hostInputChanges() -> AsyncStream<Void> { host?.changes() ?? AsyncStream { $0.finish() } }
    public nonisolated func monitorHostInput(
        _ input: String?,
        onLevel: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) throws -> (any HostMicrophoneRecording)? {
        try host?.monitor(input, onLevel: onLevel, onFailure: onFailure)
    }

    /// None without Trail Microphone or in a simulator without sound: `unsupportedReason(for:)` says why.
    public nonisolated func supportedSources(for deviceID: DeviceID) -> [String] {
        guard deviceID.namespace == .iOSSimulator, virtualDevice() != nil,
              !lostSound(deviceID.nativeIdentifier) else { return [] }
        return host == nil || playLive == nil ? Self.simulatedSources : ["host"] + Self.simulatedSources
    }

    public nonisolated func unsupportedReason(for deviceID: DeviceID) -> String? {
        guard deviceID.namespace == .iOSSimulator else { return nil }
        if virtualDevice() == nil { return "driverRequired" }
        return lostSound(deviceID.nativeIdentifier) ? Self.restartRequired : nil
    }

    public func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try requireSupport(selection.source, deviceID: access.deviceID)
        guard let app = selection.applicationID,
              try await access.listApplications().applications.contains(where: { $0.applicationID == app && !$0.isSystem })
        else {
            throw TrailError(code: .invalidArgument, message: "Choose an installed simulator app.")
        }
        try await apply(selection, deviceID: access.deviceID, applicationID: app, onEvent: onEvent)
    }

    private nonisolated func requireSupport(_ source: String, deviceID: DeviceID) throws {
        guard supportedSources(for: deviceID).contains(source) else {
            if deviceID.namespace == .iOSSimulator, virtualDevice() == nil {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "Install Trail Microphone to simulate a microphone in a simulator.",
                    details: [.init(key: "remediation", value: Self.driverRemediation)]
                )
            }
            if deviceID.namespace == .iOSSimulator, lostSound(deviceID.nativeIdentifier) {
                throw TrailError(
                    code: .deviceNotReady,
                    message: "This simulator has had no sound since the Mac's sound restarted. Restart it to simulate a microphone.",
                    retryable: true,
                    details: [
                        .init(key: "reason", value: Self.restartRequired),
                        .init(key: "remediation", value: "trail devices restart \(deviceID.rawValue)"),
                    ]
                )
            }
            throw TrailError(code: .capabilityUnavailable, message: "Choose a supported microphone source.")
        }
    }

    /// Applies a selection for an app already known to be installed.
    func apply(
        _ selection: MicrophoneSelection,
        deviceID id: DeviceID,
        applicationID app: String,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try requireSupport(selection.source, deviceID: id)
        guard let device = virtualDevice() else {
            throw TrailError(code: .capabilityUnavailable, message: "Trail Microphone is not loaded. Check it with trail microphone driver.")
        }
        let playback: (any Playback)?
        switch selection.source {
        case "silence":
            playback = nil
        case "host":
            guard let host, let playLive else { throw TrailError(code: .capabilityUnavailable, message: "Choose a supported microphone source.") }
            // The only place that may ask for the Mac's microphone: an explicit choice of it.
            try await host.requestAccess()
            playback = playLive(host, selection.input, onEvent)
        default:
            let pcm = try await prepare(selection)
            onEvent(.prepared(duration: MicrophoneAudio.duration(of: pcm)))
            playback = play(pcm, selection.loop == true)
        }
        try await select(
            deviceID: id, applicationID: app, route: .device(uid: TrailMicrophoneDriver.deviceUID),
            activity: .device(device), playback: playback, onEvent: onEvent
        )
    }

    private func select(
        deviceID id: DeviceID,
        applicationID: String,
        route target: IOSSimulatorAudioRoute.Input,
        activity: SimulatorMicrophoneActivity.Input,
        playback: (any Playback)?,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try Task.checkCancellation()
        try await retryRestore(id)
        let previous = inputs[id]
        let token = previous?.token ?? UUID()
        let route = previous?.route ?? makeRoute(id.nativeIdentifier)
        // Recording events wait until this choice is committed and the previous one has stopped,
        // so two sources never play at once.
        let gate = PlaybackGate()
        let deliver: @Sendable (Bool) -> Void = { running in
            guard let playback else {
                onEvent(running ? .started : .finished(duration: nil))
                return
            }
            guard running else {
                playback.stop()
                onEvent(.finished(duration: playback.duration))
                return
            }
            do {
                try playback.start()
                onEvent(.started)
            } catch {
                Self.logger.debug("Could not start Trail Microphone playback: \(error: error)")
                onEvent(.failed)
            }
        }
        let close = try observe(id.nativeIdentifier, applicationID, activity) { running in
            if gate.observe(running) { deliver(running) }
        }
        do {
            // A later choice keeps the input from before the first one for off.
            try await route.select(target) { [weak self] in
                Task { await self?.inputChanged(id, token: token) }
            }
            try Task.checkCancellation()
            guard try await route.owns(), inputs[id]?.token == previous?.token else {
                throw TrailError(code: .capabilityUnavailable, message: "The simulator's audio input changed. Try again.")
            }
            try Task.checkCancellation()
        } catch {
            close()
            playback?.stop()
            if previous == nil {
                pendingRestores[id] = route
                do {
                    try await retryRestore(id)
                } catch {
                    Self.logger.debug("Could not restore simulator input after selection: \(error: error)")
                    throw TrailError(
                        code: .actionOutcomeUnknown,
                        message: "The simulator input may have changed. Use off to retry restoring it.",
                        retryable: true
                    )
                }
            }
            if case .device = target, let routeError = error as? TrailError,
               routeError.details.contains(where: { $0.key == "reason" && $0.value == IOSSimulatorAudioRoute.inputNotOffered }) {
                // An older Trail Microphone that the simulator does not list as an input.
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The simulator does not offer Trail Microphone as an input. Install it again to update it.",
                    details: [.init(key: "remediation", value: Self.driverRemediation)]
                )
            }
            throw error
        }
        inputs[id] = Input(token: token, route: route, close: close, playback: playback, onEvent: onEvent)
        previous?.close()
        previous?.playback?.stop()
        if gate.arm() { deliver(true) }
    }

    private func inputChanged(_ id: DeviceID, token: UUID) async {
        guard let input = inputs[id], input.token == token else { return }
        do {
            guard try await !input.route.owns() else { return }
        } catch {
            Self.logger.debug("Could not check simulator input: \(error: error)")
            return
        }
        guard let current = inputs[id], current.token == token else { return }
        inputs[id] = nil
        current.close()
        current.playback?.stop()
        current.onEvent(.released)
        // The route checks ownership before restoring. A newer choice belongs to its caller.
        do {
            try await current.route.restore()
        } catch {
            Self.logger.debug("Could not release the changed simulator input: \(error: error)")
        }
    }

    public func stop(deviceID id: DeviceID) async throws {
        if let input = inputs.removeValue(forKey: id) {
            input.close()
            input.playback?.stop()
            pendingRestores[id] = input.route
        }
        try await retryRestore(id)
    }

    public func discard(deviceID: DeviceID) async {
        if let input = inputs.removeValue(forKey: deviceID) {
            input.close()
            input.playback?.stop()
        }
        pendingRestores[deviceID] = nil
    }

    private func retryRestore(_ id: DeviceID) async throws {
        guard let route = pendingRestores[id] else { return }
        try await Task { try await route.restore() }.value
        pendingRestores[id] = nil
    }
}

extension TrailMicrophonePlayback: IOSSimulatorMicrophoneProvider.Playback {}

/// Holds recording changes until a selection commits, then lets each one through once.
private final class PlaybackGate: Sendable {
    private struct State {
        var armed = false
        var running = false
    }

    private let state = Mutex(State())

    /// Whether to act on the change now.
    func observe(_ running: Bool) -> Bool {
        state.withLock {
            $0.running = running
            return $0.armed
        }
    }

    /// Whether a recording started before the selection committed.
    func arm() -> Bool {
        state.withLock {
            $0.armed = true
            return $0.running
        }
    }
}
