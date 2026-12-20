import Synchronization

/// Only providers with a low-priority, cancellable read bounded at the source
/// opt in. Other providers contribute existing foreground reads without starting
/// any background work on their input connection.
public protocol ScreenVideoReadinessProviding: PerceptionOutputConnection {
    func captureVideoReadiness(_ request: PerceptionRequest) async throws -> PlatformPerceptionObservation?
    func checkVideoResponsiveness(applicationID: String, geometry: ScreenGeometry) async throws -> Bool
    /// Asks the recorder for a fresh picture, so a still screen leaves evidence of being still.
    func requestVideoFrame() async
}

/// A return to the same app after a change of foreground is a different surface.
struct ScreenVideoForeground: Equatable, Sendable {
    let applicationID: String
    let generation: UInt64
    let sequence: UInt64

    init?(_ state: ApplicationContextSnapshot) {
        guard state.health == .healthy, state.lastFailureCode == nil,
              case .application(let id) = state.surface, state.visibleApplicationIDs == [id],
              let generation = state.generation, let sequence = state.sequence else { return nil }
        applicationID = id
        self.generation = generation
        self.sequence = sequence
    }
}

/// Only completed intervals cross from the Session to the recording. A lost
/// event or an incomplete timeline invalidates automatic editing for this video.
public final class ScreenVideoIdleEvidence: Sendable {
    /// Without an application, only the recorder's pictures and the sound can confirm a pause.
    struct Window: Equatable, Sendable {
        let applicationID: String?
        let revision: UInt64
    }

    private struct State {
        var enabled = false
        var applicationID: String?
        var revision: UInt64 = 0
        var foreground: ScreenVideoForeground?
        var sections = ScreenVideoIdleSections()
        var finished = false

        var window: Window? {
            enabled ? Window(applicationID: applicationID, revision: revision) : nil
        }

        mutating func interrupt() {
            revision &+= 1
            foreground = nil
            sections.interrupt()
        }
    }

    private let state = Mutex(State())

    /// With an application, its reads must also show it idle and responding. Without one,
    /// a pause rests on identical pictures, silence and the absence of any other activity.
    public func enable(applicationID: String?) {
        state.withLock {
            guard !$0.finished, !$0.enabled else { return }
            $0.enabled = true
            $0.applicationID = applicationID.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    func beginInteraction(at time: UInt64) {
        state.withLock {
            guard $0.enabled else { return }
            $0.revision &+= 1
            $0.sections.beginInteraction(at: time)
        }
    }

    var interaction: Window? { state.withLock { $0.sections.isInteracting ? $0.window : nil } }
    var observation: Window? { state.withLock { $0.sections.isObserving ? $0.window : nil } }

    /// Only a completed interaction may confirm the pending span. The foreground
    /// revision must still match when that interaction returns.
    func arm(_ window: Window, foreground: ScreenVideoForeground) -> Bool {
        state.withLock {
            guard $0.window == window, $0.sections.isInteracting else { return false }
            guard let applicationID = window.applicationID, applicationID == foreground.applicationID,
                  $0.foreground == nil || $0.foreground == foreground else {
                $0.interrupt()
                return false
            }
            $0.foreground = foreground
            $0.sections.endInteraction(succeeded: true)
            return $0.sections.isObserving
        }
    }

    /// The gesture finished; from `time` only pictures and sound can confirm the pause.
    func listen(_ window: Window, at time: UInt64) -> Bool {
        state.withLock {
            guard $0.window == window, window.applicationID == nil, $0.sections.isInteracting else { return false }
            $0.sections.endInteraction(succeeded: true, listeningSince: time)
            return $0.sections.isObserving
        }
    }

    func observe(
        _ window: Window, foreground: ScreenVideoForeground?,
        snapshot: PerceptionSnapshot, at time: UInt64, latency: UInt64
    ) {
        state.withLock {
            guard $0.window == window, window.applicationID != nil, $0.sections.isObserving else { return }
            guard let foreground, $0.foreground == foreground,
                  window.applicationID == snapshot.applicationID else {
                $0.interrupt()
                return
            }
            $0.sections.observe(snapshot, at: time, latency: latency)
        }
    }

    func responded(_ window: Window, at time: UInt64, captured: UInt64) {
        state.withLock {
            guard $0.window == window else { return }
            $0.sections.responded(at: time, captured: captured)
        }
    }

    func discardObservations(_ window: Window) {
        state.withLock {
            if $0.window == window { $0.sections.discardObservations() }
        }
    }

    /// A read that returns late cannot withdraw a newer gesture's evidence.
    func interrupt(_ window: Window? = nil) {
        state.withLock {
            if let window, $0.window != window { return }
            $0.interrupt()
        }
    }

    func close() {
        state.withLock {
            $0.enabled = false
            $0.applicationID = nil
            $0.interrupt()
            $0.finished = true
        }
    }

    public func invalidate() {
        state.withLock { $0 = State(finished: true) }
    }

    public var intervals: [Range<UInt64>] {
        state.withLock { $0.finished ? $0.sections.intervals : [] }
    }
}
