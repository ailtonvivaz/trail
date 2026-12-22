//! Failures that leave a Session generation standing.

use trail_base::{TrailError, TrailErrorCode};

/// The public detail that marks a failure contained to a Runner; callers learn the Runner was
/// restarted and the operation can be retried.
pub const RUNNER_RECYCLED_DETAIL_KEY: &str = "runnerRecycled";
/// The public detail that marks an abandoned read.
pub const RUNNER_READ_ABANDONED_DETAIL_KEY: &str = "runnerReadAbandoned";
/// The public detail that marks an intact generation.
pub const GENERATION_INTACT_DETAIL_KEY: &str = "generationIntact";

/// Marks on an error saying what it did and did not damage.
///
/// **Contained to the Runner.** The Runner (Android) serves only what has no host path (perception
/// and element input). When it fails, the connection tears it down, proves it gone and lets the next
/// demand start a fresh one; the host substrate (stream, HID input, applications) never noticed.
/// Such an error still reaches its caller, but the generation is not retired for it: retiring would
/// cut the mirror and every host capability over a Runner that no longer exists. A Runner whose
/// absence cannot be proven is never marked contained.
///
/// **Abandoned read.** A Runner serves one request at a time. A read that takes longer than its
/// deadline (an app whose UI thread is busy in a screen transition answers every accessibility call
/// slowly) is not a broken Runner: tearing the channel down would kill a healthy Runner and, with
/// it, the generation. The connection instead stops waiting for the caller, keeps reading the late
/// answer in the background, discards it, and only then admits the next request. The caller gets a
/// retryable `timeout` that is not structural. A read that is never answered still poisons the
/// channel once the connection's drain bound passes, and that later failure is not marked.
///
/// **Generation intact.** The platform-neutral sibling of the Runner markers. A physical device has
/// no Runner to recycle: a service call that timed out or hit an I/O error says nothing by itself
/// about the device link. When the platform checked the link right after the failure and found it
/// alive, the failure belongs to that one operation. A failure whose link was not proven alive is
/// never marked and retires as before.
pub trait SessionComponentFailure: Sized {
    /// This error, marked as contained to a Runner that was proven gone.
    fn contained_to_runner(self) -> Self;
    /// Whether the connection contained this failure to its Runner.
    fn is_contained_to_runner(&self) -> bool;
    /// This error, marked as a read abandoned while its Runner stays up.
    fn abandoned_runner_read(self) -> Self;
    /// Whether the connection abandoned this read and kept its Runner.
    fn is_abandoned_runner_read(&self) -> bool;
    /// This error, marked as one that left the generation intact. The caller may retry; whether an
    /// unconfirmed mutation actually ran is for the platform to say through its own code.
    fn generation_intact(self) -> Self;
    /// Whether the platform proved the generation intact after this failure.
    fn is_generation_intact(&self) -> bool;
    /// Whether this failure leaves the generation intact, for any of the three reasons. The
    /// generation is never retired for such a failure.
    fn spares_session(&self) -> bool {
        self.is_contained_to_runner()
            || self.is_abandoned_runner_read()
            || self.is_generation_intact()
    }
    /// Whether a failed screen read says "not readable right now, ask again" and a wait should keep
    /// polling: the error is flagged `retryable`, and is not one that ends the Session itself (the
    /// device changed or the Session was retired), where polling can never recover.
    fn is_transient_read_failure(&self) -> bool;
}

fn marked(error: &TrailError, key: &str) -> bool {
    error
        .details
        .iter()
        .any(|d| d.key == key && d.value == "true")
}

impl SessionComponentFailure for TrailError {
    fn contained_to_runner(self) -> Self {
        if self.is_contained_to_runner() {
            return self;
        }
        self.retryable(true)
            .detail(RUNNER_RECYCLED_DETAIL_KEY, "true")
    }

    fn is_contained_to_runner(&self) -> bool {
        marked(self, RUNNER_RECYCLED_DETAIL_KEY)
    }

    fn abandoned_runner_read(self) -> Self {
        if self.is_abandoned_runner_read() {
            return self;
        }
        self.retryable(true)
            .detail(RUNNER_READ_ABANDONED_DETAIL_KEY, "true")
    }

    fn is_abandoned_runner_read(&self) -> bool {
        marked(self, RUNNER_READ_ABANDONED_DETAIL_KEY)
    }

    fn generation_intact(self) -> Self {
        if self.is_generation_intact() {
            return self;
        }
        self.detail(GENERATION_INTACT_DETAIL_KEY, "true")
    }

    fn is_generation_intact(&self) -> bool {
        marked(self, GENERATION_INTACT_DETAIL_KEY)
    }

    fn is_transient_read_failure(&self) -> bool {
        self.retryable
            && !matches!(
                self.code,
                TrailErrorCode::SessionStale
                    | TrailErrorCode::DeviceChanged
                    | TrailErrorCode::DeviceNotFound
            )
    }
}
