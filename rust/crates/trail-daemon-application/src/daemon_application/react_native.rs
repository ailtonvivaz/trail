//! The React Native app on a device and the development server behind it.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

use trail_base::{DeviceId, EventStream, SharedClock, TrailResult, merged_signals};
use trail_diagnostics::{ProcessExitWatcher, ProcessExitWatching};
use trail_logging::{Area, LogValue, Logger};
use trail_react_native::{HostMetroPorts, ReactNativeStatus};
use trail_runtime::SessionOwnerRequest;

use super::DaemonApplication;

static LOG: Logger = Logger::new(Area::Daemon, "react-native");

/// Exit of the development server's processes behind the Metro the last status read of each
/// (device, application) found: one watcher per key, so a read for another app does not drop this
/// one's processes. Bounded by the pairs ever read; an absent Metro leaves an empty watcher.
pub(super) struct MetroProcessExits {
    clock: SharedClock,
    ports: HostMetroPorts,
    watchers: Mutex<HashMap<(DeviceId, String), Arc<ProcessExitWatcher>>>,
}

impl MetroProcessExits {
    pub(super) fn new(clock: SharedClock) -> Self {
        Self { clock, ports: HostMetroPorts::default(), watchers: Mutex::default() }
    }

    fn watcher(&self, device_id: &DeviceId, application_id: &str) -> Arc<ProcessExitWatcher> {
        self.watchers
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .entry((device_id.clone(), application_id.to_owned()))
            .or_insert_with(|| {
                let label = format!("metro.{}.{application_id}", device_id.native_identifier());
                Arc::new(ProcessExitWatcher::new(label, self.clock.clone()))
            })
            .clone()
    }

    /// The watched processes follow the last read: Metro found is watched, Metro absent drops.
    fn follow(&self, status: &ReactNativeStatus, device_id: &DeviceId, application_id: &str) {
        let listening = status.metro.as_ref().map(|metro| self.ports.listening_process_ids(metro.port));
        let processes: HashSet<i32> =
            listening.into_iter().flatten().filter_map(|process| i32::try_from(process).ok()).collect();
        self.watcher(device_id, application_id).watch(&processes);
    }
}

impl DaemonApplication {
    /// React Native inspection state for the app; detection itself never attaches a debugger.
    pub async fn react_native_status(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ReactNativeStatus> {
        self.require_admission()?;
        let mut status = self.runtime.react_native_status(device_id, application_id, owner).await?;
        self.metro_exits.follow(&status, device_id, application_id);
        if let Some(target) = &mut status.target {
            // The version is a nicety; the status stands without it.
            match self.network_traffic_controller().state(device_id).await {
                Ok(traffic) if traffic.application_id.as_deref() == Some(application_id) => {
                    if let Some(inspector) = traffic.inspector
                        && inspector.target_id == target.id
                    {
                        target.react_native_version = inspector.react_native_version;
                    }
                }
                Ok(_) => {}
                Err(error) => {
                    LOG.debug("React Native status read without traffic state", &[("error", LogValue::error(&error))])
                }
            }
        }
        Ok(status)
    }

    pub async fn reconnect_react_native(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ReactNativeStatus> {
        self.require_admission()?;
        self.runtime.reconnect_react_native(device_id, application_id, owner).await
    }

    /// Signals when the React Native inspection status may have changed: the traffic's inspector
    /// attaching or losing its socket, or an app displaced by another debugger or reconnected. Metro stopping is an event: the process that answered the last read
    /// is watched and its exit signals. Metro starting, or listing another target, has no signal
    /// (safety interval).
    pub fn react_native_changes(&self, device_id: &DeviceId, application_id: &str) -> EventStream<()> {
        merged_signals(vec![
            self.network_traffic_changes(device_id),
            self.runtime.react_native_displacement_changes(),
            self.metro_exits.watcher(device_id, application_id).changes(),
        ])
    }
}
