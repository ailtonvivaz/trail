import Foundation
import Synchronization
import TrailRuntime

enum ScreenStreamInteractiveCommand: Sendable, Hashable {
    case typeFocused(String)
    case home
    case back
    case appSwitcher
    case shake
    /// A foldable's hinge or orientation, applied at once (live slider and rotate controls).
    case foldDrive(DeviceFoldDrive)
    /// Turns the device (any device, foldable or not).
    case orientation(DevicePhysicalOrientation)
    /// One edge of a hardware button a person holds live.
    case button(HardwareButton, HardwareButtonPhase)
}

extension ScreenStreamInteractiveCommand {
    /// The finite request one mirror command performs. Back is the platform's own Back: Android
    /// has a system Back key, delivered like Home, so it is dispatched at once. Asking it for a
    /// visual change would hold the key behind a pre-action visual baseline (on Android a host
    /// screenshot, seconds per sample) and then fail on a change that sampling missed, even
    /// behind a secure window whose prompt the key did close. iOS has no system Back: its edge
    /// swipe is best effort and must show a change to count.
    func inputRequest(on namespace: DeviceNamespace) throws -> InputActionRequest {
        let action: PhysicalInputAction
        let completion: InputCompletionPolicy
        switch self {
        case let .typeFocused(text):
            action = .typeFocused(text: text)
            completion = .dispatch
        case .home:
            action = .home
            completion = .dispatch
        case .back:
            // Android has a system Back; iOS only approximates it, so the change must be observed.
            switch namespace.platform {
            case .android:
                action = .back(bestEffort: false)
                completion = .dispatch
            case .iOS:
                action = .back(bestEffort: true)
                completion = try InputCompletionPolicy(mode: .change, signal: .visual)
            }
        case .appSwitcher:
            action = .appSwitcher
            completion = .dispatch
        case .shake:
            action = .shake
            completion = .dispatch
        case .foldDrive, .orientation, .button:
            throw TrailError(
                code: .internal,
                message: "A fold drive, a turn or a live button edge is not a finite input action."
            )
        }
        return try InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: .physical(action),
            completion: completion
        )
    }
}

