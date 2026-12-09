import Foundation
import Synchronization
import TrailRuntime

/// The other panel of a multi-panel device while it draws. A fold lights one panel as the other
/// goes dark, and for about a second both draw (iPhone Duo, Xcode 27.2: closed to open, the
/// cover draws until +2.0 s and the inner panel from +0.8 s); Device Hub shows both. The lit
/// panel's sequence only switches once the guest settles, so this track streams the other one
/// meanwhile: its own encoder and H.264 sequence, in the panel's native buffer layout (no turn:
/// the client maps a native buffer onto its panel directly), offered best effort as
/// `ScreenStreamEvent.companion`.
///
/// Media-queue confined: every method runs on the hub's media queue; the mutex only makes the
/// type `Sendable` for the closures that hop back onto that queue.
final class IOSSimulatorCompanionTrack: Sendable {
    private struct State {
        var encoder: (any IOSSimulatorH264Encoding)?
        var encoderGeneration: UInt64 = 0
        var width = 0
        var height = 0
        var epochRawValue: UInt64 = 0
        var chunkSequence: UInt64 = 0
        var frameSequence: UInt64 = 0
        var inFlight = false
        var pending: IOSSimulatorFramebuffer?
        var latest: IOSSimulatorFramebuffer?
        var forceKeyframe = true
        var idleDeadline: UInt64?
    }

    /// The companion ends once its panel stops drawing for this long; the next drawing starts
    /// a new sequence.
    static let idleNanoseconds: UInt64 = 1_500_000_000

    private let mediaQueue: DispatchQueue
    private let encoderFactory: any IOSSimulatorH264EncoderFactory
    private let clock: any RuntimeClock
    /// A closure kept in a `Mutex` directly is re-wrapped in a reabstraction thunk on every
    /// `withLock` (the generic `inout` writes it back): one layer per frame, until releasing the
    /// chain overflowed the stack when the hub was freed (traild crash). A struct
    /// holds it at its own abstraction.
    private struct MailboxProvider: Sendable {
        let mailboxes: @Sendable () -> [BoundedScreenStreamMailbox]
    }

    private let mailboxProvider = Mutex<MailboxProvider?>(nil)
    /// Its own recorder: the companion's frames never count in the lit panel's statistics.
    private let metricsRecorder = ScreenStreamProducerMetricsRecorder()
    private let state = Mutex(State())

    init(
        mediaQueue: DispatchQueue,
        encoderFactory: any IOSSimulatorH264EncoderFactory,
        clock: any RuntimeClock
    ) {
        self.mediaQueue = mediaQueue
        self.encoderFactory = encoderFactory
        self.clock = clock
    }

    /// The subscribers the track offers its chunks to (the hub's video mailboxes).
    func attach(_ mailboxes: @escaping @Sendable () -> [BoundedScreenStreamMailbox]) {
        mailboxProvider.withLock { $0 = MailboxProvider(mailboxes: mailboxes) }
    }

    private func mailboxes() -> [BoundedScreenStreamMailbox] {
        mailboxProvider.withLock { $0 }?.mailboxes() ?? []
    }

