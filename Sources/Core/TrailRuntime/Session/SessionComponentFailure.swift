import Foundation

/// A failure the platform connection already contained to its Runner, a Session sub-resource.
///
/// The Runner (Android) serves only what has no host path — perception and element
/// input. When it fails, the connection tears it down, proves it gone and lets the next demand
/// start a fresh one; the host substrate (stream, HID input, applications) never noticed. Such
/// an error still reaches its caller, but `SessionSlot` must not retire the generation for it:
/// retiring would cut the mirror and every host capability over a Runner that no longer exists.
/// A Runner whose absence cannot be proven is never marked contained.
extension TrailError {
    /// The public detail that marks the containment; callers learn the Runner was restarted and
    /// the operation can be retried.
    public static let runnerRecycledDetailKey = "runnerRecycled"

    /// This error, marked as contained to a Runner that was proven gone.
    public func containedToRunner() -> TrailError {
        guard !isContainedToRunner else { return self }
        return TrailError(
            code: code,
            message: message,
            retryable: true,
            details: details + [.init(key: Self.runnerRecycledDetailKey, value: "true")],
            causes: causes
        )
    }

    /// Whether the connection contained this failure to its Runner.
    public var isContainedToRunner: Bool {
        details.contains { $0.key == Self.runnerRecycledDetailKey && $0.value == "true" }
    }
}

/// A read the platform gave up waiting for while its Runner stays up and finishes it.
///
/// A Runner serves one request at a time. A read that takes longer than its deadline (an app whose
/// UI thread is busy in a screen transition answers every accessibility call slowly) is not a
/// broken Runner: tearing the channel down would kill a healthy Runner and, with it, the
/// generation. The connection instead stops waiting for the caller, keeps reading the late
/// answer in the background, discards it, and only then admits the next request. The caller gets
/// a retryable `timeout` that `SessionSlot` must not treat as structural: nothing was torn down,
/// and the next read simply waits its turn. A read that is never answered still poisons the
/// channel once the connection's drain bound passes, and that later failure is not marked.
extension TrailError {
    /// The public detail that marks the abandonment.
    public static let runnerReadAbandonedDetailKey = "runnerReadAbandoned"

    /// This error, marked as a read abandoned while its Runner stays up.
    public func abandonedRunnerRead() -> TrailError {
        guard !isAbandonedRunnerRead else { return self }
        return TrailError(
            code: code,
            message: message,
            retryable: true,
            details: details + [.init(key: Self.runnerReadAbandonedDetailKey, value: "true")],
            causes: causes
        )
    }

    /// Whether the connection abandoned this read and kept its Runner.
    public var isAbandonedRunnerRead: Bool {
        details.contains { $0.key == Self.runnerReadAbandonedDetailKey && $0.value == "true" }
    }

    /// Whether this failure leaves the generation intact: the Runner was proven gone and will be
    /// replaced on demand (`isContainedToRunner`), it was never touched
    /// (`isAbandonedRunnerRead`), or the platform proved the generation's transport alive
    /// (`isGenerationIntact`). `SessionSlot` never retires a generation for such a failure.
    public var sparesSession: Bool {
        isContainedToRunner || isAbandonedRunnerRead || isGenerationIntact
    }
}

/// A failure the platform proved did not damage the generation, with no Runner involved.
///
/// Platform-neutral sibling of the Runner markers. A physical device has no Runner to recycle: a
/// service call that timed out or hit an I/O error says nothing by itself about the device link.
/// When the platform checked the link right after the failure and found it alive (the tunnel
/// answered), the failure belongs to that one operation, so `SessionSlot` must not retire the
/// Session for it. A failure whose link was not proven alive is never marked and retires as
/// before.
extension TrailError {
    /// The public detail that marks the intact generation.
    public static let generationIntactDetailKey = "generationIntact"

    /// This error, marked as one that left the generation intact. The caller may retry; whether
    /// an unconfirmed mutation actually ran is for the platform to say through its own code.
    public func generationIntact() -> TrailError {
        guard !isGenerationIntact else { return self }
        return TrailError(
            code: code,
            message: message,
            retryable: retryable,
            details: details + [.init(key: Self.generationIntactDetailKey, value: "true")],
            causes: causes
        )
    }

    /// Whether the platform proved the generation intact after this failure.
    public var isGenerationIntact: Bool {
        details.contains { $0.key == Self.generationIntactDetailKey && $0.value == "true" }
    }
}

extension TrailError {
    /// Whether a failed screen read says "not readable right now, ask again" and a wait should
    /// keep polling: the error is flagged `retryable`, and is not one that ends the Session
    /// itself (the device changed or the Session was retired), where polling can never recover.
    public var isTransientReadFailure: Bool {
        guard retryable else { return false }
        switch code {
        case .sessionStale, .deviceChanged, .deviceNotFound: return false
        default: return true
        }
    }
}
