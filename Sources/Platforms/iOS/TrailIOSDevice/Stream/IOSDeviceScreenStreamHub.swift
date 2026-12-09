import Foundation
import TrailIOSShared
import Synchronization
import TrailLogging
import TrailMedia
import TrailRuntime

// TODO(physical-device): extract with the Android hub (AndroidScreenStreamHub). This is a copy-adapt:
// the producer is one device stream opened lazily and closed with the last subscriber, instead of a warm
// source that lives as long as the Session.

/// Owns the one HEVC screen stream of a physical iPhone's Session connection and isolates each consumer
/// behind a bounded mailbox.
///
/// The device stream is opened on the first subscriber and closed (a confirmed stop on the device) when
/// the last one cancels: any media session holds the iPhone microphone, so the stream lives only while
/// the mirror is visible. Opening goes through admission (`IOSDeviceMirrorAdmission`). Every
/// (re)open is a new epoch. Open and close are serialized, so a subscriber arriving while the stream
/// closes waits for it and then opens a new one.
///
/// Another client may take the screen (the iPhone sends the video only to its newest media session): our
/// stream goes silent, the library reports a stall, and the hub reads the media server. When another
/// client's stream runs there, the hub stops ours (freeing the microphone) and ends its subscribers with
/// `media_session_taken`, which does not reopen on its own; opening again takes the screen back.
final class IOSDeviceScreenStreamHub: Sendable {
    typealias Configure = @Sendable (Data, Data, Data, IOSDevicePixelSize?) throws -> IOSDeviceHEVCConfiguration
    typealias CMIOStreamOpener = @Sendable (@escaping @Sendable (IOSDeviceStreamEvent) -> Void) async throws -> any IOSDeviceStream

    /// How long the device keeps our media session when this daemon dies without stopping it.
    static let deviceSessionTimeout: Duration = .seconds(30)

    /// A keyframe request still unanswered after this long is sent again.
    static let keyframeRetryNanoseconds: UInt64 = 750_000_000

    private static let logger = TrailLogger(.ios, "device-mirror")

    private struct Configured: Sendable, Equatable {
        let epoch: ScreenStreamEpoch
        let codec: ScreenStreamCodec
        let configPayload: Data
        let visiblePixels: IOSDevicePixelSize
        let geometry: ScreenGeometry
    }

    private enum AccessUnitAdmission {
        case synchronizationPoint(
            configured: Configured,
            configurationSequence: UInt64,
            keyframeSequence: UInt64,
            mailboxes: [IOSDeviceBoundedScreenStreamMailbox]
        )
        case delta(
            configured: Configured,
            sequence: UInt64,
            mailboxes: [IOSDeviceBoundedScreenStreamMailbox],
            needsKeyframe: Bool
        )
        case failure(TrailError)
    }

    private struct State {
        var stopped = false
        var terminalError: TrailError?
        var epochRawValue: UInt64 = 0
        var encodedSequence: UInt64 = 0
        var configured: Configured?
        /// The visible screen, resolved before each open.
        var screen: ScreenGeometry?
        /// The parameter sets changed and no keyframe has arrived since.
        var awaitingSynchronizationPoint = false
        /// When the last keyframe request went out and no keyframe has arrived since; a request older than
        /// `keyframeRetryNanoseconds` is sent again (the PLI may have been lost).
        var keyframeRequestedAt: UInt64?
        var mailboxes: [UUID: IOSDeviceBoundedScreenStreamMailbox] = [:]
        var stream: (any IOSDeviceStream)?
        var streamSessionID: UUID?
        /// The tail of the serialized open/close chain.
        var lifecycle: Task<Void, Never>?
        /// Pending idle-linger close scheduled after the last subscriber left; cancelled as soon as a
        /// new subscriber joins so a stale linger from an earlier close never stops a reused stream.
        var idleCloseTask: Task<Void, Never>?
        var shutdownTask: Task<SessionTeardownReport, Never>?
        /// The running check of a stall against the media server (another client took the screen?).
        var takeoverCheck: Task<Void, Never>?
        var encodedFrameCount: UInt64 = 0
        var keyframeCount: UInt64 = 0
        var encodedByteCount: UInt64 = 0
    }

