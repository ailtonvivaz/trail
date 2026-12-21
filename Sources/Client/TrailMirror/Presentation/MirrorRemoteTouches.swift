import CoreGraphics
import Foundation
import Observation
import TrailClient
import TrailLogging
import TrailMedia

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

/// The touches someone else dispatched on the device (the CLI, MCP, a script, another mirror),
/// as the daemon sends them (`stream.touch`), drawn like the mirror's own touch (`TouchTrail`):
/// an action with its whole path plays over its length from the moment it arrives; another
/// mirror's pointer follows its phases. A value with the clock passed in, so it is tested
/// without one.
///
/// Each client that made a touch also has one cursor (`cursors(at:)`): lit on its finger while its
/// action plays, then dimmed where the action ended for as long as the client still uses the
/// device (`setPresent`), and sliding from there to its next action.
public struct MirrorRemoteTouchSet: Equatable {
    public init() {}

    /// More touches than this at once is noise: the oldest goes.
    public static let maximumCount = 8
    /// The second tap of a double tap, after the first.
    public static let doubleTapGapSeconds = TouchTrail.doubleTapGapSeconds
    /// A pointer whose mirror went away mid-gesture stops showing after this long without a phase.
    public static let abandonedPointerSeconds = 5.0

    private enum Shape: Equatable {
        /// An action: its whole path, from `start`.
        case path([TouchTrail.PathPoint], duration: TimeInterval)
        /// Another mirror's pointer, stamped on the mirror's clock as its phases arrive.
        case live(TouchTrail, lastPhaseAt: TimeInterval)
    }

    private struct Entry: Equatable {
        let id: String
        let start: TimeInterval
        var shape: Shape
        /// The client that made it; nil when the daemon could not name it.
        var author: TrailClientAuthor?
        /// Whether its client's cursor rides it: the second tap of a double tap keeps its
        /// client's color but the cursor stays with the first.
        var showsTag = true
        /// The cursor's slide to this action from where it stood by.
        var approach: Approach?
    }

    /// A cursor's slide from where it stood (`from`) to an action's first point, over
    /// `start ..< end`. A touch that stays put (tap, long press) plays from `start`, the cursor
    /// catching up with it; one that moves (swipe, drag) plays from `end`, so its trail starts
    /// under the cursor.
    private struct Approach: Equatable {
        let from: CGPoint
        let start: TimeInterval
        let end: TimeInterval
    }

    /// Where a client's last action ended: its cursor stands by there.
    private struct Marker: Equatable {
        var author: TrailClientAuthor
        var rest: CGPoint
    }

    /// One client's cursor: the mirror's own touch pointer in the client's color with its name
    /// beside it. One per client, never two: lit and pressed while its action plays, dimmed to
    /// `standbyOpacity` where the action ended while the client still uses the device. While the
    /// client has more fingers down, each of the others has a ring of its own without the name
    /// (`showsName == false`), gone the moment its finger lifts.
    public struct Cursor: Equatable, Identifiable {
        /// The client's instance id; `<instance>|<finger>` for a ring of another finger.
        public let id: String
        public let author: TrailClientAuthor
        /// Upright, normalized.
        public let point: CGPoint
        public let opacity: Double
        /// Its finger is down.
        public let pressed: Bool
        /// The client's name beside it: the client's one cursor, not another finger's ring.
        public let showsName: Bool

        public init(
            id: String,
            author: TrailClientAuthor,
            point: CGPoint,
            opacity: Double,
            pressed: Bool,
            showsName: Bool = true
        ) {
            self.id = id
            self.author = author
            self.point = point
            self.opacity = opacity
            self.pressed = pressed
            self.showsName = showsName
        }
    }

