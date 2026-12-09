import Synchronization

/// A touch on the device's screen, published live to every mirror of the device: an action with
/// its whole path (sent by the CLI, MCP, a script or the desktop through the API), or one phase
/// of a mirror's live pointer. A mirror draws it as it draws its own touch (`TouchTrail`); it never
/// receives a touch that it sent itself.
public enum ScreenTouchEvent: Sendable, Hashable {
    case gesture(ScreenTouchGesture)
    case pointer(ScreenTouchPointer)
}

/// Who made a touch: the client behind the lease that dispatched it.
public struct ScreenTouchAuthor: Sendable, Hashable {
    public let kind: SessionClientKind
    public let instanceID: String
    /// The client's display name (data); nil when it sent none.
    public let name: String?

    public init(kind: SessionClientKind, instanceID: String, name: String?) {
        self.kind = kind
        self.instanceID = instanceID
        self.name = name
    }
}

/// Where a touch comes from: whether a person or an agent drives, and which client.
struct ScreenTouchOrigin: Sendable, Hashable {
    let driver: ScreenVideoAction.Driver
    let author: ScreenTouchAuthor
}

public enum ScreenTouchKind: String, Codable, Sendable, Hashable, CaseIterable {
    case tap
    case doubleTap
    case longPress
    case swipe
    case drag
}

/// An action whose whole path is known when it is dispatched. Points are upright and normalized,
/// each at milliseconds from the finger going down; the finger lifts at
/// `max(durationMilliseconds, last point)`.
public struct ScreenTouchGesture: Sendable, Hashable {
    public struct Point: Sendable, Hashable {
        public let x: Double
        public let y: Double
        public let ms: UInt64

        public init(x: Double, y: Double, ms: UInt64) {
            self.x = x
            self.y = y
            self.ms = ms
        }
    }

    /// The action's id (`InputActionRequest.actionID`).
    public let touchID: String
    public let kind: ScreenTouchKind
    public let driver: ScreenVideoAction.Driver
    public let points: [Point]
    public let durationMilliseconds: UInt64
    /// The client that made the touch; nil only for a touch built without one (tests).
    public let author: ScreenTouchAuthor?

    public init(
        touchID: String,
        kind: ScreenTouchKind,
        driver: ScreenVideoAction.Driver,
        points: [Point],
        durationMilliseconds: UInt64,
        author: ScreenTouchAuthor? = nil
    ) {
        self.touchID = touchID
        self.kind = kind
        self.driver = driver
        self.points = points
        self.durationMilliseconds = durationMilliseconds
        self.author = author
    }

    /// The touch a physical action makes, or nil for one without a point on the screen (typing,
    /// keys, Home, buttons). `point` stands for an element action's resolved point.
    static func path(
        for action: PhysicalInputAction
    ) -> (kind: ScreenTouchKind, points: [Point], durationMilliseconds: UInt64)? {
        func at(_ point: NormalizedPoint, _ ms: UInt64) -> Point { Point(x: point.x, y: point.y, ms: ms) }
        switch action {
        case let .tap(point):
            return (.tap, [at(point, 0)], 0)
        case let .doubleTap(point):
            return (.doubleTap, [at(point, 0)], 0)
        case let .longPress(point, duration):
            return (.longPress, [at(point, 0), at(point, duration.milliseconds)], duration.milliseconds)
        case let .swipe(from, to, duration):
            return (.swipe, [at(from, 0), at(to, duration.milliseconds)], duration.milliseconds)
        case let .drag(from, to, hold, move):
            let total = hold.milliseconds &+ move.milliseconds
            return (.drag, [at(from, 0), at(from, hold.milliseconds), at(to, total)], total)
        case .typeFocused, .pressKey, .home, .back, .appSwitcher, .shake, .pressButton:
            return nil
        case .multiTouch:
            // Where the fingers land depends on the screen's shape, which the platform knows: it
            // reports one touch per finger (`MultiTouchGesture.performedTouches`) once played.
            return nil
        }
    }