    func handle(_ frame: IOSSimulatorFramebuffer) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        guard frame.width > 0, frame.height > 0, !mailboxes().isEmpty else { return }
        let deadline = clock.now() &+ Self.idleNanoseconds
        let begin = state.withLock { state -> Bool in
            state.latest = frame
            let firstOfIdle = state.idleDeadline == nil
            state.idleDeadline = deadline
            if firstOfIdle {
                IOSSimulatorLog.runtime.debug(
                    "Companion panel drawing; size=\(frame.width, privacy: .public)x\(frame.height, privacy: .public)"
                )
                scheduleIdleCheck(after: Self.idleNanoseconds)
            }
            if state.inFlight {
                state.pending = frame
                return false
            }
            return true
        }
        if begin { encode(frame) }
    }

    /// A subscriber lost the companion sequence: the next frame is a keyframe, and a static panel
    /// re-sends its last picture.
    func requestKeyframe() {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let frame = state.withLock { state -> IOSSimulatorFramebuffer? in
            state.forceKeyframe = true
            guard !state.inFlight, state.idleDeadline != nil else { return nil }
            return state.latest
        }
        if let frame { encode(frame) }
    }

    /// The lit panel changed, the last subscriber left, or the hub stopped.
    func reset() {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let encoder = state.withLock { state -> (any IOSSimulatorH264Encoding)? in
            defer {
                let epoch = state.epochRawValue
                let generation = state.encoderGeneration &+ 1
                state = State()
                state.epochRawValue = epoch
                state.encoderGeneration = generation
            }
            return state.encoder
        }
        encoder?.invalidate()
    }

    private func scheduleIdleCheck(after nanoseconds: UInt64) {
        mediaQueue.asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) { [weak self] in
            self?.checkIdle()
        }
    }

    private func checkIdle() {
        let now = clock.now()
        let remaining = state.withLock { state -> UInt64? in
            guard let deadline = state.idleDeadline else { return nil }
            return deadline > now ? deadline - now : 0
        }
        guard let remaining else { return }
        if remaining > 0 {
            scheduleIdleCheck(after: remaining)
        } else {
            reset()
        }
    }

    private func encode(_ frame: IOSSimulatorFramebuffer) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let prepared: (any IOSSimulatorH264Encoding, UInt64, ScreenStreamEpoch, UInt64, Bool)
        do {
            prepared = try state.withLock { state in
                if state.encoder == nil || state.width != frame.width || state.height != frame.height {
                    state.encoder?.invalidate()
                    state.encoder = try encoderFactory.makeEncoder(
                        mediaQueue: mediaQueue,
                        width: frame.width,
                        height: frame.height,
                        quarterTurns: 0,
                        metricsRecorder: metricsRecorder,
                        clock: clock
                    )
                    state.encoderGeneration &+= 1
                    state.width = frame.width
                    state.height = frame.height
                    state.epochRawValue &+= 1
                    state.chunkSequence = 0
                    state.forceKeyframe = true
                }
                state.frameSequence &+= 1
                state.inFlight = true
                let force = state.forceKeyframe
                state.forceKeyframe = false
                return (
                    state.encoder!,
                    state.encoderGeneration,
                    try ScreenStreamEpoch(rawValue: state.epochRawValue),
                    state.frameSequence,
                    force
                )
            }
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Companion panel encoder unavailable; cause=\(error: error)"
            )
            reset()
            return
        }
        let geometry: ScreenGeometry
        do {
            geometry = try Self.nativeGeometry(frame)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Companion panel frame has no geometry; cause=\(error: error)"
            )
            state.withLock { $0.inFlight = false }
            return
        }
        prepared.0.encode(
            frame: frame,
            geometry: geometry,
            epoch: prepared.2,
            sequence: prepared.3,
            forceKeyframe: prepared.4
        ) { [weak self] result in
            self?.finish(result, generation: prepared.1)
        }
    }

    private func finish(
        _ result: Result<IOSSimulatorH264EncodingOutcome, TrailError>,
        generation: UInt64
    ) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let pending = state.withLock { state -> IOSSimulatorFramebuffer?? in
            guard state.encoderGeneration == generation else { return nil }
            state.inFlight = false
            defer { state.pending = nil }
            return .some(state.pending)
        }
        // A reset or a new size superseded this encode.
        guard let pending else { return }
        switch result {
        case let .success(.encoded(frame)):
            do {
                try publish(frame)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Companion panel chunk could not be published; cause=\(error: error)"
                )
            }
        case .success(.dropped), .success(.unchanged):
            break
        case let .failure(error):
            IOSSimulatorLog.runtime.debug(
                "Companion panel encode failed; cause=\(error: error)"
            )
            reset()
            return
        }
        if let pending { encode(pending) }
    }

    private func publish(_ frame: IOSSimulatorH264EncodedFrame) throws {
        let configuration = frame.decoderConfiguration
        let first = state.withLock { state -> UInt64 in
            let first = state.chunkSequence &+ 1
            state.chunkSequence &+= configuration == nil ? 1 : 2
            return first
        }
        var events: [ScreenStreamEvent] = []
        if let configuration {
            events.append(.companion(try EncodedScreenChunk(
                kind: .configuration,
                codec: .h264,
                format: .avcc,
                epoch: frame.epoch,
                sequence: first,
                capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
                geometry: frame.geometry,
                payload: configuration
            )))
        }
        events.append(.companion(try EncodedScreenChunk(
            kind: frame.isKeyframe ? .keyframe : .delta,
            codec: .h264,
            format: .avcc,
            epoch: frame.epoch,
            sequence: configuration == nil ? first : first &+ 1,
            capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
            geometry: frame.geometry,
            payload: frame.payload
        )))
        for mailbox in mailboxes() {
            for event in events { mailbox.offer(event) }
        }
    }

    /// The frame as it lies in the panel's native buffer: the client maps it straight onto its
    /// panel, whichever way the guest draws the interface there.
    private static func nativeGeometry(_ frame: IOSSimulatorFramebuffer) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(frame.width),
                height: Double(frame.height)
            ),
            pixelSize: ScreenPixelSize(width: frame.width, height: frame.height),
            scale: 1
        )
    }
}
