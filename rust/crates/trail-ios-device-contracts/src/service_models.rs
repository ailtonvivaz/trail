//! What the typed device tools answer, and their failures.

use serde::Deserialize;

/// Why a physical-device tool call failed. Mirrors the library's error kinds; the caller maps them
/// to Trail errors.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceServiceFailure {
    /// The service link failed (nothing, or nothing known, happened on the device). With `tunnel:
    /// "alive"` in the library's answer it is contained to the call; an answer without the field
    /// (unknown) also lands here and is treated the same.
    Unavailable(String),
    /// The generation's tunnel is gone (the library proved it with a `CheckTunnel` round trip after
    /// dropping a link): the Session cannot go on and is retired. A timeout or link failure with the
    /// tunnel `alive` stays `Timeout` / `Unavailable`.
    TunnelLost(String),
    /// The device answered with an error: the operation did not happen.
    Refused(String),
    /// No answer in time: the outcome is unknown.
    Timeout(String),
    /// Not asked: a recent call to the same device service timed out, so the library fails fast
    /// during a backoff window (15 s doubling to 120 s) instead of piling more requests on a service
    /// that stopped answering. Nothing was sent, so the outcome of a change is known: it did not
    /// happen. The message says how long Trail waits.
    BackingOff(String),
    /// The device does not offer the service (an older or restricted iOS).
    Unsupported(String),
    /// Refused locally before anything was sent (invalid arguments).
    Rejected(String),
    Other(String),
}

impl IosDeviceServiceFailure {
    pub fn message(&self) -> &str {
        match self {
            Self::Unavailable(message)
            | Self::TunnelLost(message)
            | Self::Refused(message)
            | Self::Timeout(message)
            | Self::BackingOff(message)
            | Self::Unsupported(message)
            | Self::Rejected(message)
            | Self::Other(message) => message,
        }
    }
}

impl std::fmt::Display for IosDeviceServiceFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for IosDeviceServiceFailure {}

/// An app the device lists (`listapps`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceInstalledApp {
    pub bundle_identifier: String,
    pub name: String,
    pub path: String,
    pub version: Option<String>,
    pub bundle_version: Option<String>,
    pub is_removable: bool,
    pub is_first_party: bool,
    /// Signed with a development profile (a build the developer installed), not an App Store or
    /// TestFlight app.
    pub is_developer_app: bool,
    pub is_internal: bool,
    pub is_hidden: bool,
    pub is_app_clip: bool,
    /// The URL schemes the app declares; `None` when the reading did not include them.
    pub url_schemes: Option<Vec<String>>,
}

impl IosDeviceInstalledApp {
    /// A removable app of the user with no version and no flag set; set the fields that differ.
    pub fn new(bundle_identifier: impl Into<String>, name: impl Into<String>, path: impl Into<String>) -> Self {
        Self {
            bundle_identifier: bundle_identifier.into(),
            name: name.into(),
            path: path.into(),
            version: None,
            bundle_version: None,
            is_removable: true,
            is_first_party: false,
            is_developer_app: false,
            is_internal: false,
            is_hidden: false,
            is_app_clip: false,
            url_schemes: None,
        }
    }
}

/// The process a launch started.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceLaunchedProcess {
    pub pid: u32,
    pub process_identifier_version: u32,
    /// The executable's path relative to the app bundle.
    pub executable: String,
}

impl IosDeviceLaunchedProcess {
    pub fn new(pid: u32) -> Self {
        Self { pid, process_identifier_version: 0, executable: String::new() }
    }
}

/// One running process (`listprocesses`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
pub struct IosDeviceProcess {
    pub pid: u32,
    pub executable: Option<String>,
}

/// One running process with the device's own "in front" flag (instruments `deviceinfo`,
/// `foregroundRunning`). System UI services (the keyboard, the accessibility UI server) report it
/// too: which one is the foreground application is Trail's decision.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceForegroundProcess {
    pub pid: u32,
    /// The executable's name.
    pub name: String,
    /// The device's path of the executable (inside the app bundle for an application).
    pub real_app_name: String,
    pub is_application: bool,
    /// `None` when the device omits the flag.
    pub foreground_running: Option<bool>,
}

impl IosDeviceForegroundProcess {
    /// An application with no names and no foreground flag.
    pub fn new(pid: u32) -> Self {
        Self { pid, name: String::new(), real_app_name: String::new(), is_application: true, foreground_running: None }
    }
}

/// How a process Trail watched ended (`monitorprocesstermination`). The device sends the status
/// once, when the process is gone; a field it did not send is `None`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosDeviceProcessTermination {
    pub pid: u32,
    /// The signal that ended the process (9 = killed, 11 = segmentation fault, ...).
    pub terminating_signal: Option<i32>,
    pub was_core_dump_created: Option<bool>,
    pub exit_code: Option<i32>,
}

/// One Darwin notification the device relayed (`notification_proxy`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
pub struct IosDeviceNotification {
    pub name: String,
}

/// The signals Trail sends to a process. Which process may be signalled is the caller's policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u32)]
pub enum IosDeviceSignal {
    Terminate = 15,
    Kill = 9,
}

/// What the device confirmed after a signal.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize)]
pub struct IosDeviceSignalDelivery {
    pub pid: u32,
    pub signal: u32,
}

/// An app icon as the device rendered it.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAppIcon {
    pub png: Vec<u8>,
    pub pixel_width: f64,
    pub pixel_height: f64,
    /// The device had no real icon and drew a generic one.
    pub is_placeholder: bool,
}

/// A file domain of the device's file service. Paths are relative to the domain root.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceFileDomain {
    /// An app's own data container (apps signed for development; the App Store ones refuse).
    AppDataContainer {
        bundle_identifier: String,
    },
    AppGroupDataContainer {
        group_identifier: String,
    },
    Temporary,
    /// The system crash-log store.
    SystemCrashLogs,
}

impl IosDeviceFileDomain {
    /// The library's name of the domain.
    pub fn wire_name(&self) -> &'static str {
        match self {
            Self::AppDataContainer { .. } => "appDataContainer",
            Self::AppGroupDataContainer { .. } => "appGroupDataContainer",
            Self::Temporary => "temporary",
            Self::SystemCrashLogs => "systemCrashLogs",
        }
    }

    /// The bundle or group identifier the container domains need; empty for the others.
    pub fn identifier(&self) -> &str {
        match self {
            Self::AppDataContainer { bundle_identifier } => bundle_identifier,
            Self::AppGroupDataContainer { group_identifier } => group_identifier,
            Self::Temporary | Self::SystemCrashLogs => "",
        }
    }
}

/// What an open channel pushes, on the generation's own thread, without being asked.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum IosDeviceChannelEvent {
    /// One element the device pushed, as JSON (data as base64, dates as text).
    Element(Vec<u8>),
    /// The stream finished (`None`) or failed. Always the last event of a channel that was not
    /// closed first.
    Ended(Option<IosDeviceServiceFailure>),
    /// An event this version cannot read; for the debug log.
    Issue(String),
}
