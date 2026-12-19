import Foundation
import NIOCore
import NIOPosix
import Synchronization
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime

typealias AndroidScrcpyArtifactProvider = @Sendable () async throws -> AndroidScrcpyServerArtifact
typealias AndroidScrcpyVisualSampler = @Sendable (ScreenGeometry) async throws
    -> AndroidScreenStreamVisualFrame

protocol AndroidScrcpyProcessLeasing: Sendable {
    func waitForExit() async throws -> AndroidCommandResult
    func stop() async -> AndroidScrcpyCleanupReport
    func recoverAbsence(guestSerial: String?) async -> AndroidScrcpyCleanupReport
}

extension AndroidScrcpyProcessLease: AndroidScrcpyProcessLeasing {}

protocol AndroidScrcpyStreamSocket: Sendable {
    func read(maximumBytes: Int) async throws -> Data
    func write(_ data: Data) async throws
    func close() async -> Bool
}

/// Where scrcpy's sockets come from: each `connect` is the next one in the server's order (video,
/// then control); `close` stops any open still being retried.
protocol AndroidScrcpyTunnel: Sendable {
    func connect() async throws -> any AndroidScrcpyStreamSocket
    func close() async -> Bool
}

typealias AndroidScrcpyTunnelFactory = @Sendable (_ serial: String, _ socketName: String) async throws
    -> any AndroidScrcpyTunnel
typealias AndroidScrcpyProcessFactory = @Sendable (AndroidScrcpyLaunchConfiguration) async throws
    -> any AndroidScrcpyProcessLeasing
typealias AndroidScrcpyGeometryResolver = @Sendable (
    AndroidScrcpySessionGeometry, ScreenGeometry
) throws -> ScreenGeometry

/// The device's current geometry, display included, as the Session reports it. A foldable changes
/// size, density and lit panel under a running stream, so the source asks once per session packet
/// (a fold or a quarter turn) instead of trusting the geometry it was opened with. Nil on a
/// device whose geometry cannot change this way.
typealias AndroidScrcpyLiveGeometryResolver = @Sendable () async throws -> ScreenGeometry

/// Lazy scrcpy producer used by `AndroidScreenStreamHub`.
///
/// The source starts the server in forward mode, opens the video and control sockets in scrcpy
/// order through the adb server (`ADBAndroidScrcpyTunnel`, no host port), and serializes parser callbacks from one read loop. The
/// Runner Session is independent: a stream bootstrap failure terminates only this source.
final class AndroidScrcpyScreenStreamSource: AndroidScreenStreamSourcing, Sendable {
    private enum Phase { case idle, running, stopped }

    private struct VisualGeometryContext {
        let capture: ScreenGeometry
        let emitted: ScreenGeometry
    }

    private struct State {
        var phase: Phase = .idle
        var callbacks: AndroidScrcpySourceCallbackQueue?
        var task: Task<Void, Never>?
        var declaredGeometry: ScreenGeometry?
        var videoGeometry: ScreenGeometry?
        var captureGeometry: ScreenGeometry?
        var visualSampleInFlight = false
        var visualSamplePending = false
        var visualSampleGeneration: UInt64 = 0
        var visualSampleTask: Task<Void, Never>?
        var mediaSynchronized = false
    }

    private let adbPath: String
    private let serial: String
    private let sessionID: UInt32
    private let maximumSize: Int
    private let maximumFramesPerSecond: Int
    private let videoBitRate: Int
    private let startupTimeoutNanoseconds: UInt64
    private let artifactProvider: AndroidScrcpyArtifactProvider
    private let tunnelFactory: AndroidScrcpyTunnelFactory
    private let processFactory: AndroidScrcpyProcessFactory
    private let geometryResolver: AndroidScrcpyGeometryResolver
    private let liveGeometryResolver: AndroidScrcpyLiveGeometryResolver?
    private let visualSampler: AndroidScrcpyVisualSampler?
    private let clock: any RuntimeClock
    private let h264Converter = AndroidH264AnnexBConverter()
    private let resources: AndroidScrcpySourceResources
    private let startupTasks = AndroidScrcpyStartupTaskTracker()
    private let state = Mutex(State())

    init(
        adbPath: String,
        serial: String,
        sessionID: UInt32,
        artifactProvider: @escaping AndroidScrcpyArtifactProvider,
        maximumSize: Int = AndroidScrcpyLaunchConfiguration.defaultMaximumSize,
        maximumFramesPerSecond: Int = 60,
        videoBitRate: Int = 8_000_000,
        startupTimeoutNanoseconds: UInt64 = 10_000_000_000,
        resetVideoTimeoutNanoseconds: UInt64 = 2_000_000_000,
        visualSampler: AndroidScrcpyVisualSampler? = nil,
        liveGeometryResolver: AndroidScrcpyLiveGeometryResolver? = nil,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        tunnelFactory: @escaping AndroidScrcpyTunnelFactory = { serial, socketName in
            ADBAndroidScrcpyTunnel(serial: serial, socketName: socketName)
        },
        processFactory: @escaping AndroidScrcpyProcessFactory = {
            try await AndroidScrcpyProcessLease.start(configuration: $0)
        },
        geometryResolver: @escaping AndroidScrcpyGeometryResolver = {
            try AndroidScrcpyScreenStreamSource.encodedGeometry(from: $0, declared: $1)
        }
    ) {
        self.adbPath = adbPath
        self.serial = serial
        self.sessionID = sessionID
        self.artifactProvider = artifactProvider
        self.maximumSize = maximumSize
        self.maximumFramesPerSecond = maximumFramesPerSecond
        self.videoBitRate = videoBitRate
        self.startupTimeoutNanoseconds = startupTimeoutNanoseconds
        self.visualSampler = visualSampler
        self.clock = clock
        resources = AndroidScrcpySourceResources(
            clock: clock,
            resetVideoTimeoutNanoseconds: resetVideoTimeoutNanoseconds
        )
        self.tunnelFactory = tunnelFactory
        self.processFactory = processFactory
        self.geometryResolver = geometryResolver
        self.liveGeometryResolver = liveGeometryResolver
    }

