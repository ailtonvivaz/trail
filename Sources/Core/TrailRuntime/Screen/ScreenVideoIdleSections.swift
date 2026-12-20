/// Semantic evidence between successful interactions. The exporter still needs
/// independent picture evidence over the same range of the recording.
public struct ScreenVideoIdleSections: Sendable {
    public private(set) var intervals: [Range<UInt64>] = []

    private enum Phase: Sendable {
        case disarmed
        case observing(Series?)
        /// Without an app to read, the time since the last gesture. Only the recorder's
        /// identical pictures can confirm it.
        case listening(since: UInt64)
        case interacting(Range<UInt64>?)
    }

    /// Retain only provenance, geometry and timestamps, never the tree or its text.
    private struct Series: Sendable {
        let reference: ObservationReference
        let geometry: ScreenGeometry
        let start: UInt64
        var end: UInt64
        var lastResponse: UInt64
        var captured: UInt64
        var lastID: String
        var count = 1

        func matches(_ snapshot: PerceptionSnapshot) -> Bool {
            reference.deviceID == snapshot.deviceID
                && reference.sessionID == snapshot.sessionID
                && reference.generation == snapshot.generation
                && reference.mutationSequence == snapshot.mutationSequence
                && reference.applicationID == snapshot.applicationID
                && reference.semanticFingerprint == snapshot.semanticFingerprint
                && geometry == snapshot.geometry
        }
    }

    private var phase = Phase.disarmed

    public init() {}

    var isInteracting: Bool {
        if case .interacting = phase { return true }
        return false
    }

    var isObserving: Bool {
        switch phase {
        case .observing, .listening: true
        default: false
        }
    }

    public mutating func beginInteraction(at time: UInt64? = nil) {
        switch phase {
        case .interacting:
            // Overlapping actions have no unambiguous closing result.
            interrupt()
        case .observing(let series?) where series.count >= 3 &&
            (time.map { $0 > series.lastResponse && $0 - series.lastResponse <= VideoEditPlan.maximumSampleGap } ?? true):
            phase = .interacting(series.start..<series.end)
        case .listening(let since) where time.map({ $0 > since }) == true:
            phase = .interacting(since..<(time ?? since))
        default:
            phase = .interacting(nil)
        }
    }

    /// `listeningSince` starts a span confirmed only by pictures, for a recording without an app.
    public mutating func endInteraction(succeeded: Bool, listeningSince: UInt64? = nil) {
        guard case .interacting(let candidate) = phase, succeeded else {
            interrupt()
            return
        }
        if let candidate { intervals.append(candidate) }
        guard intervals.count < 1_024 else {
            phase = .disarmed
            return
        }
        if let listeningSince, listeningSince >= (intervals.last?.upperBound ?? 0) {
            phase = .listening(since: listeningSince)
        } else {
            phase = .observing(nil)
        }
    }

    public mutating func interrupt() {
        phase = .disarmed
    }

    mutating func discardObservations() {
        if case .observing = phase { phase = .observing(nil) }
    }

    /// A fresh response can bridge two complete reads. It cannot establish a
    /// pause, increment the number of reads, or extend either end of an edit.
    mutating func responded(at time: UInt64, captured: UInt64) {
        guard case .observing(var series?) = phase else { return }
        guard time > series.lastResponse, time - series.lastResponse <= VideoEditPlan.maximumSampleGap,
              captured > series.captured, captured - series.captured <= VideoEditPlan.maximumSampleGap,
              time - series.end <= 2 * VideoEditPlan.maximumSampleGap else {
            phase = .observing(nil)
            return
        }
        series.lastResponse = time
        series.captured = captured
        phase = .observing(series)
    }

    /// Both arguments are in nanoseconds. Recording time and the snapshot's
    /// monotonic clock have different origins. Each must advance independently.
    public mutating func observe(_ snapshot: PerceptionSnapshot, at time: UInt64, latency: UInt64) {
        guard case .observing(let current) = phase else { return }
        phase = .observing(nil)
        guard latency <= 400_000_000, Self.eligible(snapshot),
              time >= (intervals.last?.upperBound ?? 0) else { return }

        let captured = snapshot.capturedAtMonotonicNanoseconds
        if var series = current {
            guard time > series.lastResponse, captured > series.captured,
                  snapshot.snapshotID != series.lastID,
                  snapshot.snapshotID != series.reference.snapshotID else { return }
            if time - series.lastResponse <= VideoEditPlan.maximumSampleGap,
               captured - series.captured <= VideoEditPlan.maximumSampleGap,
               series.matches(snapshot) {
                series.end = time
                series.lastResponse = time
                series.captured = captured
                series.lastID = snapshot.snapshotID
                series.count += 1
                phase = .observing(series)
                return
            }
        }
        phase = .observing(Series(
            reference: snapshot.reference, geometry: snapshot.geometry, start: time, end: time, lastResponse: time,
            captured: captured, lastID: snapshot.snapshotID
        ))
    }

    private static func eligible(_ snapshot: PerceptionSnapshot) -> Bool {
        // Internal reads check foreground on the connection and omit presence.
        guard snapshot.presence == nil || snapshot.presence == .foreground,
              snapshot.projection == .canonical, snapshot.quality == .complete,
              !snapshot.truncated, snapshot.truncationReason == nil, snapshot.omittedElementCount == 0,
              snapshot.readiness == .ready, snapshot.keyboardVisible != true,
              !snapshot.snapshotID.isEmpty, !snapshot.sessionID.isEmpty, snapshot.generation > 0,
              !snapshot.applicationID.isEmpty, !snapshot.semanticFingerprint.isEmpty else { return false }

        var actionable = false
        for element in snapshot.elements {
            guard element.systemOwner == nil, element.role != .progressIndicator,
                  element.role != .keyboard, element.role != .key else { return false }
            // App dialogs can have an ordinary canonical role. Only inspect
            // platform role metadata, never labels or values.
            let role = element.platformRole.lowercased()
            guard !role.contains("alert"), !role.contains("dialog") else { return false }
            if !actionable, ElementQueryResolver.acts(element),
               ElementQueryResolver.isOnScreen(element, geometry: snapshot.geometry) {
                actionable = true
            }
        }
        return actionable
    }
}
