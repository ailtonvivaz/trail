//! A microphone source outlives the command that selected it. The caller's finite lease enforces
//! agent control on every change. A daemon lease keeps the Session alive without indefinitely
//! reserving the device for the last agent.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use async_trait::async_trait;
use trail_base::{DeviceId, OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_device::{DeviceDiscoverySnapshot, DeviceObservedState};
use trail_runtime::{SessionClientKind, SessionOwnerRequest};
use trail_session::{DeviceSessionAccess, SessionGenerationEvent, SessionHandle};
use trail_tools::{MicrophoneController, MicrophoneSelection, MicrophoneState};

use crate::{DaemonFeature, DeviceTransition, ShutdownStage};

struct Hold {
    token: u64,
    handle: SessionHandle,
    boot: Option<String>,
    _watch: OwnedTask<()>,
}

#[derive(Default)]
struct State {
    holds: HashMap<DeviceId, Hold>,
    idle_watches: HashMap<DeviceId, OwnedTask<()>>,
    opening: HashSet<DeviceId>,
    interrupted: HashSet<DeviceId>,
    closed: bool,
    next_token: u64,
}

pub(crate) struct DaemonMicrophoneSessions {
    me: Weak<Self>,
    runtime: Arc<DaemonRuntimeService>,
    controller: MicrophoneController,
    state: Mutex<State>,
}

/// Marks one source change of a device in flight; on the way out the hold that remains is watched
/// for a release made outside Trail.
struct Change<'a> {
    sessions: &'a DaemonMicrophoneSessions,
    device_id: DeviceId,
}

impl Drop for Change<'_> {
    fn drop(&mut self) {
        let mut state = self.sessions.lock();
        state.opening.remove(&self.device_id);
        state.interrupted.remove(&self.device_id);
        let token = state.holds.get(&self.device_id).map(|hold| hold.token);
        if let Some(token) = token {
            let watch = self.sessions.watch_for_release(self.device_id.clone(), token);
            state.idle_watches.insert(self.device_id.clone(), watch);
        }
    }
}

fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled.")
}