    func start(
        declaredGeometry: ScreenGeometry,
        onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) throws {
        let callbacks = AndroidScrcpySourceCallbackQueue(
            onEvent: onEvent,
            onTerminal: onTerminal
        )
        try state.withLock { state in
            guard state.phase == .idle else {
                throw TrailError(
                    code: .claimConflict,
                    message: "The Android scrcpy stream source may only be started once."
                )
            }
            state.phase = .running
            state.declaredGeometry = declaredGeometry
            state.callbacks = callbacks
        }

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.run()
        }
        let keepTask = state.withLock { state -> Bool in
            guard state.phase == .running else { return false }
            state.task = task
            return true
        }
        if !keepTask { task.cancel() }
    }

    func requestKeyframe() {
        let satisfiedByInitialSync = state.withLock { state in
            state.phase == .running && !state.mediaSynchronized
        }
        Task { [resources] in
            await resources.requestResetVideo(satisfiedByInitialSync: satisfiedByInitialSync)
        }
    }

    func requestVisualSample() {
        guard let visualSampler else {
            Task {
                await fail(TrailError(
                    code: .capabilityUnavailable,
                    message: "The Android stream has no decoded visual sampler."
                ))
            }
            return
        }

        let geometry = state.withLock { state -> VisualGeometryContext? in
            guard state.phase == .running else { return nil }
            guard !state.visualSampleInFlight else {
                state.visualSamplePending = true
                return nil
            }
            guard let captureGeometry = state.captureGeometry,
                  let videoGeometry = state.videoGeometry
            else {
                state.visualSamplePending = true
                return nil
            }
            state.visualSampleInFlight = true
            state.visualSamplePending = false
            return VisualGeometryContext(capture: captureGeometry, emitted: videoGeometry)
        }
        guard let geometry else { return }
        startVisualSample(using: visualSampler, geometry: geometry)
    }

    private func startVisualSample(
        using visualSampler: @escaping AndroidScrcpyVisualSampler,
        geometry: VisualGeometryContext
    ) {
        state.withLock { state in
            guard state.phase == .running, state.visualSampleInFlight else { return }
            state.visualSampleGeneration &+= 1
            let generation = state.visualSampleGeneration
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runVisualSample(
                    using: visualSampler,
                    geometry: geometry,
                    generation: generation
                )
            }
            state.visualSampleTask = task
        }
    }

    private func runVisualSample(
        using visualSampler: @escaping AndroidScrcpyVisualSampler,
        geometry: VisualGeometryContext,
        generation: UInt64
    ) async {
        do {
            let sample = try await visualSampler(geometry.capture)
            try Task.checkCancellation()
            await emit(.visual(AndroidScreenStreamVisualFrame(
                capturedAtMonotonicNanoseconds: sample.capturedAtMonotonicNanoseconds,
                geometry: geometry.emitted,
                luma: sample.luma
            )))
            if let next = completeVisualSample(generation: generation, allowPending: true) {
                startVisualSample(using: visualSampler, geometry: next)
            }
        } catch is CancellationError {
            _ = completeVisualSample(generation: generation, allowPending: false)
        } catch {
            _ = completeVisualSample(generation: generation, allowPending: false)
            await fail(Self.mapError(
                error,
                message: "The Android visual sampler failed."
            ))
        }
    }

    private func completeVisualSample(
        generation: UInt64,
        allowPending: Bool
    ) -> VisualGeometryContext? {
        state.withLock { state -> VisualGeometryContext? in
            guard state.visualSampleGeneration == generation else { return nil }
            state.visualSampleTask = nil
            state.visualSampleInFlight = false
            guard allowPending, state.phase == .running, state.visualSamplePending,
                  let capture = state.captureGeometry,
                  let emitted = state.videoGeometry
            else {
                if !allowPending { state.visualSamplePending = false }
                return nil
            }
            state.visualSamplePending = false
            state.visualSampleInFlight = true
            return VisualGeometryContext(capture: capture, emitted: emitted)
        }
    }

    /// Polls (20 ms) until the control socket is connected and the first session packet told the
    /// video size, bounded by the producer's startup deadline: it runs once per producer start.
    func controlTarget() async throws -> AndroidStreamControlTarget {
        let deadline = Self.startupDeadline(
            now: clock.now(),
            timeoutNanoseconds: startupTimeoutNanoseconds
        )
        while true {
            try Task.checkCancellation()
            let snapshot = state.withLock { state in
                (state.phase, state.videoGeometry?.pixelSize)
            }
            guard snapshot.0 != .stopped else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android scrcpy producer stopped before its control channel was ready.",
                    retryable: true,
                    details: [.init(key: "operation", value: "android-scrcpy-control")]
                )
            }
            if let videoPixelSize = snapshot.1, let channel = await resources.controlChannel() {
                let resources = resources
                return AndroidStreamControlTarget(
                    videoPixelSize: videoPixelSize,
                    channel: channel,
                    send: { messages in try await resources.writeControl(messages) }
                )
            }
            let now = clock.now()
            guard now < deadline else {
                throw Self.startupTimeout(label: "control_channel")
            }
            try await clock.sleep(untilMonotonicNanoseconds: min(deadline, now &+ 20_000_000))
        }
    }

    func stop() async -> SessionTeardownReport {
        let context = state.withLock { state -> (
            Task<Void, Never>?, Task<Void, Never>?, AndroidScrcpySourceCallbackQueue?
        ) in
            guard state.phase != .stopped else {
                return (state.task, state.visualSampleTask, state.callbacks)
            }
            state.phase = .stopped
            let task = state.task
            state.task = nil
            let callbacks = state.callbacks
            state.callbacks = nil
            let visualTask = state.visualSampleTask
            return (task, visualTask, callbacks)
        }
        context.0?.cancel()
        context.1?.cancel()
        await context.2?.stop()
        _ = await resources.shutdown()
        await context.0?.value
        await context.1?.value
        // A cancelled factory may still install and close its result. Check the tracker
        // before reading the failures, so a late close cannot fall between the two reads.
        let pending = startupTasks.outstandingCount > 0
        let report = await resources.finalReport()
        return pending ? Self.pendingStartupReport(report) : report
    }

    func recoverAbsence(guestSerial: String?) async -> SessionTeardownReport {
        let report = await stop()
        // Recovery caches a successful audit. It must see every acquired resource.
        guard startupTasks.outstandingCount == 0 else { return report }
        return await resources.recoverAbsence(guestSerial: guestSerial)
    }

    private func run() async {
        do {
            let deadline = Self.startupDeadline(
                now: clock.now(),
                timeoutNanoseconds: startupTimeoutNanoseconds
            )
            let artifact = try await startupOperation(
                label: "artifact",
                deadline: deadline,
                operation: artifactProvider,
                cleanupLateValue: { _ in }
            )
            try Task.checkCancellation()

            let configuration = try AndroidScrcpyLaunchConfiguration(
                adbPath: adbPath,
                serial: serial,
                serverArtifactURL: artifact.fileURL,
                sessionID: sessionID,
                maximumSize: maximumSize,
                maximumFramesPerSecond: maximumFramesPerSecond,
                videoBitRate: videoBitRate
            )
            let process = try await startupOperation(
                label: "process",
                deadline: deadline,
                operation: { try await self.processFactory(configuration) },
                cleanupLateValue: { await self.resources.install(process: $0) }
            )
            await resources.install(process: process)
            try Task.checkCancellation()
            let serial = serial
            let tunnel = try await startupOperation(
                label: "tunnel",
                deadline: deadline,
                operation: { try await self.tunnelFactory(serial, configuration.socketName) },
                cleanupLateValue: { await self.resources.install(tunnel: $0) }
            )
            await resources.install(tunnel: tunnel)
            try Task.checkCancellation()
            let processExit = Task<AndroidCommandResult, any Error> {
                try await process.waitForExit()
            }

            let video = try await startupOperation(
                label: "video_socket",
                deadline: deadline,
                processExit: processExit,
                operation: { try await tunnel.connect() },
                cleanupLateValue: { await self.resources.install(video: $0) }
            )
            await resources.install(video: video)
            try Task.checkCancellation()
            let control = try await startupOperation(
                label: "control_socket",
                deadline: deadline,
                processExit: processExit,
                operation: { try await tunnel.connect() },
                cleanupLateValue: { await self.resources.install(control: $0) }
            )
            await resources.install(control: control)
            try Task.checkCancellation()

            try await supervise(video: video, processExit: processExit)
        } catch is CancellationError {
            Self.debugLog("scrcpy producer cancelled")
            _ = await resources.shutdown()
        } catch {
            Self.debugLog("scrcpy producer failed: \(error)")
            await resources.recordSetupFailure(error)
            _ = await resources.shutdown()
            await fail(Self.mapError(
                error,
                message: "The Android scrcpy stream producer terminated."
            ))
        }
    }

    private func supervise(
        video: any AndroidScrcpyStreamSocket,
        processExit: Task<AndroidCommandResult, any Error>
    ) async throws {
        // Frame-silence watchdog (K2). scrcpy sends nothing for a still screen either, so the read
        // has no short timeout: after a long silence the probe is a keyframe request (RESET_VIDEO,
        // answered by any packet even on a still screen); no packet in time ends the producer with
        // a retryable error and the client reconnects.
        let watchdog = ScreenStreamWatchdog(
            timing: .androidScrcpy,
            clock: clock,
            probe: { [weak self] in
                self?.requestKeyframe()
                return nil
            },
            restart: { [weak self] reason in
                guard let self else { return }
                Self.debugLog("scrcpy stream restart reason=\(reason.trailLogText)")
                Task {
                    await self.fail(TrailError(
                        code: .hostTransportUnavailable,
                        message: "The Android scrcpy video stream stalled.",
                        retryable: true,
                        details: [.init(key: "cause", value: reason.trailLogText)]
                    ))
                }
            }
        )
        watchdog.start()
        defer { watchdog.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.readVideo(from: video, watchdog: watchdog)
            }
            group.addTask {
                let result = try await processExit.value
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android scrcpy process exited: \(String(describing: result.termination)).",
                    retryable: true
                )
            }
            group.addTask { [resources] in
                guard let failure = await resources.nextControlFailure() else {
                    throw CancellationError()
                }
                throw failure
            }

            do {
                _ = try await group.next()
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android scrcpy video socket reached EOF.",
                    retryable: true
                )
            } catch {
                _ = await resources.shutdown()
                group.cancelAll()
                throw error
            }
        }
    }

    private func readVideo(
        from socket: any AndroidScrcpyStreamSocket,
        watchdog: ScreenStreamWatchdog
    ) async throws {
        var parser = try AndroidScrcpyParser()
        var geometry: ScreenGeometry?
        while !Task.isCancelled {
            let bytes = try await socket.read(maximumBytes: 64 * 1_024)
            guard !bytes.isEmpty else { return }
            for event in try parser.feed(bytes) {
                switch event {
                case .metadata:
                    continue
                case let .session(session):
                    Self.debugLog("scrcpy session \(session.pixelWidth)x\(session.pixelHeight)")
                    guard let openedWith = state.withLock({ $0.declaredGeometry }) else {
                        throw TrailError(
                            code: .protocolMismatch,
                            message: "scrcpy started without declared Runner geometry."
                        )
                    }
                    let declared = try await currentDeclaredGeometry(openedWith, session: session)
                    geometry = try geometryResolver(session, declared)
                    let videoGeometry = geometry
                    let captureGeometry = try Self.captureGeometry(
                        for: session,
                        declared: declared
                    )
                    let shouldSample = state.withLock { state -> Bool in
                        state.videoGeometry = videoGeometry
                        state.captureGeometry = captureGeometry
                        guard state.visualSamplePending, !state.visualSampleInFlight else {
                            return false
                        }
                        state.visualSamplePending = false
                        state.visualSampleInFlight = true
                        return true
                    }
                    if shouldSample, let visualSampler {
                        guard let videoGeometry else {
                            throw TrailError(
                                code: .protocolMismatch,
                                message: "scrcpy accepted capture geometry without video geometry."
                            )
                        }
                        startVisualSample(
                            using: visualSampler,
                            geometry: VisualGeometryContext(
                                capture: captureGeometry,
                                emitted: videoGeometry
                            )
                        )
                    }
                case let .video(packet):
                    watchdog.noteFrame(.liveness)
                    guard let geometry else {
                        throw TrailError(
                            code: .protocolMismatch,
                            message: "scrcpy emitted video before session geometry."
                        )
                    }
                    let avccPayload = try h264Converter.convert(
                        kind: packet.kind,
                        payload: packet.payload
                    )
                    // Startup forensics: config/keyframe hand-off only, never deltas.
                    let traced = packet.kind != .delta
                    if traced { Self.debugLog("scrcpy emit \(packet.kind) \(packet.payload.count)B begin") }
                    defer { if traced { Self.debugLog("scrcpy emit \(packet.kind) end") } }
                    await emit(.packet(AndroidScreenStreamPacket(
                        kind: packet.kind,
                        format: .avcc,
                        capturedAtMonotonicNanoseconds: clock.now(),
                        geometry: geometry,
                        payload: avccPayload
                    )))
                    // The startup config+IDR is itself the first synchronization point. A pending
                    // RESET_VIDEO may be serialized only after the IDR was admitted; its socket
                    // write runs independently so control backpressure can never stall ingestion.
                    if packet.kind == .keyframe {
                        let firstSynchronizationPoint = state.withLock { state -> Bool in
                            guard !state.mediaSynchronized else { return false }
                            state.mediaSynchronized = true
                            return true
                        }
                        Self.debugLog("scrcpy mark media synchronized begin first=\(firstSynchronizationPoint)")
                        await resources.markMediaSynchronized(
                            satisfyingPendingRequest: firstSynchronizationPoint
                        )
                        Self.debugLog("scrcpy mark media synchronized end")
                    }
                }
            }
        }
        throw CancellationError()
    }

    private func startupOperation<Value: Sendable>(
        label: String,
        deadline: UInt64,
        processExit: Task<AndroidCommandResult, any Error>? = nil,
        operation: @escaping @Sendable () async throws -> Value,
        cleanupLateValue: @escaping @Sendable (Value) async -> Void
    ) async throws -> Value {
        Self.debugLog("scrcpy startup \(label) begin")
        defer { Self.debugLog("scrcpy startup \(label) settled") }
        let gate = AndroidScrcpyStartupRaceGate<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                let operationID = UUID()
                let operationTask = Task<Void, Never> {
                    defer { self.startupTasks.complete(operationID) }
                    do {
                        let value = try await operation()
                        if !gate.resolve(.success(value)) {
                            await cleanupLateValue(value)
                        }
                    } catch {
                        _ = gate.resolve(.failure(error))
                    }
                }
                startupTasks.register(operationTask, id: operationID)
                gate.add(operationTask)

                let timeoutTask = Task<Void, Never> {
                    do {
                        try await self.clock.sleep(untilMonotonicNanoseconds: deadline)
                        let won = gate.resolve(.failure(Self.startupTimeout(label: label)))
                        if won { _ = await self.resources.shutdown() }
                    } catch is CancellationError {
                        return
                    } catch {
                        _ = gate.resolve(.failure(Self.mapError(
                            error,
                            message: "The Android scrcpy startup clock failed."
                        )))
                    }
                }
                gate.add(timeoutTask)

                if let processExit {
                    let processTask = Task<Void, Never> {
                        do {
                            let result = try await processExit.value
                            let won = gate.resolve(.failure(TrailError(
                                code: .hostTransportUnavailable,
                                message: "The Android scrcpy process exited before \(label) connected: \(String(describing: result.termination)).",
                                retryable: true
                            )))
                            if won { _ = await self.resources.shutdown() }
                        } catch is CancellationError {
                            return
                        } catch {
                            let won = gate.resolve(.failure(Self.mapError(
                                error,
                                message: "The Android scrcpy process failed before \(label) connected."
                            )))
                            if won { _ = await self.resources.shutdown() }
                        }
                    }
                    gate.add(processTask)
                }
            }
        } onCancel: {
            _ = gate.resolve(.failure(CancellationError()))
        }
    }

    private func emit(_ event: AndroidScreenStreamSourceEvent) async {
        let callbacks = state.withLock { state -> AndroidScrcpySourceCallbackQueue? in
            guard state.phase == .running else { return nil }
            return state.callbacks
        }
        await callbacks?.emit(event)
    }

    private func fail(_ error: TrailError) async {
        let terminal = state.withLock { state -> (
            AndroidScrcpySourceCallbackQueue?, Task<Void, Never>?, Task<Void, Never>?
        )? in
            guard state.phase == .running else { return nil }
            state.phase = .stopped
            let terminal = state.callbacks
            state.callbacks = nil
            let task = state.task
            state.task = nil
            return (terminal, task, state.visualSampleTask)
        }
        guard let terminal else { return }
        terminal.1?.cancel()
        terminal.2?.cancel()
        _ = await resources.shutdown()
        await terminal.0?.finish(error)
    }

    /// The geometry the encoded size is derived from. The one the stream opened with goes stale
    /// when a foldable folds (other panel, size, density, display), so a live resolver is asked
    /// again for every session packet; one that reads the guest mid-switch contradicts the packet
    /// and is read once more. When it cannot agree, the opened geometry stands (logged): the
    /// mirror keeps its previous behaviour instead of ending on a transient read.
    private func currentDeclaredGeometry(
        _ openedWith: ScreenGeometry,
        session: AndroidScrcpySessionGeometry
    ) async throws -> ScreenGeometry {
        guard let liveGeometryResolver else { return openedWith }
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            do {
                let live = try await liveGeometryResolver()
                guard Self.sameShape(live, session) else {
                    Self.debugLog(
                        "scrcpy live geometry disagrees with session attempt=\(attempt) "
                            + "live=\(live.pixelSize.map { "\($0.width)x\($0.height)" } ?? "none") "
                            + "session=\(session.pixelWidth)x\(session.pixelHeight)"
                    )
                    continue
                }
                state.withLock { $0.declaredGeometry = live }
                return live
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.debugLog(
                    "scrcpy live geometry unresolved attempt=\(attempt) cause=\(String(describing: error))"
                )
            }
        }
        return openedWith
    }

    private static func sameShape(_ live: ScreenGeometry, _ session: AndroidScrcpySessionGeometry) -> Bool {
        AndroidStreamGeometry.sameShape(live, width: session.pixelWidth, height: session.pixelHeight)
    }

    private static func encodedGeometry(
        from session: AndroidScrcpySessionGeometry,
        declared: ScreenGeometry
    ) throws -> ScreenGeometry {
        try AndroidStreamGeometry.encoded(width: session.pixelWidth, height: session.pixelHeight, declared: declared)
    }

    private static func captureGeometry(
        for session: AndroidScrcpySessionGeometry,
        declared: ScreenGeometry
    ) throws -> ScreenGeometry {
        guard session.orientation != .unknown,
              declared.orientation != .unknown,
              session.orientation != declared.orientation
        else { return declared }
        let viewport = declared.viewportInScreenPoints
        let pixelSize: ScreenPixelSize?
        if let declaredPixels = declared.pixelSize {
            pixelSize = try ScreenPixelSize(
                width: declaredPixels.height,
                height: declaredPixels.width
            )
        } else {
            pixelSize = nil
        }
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: viewport.x,
                y: viewport.y,
                width: viewport.height,
                height: viewport.width
            ),
            pixelSize: pixelSize,
            scale: declared.scale,
            devicePhysicalOrientation: declared.devicePhysicalOrientation,
            cornerRadii: declared.cornerRadii
        )
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }

    private static func mapError(_ error: any Error, message: String) -> TrailError {
        if let error = error as? TrailError { return error }
        if error is AndroidScrcpyProtocolError || error is AndroidH264AnnexBConversionError {
            return TrailError(code: .protocolMismatch, message: message)
        }
        return TrailError(code: .hostTransportUnavailable, message: message, retryable: true)
    }

    private static func startupDeadline(now: UInt64, timeoutNanoseconds: UInt64) -> UInt64 {
        let (deadline, overflow) = now.addingReportingOverflow(timeoutNanoseconds)
        return overflow ? UInt64.max : deadline
    }

    private static func startupTimeout(label: String) -> TrailError {
        TrailError(
            code: .timeout,
            message: "The Android scrcpy startup deadline expired while waiting for \(label).",
            retryable: true,
            details: [
                .init(key: "operation", value: "android-scrcpy-startup"),
                .init(key: "stage", value: label),
            ]
        )
    }

    private static func pendingStartupReport(_ base: SessionTeardownReport) -> SessionTeardownReport {
        SessionTeardownReport(
            resourceAbsenceProven: false,
            failures: base.failures + [
                CleanupFailure(
                    resource: "android-scrcpy-startup-operation",
                    code: .hostTransportUnavailable,
                    message: "A cancelled scrcpy startup operation has not completed cleanup."
                ),
            ]
        )
    }
}

