import Foundation
import Synchronization
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

/// The Android Runner as the microphone of an Android Emulator.
///
/// The Runner registers a loop-back audio policy over the device's capture sources, as a simulator's
/// input covers every app: whatever records (the app, or a speech recognition service recording for
/// it) gets silence until a recording starts, then the prepared audio from its start (once or in a
/// loop), again at each recording. `host` plays the Mac's microphone live instead: it opens only
/// while the device records, and its audio streams to the Runner as it is captured. The Runner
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
        let live: LiveMicrophone?
    }

    /// What the observation has reported so far.
    private struct Observed {
        var recordings = 0
        var startedAt: UInt64?
    }

    static let sources = ["file", "speech", "silence"]
    private static let logger = TrailLogger(.tools, "android-microphone")
    private let prepare: Prepare
    private let host: HostMicrophone?
    private let connect: Connect
    private let clock: any RuntimeClock
    private var inputs: [DeviceID: Input] = [:]
    private var observed: [UUID: Observed] = [:]
    /// A Runner whose clear failed; the next stop retries it.
    private var pendingClears: [DeviceID: any AndroidMicrophoneChannel] = [:]

    public init(prepare: @escaping Prepare, host: HostMicrophone? = nil, clock: any RuntimeClock = ContinuousRuntimeClock()) {
        self.init(
            prepare: prepare,
            host: host,
            connect: { access in
                try await access.withPlatformConnection(as: (any AndroidMicrophoneConnection).self) {
                    try await $0.microphoneChannel()
                }
            },
            clock: clock
        )
    }

    init(prepare: @escaping Prepare, host: HostMicrophone? = nil, connect: @escaping Connect, clock: any RuntimeClock) {
        self.prepare = prepare
        self.host = host
        self.connect = connect
        self.clock = clock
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

    public nonisolated func supportedSources(for deviceID: DeviceID) -> [String] {
        guard deviceID.namespace == .androidEmulator else { return [] }
        return host == nil ? Self.sources : ["host"] + Self.sources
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
        let isHost = selection.source == "host"
        if isHost, let host {
            // The only place that may ask for the Mac's microphone: an explicit choice of it.
            try await host.requestAccess()
        }
        let pcm = selection.source == "silence" || isHost ? Data() : try await prepare(selection)
        try Task.checkCancellation()
        if !pcm.isEmpty { onEvent(.prepared(duration: Double(pcm.count / 2) / 48_000)) }
        let channel = try await open()
        // Silence plays nothing and reports nothing; the others listen before the set, so a
        // recording that starts right after it is not missed.
        let changes = selection.source == "silence" ? nil : try await channel.changes()
        let result = isHost
            ? try await channel.setLive(packageName: packageName)
            : try await channel.set(packageName: packageName, pcm: pcm, loop: selection.loop == true)
        guard result.active else { throw Self.refused(result.reason) }
        // Committed even if the caller was cancelled meanwhile: its stop then clears the Runner.

        if let previous = inputs.removeValue(forKey: id) {
            previous.observation?.cancel()
            previous.live?.stop()
            observed[previous.token] = nil
        }
        pendingClears[id] = nil
        let token = UUID()
        // The Mac's microphone opens while the device records and closes when it stops.
        let live = isHost ? host.map {
            LiveMicrophone(host: $0, input: selection.input, channel: channel) { onEvent(.level($0)) }
        } : nil
        let report = live.map { Self.opening($0, reporting: onEvent) } ?? onEvent
        let observation = changes.map { changes in
            observed[token] = Observed()
            return Task { [weak self] in
                // Each read runs in its own task: cancelling this loop must never cut a Runner
                // exchange in the middle, which closes the whole connection.
                let provider = self
                let read: @Sendable () async -> Void = {
                    await Task { await provider?.read(id, token: token, onEvent: report) }.value
                }
                // A recording already counted at the set's answer comes first.
                await read()
                for await _ in changes {
                    guard !Task.isCancelled else { return }
                    await read()
                }
                guard !Task.isCancelled else { return }
                await self?.ended(id, token: token, onEvent: report)
            }
        }
        inputs[id] = Input(token: token, channel: channel, observation: observation, live: live)
    }

    /// Opens the Mac's microphone when a recording starts and closes it when it ends.
    private static func opening(
        _ live: LiveMicrophone, reporting onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) -> @Sendable (MicrophoneProviderEvent) -> Void {
        { event in
            switch event {
            case .started:
                // Open first: the first audio captured after the start is the recording's.
                let opened = live.start(onFailure: { onEvent(.failed) })
                onEvent(.started)
                if !opened { onEvent(.failed) }
                return
            case .finished, .failed, .released:
                live.stop()
            default:
                break
            }
            onEvent(event)
        }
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
        guard let input = inputs[id], input.token == token else { return }
        inputs[id] = nil
        observed[token] = nil
        input.live?.stop()
        onEvent(.released)
    }

    public func stop(deviceID id: DeviceID) async throws {
        if let input = inputs.removeValue(forKey: id) {
            input.observation?.cancel()
            input.live?.stop()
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
                message: "The device still routes its microphone to Trail. Use off to try again.",
                retryable: true
            )
        }
        pendingClears[id] = nil
    }

    public func discard(deviceID id: DeviceID) async {
        if let input = inputs.removeValue(forKey: id) {
            input.observation?.cancel()
            input.live?.stop()
            observed[input.token] = nil
        }
        pendingClears[id] = nil
    }

    private nonisolated func requireSupport(_ source: String, deviceID: DeviceID) throws {
        guard supportedSources(for: deviceID).contains(source) else {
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
            message: "The device refused to route its microphone to Trail.",
            details: [.init(key: "reason", value: reason ?? "routing_refused")]
        )
    }
}

