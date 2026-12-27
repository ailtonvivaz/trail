//! The pid of an installed application's process, from the device's process list. The remote
//! accessibility service reads by pid, and asking a pid that is not on screen freezes the phone's
//! `axauditd`: so the pid always comes from this lookup, never from a scan.
//!
//! A found pid is kept and checked by the caller (the app root read fails when the process is gone);
//! `forget` drops it so the next lookup reads the list again, which costs ~0.7 s on the phone.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use trail_ios_device_contracts::{
    IosDeviceForegroundProcess, IosDeviceInstalledApp, IosDeviceServiceFailure, IosDeviceServices,
};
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

impl IosDeviceForeignAccessibilitySurface {
    /// A WebContent executable can draw at a hit point, but its name cannot identify the app that
    /// hosts it.
    fn drawn_by(process: &IosDeviceForegroundProcess) -> Option<Self> {
        if process.real_app_name == "/System/Library/CoreServices/SpringBoard.app/SpringBoard" {
            Some(Self::SpringBoard)
        } else if process.name == "com.apple.WebKit.WebContent" || process.real_app_name.contains("WebKit.WebContent") {
            Some(Self::WebContent)
        } else {
            None
        }
    }
}

#[derive(Default)]
struct State {
    installed: Option<Vec<IosDeviceInstalledApp>>,
    known: HashMap<String, u32>,
    /// What each process of the last list read draws, and the one the list was read for.
    listed: HashMap<i64, Option<IosDeviceForeignAccessibilitySurface>>,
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
    /// running. The Home Screen's is known by its executable: the phone lists it neither among the
    /// installed apps nor as an application.
    pub async fn process_id(&self, bundle_identifier: &str) -> Result<Option<u32>, IosDeviceServiceFailure> {
        if let Some(pid) = self.lock().known.get(bundle_identifier) {
            return Ok(Some(*pid));
        }
        let is_home = bundle_identifier == Self::SPRING_BOARD;
        let mut path = self.path_of(bundle_identifier);
        if path.is_none() && !is_home {
            let started = Instant::now();
            let installed = self.services.installed_apps(false).await?;
            LOG.debug(
                "remote AX lookup read the installed apps",
                &[("ms", LogValue::public(started.elapsed().as_millis())), ("apps", LogValue::public(installed.len()))],
            );
            self.lock().installed = Some(installed);
            path = self.path_of(bundle_identifier);
        }
        if path.is_none() && !is_home {
            return Ok(None);
        }
        let started = Instant::now();
        let processes = self.services.foreground_processes().await?;
        LOG.debug(
            "remote AX lookup read the processes",
            &[
                ("ms", LogValue::public(started.elapsed().as_millis())),
                ("processes", LogValue::public(processes.len())),
            ],
        );
        self.keep(&processes);
        let belongs = |process: &&IosDeviceForegroundProcess| match &path {
            Some(path) => process.is_application && (self.in_bundle)(Some(&process.real_app_name), path),
            None => {
                IosDeviceForeignAccessibilitySurface::drawn_by(process)
                    == Some(IosDeviceForeignAccessibilitySurface::SpringBoard)
            }
        };
        let Some(process) = processes.iter().find(belongs) else {
            LOG.debug("remote AX lookup found no running process for the application", &[]);
            return Ok(None);
        };
        self.lock().known.insert(bundle_identifier.to_owned(), process.pid);
        Ok(Some(process.pid))
    }

    /// What a process other than the application's draws; `None` when perception has no policy for
    /// it. It is the same for as long as the process lives, so the phone's list is read only for a
    /// process not met before.
    pub async fn foreign_surface(
        &self,
        pid: i64,
    ) -> Result<Option<IosDeviceForeignAccessibilitySurface>, IosDeviceServiceFailure> {
        // The first list can be of a reading that was already running, from before the process
        // started; the second one begins after the process drew.
        for _ in 0..2 {
            if let Some(surface) = self.lock().listed.get(&pid) {
                return Ok(*surface);
            }
            let processes = self.services.foreground_processes().await?;
            self.keep(&processes);
        }
        Ok(*self.lock().listed.entry(pid).or_default())
    }

    /// The processes that draw web pages, as far as the last list tells.
    pub fn web_content(&self) -> HashSet<i64> {
        let web = |(pid, surface): (&i64, &Option<_>)| {
            (*surface == Some(IosDeviceForeignAccessibilitySurface::WebContent)).then_some(*pid)
        };
        self.lock().listed.iter().filter_map(web).collect()
    }

    /// Only a hit owned by the system process identified in the device's process list
    /// permits reading its tree over an application.
    pub fn listed_springboard(&self) -> Option<i64> {
        self.lock().listed.iter().find_map(|(&pid, &surface)| {
            (surface == Some(IosDeviceForeignAccessibilitySurface::SpringBoard)).then_some(pid)
        })
    }

    fn keep(&self, processes: &[IosDeviceForegroundProcess]) {
        let kind = |process: &IosDeviceForegroundProcess| {
            (i64::from(process.pid), IosDeviceForeignAccessibilitySurface::drawn_by(process))
        };
        self.lock().listed = processes.iter().map(kind).collect();
    }

    /// Drops the kept pid of an application (its process ended or the read of it failed).
    pub fn forget(&self, bundle_identifier: &str) {
        self.lock().known.remove(bundle_identifier);
    }

    /// iOS gives a replacement bundle a new container. Neither an executable path nor a
    /// process matched against the old installation identifies the new one.
    pub fn installations_changed(&self) {
        *self.lock() = State::default();
    }
}
