//! What identifies this installation of Trail: its names, version, channel, build identity and the
//! rules for using a daemon another build started.

mod build_identity;
mod channel;
mod coexistence;
mod command_link;
mod command_link_report;
mod command_link_status;
mod executable;
mod host_links;
mod inventory;
mod native;
mod shared_files;
mod stable_executable;
mod version;

pub use build_identity::{build_identity_of, resources_directory};
pub use channel::TrailInstallationChannel;
pub use coexistence::{DaemonCoexistence, ExecutableOnDisk, Notice, Replacement, Side, Verdict};
pub use command_link::{TrailCommandLink, TrailCommandLinkError, TrailCommandLinkState};
pub use command_link_report::{TrailCommandLinkAction, TrailCommandLinkReport};
pub use command_link_status::{TrailCommandLinkStatus, TrailCommandLinkStatusState};
pub use executable::{current_executable, resolve_command_executable, resolve_daemon_executable};
pub use inventory::{Installation, TrailInstallationInventory};
pub use native::{NativeInstallation, NativeReceipt};
pub use shared_files::{adb_server_record_file, device_owners_directory, shared_ios_device_list_file};
pub use stable_executable::TrailStableExecutable;
pub use version::TrailProductVersion;

/// Installation names shared by the CLI, daemon and Desktop.
pub struct TrailProduct;

impl TrailProduct {
    pub const HOME_ENVIRONMENT_KEY: &'static str = "TRAIL_HOME";
    pub const COMMAND_NAME: &'static str = "trail";
    pub const DAEMON_NAME: &'static str = "traild";
    pub const FORMULA_NAME: &'static str = Self::COMMAND_NAME;
}
