//! Pure decision of the frame-silence watchdog every screen-stream provider runs (no I/O, no clock
//! of its own: callers pass `now` in monotonic nanoseconds).
//!
//! A mirror whose frames stop without an error is either a legitimately still screen (the
//! simulator, the Emulator and scrcpy send nothing for a screen that does not change) or a stalled
//! stream. Silence alone cannot tell them apart, so after `silence_nanoseconds` the policy asks the
//! provider for a cheap probe, and restarts the stream only when the probe shows it is stalled:
//!
//! - the picture on the device differs from the last frame sent (`ProbeVerdict::Differs`), or
//! - the probe is not answered within `probe_timeout_nanoseconds`.
//!
//! The decision stays in the provider, never in the client (the client reconnects on a terminal
//! error and cannot tell a still screen from a frozen stream).

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ScreenStreamStallTiming {
    /// Silence after which a probe is sent.
    pub silence_nanoseconds: u64,
    /// How long an unanswered probe waits before the stream counts as stalled.
    pub probe_timeout_nanoseconds: u64,
    /// A probe's answer arrives right after it; a picture frame inside this window after a probe is
    /// the probe's own answer (see `picture_after_probe_means_stall`). Also the time a liveness
    /// answer waits for such a picture.
    pub answer_window_nanoseconds: u64,
    /// A restart for `ScreenDiffers` is not repeated inside this span: a comparison that is
    /// systematically unequal (never a real stall) restarts the stream once, not in a loop.
    pub screen_differs_cooldown_nanoseconds: u64,
    /// The provider's probe is "ask the source for the current frame" and the frame goes through
    /// the encoder: a picture frame inside the answer window means the screen had changed with no
    /// frame sent (stalled), while a liveness frame (unchanged picture) means a still screen.
    /// Providers whose probe is a direct comparison leave this off.
    pub picture_after_probe_means_stall: bool,
}

const SECOND: u64 = 1_000_000_000;

impl ScreenStreamStallTiming {
    /// iOS Simulator: damage-driven video; the probe re-reads the live framebuffer.
    pub const IOS_SIMULATOR: Self = Self {
        silence_nanoseconds: 10 * SECOND,
        probe_timeout_nanoseconds: 4 * SECOND,
        answer_window_nanoseconds: SECOND,
        screen_differs_cooldown_nanoseconds: 60 * SECOND,
        picture_after_probe_means_stall: true,
    };

    /// Android Emulator: push-on-change gRPC frames; the probe compares a screenshot.
    pub const ANDROID_EMULATOR: Self = Self {
        picture_after_probe_means_stall: false,
        ..Self::IOS_SIMULATOR
    };

    /// scrcpy: an idle screen sends nothing either, so the read silence is long (12 s) and the
    /// probe is a keyframe request (RESET_VIDEO), answered by any packet.
    pub const ANDROID_SCRCPY: Self = Self {
        silence_nanoseconds: 12 * SECOND,
        probe_timeout_nanoseconds: 5 * SECOND,
        picture_after_probe_means_stall: false,
        ..Self::IOS_SIMULATOR
    };
}

/// Why the stream is restarted; written to the debug log by case name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScreenStreamStallReason {
    /// The probe got no answer in time.
    ProbeUnanswered,
    /// The device showed a picture other than the last frame sent.
    ScreenDiffers,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScreenStreamStallAction {
    None,
    /// Send the provider's probe now.
    Probe,
    Restart(ScreenStreamStallReason),
}

/// A probe that compares the device against the last frame sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProbeVerdict {
    Unchanged,
    Differs,
}

