//! What a client says about the command link: the link's facts (the `commandLink` topic) plus the
//! `PATH` facts of this process. The same fields as `trail cli status --json` `data`.

use serde::{Deserialize, Serialize};

use super::{
    TrailCommandLink, TrailCommandLinkError, TrailCommandLinkStatusState, TrailInstallationChannel,
    TrailInstallationInventory,
};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrailCommandLinkReport {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub location: Option<String>,
    pub state: TrailCommandLinkStatusState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<String>,
    #[serde(rename = "targetExists", skip_serializing_if = "Option::is_none")]
    pub target_exists: Option<bool>,
    #[serde(rename = "targetVersion", skip_serializing_if = "Option::is_none")]
    pub target_version: Option<String>,
    #[serde(rename = "directoryOnPath")]
    pub directory_on_path: bool,
    #[serde(rename = "pathHint", skip_serializing_if = "Option::is_none")]
    pub path_hint: Option<String>,
    #[serde(rename = "firstOnPath", skip_serializing_if = "Option::is_none")]
    pub first_on_path: Option<String>,
    pub channel: TrailInstallationChannel,
    /// Local observations, never part of the daemon's shared commandLink topic.
    #[serde(default)]
    pub inventory: TrailInstallationInventory,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// A change of the command link a user (or an agent for them) asks for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TrailCommandLinkAction {
    /// Links this installation; refuses a live link to another Trail.
    Install,
    /// Links this installation even over a live link to another Trail.
    Replace,
    /// Removes a link that points here or is broken.
    Remove,
}

impl TrailCommandLinkAction {
    pub const ALL: [Self; 3] = [Self::Install, Self::Replace, Self::Remove];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Install => "install",
            Self::Replace => "replace",
            Self::Remove => "remove",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|action| action.as_str() == raw)
    }
}

impl TrailCommandLink {
    pub fn report(&self, message: Option<&str>) -> TrailCommandLinkReport {
        let status = self.status(message);
        let directory_on_path = self.directory_is_on_path();
        let first = self.first_on_path();
        let inventory = TrailInstallationInventory::inspect(self, &status, first.as_deref());
        let channel = TrailInstallationChannel::detect(self.executable.as_deref());
        // Putting a directory first can silently change which installation a terminal starts.
        let path_hint = if !directory_on_path
            && first.is_none()
            && channel != TrailInstallationChannel::Homebrew
            && matches!(status.state, TrailCommandLinkStatusState::Absent | TrailCommandLinkStatusState::PointsHere)
            && !inventory.installations.iter().any(|copy| copy.current && copy.cli_requested == Some(false))
            && !self.has_other_command()
        {
            self.path_hint()
        } else {
            None
        };
        TrailCommandLinkReport {
            location: status.location,
            state: status.state,
            target: status.target,
            target_exists: status.target_exists,
            target_version: status.target_version,
            directory_on_path,
            path_hint,
            first_on_path: first.map(|path| path.to_string_lossy().into_owned()),
            channel,
            inventory,
            message: status.message,
        }
    }

    /// Runs `action` and reports the link afterwards. A Homebrew installation is refused: brew links
    /// `trail` itself.
    pub fn perform(&self, action: TrailCommandLinkAction) -> Result<TrailCommandLinkReport, TrailCommandLinkError> {
        match action {
            TrailCommandLinkAction::Install | TrailCommandLinkAction::Replace => {
                if TrailInstallationChannel::detect(self.executable.as_deref()) == TrailInstallationChannel::Homebrew {
                    return Err(TrailCommandLinkError::ManagedByHomebrew);
                }
                self.install(action == TrailCommandLinkAction::Replace)?;
                Ok(self.report(Some(if cfg!(windows) { "Command available." } else { "Linked." })))
            }
            TrailCommandLinkAction::Remove => {
                self.remove()?;
                Ok(self.report(Some("Removed.")))
            }
        }
    }
}
