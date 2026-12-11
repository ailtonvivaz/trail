import Foundation
import Synchronization
import TrailAndroidShared
import TrailRuntime
import TrailScreenRecording

/// Why the sound of an Android recording could not be captured. Never reaches the caller: it goes to the debug
/// log and the recording's writer reports `.unavailable(.captureFailed)`.
enum AndroidScrcpyAudioError: Error, Sendable {
    case startupTimedOut(stage: String)
    case serverExited(stage: String, standardError: String)
    case tunnelClosed(stage: String)
    case audioRefused(codecWord: UInt32)
    case unexpectedCodec(codecWord: UInt32)
    case invalidPacketSize(Int)
    case streamEnded
}

/// The sound of one Android recording: a second scrcpy server, audio only, next to the mirror's.
///
/// The mirror's server stays untouched (no restart of the live stream). This one runs with its own `scid`
/// (so its jar, abstract socket and guest process never collide with the mirror's), `video=false`,
/// `control=false`, `audio_codec=raw`, `audio_source=playback` and `audio_dup=true`: the device keeps playing
/// while it is captured. It reuses the mirror's launch machinery (`AndroidScrcpyLaunchConfiguration` in the
/// `.audioCapture` role, `AndroidScrcpyProcessLease`, `ADBAndroidScrcpyTunnel`); the server jar is the one
/// already vendored for the mirror. No fallback transport: when this cannot run, the recording says
/// so and the video carries on.
///
/// Wire format: the tunnel's first socket gives one dummy byte (consumed by the tunnel), then
/// 64 bytes of device name, the codec id (`\0raw`), then packets forever, each a 12-byte header (u64 big-endian
/// `pts` in microseconds with flags in the top bits, u32 big-endian size) and PCM s16le 48 kHz stereo. The
/// stream is continuous (silence is sent too).
///
/// Timestamps: `pts` is the device's clock, unrelated to the host's. The first packet is anchored to the host
/// clock once (its arrival minus its own duration, the time of its first sample); every later packet is
/// `anchor + (pts - firstPts)`. That keeps the track continuous and immune to socket jitter (a burst of
/// packets read late is not mistaken for a gap or an overlap), and the writer's silence fill takes care of real
/// gaps. Over a recording's length the device and host clocks do not drift enough to matter (measured: 35.04 s of
/// pts in 34.99 s of samples).
///
/// Lifecycle: `begin()` starts setup immediately (jar push, server, tunnel, header) so it overlaps the video's
/// wait for its first keyframe; packets read before `attach(_:)` are dropped. `attach(_:)` gives it the
/// recording's `audioSink`; a setup that failed before then abandons the sink right away. `stop()` ends the
/// read, closes the sockets and stops the server (process, guest process, jar), and is idempotent; the
/// recorder calls it from its `onDetach` (normal stop, unexpected end or failed start).
final class AndroidScrcpyAudioSource: Sendable {
    /// The lowest API level with `audio_dup` (Android 13). Below it scrcpy can only take the output, which
    /// silences the device while recording (not offered).
    static let minimumSDKLevel = 33

    private static let startupTimeoutNanoseconds: UInt64 = 10_000_000_000
    private static let maximumPacketBytes = 1 * 1_024 * 1_024
    private static let sampleRate = 48_000
    private static let channels = 2
    private static let bytesPerFrame = 4
    private static let rawCodecID: UInt32 = 0x0072_6177 // "\0raw"

    private struct State {
        var task: Task<Void, Never>?
        var sink: ScreenAudioWriter?
        var failed = false
        var stopped = false
        var socket: (any AndroidScrcpyStreamSocket)?
        var tunnel: (any AndroidScrcpyTunnel)?
    }

    private let adbPath: String
    private let serial: String
    private let sessionID: UInt32
    private let artifactProvider: AndroidScrcpyArtifactProvider
    private let tunnelFactory: AndroidScrcpyTunnelFactory
    private let processFactory: AndroidScrcpyProcessFactory
    private let clock: any RuntimeClock
    private let hostNow: @Sendable () -> UInt64
    private let state = Mutex(State())

    init(
        adbPath: String,
        serial: String,
        artifactProvider: @escaping AndroidScrcpyArtifactProvider,
        sessionID: UInt32 = UInt32.random(in: 1 ... 0x7FFF_FFFF),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        hostNow: @escaping @Sendable () -> UInt64 = ScreenAudioHostTime.now,
        tunnelFactory: @escaping AndroidScrcpyTunnelFactory = { serial, socketName in
            ADBAndroidScrcpyTunnel(serial: serial, socketName: socketName)
        },
        processFactory: @escaping AndroidScrcpyProcessFactory = {
            try await AndroidScrcpyProcessLease.start(configuration: $0)
        }
    ) {
        self.adbPath = adbPath
        self.serial = serial
        self.sessionID = sessionID
        self.artifactProvider = artifactProvider
        self.clock = clock
        self.hostNow = hostNow
        self.tunnelFactory = tunnelFactory
        self.processFactory = processFactory
    }

