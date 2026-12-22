//! The pid of an installed application's process, from the device's process list. The remote
//! accessibility service reads by pid, and asking a pid that is not on screen freezes the phone's
//! `axauditd`: so the pid always comes from this lookup, never from a scan.
//!
//! A found pid is kept and checked by the caller (the app root read fails when the process is gone);
//! `forget` drops it so the next lookup reads the list again, which costs ~0.7 s on the phone.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use trail_ios_device_contracts::{IosDeviceInstalledApp, IosDeviceServiceFailure, IosDeviceServices};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Ios, "device-ax-process");

/// Whether the process whose executable is the first argument runs from the app bundle at the
/// second.
pub type IosDeviceBundleProcessMatch = Arc<dyn Fn(Option<&str>, &str) -> bool + Send + Sync>;

/// The foreign processes perception has an explicit policy for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceForeignAccessibilitySurface {
    SpringBoard,
    WebContent,
}

#[derive(Default)]
struct State {
    installed: Option<Vec<IosDeviceInstalledApp>>,
    known: HashMap<String, u32>,
}

pub struct IosDeviceApplicationProcessLookup {
    services: Arc<dyn IosDeviceServices>,
    in_bundle: IosDeviceBundleProcessMatch,
    state: Mutex<State>,
}

impl IosDeviceApplicationProcessLookup {
    pub const SPRING_BOARD: &'static str = "com.apple.springboard";

    pub fn new(services: Arc<dyn IosDeviceServices>, in_bundle: IosDeviceBundleProcessMatch) -> Self {
        Self { services, in_bundle, state: Mutex::new(State::default()) }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn path_of(&self, bundle_identifier: &str) -> Option<String> {
        self.lock()
            .installed
            .as_ref()?
            .iter()
            .find(|app| app.bundle_identifier == bundle_identifier)
            .map(|app| app.path.clone())
    }

    /// The pid of the process of `bundle_identifier`, or `None` when the app is not installed or not
    /// running.
    pub async fn process_id(&self, bundle_identifier: &str) -> Result<Option<u32>, IosDeviceServiceFailure> {
        if let Some(pid) = self.lock().known.get(bundle_identifier) {
            return Ok(Some(*pid));
        }
        let mut path = self.path_of(bundle_identifier);
        if path.is_none() {
            let started = Instant::now();
            let installed = self.services.installed_apps(false).await?;
            LOG.debug(
                "remote AX lookup read the installed apps",
                &[("ms", LogValue::public(started.elapsed().as_millis())), ("apps", LogValue::public(installed.len()))],
            );
            self.lock().installed = Some(installed);
            path = self.path_of(bundle_identifier);
        }
        let Some(path) = path else { return Ok(None) };
        let started = Instant::now();
        let processes = self.services.foreground_processes().await?;
        LOG.debug(
            "remote AX lookup read the processes",
            &[
                ("ms", LogValue::public(started.elapsed().as_millis())),
                ("processes", LogValue::public(processes.len())),
            ],
        );
        let Some(process) = processes
            .iter()
            .find(|process| process.is_application && (self.in_bundle)(Some(&process.real_app_name), &path))
        else {
            LOG.debug("remote AX lookup found no running process for the application", &[]);
            return Ok(None);
        };
        self.lock().known.insert(bundle_identifier.to_owned(), process.pid);
        Ok(Some(process.pid))
    }

    /// Classify only the foreign processes perception has an explicit policy for. A WebContent
    /// executable can draw at the hit point, but its name cannot identify the app that hosts it.
    pub async fn foreign_accessibility_surfaces(
        &self,
    ) -> Result<HashMap<i64, IosDeviceForeignAccessibilitySurface>, IosDeviceServiceFailure> {
        let processes = self.services.foreground_processes().await?;
        Ok(processes
            .iter()
            .filter_map(|process| {
                let surface = if process.real_app_name == "/System/Library/CoreServices/SpringBoard.app/SpringBoard" {
                    IosDeviceForeignAccessibilitySurface::SpringBoard
                } else if process.name == "com.apple.WebKit.WebContent"
                    || process.real_app_name.contains("WebKit.WebContent")
                {
                    IosDeviceForeignAccessibilitySurface::WebContent
                } else {
                    return None;
                };
                Some((i64::from(process.pid), surface))
            })
            .collect())
    }

    /// Drops the kept pid of an application (its process ended or the read of it failed).
    pub fn forget(&self, bundle_identifier: &str) {
        self.lock().known.remove(bundle_identifier);
    }
}