/// The Mac's microphone streamed to one Runner while the device records. Audio is sent in capture
/// order; when sending falls behind, the oldest audio is dropped rather than delaying what the
/// device hears.
final class LiveMicrophone: Sendable {
    private struct Running {
        let capture: any HostMicrophoneRecording
        let sink: AsyncStream<Data>.Continuation
        let stopped: Flag
    }

    final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }

    private static let logger = TrailLogger(.tools, "android-microphone")
    /// About half a second of capture buffers.
    private static let backlog = 24
    private let host: HostMicrophone
    /// The Mac's input to play; nil follows its default input.
    private let input: String?
    private let channel: any AndroidMicrophoneChannel
    private let onLevel: @Sendable (Double) -> Void
    private let running = Mutex<Running?>(nil)

    init(
        host: HostMicrophone, input: String?, channel: any AndroidMicrophoneChannel,
        onLevel: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.host = host
        self.input = input
        self.channel = channel
        self.onLevel = onLevel
    }

    /// Opens the Mac's microphone unless it is already open; false when it could not open.
    func start(onFailure: @escaping @Sendable () -> Void) -> Bool {
        running.withLock { running in
            guard running == nil else { return true }
            let (audio, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(Self.backlog))
            let capture: any HostMicrophoneRecording
            do {
                let meter = MicrophoneLevelMeter(onLevel: onLevel)
                capture = try host.capture(input, onFailure) { pcm in
                    sink.yield(pcm)
                    meter.feed(pcm)
                }
            } catch {
                Self.logger.debug("Could not open the Mac's microphone: \(error: error)")
                sink.finish()
                return false
            }
            let channel = channel
            let stopped = Flag()
            // Never cancelled: a Runner exchange cut in the middle closes the whole connection. A stop
            // ends the loop between two exchanges instead.
            Task {
                for await chunk in audio {
                    guard !stopped.isSet else { return }
                    do {
                        for part in Self.parts(of: chunk) { _ = try await channel.stream(part) }
                    } catch {
                        // The Runner is gone; its end stops this capture.
                        Self.logger.debug("Could not send the Mac's microphone audio: \(error: error)")
                        return
                    }
                }
            }
            running = Running(capture: capture, sink: sink, stopped: stopped)
            return true
        }
    }

    /// Closes the Mac's microphone. Idempotent.
    func stop() {
        guard let current = running.withLock({ running in
            defer { running = nil }
            return running
        }) else { return }
        current.stopped.set()
        current.capture.stop()
        current.sink.finish()
    }

    /// Whole 16-bit samples, each within the Runner's chunk limit.
    static func parts(of chunk: Data) -> [Data] {
        let even = chunk.prefix(chunk.count - chunk.count % 2)
        let limit = AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes
        return stride(from: 0, to: even.count, by: limit).map {
            even.subdata(in: even.startIndex + $0 ..< even.startIndex + min($0 + limit, even.count))
        }
    }
}