    /// The device's API level, read over adb (`ro.build.version.sdk`); nil when it cannot be read.
    static func sdkLevel(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> Int? {
        do {
            let result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "shell", "getprop", "ro.build.version.sdk"],
                    outputLimitBytes: 1_024
                ),
                timeoutNanoseconds: 5_000_000_000
            )
            guard result.termination.succeeded,
                  let level = Int(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                AndroidLog.stream.debug(
                    "android_audio_sdk_level_unreadable serial=\(serial, privacy: .private) termination=\(String(describing: result.termination), privacy: .private)"
                )
                return nil
            }
            return level
        } catch {
            AndroidLog.stream.debug(
                "android_audio_sdk_level_failed serial=\(serial, privacy: .private) error=\(error: error)"
            )
            return nil
        }
    }

    /// Starts the setup in the background. Idempotent.
    func begin() {
        state.withLock { state in
            guard state.task == nil, !state.stopped else { return }
            state.task = Task { [self] in await run() }
        }
    }

    /// Hands over the recording's sound file. A source that already failed abandons it at once.
    func attach(_ sink: ScreenAudioWriter) {
        let alreadyFailed = state.withLock { state -> Bool in
            state.sink = sink
            return state.failed
        }
        if alreadyFailed { sink.abandon(reason: .captureFailed) }
    }

    /// Ends the capture: closes the sockets (which unblocks a read in flight), then waits for the server to be
    /// stopped and its jar removed.
    func stop() async {
        let (task, socket, tunnel) = state.withLock { state in
            state.stopped = true
            return (state.task, state.socket, state.tunnel)
        }
        task?.cancel()
        _ = await socket?.close()
        _ = await tunnel?.close()
        await task?.value
    }

    private func run() async {
        var process: (any AndroidScrcpyProcessLeasing)?
        do {
            let deadline = Self.deadline(clock: clock)
            let artifact = try await artifactProvider()
            try Task.checkCancellation()
            let configuration = try AndroidScrcpyLaunchConfiguration(
                adbPath: adbPath,
                serial: serial,
                serverArtifactURL: artifact.fileURL,
                sessionID: sessionID,
                role: .audioCapture
            )
            let lease = try await processFactory(configuration)
            process = lease
            try Task.checkCancellation()
            let processExit = Task<AndroidCommandResult, any Error> { try await lease.waitForExit() }
            defer { processExit.cancel() }

            let tunnel = try await tunnelFactory(serial, configuration.socketName)
            guard install(tunnel: tunnel) else {
                _ = await tunnel.close()
                throw CancellationError()
            }
            let socket = try await bounded(
                stage: "socket",
                deadline: deadline,
                processExit: processExit,
                operation: { try await tunnel.connect() }
            )
            guard install(socket: socket) else {
                _ = await socket.close()
                throw CancellationError()
            }
            let reader = PacketReader(socket: socket)
            try await readHeader(reader, deadline: deadline, processExit: processExit)
            try await readPackets(reader)
        } catch is CancellationError {
            AndroidLog.stream.debug("android_audio_source_cancelled serial=\(serial, privacy: .private)")
        } catch {
            if state.withLock({ $0.stopped }) {
                AndroidLog.stream.debug(
                    "android_audio_source_ended_after_stop serial=\(serial, privacy: .private) error=\(error: error)"
                )
            } else {
                fail(error)
            }
        }
        // Shutdown of every acquired resource, whatever ended the read.
        let (socket, tunnel) = state.withLock { ($0.socket, $0.tunnel) }
        _ = await socket?.close()
        _ = await tunnel?.close()
        if let process {
            let report = await process.stop()
            if !report.isClean {
                AndroidLog.stream.debug(
                    "android_audio_source_cleanup_incomplete serial=\(serial, privacy: .private) issues=\(report.issues.count, privacy: .public)"
                )
            }
        }
    }

    /// Mid-recording or setup failure: the video carries on. Sound already written is kept (the file ends at the last
    /// sample); with none written the sound reports `capture_failed`.
    private func fail(_ error: any Error) {
        AndroidLog.stream.debug(
            "android_audio_source_failed serial=\(serial, privacy: .private) error=\(error: error) fatal=false"
        )
        let sink = state.withLock { state -> ScreenAudioWriter? in
            state.failed = true
            return state.sink
        }
        sink?.markInterrupted()
    }

    private func install(tunnel: any AndroidScrcpyTunnel) -> Bool {
        state.withLock { state in
            guard !state.stopped else { return false }
            state.tunnel = tunnel
            return true
        }
    }

    private func install(socket: any AndroidScrcpyStreamSocket) -> Bool {
        state.withLock { state in
            guard !state.stopped else { return false }
            state.socket = socket
            return true
        }
    }

    private func readHeader(
        _ reader: PacketReader,
        deadline: UInt64,
        processExit: Task<AndroidCommandResult, any Error>
    ) async throws {
        // Device name (64 bytes, unused) then the codec id. A zero codec id means audio is disabled on the
        // device and 1 an error while configuring it (scrcpy's own constants).
        let bytes = try await bounded(
            stage: "header",
            deadline: deadline,
            processExit: processExit,
            operation: { try await reader.read(exactly: AndroidScrcpyProtocol.deviceNameLength + 4) }
        )
        let codec = bytes.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard codec != 0, codec != 1 else { throw AndroidScrcpyAudioError.audioRefused(codecWord: codec) }
        guard codec == Self.rawCodecID else { throw AndroidScrcpyAudioError.unexpectedCodec(codecWord: codec) }
    }

    private func readPackets(_ reader: PacketReader) async throws {
        var clockAnchor = ScreenAudioDeviceClockAnchor()
        while true {
            try Task.checkCancellation()
            let header = try await reader.read(exactly: 12)
            let flagged = header.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let size = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 0, size <= Self.maximumPacketBytes else {
                throw AndroidScrcpyAudioError.invalidPacketSize(size)
            }
            let payload = try await reader.read(exactly: size)
            let arrived = hostNow()
            // Bit 63 marks a config packet (raw has none); bit 62 a key frame (every raw packet).
            guard flagged >> 63 == 0 else { continue }
            let pts = flagged & ((UInt64(1) << 62) - 1)
            let usable = payload.count - payload.count % Self.bytesPerFrame
            guard usable > 0 else { continue }
            let blockNanoseconds = UInt64(usable / Self.bytesPerFrame) * 1_000_000_000 / UInt64(Self.sampleRate)
            let host = clockAnchor.hostNanoseconds(
                deviceMicroseconds: pts,
                arrivedHostNanoseconds: arrived,
                blockNanoseconds: blockNanoseconds
            )
            guard let sink = state.withLock({ $0.sink }) else { continue }
            sink.appendPCM(ScreenAudioPCMBlock(
                samples: payload.prefix(usable),
                format: .int16,
                sampleRate: Self.sampleRate,
                channels: Self.channels,
                hostNanoseconds: host
            ))
        }
    }

    /// `operation` raced against the startup deadline and the server's exit (a server that dies before the
    /// header would otherwise leave the tunnel retrying until the deadline).
    private func bounded<Value: Sendable>(
        stage: String,
        deadline: UInt64,
        processExit: Task<AndroidCommandResult, any Error>,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let clock = clock
        return try await withThrowingTaskGroup(of: Value?.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await clock.sleep(untilMonotonicNanoseconds: deadline)
                throw AndroidScrcpyAudioError.startupTimedOut(stage: stage)
            }
            group.addTask {
                // The exit task outlives this stage (the next one waits on it too), so it is not
                // cancelled: only this wait for it ends, or the group could never finish.
                let result = try await ProcessExitWait.value(of: processExit)
                throw AndroidScrcpyAudioError.serverExited(stage: stage, standardError: result.standardError)
            }
            defer { group.cancelAll() }
            while let next = try await group.next() {
                if let next { return next }
            }
            throw AndroidScrcpyAudioError.tunnelClosed(stage: stage)
        }
    }

    private static func deadline(clock: any RuntimeClock) -> UInt64 {
        let (sum, overflow) = clock.now().addingReportingOverflow(startupTimeoutNanoseconds)
        return overflow ? UInt64.max : sum
    }

    /// Exact-length reads over a socket that hands back whatever arrived. Sequential use only.
    private actor PacketReader {
        private let socket: any AndroidScrcpyStreamSocket
        private var buffer = Data()

        init(socket: any AndroidScrcpyStreamSocket) { self.socket = socket }

        func read(exactly count: Int) async throws -> Data {
            while buffer.count < count {
                let chunk = try await socket.read(maximumBytes: max(count - buffer.count, 4_096))
                guard !chunk.isEmpty else { throw AndroidScrcpyAudioError.streamEnded }
                buffer.append(chunk)
            }
            let out = Data(buffer.prefix(count))
            buffer = Data(buffer.dropFirst(count))
            return out
        }
    }
}

