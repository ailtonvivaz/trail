//! What a client does with a daemon another build started.

use std::path::Path;

use serde::{Deserialize, Serialize};

use super::{TrailProductVersion, build_identity_of};

/// One side of the comparison: the client, or the running daemon.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Side {
    pub product_version: Option<TrailProductVersion>,
    pub protocol_major: u16,
    pub protocol_minor: u16,
    pub build_identity: Option<String>,
    pub executable: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Notice {
    NewerDaemon,
    SameVersionOtherBuild,
    DaemonBusy,
}

impl Notice {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NewerDaemon => "newer_daemon",
            Self::SameVersionOtherBuild => "same_version_other_build",
            Self::DaemonBusy => "daemon_busy",
        }
    }

    /// The English text every surface (CLI warning, MCP `_meta`) shows for this notice.
    pub fn message(self) -> &'static str {
        match self {
            Self::NewerDaemon => {
                "A newer Trail daemon is running, and this Trail is using it. Update this Trail to match."
            }
            Self::SameVersionOtherBuild => {
                "A Trail daemon of the same version from another build is running, and this Trail is using it."
            }
            Self::DaemonBusy => {
                "The running Trail daemon is busy. Trail will keep using it and try to switch on the next connection."
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Replacement {
    DevelopmentBuild,
    Orphan,
    /// The daemon's executable was replaced on disk (the app or package was updated in place): the
    /// running daemon is an older build of that install, whatever its version says.
    ReplacedOnDisk,
    Upgrade,
}

/// What sits at the running daemon's executable path now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ExecutableOnDisk {
    Missing,
    /// The file's build identity, `None` when it cannot be read.
    Present(Option<String>),
}

impl ExecutableOnDisk {
    /// Reads the file at `path` with the same identity the daemon registered for itself.
    pub fn at(path: &str) -> Self {
        let path = Path::new(path);
        if !path.exists() {
            return Self::Missing;
        }
        Self::Present(build_identity_of(path))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Use,
    UseWithNotice(Notice),
    Replace(Replacement),
    BlockedByNewer,
}

pub struct DaemonCoexistence;

impl DaemonCoexistence {
    pub fn verdict(
        client: &Side,
        daemon: &Side,
        development: bool,
        executable_on_disk: &dyn Fn(&str) -> ExecutableOnDisk,
    ) -> Verdict {
        let same_build = client.build_identity.is_some() && client.build_identity == daemon.build_identity;
        if development {
            return if same_build { Verdict::Use } else { Verdict::Replace(Replacement::DevelopmentBuild) };
        }
        if same_build {
            return Verdict::Use;
        }
        if let Some(executable) = &daemon.executable {
            match executable_on_disk(executable) {
                ExecutableOnDisk::Missing => return Verdict::Replace(Replacement::Orphan),
                // Installing over a running Trail keeps the old daemon alive at the same path, and
                // with the same version it would otherwise be reused with a notice.
                ExecutableOnDisk::Present(Some(identity))
                    if daemon.build_identity.as_ref().is_some_and(|running| *running != identity) =>
                {
                    return Verdict::Replace(Replacement::ReplacedOnDisk);
                }
                ExecutableOnDisk::Present(_) => {}
            }
        }
        if daemon.protocol_major != client.protocol_major {
            return if daemon.protocol_major < client.protocol_major {
                Verdict::Replace(Replacement::Upgrade)
            } else {
                Verdict::BlockedByNewer
            };
        }
        let Some(daemon_version) = &daemon.product_version else {
            return Verdict::Replace(Replacement::Upgrade);
        };
        let client_version = client.product_version.clone().unwrap_or_else(|| TrailProductVersion::new(""));
        match (daemon_version, daemon.protocol_minor).cmp(&(&client_version, client.protocol_minor)) {
            std::cmp::Ordering::Less => Verdict::Replace(Replacement::Upgrade),
            std::cmp::Ordering::Equal => Verdict::UseWithNotice(Notice::SameVersionOtherBuild),
            std::cmp::Ordering::Greater if daemon.protocol_minor == client.protocol_minor => {
                Verdict::UseWithNotice(Notice::NewerDaemon)
            }
            std::cmp::Ordering::Greater => Verdict::BlockedByNewer,
        }
    }
}