impl DaemonMicrophoneSessions {
    pub(crate) fn new(runtime: Arc<DaemonRuntimeService>, controller: MicrophoneController) -> Arc<Self> {
        Arc::new_cyclic(|me| Self { me: me.clone(), runtime, controller, state: Mutex::default() })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) async fn set(
        &self,
        selection: MicrophoneSelection,
        access: &DeviceSessionAccess,
    ) -> TrailResult<MicrophoneState> {
        let device_id = access.device_id().clone();
        {
            let mut state = self.lock();
            if state.closed {
                return Err(cancelled());
            }
            if !state.opening.insert(device_id.clone()) {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "The microphone source is changing. Try again.",
                )
                .retryable(true));
            }
            state.idle_watches.remove(&device_id);
        }
        let _change = Change { sessions: self, device_id: device_id.clone() };
        if selection.source == "off" {
            let result = self.controller.set(selection, access).await?;
            let hold = self.lock().holds.remove(&device_id);
            drop(hold);
            return Ok(result);
        }
        let is_new = !self.lock().holds.contains_key(&device_id);
        if is_new {
            self.open_hold(access).await?;
        }
        let current = self.lock().holds.get(&device_id).is_some_and(|hold| {
            hold.handle.access().session_id() == access.session_id()
                && hold.handle.access().generation() == access.generation()
        });
        if !current {
            return Err(TrailError::new(TrailErrorCode::SessionStale, "The microphone session ended. Try again.")
                .retryable(true));
        }
        let result = self.controller.set(selection, access).await;
        if result.is_err() && is_new {
            self.stop(&device_id, false).await;
        }
        result
    }

    async fn open_hold(&self, access: &DeviceSessionAccess) -> TrailResult<()> {
        let device_id = access.device_id().clone();
        let mut generations = self.runtime.session_generations(&device_id);
        let owner = SessionOwnerRequest::new(
            SessionClientKind::Daemon,
            self.runtime.daemon_boot_id(),
            "tools.microphone.hold",
            access.session_id(),
            None,
        )?;
        let opened = self.runtime.open_session(&device_id, &owner).await?;
        let mut state = self.lock();
        if state.closed
            || state.interrupted.contains(&device_id)
            || opened.snapshot.session_id != access.session_id()
            || opened.snapshot.generation != access.generation()
        {
            return Err(cancelled());
        }
        state.next_token += 1;
        let token = state.next_token;
        let (sessions, device) = (self.me.clone(), device_id.clone());
        let (session_id, generation) = (access.session_id().to_owned(), access.generation());
        let watch = OwnedTask::spawn(async move {
            while let Some(event) = generations.next().await {
                if let SessionGenerationEvent::Ending { session_id: ending, generation: ended } = event
                    && ending == session_id
                    && ended == generation
                {
                    // Retiring drops this watch: the release runs on its own task.
                    tokio::spawn(async move {
                        if let Some(sessions) = sessions.upgrade() {
                            sessions.retire(&device, token).await;
                        }
                    });
                    return;
                }
            }
        });
        state.holds.insert(
            device_id,
            Hold { token, handle: opened.handle, boot: opened.snapshot.boot_identity, _watch: watch },
        );
        Ok(())
    }

    /// The user can change the simulator's input outside Trail. Subscribes after each change so
    /// the first state also covers a release during the selection.
    fn watch_for_release(&self, device_id: DeviceId, token: u64) -> OwnedTask<()> {
        let (sessions, controller) = (self.me.clone(), self.controller.clone());
        OwnedTask::spawn(async move {
            let mut states = controller.changes(&device_id);
            while let Some(state) = states.next().await {
                if state.source == "off" {
                    if let Some(sessions) = sessions.upgrade() {
                        sessions.release_idle(&device_id, token);
                    }
                    return;
                }
            }
        })
    }

    fn release_idle(&self, device_id: &DeviceId, token: u64) {
        let released = {
            let mut state = self.lock();
            if state.opening.contains(device_id) || state.holds.get(device_id).is_none_or(|hold| hold.token != token) {
                return;
            }
            (state.idle_watches.remove(device_id), state.holds.remove(device_id))
        };
        // Dropped outside the lock: the hold gives its Session lease back.
        drop(released);
    }

    async fn retire(&self, device_id: &DeviceId, token: u64) {
        if self.lock().holds.get(device_id).is_some_and(|hold| hold.token == token) {
            self.stop(device_id, true).await;
        }
    }

    pub(crate) async fn stop(&self, device_id: &DeviceId, ending_session: bool) {
        let (hold, watch) = {
            let mut state = self.lock();
            if state.opening.contains(device_id) {
                state.interrupted.insert(device_id.clone());
            }
            let watch = state.idle_watches.remove(device_id);
            (state.holds.remove(device_id), watch)
        };
        drop(watch);
        let Some(hold) = hold else { return };
        self.controller.stop(device_id, ending_session).await;
        drop(hold);
    }

    async fn observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        for device in &snapshot.devices {
            let ended = self.lock().holds.get(&device.device_id).is_some_and(|hold| match device.observed_state {
                DeviceObservedState::Stopped => true,
                DeviceObservedState::Started => {
                    hold.boot.as_ref().zip(device.boot_identity.as_ref()).is_some_and(|(before, now)| before != now)
                }
                _ => false,
            });
            if ended {
                self.stop(&device.device_id, true).await;
            }
        }
    }

    async fn close(&self) {
        self.lock().closed = true;
        self.controller.shutdown().await;
        let held: Vec<DeviceId> = self.lock().holds.keys().cloned().collect();
        for device_id in held {
            self.stop(&device_id, true).await;
        }
    }
}

/// The microphone as a part of the daemon: it gives a device its own input back before the device
/// goes, and every device's before the daemon stops.
pub(crate) struct Microphone(pub(crate) Arc<DaemonMicrophoneSessions>);

#[async_trait]
impl DaemonFeature for Microphone {
    fn blocks_retirement(&self) -> bool {
        let state = self.0.lock();
        !state.holds.is_empty() || !state.opening.is_empty()
    }

    async fn release_device(&self, transition: &DeviceTransition) {
        self.0.stop(&transition.device_id, true).await;
    }

    async fn devices_observed(&self, snapshot: &DeviceDiscoverySnapshot) {
        self.0.observed(snapshot).await;
    }

    fn shutdown_stage(&self) -> ShutdownStage {
        ShutdownStage::Microphone
    }

    async fn shutdown(&self) {
        self.0.close().await;
    }
}
