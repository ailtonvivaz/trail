import CoreGraphics
import Foundation
import TrailClient

/// Preserves pointer lifecycle ordering while bounding backpressure to one acknowledged frame.
/// A frame lists every finger down, each with its own phase. Only consecutive all-`moved` frames
/// over the same fingers coalesce; any frame with a began/ended/cancelled contact is never dropped.
/// A gesture that begins while the last one's frames are still on their way waits behind them, so a
/// quick second tap (a double tap) is never lost.
@MainActor
public final class ScreenPointerPump {
    public init() {}

    public typealias Sender = @Sendable (ScreenPointerEvent) async throws -> Void
    public typealias FailureHandler = @MainActor @Sendable (any Error) -> Void

    private struct Gesture {
        let id: String
        let sender: Sender
        let failureHandler: FailureHandler
        var nextSequence: UInt64 = 1
        /// Fingers down after every frame accepted so far (last known points), in `began` order.
        var down: [ScreenPointerContact]
        /// Accepted frames not yet handed to the sender.
        var queue: [[ScreenPointerContact]] = []
        /// The last frame lifting every finger was accepted: no more frames.
        var closed = false
        /// A moved frame was accepted: lets `end` keep the final drag position as a move.
        var hasMoved = false
    }

    /// The newest gesture: the one that takes frames until it closes.
    private var gesture: Gesture?
    /// Closed gestures whose frames are still on their way, oldest first; they go before `gesture`.
    private var closedGestures: [Gesture] = []
    private var drainTask: Task<Void, Never>?

    /// A finger is down, or frames of a gesture are still on their way.
    public var isActive: Bool { gesture != nil || !closedGestures.isEmpty }

    // MARK: Frame API

    /// One frame of the live gesture: every finger down, each with its phase. With no gesture active
    /// every contact must be `.began` (starts a gesture). With one active the frame must list every
    /// active finger (moved/ended/cancelled) plus any new `.began` ones, at most 5 down. False = refused.
    @discardableResult
    public func send(
        frame contacts: [ScreenPointerContact],
        sender: @escaping Sender,
        onFailure: @escaping FailureHandler
    ) -> Bool {
        guard (1 ... ScreenPointerEvent.maximumFingerCount).contains(contacts.count),
              Set(contacts.map(\.id)).count == contacts.count
        else { return false }

        if var current = gesture, !current.closed {
            let downIDs = Set(current.down.map(\.id))
            for contact in contacts {
                if downIDs.contains(contact.id) {
                    guard contact.phase != .began else { return false }
                } else {
                    guard contact.phase == .began else { return false }
                }
            }
            guard Set(contacts.map(\.id)).isSuperset(of: downIDs) else { return false }
            apply(contacts, to: &current)
            gesture = current
        } else {
            guard contacts.allSatisfy({ $0.phase == .began }) else { return false }
            if let closed = gesture {
                closedGestures.append(closed)
            }
            var created = Gesture(
                id: UUID().uuidString.lowercased(),
                sender: sender,
                failureHandler: onFailure,
                down: []
            )
            apply(contacts, to: &created)
            gesture = created
        }
        scheduleDrain()
        return true
    }

    /// Cancels every finger still down at its last point (no-op with no gesture).
    public func cancel() {
        guard var gesture, !gesture.closed else { return }
        // The cancel supersedes any queued plain moves: drop them, keep began/ended frames in order.
        while let last = gesture.queue.last, Self.isAllMoved(last) {
            gesture.queue.removeLast()
        }
        let cancelled = gesture.down.compactMap { finger -> ScreenPointerContact? in
            do {
                return try ScreenPointerContact(id: finger.id, phase: .cancelled, point: finger.point)
            } catch {
                // Ids and points were valid when the finger landed; a finger left out here makes the
                // daemon refuse the cancel as inconsistent, so it is logged.
                MirrorLog.input.debug("Pointer cancel left a finger out id=\(Int(finger.id), privacy: .public) error=\(error: error)")
                return nil
            }
        }
        apply(cancelled, to: &gesture)
        self.gesture = gesture
        scheduleDrain()
    }

    public func cancelAndWait() async {
        cancel()
        let task = drainTask
        await task?.value
    }

    // MARK: Sugar: N fingers that come down, move and lift together (ids 0...N-1)

    @discardableResult
    public func begin(
        at point: CGPoint,
        sender: @escaping Sender,
        onFailure: @escaping FailureHandler
    ) -> Bool {
        begin(points: [point], sender: sender, onFailure: onFailure)
    }

    /// Begins a gesture of 1...5 fingers moving together; `points` is every finger, in order, and
    /// its count is the gesture's for every later phase. Refused (false) while a gesture is active
    /// or when the count is outside 1...5.
    @discardableResult
    public func begin(
        points: [CGPoint],
        sender: @escaping Sender,
        onFailure: @escaping FailureHandler
    ) -> Bool {
        guard gesture?.closed != false, let contacts = Self.contacts(points, phase: .began) else { return false }
        return send(frame: contacts, sender: sender, onFailure: onFailure)
    }

    public func move(to point: CGPoint) {
        move(to: [point])
    }

    /// Moves every finger. The latest full set wins when moves coalesce; a set whose count is not
    /// the gesture's is ignored.
    public func move(to points: [CGPoint]) {
        guard let gesture, !gesture.closed, points.count == gesture.down.count,
              let contacts = Self.contacts(points, phase: .moved, ids: gesture.down.map(\.id))
        else { return }
        sendSugar(contacts)
    }