private final class AndroidScrcpyStartupTaskTracker: Sendable {
    private struct State {
        var tasks: [UUID: Task<Void, Never>] = [:]
        var completedBeforeRegistration: Set<UUID> = []
    }
    private let state = Mutex(State())

    var outstandingCount: Int { state.withLock { $0.tasks.count } }

    func register(_ task: Task<Void, Never>, id: UUID) {
        state.withLock { state in
            if state.completedBeforeRegistration.remove(id) == nil {
                state.tasks[id] = task
            }
        }
    }

    func complete(_ id: UUID) {
        state.withLock { state in
            if state.tasks.removeValue(forKey: id) == nil {
                state.completedBeforeRegistration.insert(id)
            }
        }
    }
}

private final class AndroidScrcpyStartupRaceGate<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var tasks: [Task<Void, Never>] = []
        var resolved = false
    }

    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let cancel = state.withLock { state -> Bool in
            guard !state.resolved else { return true }
            state.continuation = continuation
            return false
        }
        if cancel { continuation.resume(throwing: CancellationError()) }
    }

    func add(_ task: Task<Void, Never>) {
        let cancel = state.withLock { state -> Bool in
            guard !state.resolved else { return true }
            state.tasks.append(task)
            return false
        }
        if cancel { task.cancel() }
    }

    @discardableResult
    func resolve(_ result: Result<Value, any Error>) -> Bool {
        let resolution = state.withLock { state -> (
            CheckedContinuation<Value, any Error>?, [Task<Void, Never>]
        )? in
            guard !state.resolved else { return nil }
            state.resolved = true
            let continuation = state.continuation
            state.continuation = nil
            let tasks = state.tasks
            state.tasks.removeAll()
            return (continuation, tasks)
        }
        guard let resolution else { return false }
        for task in resolution.1 { task.cancel() }
        resolution.0?.resume(with: result)
        return true
    }
}