    /// How long a cursor stays lit after its action's trail ends, the last part of it dimming.
    public static let tagLingerSeconds = 0.9
    public static let tagFadeSeconds = 0.3
    /// A cursor standing by.
    public static let standbyOpacity = 0.25
    /// A cursor's slide to its next action: short, so a moving touch is drawn barely late.
    public static let slideSeconds = 0.18
    /// An action that starts this near (normalized) where the cursor stands plays with no slide.
    public static let slideMinimumDistance = 0.01
    /// Past this many remembered places, those of clients no longer here go.
    public static let maximumMarkerCount = 32

    private var entries: [Entry] = []
    private var markers: [String: Marker] = [:]
    /// The clients using the device now (the daemon's `deviceDrivers`): only theirs stand by.
    private var present: Set<String> = []

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// Whether any cursor stands by: something shows with no touch playing.
    public var hasStandby: Bool { markers.keys.contains(where: present.contains) }

    /// `slides` false (Reduce Motion): a cursor is at its next action at once.
    public mutating func receive(_ touch: ScreenTouch, at now: TimeInterval, slides: Bool = true) {
        switch touch.kind {
        case .pointer:
            // One trail per finger: a frame lists every finger down, each with its own phase, so
            // one finger lifting leaves the others drawing.
            for contact in touch.contacts {
                let point = CGPoint(x: contact.point.x, y: contact.point.y)
                let id = Self.fingerID(touchID: touch.touchID, contactID: contact.id)
                let index = entries.firstIndex { $0.id == id }
                var trail = TouchTrail()
                if let index, case let .live(current, _) = entries[index].shape { trail = current }
                switch contact.phase {
                case .began:
                    // A finger id reused after its finger lifted starts a new trail.
                    trail = TouchTrail()
                    trail.began(at: point, time: now)
                case .moved:
                    // A `began` the daemon dropped for a lagging mirror: the trail starts here.
                    if trail.isEmpty { trail.began(at: point, time: now) } else { trail.moved(to: point, time: now) }
                case .ended, .cancelled:
                    if trail.isEmpty { trail.began(at: point, time: now) }
                    trail.ended(at: point, time: now)
                }
                if let index {
                    entries[index].shape = .live(trail, lastPhaseAt: now)
                    entries[index].author = touch.author ?? entries[index].author
                } else {
                    append(Entry(
                        id: id,
                        start: now,
                        shape: .live(trail, lastPhaseAt: now),
                        author: touch.author
                    ))
                }
            }
            // Another mirror's pointer is followed live, never slid to; its client stands by
            // where its first finger is.
            if let first = touch.contacts.first, let author = touch.author ?? entries.last(where: {
                $0.id == Self.fingerID(touchID: touch.touchID, contactID: first.id)
            })?.author {
                markers[author.instanceID] = Marker(
                    author: author,
                    rest: CGPoint(x: first.point.x, y: first.point.y)
                )
            }
        case .tap, .doubleTap, .longPress, .swipe, .drag:
            guard let first = touch.points.first else { return }
            let path = touch.points.map {
                TouchTrail.PathPoint(point: CGPoint(x: $0.x, y: $0.y), seconds: Double($0.milliseconds) / 1000)
            }
            let duration = Double(touch.durationMilliseconds ?? 0) / 1000
            // From where the cursor shows now: mid-path when its last action still plays.
            var approach: Approach?
            if slides, let author = touch.author, let from = cursor(of: author.instanceID, at: now)?.point,
               hypot(first.x - from.x, first.y - from.y) > Self.slideMinimumDistance
            {
                approach = Approach(from: from, start: now, end: now + Self.slideSeconds)
            }
            // A trail that started while its cursor still slid in would read as a second finger.
            let moves = touch.kind == .swipe || touch.kind == .drag
            let start = moves ? approach?.end ?? now : now
            append(Entry(
                id: touch.touchID,
                start: start,
                shape: .path(path, duration: duration),
                author: touch.author,
                approach: approach
            ))
            if touch.kind == .doubleTap {
                // One cursor for the two taps: the first one's.
                append(Entry(
                    id: touch.touchID + "#2",
                    start: start + Self.doubleTapGapSeconds,
                    shape: .path(path, duration: duration),
                    author: touch.author,
                    showsTag: false
                ))
            }
            if let author = touch.author, let last = path.last {
                markers[author.instanceID] = Marker(author: author, rest: last.point)
            }
        }
    }