private actor ScreenStreamPointerController {
    private struct ActiveGesture: Sendable {
        let gestureID: String
        let claimID: String
        var sequence: UInt64
        /// Every finger still down as of the last accepted frame, in the order they began, with the
        /// last point of each.
        var fingers: [ActiveFinger]
    }

    private struct ActiveFinger: Sendable {
        let id: UInt8
        var point: NormalizedPoint
    }

    private let handle: SessionHandle
    private let namespace: DeviceNamespace
    private let logger = TrailLogger(.daemon, "screen-stream.pointer")
    private var active: ActiveGesture?
    /// Buttons this stream holds down. Each is released when its `up` arrives or the stream
    /// closes, so a client that disappears mid-hold never leaves the device's button pressed.
    private var heldButtons: Set<HardwareButton> = []
    private var operationInFlight = false
    private var closing = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    init(handle: SessionHandle, namespace: DeviceNamespace) {
        self.handle = handle
        self.namespace = namespace
    }

    func perform(_ event: InteractivePointerEvent) async throws {
        guard !closing, !operationInFlight else {
            throw TrailError(
                code: .claimConflict,
                message: "Another interactive input operation is still in flight."
            )
        }
        operationInFlight = true
        defer { completeOperation() }
        let startsGesture = event.contacts.allSatisfy { $0.phase == .began }
        if startsGesture, active == nil || active?.gestureID != event.gestureID {
            if let abandoned = active {
                // One client drives one stream and sends frames in order, so a new gesture means
                // it gave up on the old one (a frame it never sent); holding the old claim would
                // refuse every touch until the stream closed.
                await cancelAndRelease(abandoned, context: "superseded by a new gesture")
            }
            let claimID = try await handle.acquireClaim(.interactiveInput)
            do {
                try await handle.access.performInteractivePointer(event)
                active = ActiveGesture(
                    gestureID: event.gestureID,
                    claimID: claimID,
                    sequence: event.sequence,
                    fingers: event.contacts.map { ActiveFinger(id: $0.id, point: $0.point) }
                )
            } catch {
                await handle.releaseClaim(claimID)
                throw error
            }
            return
        }
        guard var current = active,
              current.gestureID == event.gestureID,
              current.sequence < UInt64.max,
              event.sequence == current.sequence + 1,
              Self.isConsistent(event, with: current.fingers)
        else {
            // The client drops its gesture on any refused frame, so the gesture held here
            // ends too; otherwise its claim would refuse every later input.
            if let stale = active {
                await cancelAndRelease(stale, context: "out-of-order frame")
            }
            throw TrailError(
                code: .invalidArgument,
                message: "The pointer gesture frame is stale or out of order."
            )
        }
        do {
            try await handle.access.performInteractivePointer(event)
        } catch {
            await cancelAndRelease(current, context: "frame failure")
            throw error
        }
        if event.isFinal {
            active = nil
            await handle.releaseClaim(current.claimID)
        } else {
            current.sequence = event.sequence
            current.fingers = event.contacts
                .filter { $0.phase == .began || $0.phase == .moved }
                .map { ActiveFinger(id: $0.id, point: $0.point) }
            active = current
        }
    }

    /// A continuing frame lists every finger still down exactly once (`moved`, or lifting), may add
    /// fingers that begin on a free id, and never carries more than the maximum at once.
    private static func isConsistent(
        _ event: InteractivePointerEvent,
        with fingers: [ActiveFinger]
    ) -> Bool {
        let activeIDs = Set(fingers.map(\.id))
        var listedActive = Set<UInt8>()
        for contact in event.contacts {
            if activeIDs.contains(contact.id) {
                // A finger already down can no longer begin.
                guard contact.phase != .began else { return false }
                listedActive.insert(contact.id)
            } else {
                // An id that is not down can only enter with `began`.
                guard contact.phase == .began else { return false }
            }
        }
        return listedActive == activeIDs
            && event.fingerCount <= InteractivePointerEvent.maximumFingerCount
    }

    func performAtomic(_ command: ScreenStreamInteractiveCommand) async throws {
        guard !closing, !operationInFlight else {
            throw TrailError(
                code: .claimConflict,
                message: "An interactive pointer gesture or command is already active."
            )
        }
        operationInFlight = true
        defer { completeOperation() }
        if case let .button(button, phase) = command {
            try await performButton(button, phase: phase)
            return
        }
        if let abandoned = active {
            // The client sends a command only between gestures: a gesture still held here is one
            // whose end it never sent.
            await cancelAndRelease(abandoned, context: "superseded by a command")
        }

        let claimID = try await handle.acquireClaim(.interactiveInput)
        let startedAt = DispatchTime.now().uptimeNanoseconds
        do {
            if case let .foldDrive(drive) = command {
                try await handle.access.driveFold(drive)
            } else if case let .orientation(orientation) = command {
                try await handle.access.setDeviceOrientation(orientation)
            } else {
                let request = try command.inputRequest(on: namespace)
                let receipt = try await handle.access.performInput(request)
                logger.debug(
                    "Screen stream command performed",
                    [
                        "command": .public(request.action.summary.kind),
                        "completion": .public(request.completion.mode),
                        "action": .id(receipt.actionID),
                        "elapsed.ms": .public(Self.elapsedMilliseconds(since: startedAt)),
                    ]
                )
            }
            await handle.releaseClaim(claimID)
        } catch {
            logger.debug(
                "Screen stream command failed",
                [
                    "command": .private(String(describing: command)),
                    "namespace": .public(namespace),
                    "elapsed.ms": .public(Self.elapsedMilliseconds(since: startedAt)),
                    "error.code": .private((error as? TrailError)?.code.rawValue ?? "unknown"),
                    "error.type": .type(of: error),
                ]
            )
            await handle.releaseClaim(claimID)
            throw error
        }
    }

    /// A button edge does not interrupt a touch: a person can hold Volume while touching the
    /// screen. Each edge takes the input claim only for its own dispatch.
    private func performButton(_ button: HardwareButton, phase: HardwareButtonPhase) async throws {
        let claimID = try await handle.acquireClaim(.interactiveInput)
        do {
            try await handle.access.performHardwareButton(button, phase: phase)
            await handle.releaseClaim(claimID)
        } catch {
            await handle.releaseClaim(claimID)
            // A failed `down` may still have pressed; keep it to release at close. A failed `up`
            // stays held for the same reason.
            if phase == .down { heldButtons.insert(button) }
            throw error
        }
        switch phase {
        case .down: heldButtons.insert(button)
        case .up: heldButtons.remove(button)
        }
    }

    private func releaseHeldButtons(context: String) async {
        let held = heldButtons
        heldButtons.removeAll()
        for button in held {
            var claimID: String?
            do {
                claimID = try await handle.acquireClaim(.interactiveInput)
                try await handle.access.performHardwareButton(button, phase: .up)
            } catch {
                logger.debug(
                    "Best-effort hardware button release failed",
                    [
                        "context": .private(context),
                        "button": .public(button),
                        "error.type": .type(of: error),
                    ]
                )
            }
            if let claimID { await handle.releaseClaim(claimID) }
        }
    }

    func close() async {
        closing = true
        if operationInFlight {
            await withCheckedContinuation { continuation in
                idleWaiters.append(continuation)
            }
        }
        await releaseHeldButtons(context: "stream close")
        guard let active else { return }
        await cancelAndRelease(active, context: "stream close")
    }

    private func completeOperation() {
        operationInFlight = false
        let waiters = idleWaiters
        idleWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
    }

    private static func elapsedMilliseconds(since start: UInt64) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= start ? (now - start) / 1_000_000 : 0
    }

    private func cancelAndRelease(_ gesture: ActiveGesture, context: String) async {
        active = nil
        if gesture.sequence < UInt64.max {
            do {
                // One frame that cancels every finger still down, at its last point.
                try await handle.access.performInteractivePointer(InteractivePointerEvent(
                    gestureID: gesture.gestureID,
                    sequence: gesture.sequence + 1,
                    contacts: gesture.fingers.map {
                        try InteractivePointerContact(id: $0.id, phase: .cancelled, point: $0.point)
                    }
                ))
            } catch {
                logger.debug(
                    "Best-effort interactive pointer cancellation failed",
                    [
                        "context": .private(context),
                        "gesture": .id(gesture.gestureID),
                        "error.type": .type(of: error),
                    ]
                )
            }
        }
        await handle.releaseClaim(gesture.claimID)
    }
}

