import Foundation

/// Pure decision of the frame-silence watchdog every screen-stream provider runs (no I/O, no clock
/// of its own: callers pass `now` in monotonic nanoseconds).
///
/// A mirror whose frames stop without an error is either a legitimately still screen (the
/// simulator, the Emulator and scrcpy send nothing for a screen that does not change) or a stalled
/// stream. Silence alone cannot tell them apart, so after `silenceNanoseconds` the policy asks the
/// provider for a cheap probe, and restarts the stream only when the probe shows it is stalled:
///
/// - the picture on the device differs from the last frame sent (`noteProbeVerdict(.differs)`), or
/// - the probe is not answered within `probeTimeoutNanoseconds`.
///
/// The decision stays in the provider, never in the client (the client reconnects on a terminal
/// error and cannot tell a still screen from a frozen stream).
public struct ScreenStreamStallPolicy: Sendable, Equatable {
    public struct Timing: Sendable, Equatable {
        /// Silence after which a probe is sent.
        public var silenceNanoseconds: UInt64
        /// How long an unanswered probe waits before the stream counts as stalled.
        public var probeTimeoutNanoseconds: UInt64
        /// A probe's answer arrives right after it; a picture frame inside this window after a probe
        /// is the probe's own answer (see `pictureAfterProbeMeansStall`). Also the time a liveness
        /// answer waits for such a picture.
        public var answerWindowNanoseconds: UInt64
        /// A restart for `screenDiffers` is not repeated inside this span: a comparison that is
        /// systematically unequal (never a real stall) restarts the stream once, not in a loop.
        public var screenDiffersCooldownNanoseconds: UInt64
        /// The provider's probe is "ask the source for the current frame" and the frame goes
        /// through the encoder: a picture frame inside the answer window means the screen had
        /// changed with no frame sent (stalled), while a liveness frame (unchanged picture) means a
        /// still screen. Providers whose probe is a direct comparison leave this off.
        public var pictureAfterProbeMeansStall: Bool

        public init(
            silenceNanoseconds: UInt64,
            probeTimeoutNanoseconds: UInt64,
            answerWindowNanoseconds: UInt64,
            screenDiffersCooldownNanoseconds: UInt64,
            pictureAfterProbeMeansStall: Bool
        ) {
            self.silenceNanoseconds = silenceNanoseconds
            self.probeTimeoutNanoseconds = probeTimeoutNanoseconds
            self.answerWindowNanoseconds = answerWindowNanoseconds
            self.screenDiffersCooldownNanoseconds = screenDiffersCooldownNanoseconds
            self.pictureAfterProbeMeansStall = pictureAfterProbeMeansStall
        }

        /// iOS Simulator: damage-driven video; the probe re-reads the live framebuffer.
        public static let iosSimulator = Timing(
            silenceNanoseconds: 10_000_000_000,
            probeTimeoutNanoseconds: 4_000_000_000,
            answerWindowNanoseconds: 1_000_000_000,
            screenDiffersCooldownNanoseconds: 60_000_000_000,
            pictureAfterProbeMeansStall: true
        )

        /// Android Emulator: push-on-change gRPC frames; the probe compares a screenshot.
        public static let androidEmulator = Timing(
            silenceNanoseconds: 10_000_000_000,
            probeTimeoutNanoseconds: 4_000_000_000,
            answerWindowNanoseconds: 1_000_000_000,
            screenDiffersCooldownNanoseconds: 60_000_000_000,
            pictureAfterProbeMeansStall: false
        )

        /// scrcpy: an idle screen sends nothing either, so the read silence is long (12 s) and the
        /// probe is a keyframe request (RESET_VIDEO), answered by any packet.
        public static let androidScrcpy = Timing(
            silenceNanoseconds: 12_000_000_000,
            probeTimeoutNanoseconds: 5_000_000_000,
            answerWindowNanoseconds: 1_000_000_000,
            screenDiffersCooldownNanoseconds: 60_000_000_000,
            pictureAfterProbeMeansStall: false
        )
    }

    /// Why the stream is restarted; written to the debug log by case name.
    public enum Reason: TrailLogCase, Sendable {
        /// The probe got no answer in time.
        case probeUnanswered
        /// The device showed a picture other than the last frame sent.
        case screenDiffers
    }