    private let generation: any IOSDeviceGeneration
    private let deviceID: DeviceID
    private let marker: IOSDeviceMediaMarker
    private let clock: any RuntimeClock
    private let configure: Configure
    /// The visible screen's geometry from lockdown; the chunks carry it, not the decoded (padded) size.
    private let screenGeometry: @Sendable () async throws -> ScreenGeometry
    /// Present on iOS < 27 (no `displayservice`): captures upright frames over USB via CoreMediaIO.
    private let cmioStreamOpener: CMIOStreamOpener?
    private let state = Mutex(State())
    /// Fires when an upright stream (CMIO on iOS 26) first reports or flips portrait/landscape picture orientation.
    private let pictureOrientationSignals = IOSSignalBroadcast()
    /// Whether the underlying video stream delivers frames already rotated upright (CMIO on iOS 26).
    var framesAreUpright: Bool { cmioStreamOpener != nil }
    /// The latest configured picture size of the live stream, if any.
    var currentVisiblePixels: IOSDevicePixelSize? { state.withLock { $0.configured?.visiblePixels } }
    /// Signals when the upright stream's picture orientation (`width > height`) first arrives or flips.
    func pictureOrientationChanges() -> AsyncStream<Void> { pictureOrientationSignals.subscribe() }
    /// How long the device stream outlives its last subscriber. A viewer that re-subscribes at once (a view
    /// rebuilt, a reconnect) keeps the same media session instead of a stop and a start on the iPhone, each of
    /// which flashes the screen-sharing indicator (seen: one start every 2 s).
    private let idleLinger: Duration
    /// How long a stalled stream waits for the keyframe it asked for before checking whether another client
    /// took the screen.
    private let takeoverGrace: Duration

    init(
        generation: any IOSDeviceGeneration,
        deviceID: DeviceID,
        marker: IOSDeviceMediaMarker,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        idleLinger: Duration = .seconds(5),
        takeoverGrace: Duration = .milliseconds(750),
        screenGeometry: @escaping @Sendable () async throws -> ScreenGeometry,
        cmioStreamOpener: CMIOStreamOpener? = nil,
        configure: @escaping Configure = { vps, sps, pps, visible in
            try IOSDeviceHEVCConfiguration(vps: vps, sps: sps, pps: pps, visiblePixels: visible)
        }
    ) {
        self.generation = generation
        self.deviceID = deviceID
        self.marker = marker
        self.clock = clock
        self.idleLinger = idleLinger
        self.takeoverGrace = takeoverGrace
        self.screenGeometry = screenGeometry
        self.cmioStreamOpener = cmioStreamOpener
        self.configure = configure
    }

    func openScreenStream(
        maximumChunks: Int = ScreenStreamLimits.maximumMailboxChunks,
        maximumBytes: Int = ScreenStreamLimits.maximumMailboxBytes
    ) async throws -> any PlatformScreenStreamSubscription {
        let identifier = UUID()
        let mailbox = try state.withLock { state -> IOSDeviceBoundedScreenStreamMailbox in
            try Self.requireOpen(state)
            state.idleCloseTask?.cancel()
            state.idleCloseTask = nil
            let mailbox = IOSDeviceBoundedScreenStreamMailbox(
                maximumChunks: maximumChunks,
                maximumBytes: maximumBytes,
                onKeyframeRequest: { [weak self] in self?.requestKeyframe() }
            )
            state.mailboxes[identifier] = mailbox
            return mailbox
        }

        let opened = await enqueue { await self.ensureOpen() }.value
        if case let .failure(error) = opened {
            removeSubscriber(identifier)
            throw error
        }
        // A late subscriber holds no configuration yet: it gets one, with the next keyframe. The first one
        // may already hold the open's configuration + keyframe: asking again would throw them away.
        let epoch = state.withLock { $0.configured?.epoch }
        if !(epoch.map { mailbox.hasSynchronizationPoint(epoch: $0) } ?? false) {
            mailbox.requestKeyframe()
        }
        return IOSDeviceHubScreenStreamSubscription(
            codec: cmioStreamOpener != nil ? .h264 : .hevc,
            mailbox: mailbox,
            onCancel: { [weak self] in self?.removeSubscriber(identifier) }
        )
    }