    /// The entry of one finger of a live pointer: the first finger keeps the gesture's id, the
    /// others take `<gesture>#<n>` (the id the platform uses for performed touches).
    private static func fingerID(touchID: String, contactID: UInt8) -> String {
        contactID == 0 ? touchID : "\(touchID)#\(Int(contactID) + 1)"
    }

    /// What shows at `now`, each with the ring under the finger (no pointer stands for it).
    public func moments(at now: TimeInterval) -> [TouchTrailMoment] {
        authoredMoments(at: now).map(\.moment)
    }

    /// `moments(at:)` with the client that made each one, for its color.
    public func authoredMoments(at now: TimeInterval) -> [(moment: TouchTrailMoment, author: TrailClientAuthor?)] {
        entries.compactMap { entry in
            Self.moment(of: entry, at: now).map { ($0, entry.author) }
        }
    }

    /// Each client's cursor at `now`, in a stable order: on its action while one plays (sliding
    /// to it first), else standing by where its last one ended, while the client is present.
    public func cursors(at now: TimeInterval) -> [Cursor] {
        markers.keys.sorted().flatMap { id -> [Cursor] in
            guard let main = cursor(of: id, at: now) else { return [] }
            return [main] + otherFingers(of: id, besides: main, at: now)
        }
    }

    /// The rings of a client's other fingers down at `now` on another mirror's live pointer.
    private func otherFingers(of id: String, besides main: Cursor, at now: TimeInterval) -> [Cursor] {
        guard main.pressed else { return [] }
        let mainEntry = entries.last {
            $0.showsTag && $0.author?.instanceID == id && ($0.approach?.start ?? $0.start) <= now
        }
        return entries.compactMap { entry in
            guard entry.id != mainEntry?.id, entry.author?.instanceID == id, entry.start <= now,
                  case let .live(trail, _) = entry.shape, trail.liftTime == nil,
                  let point = Self.finger(of: entry, at: now)
            else { return nil }
            return Cursor(
                id: "\(id)|\(entry.id)",
                author: entry.author ?? main.author,
                point: point,
                opacity: 1,
                pressed: true,
                showsName: false
            )
        }
    }

    private func cursor(of id: String, at now: TimeInterval) -> Cursor? {
        guard let marker = markers[id] else { return nil }
        let entry = entries.last {
            $0.showsTag && $0.author?.instanceID == id && ($0.approach?.start ?? $0.start) <= now
        }
        guard let entry, now < Self.tagEnd(of: entry) else {
            guard present.contains(id) else { return nil }
            return Cursor(id: id, author: marker.author, point: marker.rest, opacity: Self.standbyOpacity, pressed: false)
        }
        let author = entry.author ?? marker.author
        if let approach = entry.approach, now < approach.end, let to = Self.firstPoint(of: entry) {
            let u = min(1, max(0, (now - approach.start) / (approach.end - approach.start)))
            let eased = u * u * (3 - 2 * u)
            let point = CGPoint(
                x: approach.from.x + (to.x - approach.from.x) * eased,
                y: approach.from.y + (to.y - approach.from.y) * eased
            )
            return Cursor(id: id, author: author, point: point, opacity: Self.opacity(lit: eased), pressed: false)
        }
        guard let point = Self.finger(of: entry, at: now) else { return nil }
        let lit = min(1, max(0, (Self.tagEnd(of: entry) - now) / Self.tagFadeSeconds))
        // Any of the client's fingers down: a double tap's second tap presses it again.
        let pressed = entries.contains {
            $0.author?.instanceID == id && $0.start <= now && (Self.trailEnd(of: $0).map { now <= $0 } ?? true)
        }
        return Cursor(id: id, author: author, point: point, opacity: Self.opacity(lit: lit), pressed: pressed)
    }