/// Which Session a stream shows: the identity `stream.opened` and every event carry.
struct ScreenStreamIdentity: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
}

/// Connection-scoped ownership of one long-lived screen stream: either with its own Runtime
/// Session handle (the mirror, which can also drive the device) or watching a Session it holds no
/// lease on (`watch`), which only shows the screen.
final class ScreenStreamController: Sendable {
    typealias CloseObserver = @Sendable (String) async -> Void

    private struct CloseState: Sendable {
        var task: Task<ScreenStreamRelease, Never>?
    }

    /// How the stream reaches its Session.
    private enum Access: Sendable {
        case owned(SessionHandle, ScreenStreamPointerController)
        /// No lease: nothing on the Session can be asked through it.
        case watching
    }

    let connectionID: String
    let identity: ScreenStreamIdentity
    let streamID: String
    /// The codec every chunk carries, announced in `stream.opened`.
    var codec: ScreenStreamCodec { stream.codec }
    /// A watch-only stream: no touches, no input, no lease.
    var isWatching: Bool {
        if case .watching = access { true } else { false }
    }

    private let access: Access
    private let stream: ScreenStream
    private let onClose: CloseObserver
    private let closeState = Mutex(CloseState())

    init(
        connectionID: String,
        openedSession: DaemonRuntimeService.OpenedSession,
        stream: ScreenStream,
        onClose: @escaping CloseObserver
    ) {
        self.connectionID = connectionID
        self.identity = ScreenStreamIdentity(
            deviceID: openedSession.snapshot.deviceID,
            sessionID: openedSession.snapshot.sessionID,
            generation: openedSession.snapshot.generation
        )
        self.streamID = stream.streamID
        self.access = .owned(
            openedSession.handle,
            ScreenStreamPointerController(
                handle: openedSession.handle,
                namespace: openedSession.snapshot.deviceID.namespace
            )
        )
        self.stream = stream
        self.onClose = onClose
    }

    /// A watch-only stream (`RuntimeCoordinator.watchScreenStream`).
    init(
        connectionID: String,
        watching stream: ScreenStream,
        onClose: @escaping CloseObserver
    ) {
        self.connectionID = connectionID
        self.identity = ScreenStreamIdentity(
            deviceID: stream.deviceID,
            sessionID: stream.sessionID,
            generation: stream.generation
        )
        self.streamID = stream.streamID
        self.access = .watching
        self.stream = stream
        self.onClose = onClose
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        try await stream.next()
    }

    func requestKeyframe() {
        stream.requestKeyframe()
    }

    /// The device's touches from anyone but this stream's own lease (`ScreenStream.touches`);
    /// none on a watch-only stream.
    var touches: AsyncStream<ScreenTouchEvent> { stream.touches }

    /// The stream is host-only: its readiness and liveness pings never start a Runner. A watch-only
    /// stream holds no lease to confirm: the Session it shows ends it when it retires.
    func ping() async throws {
        if case let .owned(handle, _) = access {
            _ = try await handle.access.confirmLeaseReadiness()
        }
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try await pointer().perform(event)
    }

    func performInteractiveCommand(_ command: ScreenStreamInteractiveCommand) async throws {
        try await pointer().performAtomic(command)
    }

    private func pointer() throws -> ScreenStreamPointerController {
        switch access {
        case let .owned(_, pointer):
            return pointer
        case .watching:
            throw TrailError(
                code: .inputUnsupported,
                message: "This screen stream only watches the device: it takes no input.",
                details: [.init(key: "reason", value: "watch_only")]
            )
        }
    }

    func close(reason: SessionHoldReleaseReason) async -> ScreenStreamRelease {
        let task = closeState.withLock { state -> Task<ScreenStreamRelease, Never> in
            if let task = state.task {
                return task
            }

            let connectionID = self.connectionID
            let streamID = self.streamID
            let identity = self.identity
            let stream = self.stream
            let access = self.access
            let onClose = self.onClose
            let task = Task {
                if case let .owned(handle, pointer) = access {
                    await pointer.close()
                    await stream.close()
                    await handle.close()
                } else {
                    await stream.close()
                }
                await onClose(connectionID)
                return ScreenStreamRelease(
                    connectionID: connectionID,
                    streamID: streamID,
                    deviceID: identity.deviceID,
                    sessionID: identity.sessionID,
                    generation: identity.generation,
                    reason: reason
                )
            }
            state.task = task
            return task
        }
        return await task.value
    }
}
