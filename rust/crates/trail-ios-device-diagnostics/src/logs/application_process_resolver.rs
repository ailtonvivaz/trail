//! Which process of the device is an app's main process, from the app and process lists.

use percent_encoding::percent_decode_str;
use trail_ios_device_contracts::{IosDeviceInstalledApp, IosDeviceProcess};

pub struct IosDeviceApplicationProcessResolver;

impl IosDeviceApplicationProcessResolver {
    /// The pid of `bundle_identifier`'s main process and whether the app is installed.
    pub fn resolve(
        bundle_identifier: &str,
        apps: &[IosDeviceInstalledApp],
        processes: &[IosDeviceProcess],
    ) -> (Option<u32>, bool) {
        let (app, pid) = Self::resolve_application(bundle_identifier, apps, processes);
        (pid, app.is_some())
    }

    /// The installed app of `bundle_identifier` and its main process, if any: the process whose
    /// executable sits directly in the app's `.app` directory (an extension's lives deeper, under
    /// `PlugIns/`). The lowest pid wins when several match.
    pub fn resolve_application<'a>(
        bundle_identifier: &str,
        apps: &'a [IosDeviceInstalledApp],
        processes: &[IosDeviceProcess],
    ) -> (Option<&'a IosDeviceInstalledApp>, Option<u32>) {
        let Some(app) = apps.iter().find(|app| app.bundle_identifier == bundle_identifier) else {
            return (None, None);
        };
        let main = processes
            .iter()
            .filter(|process| Self::is_main_executable(process.executable.as_deref(), &app.path))
            .map(|process| process.pid)
            .min();
        (Some(app), main)
    }

    /// Whether `executable_path` is a binary directly under `bundle_path` (not under `PlugIns/`).
    pub fn is_main_executable(executable_path: Option<&str>, bundle_path: &str) -> bool {
        let Some(executable_path) = executable_path else {
            return false;
        };
        let root = Self::normalized(bundle_path);
        if root.is_empty() {
            return false;
        }
        Self::normalized(executable_path)
            .strip_prefix(&root)
            .and_then(|rest| rest.strip_prefix('/'))
            .is_some_and(|name| !name.contains('/'))
    }

    /// A path without scheme, percent-encoding, trailing slash or the `/private` firmlink prefix, so
    /// `file:///private/var/…/App.app/` and `/var/…/App.app` compare equal.
    pub fn normalized(path: &str) -> String {
        let text = path.strip_prefix("file://").unwrap_or(path);
        // Text that does not decode to UTF-8 is compared as written.
        let mut text =
            percent_decode_str(text).decode_utf8().map_or_else(|_| text.to_owned(), |text| text.into_owned());
        while text.len() > 1 && text.ends_with('/') {
            text.pop();
        }
        if text.starts_with("/private/") {
            text.drain(.."/private".len());
        }
        text
    }
}