/// A wait for the server's exit that a cancelled stage can leave: `Task.value` ignores the waiter's
/// cancellation, so a stage raced against it would keep its task group open until the server exits,
/// which only happens after the source has finished.
private final class ProcessExitWait: Sendable {
    private struct State {
        var continuation: CheckedContinuation<AndroidCommandResult, any Error>?
        var outcome: Result<AndroidCommandResult, any Error>?
    }

    private let state = Mutex(State())

    static func value(of task: Task<AndroidCommandResult, any Error>) async throws -> AndroidCommandResult {
        let wait = ProcessExitWait()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                wait.install(continuation)
                Task { wait.resolve(await task.result) }
            }
        } onCancel: {
            wait.resolve(.failure(CancellationError()))
        }
    }

    private func install(_ continuation: CheckedContinuation<AndroidCommandResult, any Error>) {
        let ready = state.withLock { state -> Result<AndroidCommandResult, any Error>? in
            guard let outcome = state.outcome else {
                state.continuation = continuation
                return nil
            }
            return outcome
        }
        if let ready { continuation.resume(with: ready) }
    }

    /// The first outcome wins; a continuation not installed yet gets it when it is.
    private func resolve(_ outcome: Result<AndroidCommandResult, any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<AndroidCommandResult, any Error>? in
            guard state.outcome == nil else { return nil }
            state.outcome = outcome
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: outcome)
    }
}