    /// The clients using the device now. One that left has no cursor once its last touch has
    /// faded; where it stood is kept, so it stands by there again if it comes back (presence
    /// can arrive after a touch, and is empty while nothing follows it).
    public mutating func setPresent(_ instanceIDs: Set<String>) {
        present = instanceIDs
        // Clients come and go for as long as the app runs: the places of the absent are bounded.
        guard markers.count > Self.maximumMarkerCount else { return }
        let playing = Set(entries.compactMap { $0.author?.instanceID })
        markers = markers.filter { present.contains($0.key) || playing.contains($0.key) }
    }

    private static func opacity(lit: Double) -> Double {
        standbyOpacity + (1 - standbyOpacity) * lit
    }

    private static func firstPoint(of entry: Entry) -> CGPoint? {
        switch entry.shape {
        case let .path(path, _): path.first?.point
        case let .live(trail, _): trail.samples.first?.point
        }
    }

    private static func finger(of entry: Entry, at now: TimeInterval) -> CGPoint? {
        switch entry.shape {
        case let .path(path, _):
            return TouchTrail.point(of: path, at: now - entry.start)
        case let .live(trail, _):
            return trail.samples.last { $0.time <= now }?.point ?? trail.samples.first?.point
        }
    }

    private static func moment(of entry: Entry, at now: TimeInterval) -> TouchTrailMoment? {
        switch entry.shape {
        case let .path(path, duration):
            guard now >= entry.start else { return nil }
            let elapsed = now - entry.start
            let trail = TouchTrail.replaying(path, duration: duration, at: elapsed)
            guard trail.isVisible(at: elapsed) else { return nil }
            return TouchTrailMoment(trail: trail, time: elapsed)
        case let .live(trail, _):
            guard trail.isVisible(at: now) else { return nil }
            return TouchTrailMoment(trail: trail, time: now)
        }
    }

    /// Drops what no longer shows at `now`.
    public mutating func prune(at now: TimeInterval) {
        entries.removeAll { Self.expiry(of: $0) <= now }
    }

    /// When the next touch stops showing; nil with none.
    public var nextExpiry: TimeInterval? {
        entries.map(Self.expiry(of:)).min()
    }

    /// Forgets every touch. Where each client's cursor stands stays: the stream's end says
    /// nothing of who uses the device, and a mirror that reconnects shows them standing by again.
    public mutating func clear() {
        entries.removeAll()
    }

    private mutating func append(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        entries.append(entry)
        // Past the cap the oldest action goes first: a pointer still down keeps its trail, or
        // its next phase would start it over mid-gesture.
        while entries.count > Self.maximumCount {
            let index = entries.firstIndex { !Self.isPointerDown($0) } ?? 0
            entries.remove(at: index)
        }
    }

    private static func isPointerDown(_ entry: Entry) -> Bool {
        if case let .live(trail, _) = entry.shape { return trail.liftTime == nil }
        return false
    }

    /// When the trail stops drawing; nil for a pointer still down.
    private static func trailEnd(of entry: Entry) -> TimeInterval? {
        switch entry.shape {
        case let .path(path, duration):
            entry.start + TouchTrail.length(of: path, duration: duration)
        case let .live(trail, _):
            trail.liftTime
        }
    }

    /// When its cursor is back to standing by: a moment after the trail ends.
    private static func tagEnd(of entry: Entry) -> TimeInterval {
        trailEnd(of: entry).map { $0 + tagLingerSeconds } ?? expiry(of: entry)
    }

