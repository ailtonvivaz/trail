//! Installations visible to the calling process. A PATH entry is a reference to a command, never
//! permission to run it, change it or infer that Trail owns the entry.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use trail_host::process::executable_name;
use trail_logging::{Area, LogValue, Logger};

use super::channel::resolve_links;
use super::{
    NativeInstallation, TrailCommandLink, TrailCommandLinkStatus, TrailCommandLinkStatusState,
    TrailInstallationChannel, TrailProduct, TrailProductVersion, host_links,
};

static LOG: Logger = Logger::new(Area::Install, "inventory");

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrailInstallationInventory {
    pub installations: Vec<Installation>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Installation {
    /// The resolved command. Equal versions in different locations remain separate.
    pub command: String,
    /// A verified native launcher, stable across updates.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub launcher: Option<String>,
    pub source: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub current: bool,
    pub first_on_path: bool,
    /// The distinct names through which PATH reaches this installation, in search order.
    pub path_commands: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cli_requested: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub desktop_requested: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path_added: Option<bool>,
}

enum Reference {
    Current,
    OnPath { first: bool },
    Other,
}

#[derive(Default)]
struct Scan {
    inventory: TrailInstallationInventory,
    by_command: HashMap<PathBuf, usize>,
}

impl Scan {
    fn record(&mut self, candidate: &Path, reference: Reference) {
        if !host_links::is_executable(candidate) {
            return;
        }
        let resolved = resolve_links(candidate);
        let native = NativeInstallation::for_executable(&resolved);
        let command = native.as_ref().map(NativeInstallation::command).unwrap_or(resolved);
        let copies = &mut self.inventory.installations;
        let index = if let Some(&index) = self.by_command.get(&command) {
            index
        } else {
            let current = matches!(reference, Reference::Current);
            if !current && native.is_none() && !TrailCommandLink::is_trail_command(candidate, true) {
                return;
            }
            let channel = TrailInstallationChannel::detect(Some(&command));
            let receipt = native.as_ref().map(|install| &install.receipt);
            let source = if receipt.is_some() { "native" } else { channel.as_str() };
            let version = receipt
                .map(|record| record.version.clone())
                .or_else(|| TrailCommandLink::version_of_target(&command))
                .or_else(|| current.then(|| TrailProductVersion::current().to_string()));
            let index = copies.len();
            copies.push(Installation {
                command: command.to_string_lossy().into_owned(),
                launcher: native.as_ref().map(|install| install.launcher().to_string_lossy().into_owned()),
                source: source.to_owned(),
                version,
                current,
                first_on_path: false,
                path_commands: Vec::new(),
                cli_requested: receipt.map(|record| record.cli_requested),
                desktop_requested: receipt.map(|record| record.desktop_requested),
                path_added: receipt.map(|record| record.path_added),
            });
            self.by_command.insert(command, index);
            index
        };
        if let Reference::OnPath { first } = reference {
            let copy = &mut copies[index];
            copy.first_on_path |= first;
            let path = candidate.to_string_lossy().into_owned();
            if !copy.path_commands.contains(&path) {
                copy.path_commands.push(path);
            }
        }
    }

    fn known_locations(&mut self, link: &TrailCommandLink) {
        if let Some(root) = link.native_root()
            && (root.join("installation.json").exists() || root.join("installation.json").is_symlink())
        {
            match NativeInstallation::installed_at(&root) {
                Ok(Some(install)) => self.record(&install.launcher(), Reference::Other),
                Ok(None) => {}
                Err(error) => {
                    LOG.debug(
                        "Could not read the native Trail installation",
                        &[("root", LogValue::private(root.display())), ("error", LogValue::private(&error))],
                    );
                    self.inventory.warnings.push(
                        "The native Trail installation is incomplete or unreadable. Run the native installer to repair it."
                            .to_owned(),
                    );
                }
            }
        }
        #[cfg(target_os = "macos")]
        if link.variable(TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY).is_none() {
            for base in [PathBuf::from("/Applications"), link.home.join("Applications")] {
                self.record(&base.join("Trail.app/Contents/MacOS/trail"), Reference::Other);
            }
        }
        for command in link.homebrew_commands() {
            self.record(&command, Reference::Other);
        }
    }
}

impl TrailInstallationInventory {
    pub(super) fn inspect(link: &TrailCommandLink, status: &TrailCommandLinkStatus, first: Option<&Path>) -> Self {
        let mut scan = Scan::default();
        if let Some(current) = &link.executable {
            scan.record(current, Reference::Current);
        }
        let name = executable_name(TrailProduct::COMMAND_NAME);
        for folder in link.path_entries() {
            let path = folder.join(&name);
            scan.record(&path, Reference::OnPath { first: first == Some(path.as_path()) });
        }
        if let Some(location) = link.location() {
            scan.record(&location, Reference::Other);
        }
        if !link.development {
            scan.known_locations(link);
            scan.inventory.diagnose(status, first.is_some());
        }
        scan.inventory
    }

    fn diagnose(&mut self, status: &TrailCommandLinkStatus, found_on_path: bool) {
        if status.target_exists == Some(false) {
            self.warnings.push(
                "The terminal command points to a missing Trail. Restore that installation or choose another copy."
                    .to_owned(),
            );
        }
        let Some(current) = self.installations.iter().find(|copy| copy.current) else { return };
        if found_on_path && !current.first_on_path {
            let reason = if self.installations.iter().any(|copy| copy.first_on_path) {
                "PATH selects another Trail installation."
            } else {
                "The first command named `trail` on PATH could not be identified as Trail."
            };
            self.warnings.push(format!(
                "{reason} Use the full path of the copy you want or review the order of folders in PATH."
            ));
        } else if status.state == TrailCommandLinkStatusState::PointsToAnotherTrail
            && status.target_exists == Some(true)
        {
            self.warnings.push(
                "The managed command points to another Trail. Use the full path to run this copy without changing it."
                    .to_owned(),
            );
        } else if !found_on_path
            && status.state == TrailCommandLinkStatusState::PointsHere
            && current.cli_requested != Some(false)
        {
            self.warnings
                .push("PATH cannot find this command. Check its folder in PATH and reopen the terminal.".to_owned());
        }
    }
}