    /// Stops the device's media stream immediately when no subscriber remains, waiting for the
    /// device to confirm so the iPhone microphone is released before returning. Leaves the stream
    /// untouched while any subscriber (such as a live mirror) is still attached.
    func closeStreamIfIdleNow() async {
        state.withLock { state in
            state.idleCloseTask?.cancel()
            state.idleCloseTask = nil
        }
        await enqueue { await self.closeIfIdle() }.value
    }

    /// Whether the device stream can carry the device's sound: the DisplayService stream (iOS 27+) can, CoreMediaIO
    /// (iOS 26 or earlier) cannot.
    var carriesDeviceAudio: Bool { cmioStreamOpener == nil }

    /// Adds the device's sound to the open device stream (its client session), for a recording with sound. The
    /// video is not restarted. Serialized with open and close, so the stream cannot close under the open. The
    /// sound ends with `.ended` if the device stream closes first (takeover, shutdown); the caller still closes it.
    /// Throws when no device stream is open, or the device refused (`IOSDeviceMediaFailure`).
    func openAudio(events: @escaping @Sendable (IOSDeviceAudioEvent) -> Void) async throws -> any IOSDeviceAudioStream {
        let opened = await enqueue { () async -> Result<any IOSDeviceAudioStream, any Error> in
            guard let stream = self.state.withLock({ $0.stopped ? nil : $0.stream }) else {
                return .failure(IOSDeviceMediaFailure.other("The screen stream is not open, so no sound can join it."))
            }
            do {
                return .success(try await stream.openAudio(events: events))
            } catch {
                return .failure(error)
            }
        }.value
        return try opened.get()
    }

    /// Ends every subscription and closes the device stream (a confirmed stop on the device).
    /// `resourceAbsenceProven` is `false` when the stop was not confirmed: the session may still run on the
    /// device until its timeout, and the orphan marker keeps it for the next open's cleanup.
    func shutdown() async -> SessionTeardownReport {
        await beginShutdown(throwing: nil).value
    }

    // MARK: - Lifecycle