    /// When it stops showing at all: its trail's tail, or its name's linger when longer.
    private static func expiry(of entry: Entry) -> TimeInterval {
        guard let end = trailEnd(of: entry) else {
            if case let .live(_, lastPhaseAt) = entry.shape { return lastPhaseAt + abandonedPointerSeconds }
            return entry.start
        }
        let tag = entry.showsTag && entry.author != nil ? tagLingerSeconds : 0
        return end + max(TouchTrail.tailSeconds, tag)
    }
}

/// The device's remote touches for its mirrors (2D and 3D), on the mirrors' clock, cleared
/// once each has faded.
@MainActor
@Observable
public final class MirrorRemoteTouches {
    public private(set) var touches = MirrorRemoteTouchSet()
    /// The client whose touch came last: the presence ring takes its color.
    public private(set) var lastAuthor: TrailClientAuthor?
    /// Gestures received from another client, ever: the presence button bounces on each change
    /// (a count, since a bounce needs a value that differs). One per gesture: a live pointer counts
    /// when it goes down, not on every move; a touch without an author is not a client's.
    public private(set) var receivedCount = 0
    /// Each client's shape and color, shared with the presence ring and pill.
    public let appearances: DriverAppearanceRegistry
    @ObservationIgnored private var cleanup: Task<Void, Never>?

    public init(appearances: DriverAppearanceRegistry = DriverAppearanceRegistry()) {
        self.appearances = appearances
    }

    public var isEmpty: Bool { touches.isEmpty }

    /// A restricted screen can receive previews of gestures the device will reject.
    public var isSuppressed = false {
        didSet { if isSuppressed { clear() } }
    }

    public func receive(_ touch: ScreenTouch) {
        guard !isSuppressed else { return }
        if touch.author != nil, touch.kind != .pointer || touch.contacts.contains(where: { $0.phase == .began }) {
            receivedCount += 1
        }
        if let author = touch.author {
            appearances.register(author)
            lastAuthor = author
        }
        touches.receive(
            touch,
            at: MirrorTouchClock.now,
            slides: !Self.reducesMotion
        )
        scheduleCleanup()
    }

    public func moments(at now: TimeInterval) -> [TouchTrailMoment] {
        touches.moments(at: now)
    }

    /// The clients using the device now, as the daemon pushes them (`DevicePresenceController`):
    /// each one's cursor stands by between its actions, and goes when the client does.
    public func presenceChanged(_ instanceIDs: Set<String>) {
        touches.setPresent(instanceIDs)
    }

    /// The touches showing at `now`, each in its client's color, for the 3D mirror's screen texture (a touch
    /// without an author keeps the surface's accent color and its ring; a client's cursor is the
    /// ring of its own).
    public func coloredMoments(at now: TimeInterval) -> [TouchTrailMoment] {
        touches.authoredMoments(at: now).map { moment, author in
            var moment = moment
            let appearance = author.flatMap { appearances.appearance(for: $0.instanceID) }
            moment.color = appearance?.color.cgColor
            moment.drawsRing = appearance == nil
            return moment
        }
    }

    /// A stream that reconnects or closes forgets what it was showing.
    public func clear() {
        cleanup?.cancel()
        cleanup = nil
        touches.clear()
    }

    /// Reduce Motion: a cursor is at its client's next action at once, with no slide.
    private static var reducesMotion: Bool {
        #if canImport(AppKit)
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
            UIAccessibility.isReduceMotionEnabled
        #endif
    }

    private func scheduleCleanup() {
        cleanup?.cancel()
        guard let expiry = touches.nextExpiry else {
            cleanup = nil
            return
        }
        let delay = max(0, expiry - MirrorTouchClock.now)
        cleanup = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch is CancellationError {
                MirrorLog.input.debug("Mirror remote touch cleanup rescheduled by a newer touch")
                return
            } catch {
                MirrorLog.input.debug(
                    "Mirror remote touch cleanup failed code=\(error: error)"
                )
                return
            }
            self?.prune()
        }
    }

    private func prune() {
        touches.prune(at: MirrorTouchClock.now)
        scheduleCleanup()
    }
}
