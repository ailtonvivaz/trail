//! What the command link looks like on disk, as the `commandLink` observation topic carries it and
//! `trail cli status` reports it (same field names and `state` values).
//!
//! Only facts about the link live here. `directoryOnPath`, `pathHint` and `firstOnPath` depend on the
//! `PATH` of whoever asks (a terminal is not the Desktop is not the daemon), so each client reads them
//! from its own [`TrailCommandLink`], never from a shared payload.
//!
//! `state` is `points_here` when the link points to the installation of whoever evaluated it. The
//! daemon evaluates it against its own installation: a daemon and the clients that talk to it are the
//! same build (a client of another build replaces the daemon), so "here" means the same `trail`
//! command for all of them.

use std::path::Path;

pub use trail_api::ObserveCommandLinkValue as TrailCommandLinkStatus;
pub use trail_api::ObserveCommandLinkValueState as TrailCommandLinkStatusState;
use trail_api::ObserveCommandLinkValueChannel as WireChannel;

use super::{TrailCommandLink, TrailCommandLinkState, TrailInstallationChannel};

impl TrailCommandLink {
    /// The link's facts now. `message` replaces the explanation of a link Trail leaves alone.
    pub fn status(&self, message: Option<&str>) -> TrailCommandLinkStatus {
        let state = self.state();
        let shown = |path: &Path| path.to_string_lossy().into_owned();
        let (wire_state, target, target_exists, target_version) = match &state {
            TrailCommandLinkState::Absent => (TrailCommandLinkStatusState::Absent, None, None, None),
            TrailCommandLinkState::PointsHere => (
                TrailCommandLinkStatusState::PointsHere,
                self.executable.as_deref().map(shown),
                Some(true),
                self.executable.as_deref().and_then(Self::version_of_target),
            ),
            TrailCommandLinkState::PointsToAnotherTrail { target, exists } => (
                TrailCommandLinkStatusState::PointsToAnotherTrail,
                Some(target.clone()),
                Some(*exists),
                exists.then(|| Self::version_of_target(Path::new(target))).flatten(),
            ),
            TrailCommandLinkState::NotTrails(_) => (TrailCommandLinkStatusState::NotTrails, None, None, None),
        };
        let channel = match TrailInstallationChannel::detect(self.executable.as_deref()) {
            TrailInstallationChannel::Homebrew => WireChannel::Homebrew,
            TrailInstallationChannel::App => WireChannel::App,
            TrailInstallationChannel::Standalone => WireChannel::Standalone,
        };
        let message = message.map(str::to_owned).or_else(|| match &state {
            TrailCommandLinkState::NotTrails(what) => Some(format!("Not Trail's: {what}.")),
            _ => None,
        });
        TrailCommandLinkStatus {
            location: self.location().as_deref().map(shown),
            state: wire_state,
            target,
            target_exists,
            target_version,
            channel,
            message,
        }
    }
}
