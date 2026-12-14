import Foundation
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

/// The Android Runner as the microphone of an Android Emulator.
///
/// The Runner registers a loop-back audio policy over the device's capture sources, as a simulator's
/// input covers every app: whatever records (the app, or a speech recognition service recording for
/// it) gets silence until a recording starts, then the prepared audio from its start (once or in a
/// loop), again at each recording. The Mac's microphone is never opened, so there is no `host` source. The Runner
/// pushes a signal when a recording starts or stops; each push is followed by a state read
/// whose recording count reveals a start and stop that happened between two reads.
public actor AndroidEmulatorMicrophoneProvider: MicrophoneProvider {
    /// Renders a file or speech selection to headerless mono signed 16-bit PCM at 48 kHz; empty for silence.
    public typealias Prepare = @Sendable (MicrophoneSelection) async throws -> Data
    typealias Connect = @Sendable (DeviceSessionAccess) async throws -> any AndroidMicrophoneChannel

    private struct Input {
        let token: UUID
        let channel: any AndroidMicrophoneChannel
        let observation: Task<Void, Never>?
    }

    /// What the observation has reported so far.
    private struct Observed {
        var recordings = 0
        var startedAt: UInt64?
    }

    static let sources = ["file", "speech", "silence"]
    private static let logger = TrailLogger(.tools, "android-microphone")
    private let prepare: Prepare
    private let connect: Connect
    private let clock: any RuntimeClock
    private var inputs: [DeviceID: Input] = [:]
    private var observed: [UUID: Observed] = [:]
    /// A Runner whose clear failed; the next stop retries it.
    private var pendingClears: [DeviceID: any AndroidMicrophoneChannel] = [:]

    public init(prepare: @escaping Prepare, clock: any RuntimeClock = ContinuousRuntimeClock()) {
        self.init(
            prepare: prepare,
            connect: { access in
                try await access.withPlatformConnection(as: (any AndroidMicrophoneConnection).self) {
                    try await $0.microphoneChannel()
                }
            },
            clock: clock
        )
    }

    init(prepare: @escaping Prepare, connect: @escaping Connect, clock: any RuntimeClock) {
        self.prepare = prepare
        self.connect = connect
        self.clock = clock
    }

    /// The Mac's microphone is never used for an Android device.
    public nonisolated var permission: String { "managedByDevice" }

    public nonisolated func supportedSources(for deviceID: DeviceID) -> [String] {
        deviceID.namespace == .androidEmulator ? Self.sources : []
    }

    public func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try requireSupport(selection.source, deviceID: access.deviceID)
        guard let packageName = selection.applicationID,
              try await access.listApplications().applications.contains(where: {
                  $0.applicationID == packageName && !$0.isSystem
              })
        else {
            throw Self.chooseInstalledApp
        }
        try await apply(
            selection, deviceID: access.deviceID, packageName: packageName,
            channel: { [connect] in try await connect(access) }, onEvent: onEvent
        )
    }

    /// Applies a selection for an app already known to be installed.
    func apply(
        _ selection: MicrophoneSelection,
        deviceID id: DeviceID,
        packageName: String,
        channel open: @Sendable () async throws -> any AndroidMicrophoneChannel,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws {
        try requireSupport(selection.source, deviceID: id)
        let pcm = selection.source == "silence" ? Data() : try await prepare(selection)
        try Task.checkCancellation()
        let channel = try await open()
        // Silence plays nothing and reports nothing; the others listen before the set, so a
        // recording that starts right after it is not missed.
        let changes = selection.source == "silence" ? nil : try await channel.changes()
        let result = try await channel.set(packageName: packageName, pcm: pcm, loop: selection.loop == true)
        guard result.active else { throw Self.refused(result.reason) }
        // Committed even if the caller was cancelled meanwhile: its stop then clears the Runner.

        if let previous = inputs.removeValue(forKey: id) {
            previous.observation?.cancel()
            observed[previous.token] = nil
        }
        pendingClears[id] = nil
        let token = UUID()
        let observation = changes.map { changes in
            observed[token] = Observed()
            return Task { [weak self] in
                // A recording already counted at the set's answer comes first.
                await self?.read(id, token: token, onEvent: onEvent)
                for await _ in changes {
                    guard !Task.isCancelled else { return }
                    await self?.read(id, token: token, onEvent: onEvent)
                }
                guard !Task.isCancelled else { return }
                await self?.ended(id, token: token, onEvent: onEvent)
            }
        }
        inputs[id] = Input(token: token, channel: channel, observation: observation)
    }

    /// Turns the Runner's state into recording events, in capture order.
    private func read(
        _ id: DeviceID, token: UUID, onEvent: @Sendable (MicrophoneProviderEvent) -> Void
    ) async {
        guard let input = inputs[id], input.token == token else { return }
        let state: AndroidRunnerMicrophoneState
        do {
            state = try await input.channel.state()
        } catch {
            // The next push reads again; a Runner that is gone ends the pushes too.
            Self.logger.debug("Could not read the Android microphone state: \(error: error)")
            return
        }
        guard inputs[id]?.token == token, var seen = observed[token] else { return }
        let now = clock.now()
        if state.recordings > seen.recordings {
            if seen.startedAt != nil {
                // The previous recording stopped between two reads.
                onEvent(.finished(duration: nil))
                seen.startedAt = nil
            }
            // Recordings that started and stopped between two reads.
            for _ in 0 ..< state.recordings - seen.recordings - 1 {
                onEvent(.started)
                onEvent(.finished(duration: nil))
            }
            onEvent(.started)
            if state.recording {
                seen.startedAt = now
            } else {
                onEvent(.finished(duration: nil))
            }
            seen.recordings = state.recordings
        } else if !state.recording, let startedAt = seen.startedAt {
            onEvent(.finished(duration: Double(now - startedAt) / 1_000_000_000))
            seen.startedAt = nil
        }
        observed[token] = seen
    }

    /// The Runner generation ended (a reboot, or a lock that replaced it) and unregistered its
    /// policy: the device records its own input again and Trail holds nothing.
    private func ended(
        _ id: DeviceID, token: UUID, onEvent: @Sendable (MicrophoneProviderEvent) -> Void
    ) {
        guard inputs[id]?.token == token else { return }
        inputs[id] = nil
        observed[token] = nil
        onEvent(.released)
    }

    public func stop(deviceID id: DeviceID) async throws {
        if let input = inputs.removeValue(forKey: id) {
            input.observation?.cancel()
            observed[input.token] = nil
            pendingClears[id] = input.channel
        }
        guard let channel = pendingClears[id] else { return }
        let result: AndroidRunnerMicrophoneResult
        do {
            result = try await channel.clear()
        } catch let error as TrailError where error.code == .runnerUnavailable {
            // The Runner unregisters its policy when its connection closes.
            Self.logger.debug("The Android Runner closed before the microphone was cleared: \(error: error)")
            pendingClears[id] = nil
            return
        }
        guard !result.active else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The device still routes the app's microphone to Trail. Use off to try again.",
                retryable: true
            )
        }
        pendingClears[id] = nil
    }

    public func discard(deviceID id: DeviceID) async {
        if let input = inputs.removeValue(forKey: id) {
            input.observation?.cancel()
            observed[input.token] = nil
        }
        pendingClears[id] = nil
    }

    private nonisolated func requireSupport(_ source: String, deviceID: DeviceID) throws {
        guard supportedSources(for: deviceID).contains(source) else {
            if deviceID.namespace == .androidEmulator {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "An Android Emulator plays files, speech or silence; it can't use the Mac's microphone.",
                    details: [.init(key: "remediation", value: "Choose file, speech or silence.")]
                )
            }
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Microphone simulation is unavailable on this device."
            )
        }
    }

    private static let chooseInstalledApp = TrailError(
        code: .invalidArgument, message: "Choose an installed app.",
        details: [.init(key: "field", value: "applicationId")]
    )

    static func refused(_ reason: String?) -> TrailError {
        if reason == "app_not_found" { return chooseInstalledApp }
        return TrailError(
            code: .capabilityUnavailable,
            message: "The device refused to route the app's microphone to Trail.",
            details: [.init(key: "reason", value: reason ?? "routing_refused")]
        )
    }
}