/// The sole callback executor for one source lifetime. Video parsing, visual capture, and terminal
/// paths all await this actor, so consumer callbacks never overlap and no event follows terminal.
private actor AndroidScrcpySourceCallbackQueue {
    private var onEvent: (@Sendable (AndroidScreenStreamSourceEvent) -> Void)?
    private var onTerminal: (@Sendable (TrailError) -> Void)?
    private var stopped = false

    init(
        onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) {
        self.onEvent = onEvent
        self.onTerminal = onTerminal
    }

    func emit(_ event: AndroidScreenStreamSourceEvent) {
        guard !stopped else { return }
        onEvent?(event)
    }

    func finish(_ error: TrailError) {
        guard !stopped else { return }
        stopped = true
        let callback = onTerminal
        onEvent = nil
        onTerminal = nil
        callback?(error)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        onEvent = nil
        onTerminal = nil
    }
}

private actor AndroidScrcpySourceResources {
    private enum ResetVideoWriteOutcome: Sendable {
        case written
        case timedOut
    }

    private var tunnel: (any AndroidScrcpyTunnel)?
    private var video: (any AndroidScrcpyStreamSocket)?
    private var control: (any AndroidScrcpyStreamSocket)?
    /// Identity of `control`, unique in the process.
    private var controlChannelID: UInt64 = 0
    private static let channelCounter = Mutex<UInt64>(0)
    private var process: (any AndroidScrcpyProcessLeasing)?
    private var mediaSynchronized = false
    private var resetVideoPending = false
    private var resetVideoTask: Task<Void, Never>?
    private var controlFailure: TrailError?
    private var controlFailureWaiter: CheckedContinuation<TrailError?, Never>?
    private var stopped = false
    private var setupFailures: [CleanupFailure] = []
    private var lateFailures: [CleanupFailure] = []
    private var shutdownTask: Task<SessionTeardownReport, Never>?
    private var recoveryTunnel: (any AndroidScrcpyTunnel)?
    private var recoveryVideo: (any AndroidScrcpyStreamSocket)?
    private var recoveryControl: (any AndroidScrcpyStreamSocket)?
    private var recoveryProcess: (any AndroidScrcpyProcessLeasing)?
    private var recoveryTask: Task<SessionTeardownReport, Never>?
    private var provenRecovery: SessionTeardownReport?
    private let clock: any RuntimeClock
    private let resetVideoTimeoutNanoseconds: UInt64

    init(clock: any RuntimeClock, resetVideoTimeoutNanoseconds: UInt64) {
        self.clock = clock
        self.resetVideoTimeoutNanoseconds = max(1, resetVideoTimeoutNanoseconds)
    }

    func install(tunnel: any AndroidScrcpyTunnel) async {
        recoveryTunnel = tunnel
        guard !stopped else {
            if !(await tunnel.close()) {
                lateFailures.append(Self.closeFailure(resource: "android-scrcpy-tunnel"))
            }
            return
        }
        self.tunnel = tunnel
    }

    func install(video: any AndroidScrcpyStreamSocket) async {
        recoveryVideo = video
        guard !stopped else {
            if !(await video.close()) {
                lateFailures.append(Self.closeFailure(resource: "android-scrcpy-video-socket"))
            }
            return
        }
        self.video = video
    }

    func install(control: any AndroidScrcpyStreamSocket) async {
        recoveryControl = control
        guard !stopped else {
            if !(await control.close()) {
                lateFailures.append(Self.closeFailure(resource: "android-scrcpy-control-socket"))
            }
            return
        }
        self.control = control
        controlChannelID = Self.channelCounter.withLock { counter in
            counter &+= 1
            return counter
        }
        startResetVideoIfNeeded()
    }

    func install(process: any AndroidScrcpyProcessLeasing) async {
        recoveryProcess = process
        guard !stopped else {
            lateFailures += Self.failures(from: await process.stop())
            return
        }
        self.process = process
    }

    func recordSetupFailure(_ error: any Error) {
        guard case let AndroidScrcpyProcessError.startRolledBack(_, cleanupIssues) = error,
              !cleanupIssues.isEmpty
        else { return }
        setupFailures += cleanupIssues.map {
            CleanupFailure(
                resource: "android-scrcpy-\($0.operation)",
                code: .hostTransportUnavailable,
                message: $0.cause.isEmpty ? "scrcpy startup rollback was not proven." : $0.cause
            )
        }
    }

    func hasControl() -> Bool {
        !stopped && controlFailure == nil && control != nil
    }

    /// The live control connection's identity; nil while there is none.
    func controlChannel() -> UInt64? {
        hasControl() ? controlChannelID : nil
    }

    /// Writes input messages in order. A write that fails or times out breaks the control
    /// channel the same way a failed RESET_VIDEO does: the producer terminates.
    func writeControl(_ messages: [Data]) async throws {
        guard !stopped, controlFailure == nil, let control else {
            throw controlFailure ?? TrailError(
                code: .hostTransportUnavailable,
                message: "The Android scrcpy control channel is closed.",
                retryable: true,
                details: [.init(key: "operation", value: "android-scrcpy-control")]
            )
        }
        for message in messages {
            do {
                try await Self.writeControlMessage(
                    message,
                    label: "input",
                    to: control,
                    clock: clock,
                    timeoutNanoseconds: resetVideoTimeoutNanoseconds
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let failure = Self.controlWriteError(error)
                recordControlFailure(failure)
                throw failure
            }
        }
    }

    private func recordControlFailure(_ failure: TrailError) {
        guard !stopped, controlFailure == nil else { return }
        controlFailure = failure
        resetVideoPending = false
        let waiter = controlFailureWaiter
        controlFailureWaiter = nil
        waiter?.resume(returning: failure)
    }

    func requestResetVideo(satisfiedByInitialSync: Bool) {
        guard !stopped, controlFailure == nil else { return }
        if satisfiedByInitialSync {
            guard !mediaSynchronized else { return }
            resetVideoPending = true
            return
        }
        resetVideoPending = true
        startResetVideoIfNeeded()
    }

    func markMediaSynchronized(satisfyingPendingRequest: Bool) {
        guard !stopped else { return }
        mediaSynchronized = true
        if satisfyingPendingRequest {
            // scrcpy's startup IDR already satisfies the subscriber that opened the source.
            resetVideoPending = false
        }
        startResetVideoIfNeeded()
    }

    func nextControlFailure() async -> TrailError? {
        if let controlFailure { return controlFailure }
        if stopped { return nil }
        return await withCheckedContinuation { continuation in
            if let controlFailure {
                continuation.resume(returning: controlFailure)
            } else if stopped {
                continuation.resume(returning: nil)
            } else {
                precondition(
                    controlFailureWaiter == nil,
                    "Only one scrcpy control failure waiter is allowed."
                )
                controlFailureWaiter = continuation
            }
        }
    }

    private func startResetVideoIfNeeded() {
        guard !stopped, controlFailure == nil, mediaSynchronized,
              resetVideoPending, resetVideoTask == nil, let control
        else { return }
        resetVideoPending = false
        let clock = self.clock
        let timeout = resetVideoTimeoutNanoseconds
        resetVideoTask = Task { [weak self] in
            let result: Result<Void, any Error>
            do {
                try await Self.writeControlMessage(
                    AndroidScrcpyProtocol.resetVideoControlMessage,
                    label: "RESET_VIDEO",
                    to: control,
                    clock: clock,
                    timeoutNanoseconds: timeout
                )
                result = .success(())
            } catch {
                result = .failure(error)
            }
            await self?.completeResetVideo(result)
        }
    }

    private func completeResetVideo(_ result: Result<Void, any Error>) {
        resetVideoTask = nil
        guard !stopped else { return }
        switch result {
        case .success:
            startResetVideoIfNeeded()
        case let .failure(error):
            recordControlFailure(Self.controlWriteError(error))
        }
    }

    private static func writeControlMessage(
        _ message: Data,
        label: String,
        to control: any AndroidScrcpyStreamSocket,
        clock: any RuntimeClock,
        timeoutNanoseconds: UInt64
    ) async throws {
        let now = clock.now()
        let (candidate, overflow) = now.addingReportingOverflow(timeoutNanoseconds)
        let deadline = overflow ? UInt64.max : candidate
        try await withThrowingTaskGroup(of: ResetVideoWriteOutcome.self) { group in
            group.addTask {
                try await control.write(message)
                return .written
            }
            group.addTask {
                try await clock.sleep(untilMonotonicNanoseconds: deadline)
                return .timedOut
            }

            do {
                guard let outcome = try await group.next() else { throw CancellationError() }
                switch outcome {
                case .written:
                    group.cancelAll()
                case .timedOut:
                    group.cancelAll()
                    if !(await control.close()) {
                        debugLog("scrcpy \(label) timeout could not prove control socket closure")
                    }
                    do {
                        while let _ = try await group.next() {}
                    } catch is CancellationError {
                        // The cancelled timeout sibling is the expected drain result.
                    } catch {
                        debugLog(
                            "scrcpy \(label) timeout drain failed; causeType=\(String(reflecting: type(of: error)))"
                        )
                    }
                    throw TrailError(
                        code: .timeout,
                        message: "The Android scrcpy control socket timed out writing \(label).",
                        retryable: true,
                        details: [
                            .init(
                                key: "operation",
                                value: label == "RESET_VIDEO"
                                    ? "android-scrcpy-reset-video" : "android-scrcpy-control"
                            ),
                        ]
                    )
                }
            } catch is CancellationError {
                group.cancelAll()
                if !(await control.close()) {
                    debugLog("cancelled scrcpy \(label) could not prove control socket closure")
                }
                throw CancellationError()
            }
        }
    }

    private static func controlWriteError(_ error: any Error) -> TrailError {
        if let error = error as? TrailError { return error }
        return TrailError(
            code: .hostTransportUnavailable,
            message: "The Android scrcpy control socket rejected a control message.",
            retryable: true
        )
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }

    func shutdown() async -> SessionTeardownReport {
        if let shutdownTask { return await shutdownTask.value }
        stopped = true
        resetVideoPending = false
        let resetVideoTask = self.resetVideoTask
        self.resetVideoTask = nil
        resetVideoTask?.cancel()
        let controlFailureWaiter = self.controlFailureWaiter
        self.controlFailureWaiter = nil
        controlFailureWaiter?.resume(returning: nil)
        let tunnel = self.tunnel
        let video = self.video
        let control = self.control
        let process = self.process
        let setupFailures = self.setupFailures
        self.tunnel = nil
        self.video = nil
        self.control = nil
        self.process = nil
        let task = Task<SessionTeardownReport, Never> {
            var failures = setupFailures
            if let video, !(await video.close()) {
                failures.append(Self.closeFailure(resource: "android-scrcpy-video-socket"))
            }
            if let control, !(await control.close()) {
                failures.append(Self.closeFailure(resource: "android-scrcpy-control-socket"))
            }
            await resetVideoTask?.value
            if let tunnel, !(await tunnel.close()) {
                failures.append(Self.closeFailure(resource: "android-scrcpy-tunnel"))
            }
            if let process {
                let report = await process.stop()
                failures += Self.failures(from: report)
            }
            return SessionTeardownReport(
                resourceAbsenceProven: failures.isEmpty,
                failures: failures
            )
        }
        shutdownTask = task
        return await task.value
    }

    func finalReport() async -> SessionTeardownReport {
        let base = await shutdown()
        return SessionTeardownReport(
            resourceAbsenceProven: base.resourceAbsenceProven && lateFailures.isEmpty,
            failures: base.failures + lateFailures
        )
    }

    func recoverAbsence(guestSerial: String?) async -> SessionTeardownReport {
        if let provenRecovery { return provenRecovery }
        if let recoveryTask { return await recoveryTask.value }
        let tunnel = recoveryTunnel
        let video = recoveryVideo
        let control = recoveryControl
        let process = recoveryProcess
        let task = Task<SessionTeardownReport, Never> {
            var failures: [CleanupFailure] = []
            if let video, !(await video.close()) {
                failures.append(Self.closeFailure(resource: "android-scrcpy-video-socket"))
            }
            if let control, !(await control.close()) {
                failures.append(Self.closeFailure(resource: "android-scrcpy-control-socket"))
            }
            if let tunnel, !(await tunnel.close()) {
                failures.append(Self.closeFailure(resource: "android-scrcpy-tunnel"))
            }
            if let process {
                failures += Self.failures(from: await process.recoverAbsence(guestSerial: guestSerial))
            }
            return SessionTeardownReport(
                resourceAbsenceProven: failures.isEmpty,
                failures: failures
            )
        }
        recoveryTask = task
        let report = await task.value
        recoveryTask = nil
        if report.resourceAbsenceProven { provenRecovery = report }
        return report
    }

    private static func failures(
        from report: AndroidScrcpyCleanupReport
    ) -> [CleanupFailure] {
        var failures: [CleanupFailure] = []
        if !report.processTerminated {
            failures.append(closeFailure(resource: "android-scrcpy-process"))
        }
        if !report.guestProcessAbsent {
            failures.append(closeFailure(resource: "android-scrcpy-guest-process"))
        }
        if !report.remoteArtifactAbsent {
            failures.append(closeFailure(resource: "android-scrcpy-remote-artifact"))
        }
        failures += report.issues.map {
            CleanupFailure(
                resource: "android-scrcpy-\($0.operation)",
                code: .hostTransportUnavailable,
                message: $0.cause.isEmpty ? "scrcpy cleanup was not proven." : $0.cause
            )
        }
        return failures
    }

    private static func closeFailure(resource: String) -> CleanupFailure {
        CleanupFailure(
            resource: resource,
            code: .hostTransportUnavailable,
            message: "The scrcpy resource could not be proven absent."
        )
    }
}

enum AndroidScrcpyNIOError: Error, Sendable {
    case tunnelClosed
    case tunnelRefused
    case connectionOverflow
    case socketClosed
    case inboundBufferExceeded
}

/// scrcpy's sockets opened on the device through the adb server's smart socket
/// (`host:transport:<serial>` then `localabstract:<socket>`), the way `adb forward` would but
/// without a port on the host: nothing another local process could connect to first.
///
/// The server (`tunnel_forward=true`) accepts in its order, video then control, and writes one
/// byte on the video socket once it accepted it. Until it listens, adb fails the open or closes
/// the stream before that byte, so the first socket is retried until the byte arrives, bounded
/// by the source's startup deadline (no signal tells the host the server is listening; scrcpy's
/// own client retries the same way).
final class ADBAndroidScrcpyTunnel: AndroidScrcpyTunnel, Sendable {
    static let retryIntervalNanoseconds: UInt64 = 100_000_000

    private struct State {
        var opened = 0
        var closed = false
    }

    private let serial: String
    private let socketName: String
    private let host: String
    private let port: Int
    private let clock: any RuntimeClock
    private let state = Mutex(State())

    init(
        serial: String,
        socketName: String,
        host: String = "127.0.0.1",
        port: Int = 5037,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.serial = serial
        self.socketName = socketName
        self.host = host
        self.port = port
        self.clock = clock
    }

    func connect() async throws -> any AndroidScrcpyStreamSocket {
        let isVideo = try state.withLock { state -> Bool in
            guard !state.closed else { throw AndroidScrcpyNIOError.tunnelClosed }
            return state.opened == 0
        }
        while true {
            try Task.checkCancellation()
            guard !state.withLock({ $0.closed }) else { throw AndroidScrcpyNIOError.tunnelClosed }
            do {
                let socket = try await open()
                do {
                    if isVideo {
                        guard try await Self.read(exactly: 1, from: socket).count == 1 else {
                            throw AndroidScrcpyNIOError.socketClosed
                        }
                    }
                } catch {
                    _ = await socket.close()
                    throw error
                }
                state.withLock { $0.opened += 1 }
                return socket
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.debugLog("scrcpy tunnel open retry video=\(isVideo) causeType=\(String(reflecting: type(of: error)))")
                let (deadline, overflow) = clock.now().addingReportingOverflow(Self.retryIntervalNanoseconds)
                try await clock.sleep(untilMonotonicNanoseconds: overflow ? UInt64.max : deadline)
            }
        }
    }

    func close() async -> Bool {
        state.withLock { $0.closed = true }
        return true
    }

    private func open() async throws -> any AndroidScrcpyStreamSocket {
        let socketInbox = NIOAndroidScrcpySocketInbox(
            maximumBufferedBytes: AndroidScrcpyParserLimits.production.maximumBufferedBytes
        )
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .channelOption(ChannelOptions.autoRead, value: false)
            .connectTimeout(.seconds(2))
            .channelInitializer { channel in
                channel.pipeline.addHandler(NIOAndroidScrcpyInboundHandler(inbox: socketInbox))
            }
            .connect(host: host, port: port)
            .get()
        let socket = NIOAndroidScrcpyStreamSocket(channel: channel, inbox: socketInbox)
        do {
            try await Self.request("host:transport:\(serial)", on: socket)
            try await Self.request("localabstract:\(socketName)", on: socket)
            return socket
        } catch {
            _ = await socket.close()
            throw error
        }
    }

    /// One smart-socket request: `OKAY`, or `FAIL` with a reason (logged, never thrown as text).
    private static func request(_ service: String, on socket: any AndroidScrcpyStreamSocket) async throws {
        try await socket.write(try ADBWire.encodeRequest(service))
        let status = try await read(exactly: 4, from: socket)
        guard status == Data("OKAY".utf8) else {
            if status == Data("FAIL".utf8),
               let lengthText = String(data: try await read(exactly: 4, from: socket), encoding: .ascii),
               let length = Int(lengthText, radix: 16), length <= 4_096 {
                let reason = String(decoding: try await read(exactly: length, from: socket), as: UTF8.self)
                debugLog("scrcpy tunnel adb refused service=\(service.hasPrefix("host:") ? "transport" : "socket") reason=\(reason)")
            }
            throw AndroidScrcpyNIOError.tunnelRefused
        }
    }

    private static func read(exactly count: Int, from socket: any AndroidScrcpyStreamSocket) async throws -> Data {
        var data = Data()
        while data.count < count {
            let chunk = try await socket.read(maximumBytes: count - data.count)
            guard !chunk.isEmpty else { throw AndroidScrcpyNIOError.socketClosed }
            data.append(chunk)
        }
        return data
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }
}

final class NIOAndroidScrcpySocketInbox: Sendable {
    private struct Waiter {
        let maximumBytes: Int
        let continuation: CheckedContinuation<Data, any Error>
    }

    private struct State {
        var buffered = Data()
        var waiter: Waiter?
        var terminalError: (any Error)?
        var finished = false
    }

    private let maximumBufferedBytes: Int
    private let state = Mutex(State())

    init(maximumBufferedBytes: Int) { self.maximumBufferedBytes = maximumBufferedBytes }

    func push(_ data: Data) -> Bool {
        let result = state.withLock { state -> (Waiter?, Data?, Bool) in
            guard !state.finished, !data.isEmpty else {
                return (nil, nil, !state.finished)
            }
            guard let waiter = state.waiter else {
                guard state.buffered.count <= maximumBufferedBytes
                    - min(data.count, maximumBufferedBytes + 1)
                else {
                    state.finished = true
                    state.terminalError = AndroidScrcpyNIOError.inboundBufferExceeded
                    return (nil, nil, false)
                }
                state.buffered.append(data)
                return (nil, nil, true)
            }
            state.waiter = nil
            let deliveredCount = min(waiter.maximumBytes, data.count)
            let delivered = Data(data.prefix(deliveredCount))
            let remainder = data.dropFirst(deliveredCount)
            guard remainder.count <= maximumBufferedBytes else {
                state.finished = true
                state.terminalError = AndroidScrcpyNIOError.inboundBufferExceeded
                return (waiter, nil, false)
            }
            state.buffered.append(contentsOf: remainder)
            return (waiter, delivered, true)
        }
        if let waiter = result.0 {
            if let delivered = result.1 {
                waiter.continuation.resume(returning: delivered)
            } else {
                waiter.continuation.resume(throwing: AndroidScrcpyNIOError.inboundBufferExceeded)
            }
        }
        return result.2
    }

    func read(
        maximumBytes: Int,
        requestNetworkRead: @escaping @Sendable () -> Void
    ) async throws -> Data {
        guard maximumBytes > 0 else { throw AndroidScrcpyNIOError.socketClosed }
        return try await withCheckedThrowingContinuation { continuation in
            let disposition = state.withLock { state -> Result<Data, any Error>? in
                if !state.buffered.isEmpty {
                    let count = min(maximumBytes, state.buffered.count)
                    let data = Data(state.buffered.prefix(count))
                    state.buffered.removeFirst(count)
                    return .success(data)
                }
                if let terminalError = state.terminalError { return .failure(terminalError) }
                if state.finished { return .success(Data()) }
                guard state.waiter == nil else {
                    return .failure(AndroidScrcpyNIOError.connectionOverflow)
                }
                state.waiter = Waiter(
                    maximumBytes: maximumBytes,
                    continuation: continuation
                )
                return nil
            }
            if let disposition {
                continuation.resume(with: disposition)
            } else {
                // The waiter is installed before NIO is asked for exactly one read. The next read
                // is requested only after the consumer has processed the previous bounded chunk.
                requestNetworkRead()
            }
        }
    }

    func finish(throwing error: (any Error)? = nil) {
        let waiter = state.withLock { state -> Waiter? in
            guard !state.finished else { return nil }
            state.finished = true
            state.terminalError = error
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        if let waiter {
            if let error {
                waiter.continuation.resume(throwing: error)
            } else {
                waiter.continuation.resume(returning: Data())
            }
        }
    }
}

final class NIOAndroidScrcpyStreamSocket: AndroidScrcpyStreamSocket, Sendable {
    private let channel: any Channel
    private let inbox: NIOAndroidScrcpySocketInbox
    private let closed = Mutex(false)

    init(channel: any Channel, inbox: NIOAndroidScrcpySocketInbox) {
        self.channel = channel
        self.inbox = inbox
    }

    func read(maximumBytes: Int) async throws -> Data {
        let channel = channel
        return try await inbox.read(maximumBytes: maximumBytes) {
            channel.read()
        }
    }

    func write(_ data: Data) async throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        try await channel.writeAndFlush(buffer).get()
    }

    func close() async -> Bool {
        let shouldClose = closed.withLock { value -> Bool in
            guard !value else { return false }
            value = true
            return true
        }
        guard shouldClose else { return true }
        inbox.finish()
        do {
            try await channel.close().get()
            return true
        } catch ChannelError.alreadyClosed {
            return true
        } catch {
            Self.debugLog(
                "scrcpy socket close failed; causeType=\(String(reflecting: type(of: error)))"
            )
            closed.withLock { $0 = false }
            return false
        }
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }
}

/// Handler fields are touched only by the owning NIO event loop. This established NIO bridge can become
/// a first-class Sendable handler when the API exposes one.
final class NIOAndroidScrcpyInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let inbox: NIOAndroidScrcpySocketInbox

    init(inbox: NIOAndroidScrcpySocketInbox) { self.inbox = inbox }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
        if !inbox.push(Data(bytes)) { context.close(promise: nil) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        inbox.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: any Error) {
        inbox.finish(throwing: AndroidScrcpyNIOError.socketClosed)
        context.close(promise: nil)
    }
}