    /// Appends `work` to the serialized open/close chain.
    private func enqueue<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) -> Task<Value, Never> {
        state.withLock { Self.chain(&$0, work) }
    }

    private static func chain<Value: Sendable>(
        _ state: inout State,
        _ work: @escaping @Sendable () async -> Value
    ) -> Task<Value, Never> {
        let previous = state.lifecycle
        let task = Task<Value, Never> {
            await previous?.value
            return await work()
        }
        state.lifecycle = Task { _ = await task.value }
        return task
    }

    private func ensureOpen() async -> Result<Void, TrailError> {
        let gate = state.withLock { state -> Result<Bool, TrailError> in
            if state.stopped { return .failure(Self.closedError(state)) }
            return .success(state.stream == nil)
        }
        switch gate {
        case let .failure(error): return .failure(error)
        case .success(false): return .success(())
        case .success(true): break
        }

        let sessionID = UUID()
        do {
            // The screen's size first: without it nothing can be described, and the device is not touched.
            let screen = try await screenGeometry()
            state.withLock { $0.screen = screen }

            if let cmioStreamOpener {
                guard generation.info.transport == .usb else {
                    return .failure(IOSDeviceMirrorError.unavailable(
                        deviceID,
                        message: "Screen mirroring on iOS \(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion) or earlier requires a USB cable. Connect the cable to mirror this device.",
                        reason: "cmio_requires_usb"
                    ))
                }
                Self.logger.debug("device CMIO screen stream opening", ["device": .id(deviceID.rawValue)])
                state.withLock { state in
                    state.epochRawValue = state.epochRawValue == .max ? 1 : state.epochRawValue + 1
                    state.configured = nil
                    state.awaitingSynchronizationPoint = false
                    state.keyframeRequestedAt = nil
                }
                let stream = try await cmioStreamOpener { [weak self] event in self?.receive(event) }
                let accepted = state.withLock { state -> Bool in
                    guard !state.stopped else { return false }
                    state.stream = stream
                    state.streamSessionID = sessionID
                    return true
                }
                guard accepted else {
                    await close(stream, sessionID: sessionID)
                    return .failure(state.withLock { Self.closedError($0) })
                }
                return .success(())
            }

            try await IOSDeviceMirrorAdmission(generation: generation, marker: marker, deviceID: deviceID).admit()
            // Marked before the stream is asked for: a daemon killed from here on leaves an orphan the next
            // open recognises as ours.
            marker.add(sessionID)
            // The epoch is bumped before the open so what the open delivers belongs to it.
            Self.logger.debug("device screen stream opening", ["device": .id(deviceID.rawValue)])
            state.withLock { state in
                state.epochRawValue = state.epochRawValue == .max ? 1 : state.epochRawValue + 1
                state.configured = nil
                state.awaitingSynchronizationPoint = false
                state.keyframeRequestedAt = nil
            }
            let stream = try await generation.openStream(
                clientSessionID: sessionID,
                timeout: Self.deviceSessionTimeout,
                events: { [weak self] event in self?.receive(event) }
            )
            let accepted = state.withLock { state -> Bool in
                guard !state.stopped else { return false }
                state.stream = stream
                state.streamSessionID = sessionID
                return true
            }
            guard accepted else {
                // The hub stopped while the stream opened: it must not outlive the hub.
                await close(stream, sessionID: sessionID)
                return .failure(state.withLock { Self.closedError($0) })
            }
            return .success(())
        } catch let error as TrailError {
            return .failure(error)
        } catch let failure as IOSDeviceMediaFailure {
            Self.logger.debug(
                "device screen stream did not open",
                ["device": .id(deviceID.rawValue), "failure": .private(failure)]
            )
            if case .refused = failure {
                // The device answered with an error: nothing was started.
                marker.remove(sessionID)
            }
            return .failure(IOSDeviceMirrorError.open(failure, deviceID: deviceID))
        } catch {
            Self.logger.debug(
                "device screen stream failed unexpectedly while opening",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            return .failure(IOSDeviceMirrorError.open(.other("internal"), deviceID: deviceID))
        }
    }

    /// Closes the device stream when no subscriber is left (and the hub is still running).
    private func closeIfIdle() async {
        let idle = state.withLock { $0.mailboxes.isEmpty && !$0.stopped }
        guard idle else { return }
        _ = await closeOpenStream()
    }

    /// Takes the open stream, if any, and stops it on the device. `true` when nothing is left running.
    private func closeOpenStream() async -> Bool {
        let taken = state.withLock { state -> (stream: any IOSDeviceStream, session: UUID)? in
            guard let stream = state.stream, let session = state.streamSessionID else { return nil }
            state.stream = nil
            state.streamSessionID = nil
            state.configured = nil
            state.awaitingSynchronizationPoint = false
            state.keyframeRequestedAt = nil
            return (stream, session)
        }
        guard let taken else { return true }
        return await close(taken.stream, sessionID: taken.session)
    }

    private func close(_ stream: any IOSDeviceStream, sessionID: UUID) async -> Bool {
        do {
            try await stream.close()
            if cmioStreamOpener == nil { marker.remove(sessionID) }
            Self.logger.debug("device screen stream stop confirmed", ["device": .id(deviceID.rawValue)])
            return true
        } catch {
            // Not confirmed: the marker keeps the session, so the next open stops it as our orphan.
            Self.logger.debug(
                "device screen stream stop was not confirmed",
                [
                    "device": .id(deviceID.rawValue),
                    "error.type": .type(of: error),
                    "error": .error(error),
                ]
            )
            return false
        }
    }

    private func removeSubscriber(_ identifier: UUID) {
        let removed = state.withLock { state -> (IOSDeviceBoundedScreenStreamMailbox?, Bool) in
            let mailbox = state.mailboxes.removeValue(forKey: identifier)
            let becameIdle = mailbox != nil && state.mailboxes.isEmpty && !state.stopped
            if becameIdle {
                state.idleCloseTask?.cancel()
                state.idleCloseTask = nil
            }
            return (mailbox, becameIdle)
        }
        removed.0?.cancel()
        // The last subscriber is gone: the mirror is not visible, so free the device's media session once the
        // linger passes without a new subscriber (`closeIfIdle` checks again).
        guard removed.1 else { return }
        guard idleLinger > .zero else {
            _ = enqueue { await self.closeIfIdle() }
            return
        }
        let linger = idleLinger
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: linger)
            } catch {
                Self.logger.debug("device screen stream linger interrupted", ["error.type": .type(of: error)])
                return
            }
            guard !Task.isCancelled, let self else { return }
            _ = self.enqueue { await self.closeIfIdle() }
        }
        let installed = state.withLock { state -> Bool in
            guard state.mailboxes.isEmpty, !state.stopped else { return false }
            state.idleCloseTask?.cancel()
            state.idleCloseTask = task
            return true
        }
        if !installed { task.cancel() }
    }

    @discardableResult
    private func beginShutdown(throwing error: TrailError?) -> Task<SessionTeardownReport, Never> {
        pictureOrientationSignals.finish()
        return state.withLock { state -> Task<SessionTeardownReport, Never> in
            if let shutdownTask = state.shutdownTask { return shutdownTask }
            state.stopped = true
            state.terminalError = error
            state.idleCloseTask?.cancel()
            state.idleCloseTask = nil
            let mailboxes = Array(state.mailboxes.values)
            state.mailboxes.removeAll()
            state.configured = nil
            let task = Self.chain(&state) { [self] () async -> SessionTeardownReport in
                for mailbox in mailboxes {
                    if let error {
                        mailbox.finish(throwing: .producerFailure(error))
                    } else {
                        mailbox.cancel()
                    }
                }
                guard await closeOpenStream() else {
                    return SessionTeardownReport(
                        resourceAbsenceProven: false,
                        failures: [
                            CleanupFailure(
                                resource: "ios-device-media-stream",
                                code: .hostTransportUnavailable,
                                message: "The screen stream's stop on the device was not confirmed."
                            ),
                        ]
                    )
                }
                return SessionTeardownReport(resourceAbsenceProven: true)
            }
            state.shutdownTask = task
            return task
        }
    }

    // MARK: - Producer events (called on the library's generation thread; must not block)

    func receive(_ event: IOSDeviceStreamEvent) {
        switch event {
        case let .parameterSets(vps, sps, pps, visiblePixels):
            receiveParameterSets(vps: vps, sps: sps, pps: pps, visiblePixels: visiblePixels)
        case let .codecConfiguration(codec, data, visiblePixels):
            receiveCodecConfiguration(codec: codec, data: data, visiblePixels: visiblePixels)
        case let .accessUnit(payload, isSync, _):
            receiveAccessUnit(payload, isSync: isSync)
        case let .stalled(detail):
            Self.logger.debug("device screen stream stalled", ["device": .id(deviceID.rawValue), "detail": .private(detail)])
            state.withLock { $0.keyframeRequestedAt = nil }
            requestKeyframe()
            publishStatistics()
            checkTakeover()
        case let .ended(detail):
            Self.logger.debug("device screen stream ended", ["device": .id(deviceID.rawValue), "detail": .private(detail)])
            beginShutdown(throwing: IOSDeviceMirrorError.disconnected(
                deviceID,
                message: "The connection to the physical device was lost."
            ))
        case let .issue(detail):
            Self.logger.debug(
                "device screen stream: best-effort step failed",
                ["device": .id(deviceID.rawValue), "detail": .private(detail)]
            )
        }
    }

    private func receiveParameterSets(vps: Data, sps: Data, pps: Data, visiblePixels: IOSDevicePixelSize?) {
        let configuration: IOSDeviceHEVCConfiguration
        do {
            configuration = try configure(vps, sps, pps, visiblePixels)
        } catch {
            beginShutdown(throwing: Self.trailError(error, message: "The iPhone sent HEVC parameter sets that cannot be decoded."))
            return
        }
        receiveCodecConfiguration(
            codec: .hevc,
            data: configuration.hvcC,
            visiblePixels: configuration.visiblePixels
        )
    }

    private func receiveCodecConfiguration(
        codec: ScreenStreamCodec,
        data configPayload: Data,
        visiblePixels: IOSDevicePixelSize
    ) {
        let (mailboxes, notifyOrientation) = state.withLock { state -> ([IOSDeviceBoundedScreenStreamMailbox]?, Bool) in
            guard !state.stopped else { return (nil, false) }
            if let current = state.configured,
               current.codec == codec,
               current.configPayload == configPayload,
               current.visiblePixels == visiblePixels
            {
                return (nil, false)
            }
            let previousVisible = state.configured?.visiblePixels
            guard let screen = state.screen else { return (nil, false) }
            let geometry: ScreenGeometry
            if cmioStreamOpener != nil {
                do {
                    geometry = try ScreenGeometry(
                        viewportInScreenPoints: ScreenRect(
                            x: 0,
                            y: 0,
                            width: Double(visiblePixels.width) / screen.scale,
                            height: Double(visiblePixels.height) / screen.scale
                        ),
                        pixelSize: ScreenPixelSize(width: visiblePixels.width, height: visiblePixels.height),
                        scale: screen.scale
                    )
                } catch {
                    Self.logger.debug(
                        "CMIO stream geometry rejected; keeping lockdown geometry",
                        ["error.type": .type(of: error), "error": .error(error)]
                    )
                    geometry = screen
                }
            } else {
                geometry = screen
            }
            // The first configuration of an open keeps the epoch the open bumped; a later one changes it
            // only when the encoded picture changed size (the screen geometry itself is the lockdown one).
            if let current = state.configured, current.visiblePixels != visiblePixels {
                state.epochRawValue = state.epochRawValue == .max ? 1 : state.epochRawValue + 1
                Self.logger.debug(
                    "device screen stream picture size changed; new epoch",
                    [
                        "from": .private(String(describing: current.visiblePixels)),
                        "to": .private(String(describing: visiblePixels)),
                    ]
                )
            }
            let epoch: ScreenStreamEpoch
            do { epoch = try ScreenStreamEpoch(rawValue: state.epochRawValue) } catch {
                Self.logger.debug(
                    "screen stream epoch rejected; the configuration was not applied",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
                return (nil, false)
            }
            state.configured = Configured(
                epoch: epoch,
                codec: codec,
                configPayload: configPayload,
                visiblePixels: visiblePixels,
                geometry: geometry
            )
            state.awaitingSynchronizationPoint = true
            let orientationChanged = cmioStreamOpener != nil && (
                previousVisible == nil
                    || (previousVisible!.width > previousVisible!.height) != (visiblePixels.width > visiblePixels.height)
            )
            return (Array(state.mailboxes.values), orientationChanged)
        }
        if notifyOrientation { pictureOrientationSignals.signal() }
        guard let mailboxes else { return }
        // Decoders restart from the next keyframe, which carries the new configuration.
        for mailbox in mailboxes { mailbox.awaitNextSynchronizationPoint() }
    }

    private func receiveAccessUnit(_ payload: Data, isSync: Bool) {
        let capturedAt = clock.now()
        let admission = state.withLock { state -> AccessUnitAdmission? in
            // Before the first configuration (or after the hub stopped) nothing can be decoded.
            guard !state.stopped, let configured = state.configured else { return nil }
            let mailboxes = Array(state.mailboxes.values)
            state.encodedFrameCount &+= 1
            state.encodedByteCount &+= UInt64(payload.count)
            if isSync {
                state.keyframeCount &+= 1
                state.keyframeRequestedAt = nil
                state.awaitingSynchronizationPoint = false
                guard state.encodedSequence <= UInt64.max - 2 else {
                    return .failure(Self.sequenceExhaustedError())
                }
                let configurationSequence = state.encodedSequence + 1
                state.encodedSequence = configurationSequence + 1
                return .synchronizationPoint(
                    configured: configured,
                    configurationSequence: configurationSequence,
                    keyframeSequence: state.encodedSequence,
                    mailboxes: mailboxes
                )
            }
            guard state.encodedSequence < UInt64.max else {
                return .failure(Self.sequenceExhaustedError())
            }
            state.encodedSequence += 1
            return .delta(
                configured: configured,
                sequence: state.encodedSequence,
                mailboxes: mailboxes,
                needsKeyframe: state.awaitingSynchronizationPoint
            )
        }
        guard let admission else { return }

        do {
            switch admission {
            case let .synchronizationPoint(configured, configurationSequence, keyframeSequence, mailboxes):
                let configuration = try EncodedScreenChunk(
                    kind: .configuration,
                    codec: configured.codec,
                    format: .avcc,
                    epoch: configured.epoch,
                    sequence: configurationSequence,
                    capturedAtMonotonicNanoseconds: capturedAt,
                    geometry: configured.geometry,
                    payload: configured.configPayload
                )
                let keyframe = try EncodedScreenChunk(
                    kind: .keyframe,
                    codec: configured.codec,
                    format: .avcc,
                    epoch: configured.epoch,
                    sequence: keyframeSequence,
                    capturedAtMonotonicNanoseconds: capturedAt,
                    geometry: configured.geometry,
                    payload: payload
                )
                for mailbox in mailboxes {
                    mailbox.offerSynchronizationPoint(configuration: configuration, keyframe: keyframe)
                }
                publishStatistics()

            case let .delta(configured, sequence, mailboxes, needsKeyframe):
                // Deltas while the parameter sets changed, or while a subscriber waits for its synchronization
                // point, cannot be decoded: make sure a keyframe is coming. A subscriber asks only once and the
                // device ignores a request made while its encoder starts (seen on the iPhone), so the
                // hub re-asks on every delta, rate-limited by `requestKeyframe`.
                if needsKeyframe || mailboxes.contains(where: \.isAwaitingKeyframe) { requestKeyframe() }
                let chunk = try EncodedScreenChunk(
                    kind: .delta,
                    codec: configured.codec,
                    format: .avcc,
                    epoch: configured.epoch,
                    sequence: sequence,
                    capturedAtMonotonicNanoseconds: capturedAt,
                    geometry: configured.geometry,
                    payload: payload
                )
                for mailbox in mailboxes { mailbox.offer(.chunk(chunk)) }

            case let .failure(error):
                beginShutdown(throwing: error)
            }
        } catch {
            beginShutdown(throwing: Self.trailError(error, message: "The iPhone emitted an invalid HEVC access unit."))
        }
    }

    // MARK: - Another client takes the screen

    /// On a stall, waits for the keyframe the stall asked for: a still screen sends nothing but still answers
    /// it. No frame within `takeoverGrace` and another client's stream on the media server means the device
    /// moved the video there. Without one (a slow link) the stream goes on waiting. A stream another client
    /// left listed (it dies by its timeout) does not count while ours still gets frames.
    private func checkTakeover() {
        guard cmioStreamOpener == nil else { return }
        state.withLock { state in
            guard !state.stopped, state.takeoverCheck == nil, let session = state.streamSessionID else { return }
            let frames = state.encodedFrameCount
            state.takeoverCheck = Task { [weak self] in
                await self?.runTakeoverCheck(session: session, framesAtStall: frames)
            }
        }
    }

    private func runTakeoverCheck(session: UUID, framesAtStall: UInt64) async {
        defer { state.withLock { $0.takeoverCheck = nil } }
        let (deadline, overflow) = clock.now().addingReportingOverflow(UInt64(takeoverGrace.components.seconds) * 1_000_000_000
            + UInt64(takeoverGrace.components.attoseconds / 1_000_000_000))
        do {
            try await clock.sleep(untilMonotonicNanoseconds: overflow ? .max : deadline)
        } catch {
            Self.logger.debug("device screen stream takeover check interrupted", ["error.type": .type(of: error)])
            return
        }
        let silent = state.withLock { state in
            state.streamSessionID == session && state.encodedFrameCount == framesAtStall
        }
        guard silent else { return }
        let status: IOSDeviceMediaStatus
        do {
            status = try await generation.mediaStatus()
        } catch {
            Self.logger.debug(
                "device media status unreadable after a stall; the stream waits",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            return
        }
        var ours = marker.ids()
        ours.insert(session.uuidString.lowercased())
        guard Self.anotherClientStreams(status, ours: ours) else { return }
        await enqueue { await self.yield(session) }.value
    }

    /// Whether the media server runs a stream that is not one of `ours` (lowercase client session ids). An
    /// unnamed stream is not ours either; an answer that lists nothing tells nothing.
    static func anotherClientStreams(_ status: IOSDeviceMediaStatus, ours: Set<String>) -> Bool {
        status.streams.contains { stream in stream.clientSessionID.map { !ours.contains($0) } ?? true }
    }

    /// Waits for the running stall check, if any (tests: the signal that it decided).
    func takeoverCheckFinished() async {
        await state.withLock { $0.takeoverCheck }?.value
    }

    /// Ends the subscribers of `session` with `media_session_taken` and stops it on the device, unless a new
    /// open already replaced it.
    private func yield(_ session: UUID) async {
        let mailboxes = state.withLock { state -> [IOSDeviceBoundedScreenStreamMailbox]? in
            guard !state.stopped, state.streamSessionID == session else { return nil }
            let mailboxes = Array(state.mailboxes.values)
            state.mailboxes.removeAll()
            return mailboxes
        }
        guard let mailboxes else { return }
        Self.logger.debug(
            "another client took the device's screen; the mirror pauses",
            ["device": .id(deviceID.rawValue), "subscribers": .public(mailboxes.count)]
        )
        // A subscriber failure: the Session and its input stay; only this stream ends.
        let terminal = ScreenStreamTerminal.subscriberFailure(IOSDeviceMirrorError.taken(deviceID))
        for mailbox in mailboxes { mailbox.finish(throwing: terminal) }
        _ = await closeOpenStream()
    }

    private func publishStatistics() {
        let context = state.withLock { state -> (Configured, [IOSDeviceBoundedScreenStreamMailbox], ScreenStreamProducerStatistics)? in
            guard !state.stopped, let configured = state.configured else { return nil }
            return (
                configured,
                Array(state.mailboxes.values),
                ScreenStreamProducerStatistics(
                    encodedFrameCount: state.encodedFrameCount,
                    keyframeCount: state.keyframeCount,
                    encodedByteCount: state.encodedByteCount,
                    activeSourceCount: state.stream == nil ? 0 : 1,
                    activeEncoderCount: state.stream == nil ? 0 : 1,
                    activeSubscriberCount: UInt64(state.mailboxes.count)
                )
            )
        }
        guard let context else { return }
        for mailbox in context.1 {
            mailbox.offer(.statistics(ScreenStreamStatistics(
                sampledAtMonotonicNanoseconds: clock.now(),
                epoch: context.0.epoch,
                producer: context.2,
                subscriber: mailbox.statisticsSnapshot()
            )))
        }
    }

    /// Asks the device for a keyframe unless one is already on its way.
    private func requestKeyframe() {
        let now = clock.now()
        let stream = state.withLock { state -> (any IOSDeviceStream)? in
            guard !state.stopped, let stream = state.stream else { return nil }
            if let requestedAt = state.keyframeRequestedAt, now &- requestedAt < Self.keyframeRetryNanoseconds {
                return nil
            }
            state.keyframeRequestedAt = now
            return stream
        }
        stream?.requestKeyframe()
    }

    // MARK: - Helpers

    private static func requireOpen(_ state: State) throws {
        guard !state.stopped else { throw closedError(state) }
    }

    private static func closedError(_ state: State) -> TrailError {
        state.terminalError ?? TrailError(
            code: .cancelled,
            message: "The physical device screen stream hub is closed."
        )
    }

    private static func sequenceExhaustedError() -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "The physical device encoded screen chunk sequence exhausted its sequence space."
        )
    }

    private static func trailError(_ error: any Error, message: String) -> TrailError {
        if let error = error as? TrailError { return error }
        return TrailError(code: .hostTransportUnavailable, message: message, retryable: true)
    }
}

private final class IOSDeviceHubScreenStreamSubscription: PlatformScreenStreamSubscription, Sendable {
    let codec: ScreenStreamCodec

    private let mailbox: IOSDeviceBoundedScreenStreamMailbox
    private let onCancel: @Sendable () -> Void
    private let cancelled = Mutex(false)

    init(
        codec: ScreenStreamCodec = .hevc,
        mailbox: IOSDeviceBoundedScreenStreamMailbox,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.codec = codec
        self.mailbox = mailbox
        self.onCancel = onCancel
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        try await mailbox.next()
    }

    func requestKeyframe() { mailbox.requestKeyframe() }

    func cancel() {
        let shouldCancel = cancelled.withLock { cancelled -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldCancel { onCancel() }
    }
}