    public enum Action: Equatable, Sendable {
        case none
        /// Send the provider's probe now.
        case probe
        case restart(Reason)
    }

    /// A probe that compares the device against the last frame sent.
    public enum ProbeVerdict: Sendable {
        case unchanged
        case differs
    }

    /// What a frame proves.
    public enum FrameEvidence: Sendable {
        /// The pipe works (a keyframe re-send, an unchanged re-read, a packet).
        case liveness
        /// A frame whose picture is new.
        case picture
    }

    private struct Probe: Equatable {
        let sentAt: UInt64
        var answered = false
    }

    public let timing: Timing
    private var lastActivityAt: UInt64
    private var probe: Probe?
    private var pendingStall: Reason?
    private var lastScreenDiffersRestartAt: UInt64?
    /// Whether a `.picture` frame arrived since the last `screenDiffers` restart. A new image after the
    /// restart proves the stream delivers real content, so a later stop is a genuine one.
    private var pictureSinceDiffersRestart = false

    public init(timing: Timing, now: UInt64) {
        self.timing = timing
        lastActivityAt = now
    }

    /// A new stream generation (a restart, a reopen): silence counts from `now`.
    public mutating func reset(at now: UInt64) {
        lastActivityAt = now
        probe = nil
        pendingStall = nil
    }

    public mutating func noteFrame(_ evidence: FrameEvidence, at now: UInt64) {
        if evidence == .picture { pictureSinceDiffersRestart = true }
        guard let outstanding = probe else {
            lastActivityAt = now
            return
        }
        let insideWindow = now >= outstanding.sentAt
            && now - outstanding.sentAt <= timing.answerWindowNanoseconds
        guard timing.pictureAfterProbeMeansStall, insideWindow else {
            probe = nil
            lastActivityAt = now
            return
        }
        switch evidence {
        case .picture:
            pendingStall = .screenDiffers
        case .liveness:
            probe?.answered = true
        }
    }

    public mutating func noteProbeVerdict(_ verdict: ProbeVerdict, at now: UInt64) {
        guard probe != nil else { return }
        switch verdict {
        case .unchanged:
            probe = nil
            lastActivityAt = now
        case .differs:
            pendingStall = .screenDiffers
        }
    }

    public mutating func evaluate(at now: UInt64) -> Action {
        if let reason = pendingStall {
            pendingStall = nil
            probe = nil
            lastActivityAt = now
            // The cooldown only guards a systematically unequal comparison: a restart by `screenDiffers`
            // that was followed by no new image at all, and then reports `differs` again inside the
            // cooldown, would loop forever. Once a picture frame arrived after the last restart, the
            // new stop is real and restarts normally.
            if let last = lastScreenDiffersRestartAt,
               !pictureSinceDiffersRestart,
               now >= last, now - last < timing.screenDiffersCooldownNanoseconds
            {
                return .none
            }
            lastScreenDiffersRestartAt = now
            pictureSinceDiffersRestart = false
            return .restart(reason)
        }
        if let outstanding = probe {
            let elapsed = now >= outstanding.sentAt ? now - outstanding.sentAt : 0
            if outstanding.answered {
                guard elapsed >= timing.answerWindowNanoseconds else { return .none }
                probe = nil
                lastActivityAt = now
                return .none
            }
            guard elapsed >= timing.probeTimeoutNanoseconds else { return .none }
            probe = nil
            lastActivityAt = now
            return .restart(.probeUnanswered)
        }
        let silence = now >= lastActivityAt ? now - lastActivityAt : 0
        guard silence >= timing.silenceNanoseconds else { return .none }
        probe = Probe(sentAt: now)
        return .probe
    }

    /// The next instant `evaluate` can return something other than `.none`; a frame only pushes it
    /// later, a verdict evaluates on its own.
    public func nextEvaluation(at now: UInt64) -> UInt64 {
        if pendingStall != nil { return now }
        if let outstanding = probe {
            let wait = outstanding.answered
                ? timing.answerWindowNanoseconds
                : timing.probeTimeoutNanoseconds
            return Self.saturatingAdd(outstanding.sentAt, wait)
        }
        return Self.saturatingAdd(lastActivityAt, timing.silenceNanoseconds)
    }

    private static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }
}