    /// A touch the platform reports it made (`PlatformActionResult.touches`).
    init(performed touch: PerformedTouch, touchID: String, origin: ScreenTouchOrigin) {
        self.init(
            touchID: touchID,
            kind: touch.kind,
            driver: origin.driver,
            points: touch.points.map { Point(x: $0.x, y: $0.y, ms: $0.ms) },
            durationMilliseconds: touch.durationMilliseconds,
            author: origin.author
        )
    }

    /// Whether the action's touch is already known before it is dispatched, and so published
    /// then: a physical action with its points. Everything else (an element action, the focus tap
    /// of typing, Back's edge swipe) is published from what the platform reports it touched.
    static func isKnownBeforeDispatch(_ action: InputAction) -> Bool {
        guard case let .physical(physical) = action else { return false }
        return path(for: physical) != nil
    }
}

/// One frame of a mirror's live pointer, as that mirror sent it: every finger of the frame with
/// its own phase, so a watcher draws one trail per finger and sees one lift while the other holds.
public struct ScreenTouchPointer: Sendable, Hashable {
    public let gestureID: String
    /// Every finger of the frame (`InteractivePointerEvent.contacts`), in the sender's order.
    public let contacts: [InteractivePointerContact]
    public let driver: ScreenVideoAction.Driver
    /// The mirror's client; nil only for a pointer built without one (tests).
    public let author: ScreenTouchAuthor?

    public init(
        gestureID: String,
        contacts: [InteractivePointerContact],
        driver: ScreenVideoAction.Driver,
        author: ScreenTouchAuthor? = nil
    ) {
        self.gestureID = gestureID
        self.contacts = contacts
        self.driver = driver
        self.author = author
    }
}

/// The device's open screen streams, each with its own bounded queue of touches. Publishing never
/// waits: a queue that is full drops its oldest touch, so a slow mirror never holds the input
/// back. Sendable, so a mutation publishes at the moment it dispatches, off the Session's actor.
final class ScreenTouchHub: Sendable {
    /// Touches a mirror may lag behind by before the oldest go.
    static let capacity = 64

    private struct Subscriber: Sendable {
        let leaseID: String
        let continuation: AsyncStream<ScreenTouchEvent>.Continuation
    }

    private let subscribers = Mutex<[String: Subscriber]>([:])
    private let deviceID: String

    init(deviceID: String) {
        self.deviceID = deviceID
    }

    /// The touches for the stream `streamID`, opened under `leaseID`: everything published after
    /// this call, except what that lease itself sent.
    func subscribe(streamID: String, leaseID: String) -> AsyncStream<ScreenTouchEvent> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: ScreenTouchEvent.self,
            bufferingPolicy: .bufferingNewest(Self.capacity)
        )
        continuation.onTermination = { [weak self] _ in
            self?.subscribers.withLock { _ = $0.removeValue(forKey: streamID) }
        }
        subscribers.withLock { $0[streamID] = Subscriber(leaseID: leaseID, continuation: continuation) }
        return stream
    }

    func unsubscribe(streamID: String) {
        let subscriber = subscribers.withLock { $0.removeValue(forKey: streamID) }
        subscriber?.continuation.finish()
    }

    /// Hands `event` to every stream but those of the lease that sent it.
    func publish(_ event: ScreenTouchEvent, originLeaseID: String) {
        let targets = subscribers.withLock { subscribers in
            subscribers.filter { $0.value.leaseID != originLeaseID }
        }
        for (streamID, subscriber) in targets {
            switch subscriber.continuation.yield(event) {
            case .enqueued:
                continue
            case let .dropped(oldest):
                RuntimeLog.debug(
                    category: "touch",
                    "Mirror touch queue full; oldest dropped device=\(deviceID, privacy: .id) stream=\(streamID, privacy: .id) dropped=\(String(describing: oldest), privacy: .private)"
                )
            case .terminated:
                subscribers.withLock { _ = $0.removeValue(forKey: streamID) }
            @unknown default:
                RuntimeLog.debug(
                    category: "touch",
                    "Mirror touch delivery returned an unknown result device=\(deviceID, privacy: .id) stream=\(streamID, privacy: .id)"
                )
            }
        }
    }
}