    public func end(at point: CGPoint) {
        end(at: [point])
    }

    public func end(at points: [CGPoint]) {
        guard let gesture, !gesture.closed, points.count == gesture.down.count else { return }
        let ids = gesture.down.map(\.id)
        guard let ended = Self.contacts(points, phase: .ended, ids: ids) else {
            cancel()
            return
        }
        // Preserve the final drag position as a move before lifting the pointers. A tap has no
        // move and therefore remains exactly began -> ended.
        if gesture.hasMoved, let moved = Self.contacts(points, phase: .moved, ids: ids) {
            sendSugar(moved)
        }
        sendSugar(ended)
    }

    // MARK: Internals

    private func sendSugar(_ contacts: [ScreenPointerContact]) {
        guard let gesture else { return }
        // The gesture already holds its sender: the closures here are never read.
        send(frame: contacts, sender: gesture.sender, onFailure: gesture.failureHandler)
    }

    private static func contacts(
        _ points: [CGPoint],
        phase: ScreenPointerPhase,
        ids: [UInt8]? = nil
    ) -> [ScreenPointerContact]? {
        guard (1 ... ScreenPointerEvent.maximumFingerCount).contains(points.count) else { return nil }
        var result: [ScreenPointerContact] = []
        for (index, point) in points.enumerated() {
            do {
                let normalized = try NormalizedPoint(x: point.x, y: point.y)
                result.append(try ScreenPointerContact(id: ids?[index] ?? UInt8(index), phase: phase, point: normalized))
            } catch {
                MirrorLog.input.debug("Pointer frame dropped: a finger is not a valid contact error=\(error: error)")
                return nil
            }
        }
        return result
    }

    private static func isAllMoved(_ frame: [ScreenPointerContact]) -> Bool {
        frame.allSatisfy { $0.phase == .moved }
    }

    /// Records an already validated frame: updates the fingers down and queues it, merging it into
    /// the last queued frame only when both are all-moved over the same fingers.
    private func apply(_ contacts: [ScreenPointerContact], to gesture: inout Gesture) {
        var down: [ScreenPointerContact] = []
        let known = gesture.down
        for contact in contacts where contact.phase == .began || contact.phase == .moved {
            down.append(contact)
        }
        // Keep `began` order for fingers that were already down.
        let order = known.map(\.id)
        down.sort { lhs, rhs in
            let l = order.firstIndex(of: lhs.id) ?? Int.max
            let r = order.firstIndex(of: rhs.id) ?? Int.max
            return l < r
        }
        gesture.down = down
        if down.isEmpty { gesture.closed = true }
        if contacts.contains(where: { $0.phase == .moved }) { gesture.hasMoved = true }

        if Self.isAllMoved(contacts), let last = gesture.queue.last, Self.isAllMoved(last),
           Set(last.map(\.id)) == Set(contacts.map(\.id)) {
            gesture.queue[gesture.queue.count - 1] = contacts
        } else {
            gesture.queue.append(contacts)
        }
    }

    private func scheduleDrain() {
        guard drainTask == nil else { return }
        drainTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while !Task.isCancelled {
            let event: ScreenPointerEvent
            let gestureID: String
            let sender: Sender
            let failureHandler: FailureHandler
            do {
                guard let next = try nextEvent() else {
                    drainTask = nil
                    return
                }
                event = next.event
                gestureID = next.gestureID
                sender = next.sender
                failureHandler = next.failureHandler
            } catch {
                let failureHandler = (closedGestures.first ?? gesture)?.failureHandler
                finish(closedGestures.first?.id ?? gesture?.id)
                failureHandler?(error)
                continue
            }

            do {
                try await sender(event)
            } catch {
                finish(gestureID)
                failureHandler(error)
                continue
            }

            if event.isFinal {
                finish(gestureID)
            }
        }
        gesture = nil
        closedGestures = []
        drainTask = nil
    }

    /// The gesture is done (sent to its last frame, or failed): the next one goes.
    private func finish(_ gestureID: String?) {
        guard let gestureID else { return }
        if let index = closedGestures.firstIndex(where: { $0.id == gestureID }) {
            closedGestures.remove(at: index)
        } else if gesture?.id == gestureID {
            gesture = nil
        }
    }

    private func nextEvent() throws -> (
        event: ScreenPointerEvent, gestureID: String, sender: Sender, failureHandler: FailureHandler
    )? {
        // The oldest gesture with frames left goes first.
        if var head = closedGestures.first {
            guard let next = try Self.take(from: &head) else { return nil }
            closedGestures[0] = head
            return next
        }
        guard var current = gesture, let next = try Self.take(from: &current) else { return nil }
        gesture = current
        return next
    }

    private static func take(from gesture: inout Gesture) throws -> (
        event: ScreenPointerEvent, gestureID: String, sender: Sender, failureHandler: FailureHandler
    )? {
        guard !gesture.queue.isEmpty else { return nil }
        let contacts = gesture.queue.removeFirst()
        let sequence = gesture.nextSequence
        let (nextSequence, overflow) = sequence.addingReportingOverflow(1)
        guard !overflow else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "The screen pointer sequence overflowed."
            )
        }
        gesture.nextSequence = nextSequence
        return (
            try ScreenPointerEvent(gestureID: gesture.id, sequence: sequence, contacts: contacts),
            gesture.id,
            gesture.sender,
            gesture.failureHandler
        )
    }
}
