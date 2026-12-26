//! The readings of the process list, and which process belongs to which app of the user.

use std::collections::{BTreeMap, HashSet};
use std::sync::Arc;

use trail_application::InstalledApplication;
use trail_base::TrailResult;
use trail_ios_device_contracts::{IosDeviceInstalledApp, IosDeviceProcess, IosDeviceServiceFailure};
use trail_logging::LogValue;

use super::watcher::{Scanning, Tracked};
use crate::{IosDeviceApplicationProcessResolver, IosDeviceCrashWatcher, IosDeviceToolsLog};

impl IosDeviceCrashWatcher {
    /// One reading of the process list: starts of app processes since the last one, exits of the
    /// ones with no monitor, and monitors for the new ones. Readings never overlap; one requested
    /// meanwhile runs right after.
    pub async fn scan(self: &Arc<Self>) -> Result<(), IosDeviceServiceFailure> {
        {
            let mut state = self.state();
            if state.scanning {
                state.rescan_needed = true;
                return Ok(());
            }
            state.scanning = true;
        }
        let mut scanning = Scanning(Some(self.as_ref()));
        loop {
            let reload = {
                let mut state = self.state();
                state.rescan_needed = false;
                std::mem::take(&mut state.application_refresh_needed)
            };
            if reload {
                self.reload_applications().await;
            }
            self.read_processes().await?;
            let mut state = self.state();
            if state.stopped || !(state.rescan_needed || state.application_refresh_needed) {
                // Cleared under the same lock as the check, so no request falls between them.
                state.scanning = false;
                scanning.0 = None;
                return Ok(());
            }
        }
    }

    async fn reload_applications(&self) {
        let apps = match self.services.installed_apps(false).await {
            Ok(apps) => apps,
            Err(error) => return self.refresh_failed(&error),
        };
        if self.state().stopped {
            return;
        }
        match Self::map_installed_applications(&apps) {
            Ok(applications) => self.state().applications = applications,
            Err(error) => self.refresh_failed(&error),
        }
    }

    fn refresh_failed<E: std::error::Error + 'static>(&self, error: &E) {
        IosDeviceToolsLog::CRASHES.debug(
            "crash watch applications refresh failed",
            &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(error))],
        );
    }

    pub fn map_installed_applications(apps: &[IosDeviceInstalledApp]) -> TrailResult<Vec<InstalledApplication>> {
        apps.iter()
            .map(|app| {
                InstalledApplication::new(
                    app.bundle_identifier.clone(),
                    app.name.clone(),
                    app.is_first_party,
                    Some(app.path.clone()),
                    app.version.clone(),
                    app.bundle_version.clone(),
                )
            })
            .collect()
    }

    async fn read_processes(self: &Arc<Self>) -> Result<(), IosDeviceServiceFailure> {
        let processes = self.services.running_processes().await?;
        let at = {
            let mut state = self.state();
            if state.stopped {
                return Ok(());
            }
            let at = (self.now)();
            state.last_read_at = Some(at);
            at
        };
        let under_test = self.under_test().await;
        let by_trail = {
            let mut state = self.state();
            let by_trail = std::mem::take(&mut state.activity_since_last_read);
            let started_at = state.baseline_read.then_some(at);
            let mut current = BTreeMap::new();
            let mut listed = HashSet::new();
            for process in &processes {
                listed.insert(process.pid);
                if state.terminated.contains(&process.pid) {
                    continue;
                }
                let Some(application) = Self::application(&state.applications, process) else {
                    continue;
                };
                let tracked = state.tracked.get(&process.pid).cloned().unwrap_or_else(|| Tracked {
                    application_id: application.application_id.clone(),
                    process_name: process
                        .executable
                        .as_deref()
                        .and_then(Self::process_name)
                        .unwrap_or_else(|| application.name.clone()),
                    opened_by_trail: by_trail,
                    started_at,
                });
                current.insert(process.pid, tracked);
            }
            // A monitored process stays tracked until its channel reports it, even if the list no
            // longer shows it.
            for (pid, process) in &state.tracked {
                if !current.contains_key(pid) && state.monitors.contains_key(pid) {
                    current.insert(*pid, process.clone());
                }
            }
            state.terminated.retain(|pid| listed.contains(pid));
            state.unmonitorable.retain(|pid| listed.contains(pid));
            let before = std::mem::replace(&mut state.tracked, current);
            let mut gone = Vec::new();
            if state.baseline_read {
                for (pid, process) in &state.tracked {
                    if !before.contains_key(pid) {
                        self.events.send(Ok(Self::started(*pid, process, at)));
                    }
                }
                // A monitored process that left the list reports through its channel; only the
                // others are told here.
                for (pid, process) in before {
                    if !state.tracked.contains_key(&pid) && !state.monitors.contains_key(&pid) {
                        gone.push((pid, process));
                    }
                }
            }
            state.baseline_read = true;
            drop(state);
            for (pid, process) in gone {
                self.exited(pid, process, at, None);
            }
            by_trail
        };
        self.fill_monitors(under_test).await;
        let (tracked, monitored) = {
            let state = self.state();
            (state.tracked.len(), state.monitors.len())
        };
        IosDeviceToolsLog::CRASHES.debug(
            "crash watch processes read",
            &[
                ("device", LogValue::id(&self.udid)),
                ("processes", LogValue::public(processes.len())),
                ("tracked", LogValue::public(tracked)),
                ("monitored", LogValue::public(monitored)),
                ("openedByTrail", LogValue::public(by_trail)),
            ],
        );
        Ok(())
    }

    pub(super) fn application<'a>(
        applications: &'a [InstalledApplication],
        process: &IosDeviceProcess,
    ) -> Option<&'a InstalledApplication> {
        let executable = Self::normalized(process.executable.as_deref()?);
        applications.iter().find(|app| {
            // Apple's removable apps (Maps, Stocks) also live under the user marker; they are not
            // the user's apps.
            Self::is_user_application(app)
                && app.bundle_path.as_deref().map(Self::normalized).is_some_and(|path| {
                    executable.strip_prefix(&path).is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
                })
        })
    }

    /// An app the user installed.
    pub(super) fn is_user_application(app: &InstalledApplication) -> bool {
        !app.is_system
            && app
                .bundle_path
                .as_deref()
                .map(Self::normalized)
                .is_some_and(|path| path.to_lowercase().contains(Self::USER_APPLICATION_MARKER))
    }

    /// A process URL is percent-encoded; the installation proxy's bundle path is not and is taken as
    /// written.
    pub(super) fn normalized(path: &str) -> String {
        if path.starts_with("file://") {
            return IosDeviceApplicationProcessResolver::normalized(path);
        }
        let mut path = path.strip_prefix("/private").filter(|rest| rest.starts_with('/')).unwrap_or(path).to_owned();
        while path.len() > 1 && path.ends_with('/') {
            path.pop();
        }
        path
    }

    pub(super) fn process_name(executable: &str) -> Option<String> {
        Self::normalized(executable).split('/').rfind(|part| !part.is_empty()).map(str::to_owned)
    }
}