/// What a frame proves.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum FrameEvidence {
    /// The pipe works (a keyframe re-send, an unchanged re-read, a packet).
    #[default]
    Liveness,
    /// A frame whose picture is new.
    Picture,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Probe {
    sent_at: u64,
    answered: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenStreamStallPolicy {
    pub timing: ScreenStreamStallTiming,
    last_activity_at: u64,
    probe: Option<Probe>,
    pending_stall: Option<ScreenStreamStallReason>,
    last_screen_differs_restart_at: Option<u64>,
    /// Whether a `Picture` frame arrived since the last `ScreenDiffers` restart. A new image after
    /// the restart proves the stream delivers real content, so a later stop is a genuine one.
    picture_since_differs_restart: bool,
}

impl ScreenStreamStallPolicy {
    pub fn new(timing: ScreenStreamStallTiming, now: u64) -> Self {
        Self {
            timing,
            last_activity_at: now,
            probe: None,
            pending_stall: None,
            last_screen_differs_restart_at: None,
            picture_since_differs_restart: false,
        }
    }

    /// A new stream generation (a restart, a reopen): silence counts from `now`.
    pub fn reset(&mut self, now: u64) {
        self.last_activity_at = now;
        self.probe = None;
        self.pending_stall = None;
    }

    pub fn note_frame(&mut self, evidence: FrameEvidence, now: u64) {
        if evidence == FrameEvidence::Picture {
            self.picture_since_differs_restart = true;
        }
        let Some(outstanding) = self.probe else {
            self.last_activity_at = now;
            return;
        };
        let inside_window = now >= outstanding.sent_at
            && now - outstanding.sent_at <= self.timing.answer_window_nanoseconds;
        if !(self.timing.picture_after_probe_means_stall && inside_window) {
            self.probe = None;
            self.last_activity_at = now;
            return;
        }
        match evidence {
            FrameEvidence::Picture => {
                self.pending_stall = Some(ScreenStreamStallReason::ScreenDiffers);
            }
            FrameEvidence::Liveness => {
                self.probe = Some(Probe {
                    answered: true,
                    ..outstanding
                });
            }
        }
    }

    pub fn note_probe_verdict(&mut self, verdict: ProbeVerdict, now: u64) {
        if self.probe.is_none() {
            return;
        }
        match verdict {
            ProbeVerdict::Unchanged => {
                self.probe = None;
                self.last_activity_at = now;
            }
            ProbeVerdict::Differs => {
                self.pending_stall = Some(ScreenStreamStallReason::ScreenDiffers);
            }
        }
    }

    pub fn evaluate(&mut self, now: u64) -> ScreenStreamStallAction {
        use ScreenStreamStallAction as Action;
        if let Some(reason) = self.pending_stall.take() {
            self.probe = None;
            self.last_activity_at = now;
            // The cooldown only guards a systematically unequal comparison: a restart by
            // `ScreenDiffers` that was followed by no new image at all, and then reports `Differs`
            // again inside the cooldown, would loop forever. Once a picture frame arrived after
            // the last restart, the new stop is real and restarts normally.
            if let Some(last) = self.last_screen_differs_restart_at
                && !self.picture_since_differs_restart
                && now >= last
                && now - last < self.timing.screen_differs_cooldown_nanoseconds
            {
                return Action::None;
            }
            self.last_screen_differs_restart_at = Some(now);
            self.picture_since_differs_restart = false;
            return Action::Restart(reason);
        }
        if let Some(outstanding) = self.probe {
            let elapsed = now.saturating_sub(outstanding.sent_at);
            if outstanding.answered {
                if elapsed >= self.timing.answer_window_nanoseconds {
                    self.probe = None;
                    self.last_activity_at = now;
                }
                return Action::None;
            }
            if elapsed < self.timing.probe_timeout_nanoseconds {
                return Action::None;
            }
            self.probe = None;
            self.last_activity_at = now;
            return Action::Restart(ScreenStreamStallReason::ProbeUnanswered);
        }
        if now.saturating_sub(self.last_activity_at) < self.timing.silence_nanoseconds {
            return Action::None;
        }
        self.probe = Some(Probe {
            sent_at: now,
            answered: false,
        });
        Action::Probe
    }

    /// The next instant `evaluate` can return something other than `None`; a frame only pushes it
    /// later, a verdict evaluates on its own.
    pub fn next_evaluation(&self, now: u64) -> u64 {
        if self.pending_stall.is_some() {
            return now;
        }
        match self.probe {
            Some(probe) => probe.sent_at.saturating_add(if probe.answered {
                self.timing.answer_window_nanoseconds
            } else {
                self.timing.probe_timeout_nanoseconds
            }),
            None => self
                .last_activity_at
                .saturating_add(self.timing.silence_nanoseconds),
        }
    }
}
