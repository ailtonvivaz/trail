//! Every device's sound output: follows who uses the device, asks [`SoundOutputPolicy`] and applies
//! the result, the newest one last.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use trail_base::{
    Buffering, DeviceId, EventSender, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
    event_stream, run_to_completion, this_host,
};
use trail_logging::{Area, LogValue, Logger};

use super::{
    HostSoundOutputs, SavedSoundOutput, SavedSoundOutputs, SoundOutputActivity, SoundOutputDestination,
    SoundOutputDevice, SoundOutputPolicy, SoundOutputPreference, SoundOutputProvider, SoundOutputState,
    SoundOutputStore, SoundOutputSupport, SoundOutputUnsupported,
};

static LOG: Logger = Logger::new(Area::Tools, "sound-output");

struct Linger {
    id: u64,
    _wait: OwnedTask<()>,
}

#[derive(Default)]
struct Device {
    saved: SavedSoundOutput,
    started: bool,
    agent: Option<String>,
    agent_name: Option<String>,
    linger: Option<Linger>,
    unmuted_for_agent: bool,
    played: bool,
    /// Sounds from before this moment belong to an earlier use.
    window_start: u64,
    level: Option<f64>,
    support: Option<SoundOutputSupport>,
    applied: Option<SoundOutputDestination>,
    observers: BTreeMap<u64, EventSender<SoundOutputState>>,
    listening: Option<OwnedTask<()>>,
    /// One change at a time; each one applies what is wanted when its turn comes.
    applying: Arc<tokio::sync::Mutex<()>>,
}

impl Device {
    fn can_route(&self) -> bool {
        self.support.is_none_or(|support| support.unsupported.is_none())
    }

    fn turn_off(&mut self, now: u64) {
        self.saved.preference.muted = true;
        self.unmuted_for_agent = false;
        self.played = false;
        self.window_start = now;
    }

    fn end_agent(&mut self, now: u64) {
        self.linger = None;
        self.agent = None;
        self.agent_name = None;
        self.unmuted_for_agent = false;
        self.played = false;
        self.window_start = now;
    }

    fn stop_listening(&mut self) {
        self.listening = None;
        self.level = None;
    }

    fn hear(&mut self, reading: SoundOutputActivity, now: u64) {
        self.level = reading.level;
        let Some(ago) = reading.heard_ago else { return };
        let since = (ago.max(0.0) * 1_000_000_000.0) as u64;
        if now > since && now - since >= self.window_start {
            self.played = true;
        }
    }
}

/// The host's outputs at one moment.
struct HostReading {
    outputs: Vec<SoundOutputDevice>,
    default_output: Option<String>,
}

struct State {
    devices: HashMap<DeviceId, Device>,
    stored: SavedSoundOutputs,
    connected: HashSet<String>,
    /// Shared outputs the person has not chosen since they connected or the daemon started: sound
    /// sent there may go nowhere, unless the host itself plays on them.
    unproven: HashSet<String>,
    next_id: u64,
    closed: bool,
}

impl State {
    fn id(&mut self) -> u64 {
        self.next_id += 1;
        self.next_id
    }

    /// The device's entry, starting from what was saved for it.
    fn device(&mut self, device_id: &DeviceId) -> &mut Device {
        let stored = &self.stored;
        self.devices.entry(device_id.clone()).or_insert_with(|| Device {
            // A temporary app never inherits a host route or opens a speaker by itself.
            saved: if device_id.is_instance() {
                SavedSoundOutput {
                    preference: SoundOutputPreference {
                        output: Some(SoundOutputPreference::SYSTEM.to_owned()),
                        muted: true,
                        ..Default::default()
                    },
                    route: None,
                }
            } else {
                stored.get(device_id.as_str()).cloned().unwrap_or_default()
            },
            ..Device::default()
        })
    }

    fn policy(&mut self, device_id: &DeviceId, host: &HostReading) -> SoundOutputPolicy {
        let device = self.device(device_id);
        let mut policy = SoundOutputPolicy::new(device.saved.preference.clone());
        policy.agent_using = device.agent.is_some();
        policy.unmuted_for_agent = device.unmuted_for_agent;
        policy.can_silence =
            device.support.is_some_and(|support| support.unsupported.is_none() && !support.needs_driver);
        policy.played = device.played;
        if let Some(fixed) = policy.preference.fixed_output() {
            policy.output_available = host.outputs.iter().any(|output| output.id == fixed)
                && (!self.unproven.contains(fixed) || host.default_output.as_deref() == Some(fixed));
        }
        policy
    }

    fn snapshot(&mut self, device_id: &DeviceId, host: &HostReading) -> SoundOutputState {
        let policy = self.policy(device_id, host);
        let device = self.device(device_id);
        SoundOutputState {
            device_id: device_id.clone(),
            support: device
                .support
                .unwrap_or_else(|| SoundOutputSupport::unsupported(SoundOutputUnsupported::Unavailable)),
            output_available: policy.output_available,
            silence: policy.silence(),
            agent_using: policy.agent_using,
            recent_agent: device.linger.as_ref().and(device.agent_name.clone()),
            played: device.played,
            shows_control: policy.shows_control(),
            level: device.level,
            preference: policy.preference,
            outputs: host.outputs.clone(),
            default_output: host.default_output.clone(),
        }
    }
}

struct Inner {
    provider: Arc<dyn SoundOutputProvider>,
    host: Arc<dyn HostSoundOutputs>,
    store: Arc<dyn SoundOutputStore>,
    clock: SharedClock,
    state: Mutex<State>,
}

#[derive(Clone)]
pub struct SoundOutputController {
    inner: Arc<Inner>,
}

impl SoundOutputController {
    /// An agent that stopped sending commands may only be thinking. Its silence outlasts its control
    /// of the device by this much, so the sound does not come and go during one task.
    pub const AGENT_LINGER: Duration = Duration::from_secs(120);

    pub fn new(
        provider: Arc<dyn SoundOutputProvider>,
        host: Arc<dyn HostSoundOutputs>,
        store: Arc<dyn SoundOutputStore>,
        clock: SharedClock,
    ) -> Self {
        let outputs = host.outputs();
        let mut stored = store.load().unwrap_or_else(|error| {
            LOG.error("Could not read the saved sound outputs", &[("error", LogValue::error(&error))]);
            SavedSoundOutputs::default()
        });
        stored.retain(|id, _| !DeviceId::parse(id).is_ok_and(|id| id.is_instance()));
        let state = State {
            devices: HashMap::new(),
            stored,
            connected: outputs.iter().map(|output| output.id.clone()).collect(),
            unproven: outputs.into_iter().filter(|output| output.is_shared).map(|output| output.id).collect(),
            next_id: 0,
            closed: false,
        };
        Self { inner: Arc::new(Inner { provider, host, store, clock, state: Mutex::new(state) }) }
    }

    pub async fn state(&self, device_id: &DeviceId) -> SoundOutputState {
        self.inner.state(device_id).await
    }

    /// The state now, then every change. The device is listened to only while someone subscribes.
    pub async fn changes(&self, device_id: &DeviceId) -> EventStream<SoundOutputState> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        self.inner.refresh_support(device_id).await;
        let host = self.inner.read_host();
        let id = {
            let mut state = self.inner.lock();
            let snapshot = state.snapshot(device_id, &host);
            sender.send(snapshot);
            if state.closed {
                // Its only sender goes with this scope, which ends the stream after the state.
                return stream;
            }
            let id = state.id();
            state.device(device_id).observers.insert(id, sender.clone());
            id
        };
        let inner = Arc::downgrade(&self.inner);
        let of_observer = device_id.clone();
        sender.on_termination(move |_| {
            if let Some(inner) = inner.upgrade() {
                inner.remove_observer(id, &of_observer);
            }
        });
        self.inner.listen(device_id);
        stream
    }

    /// `system`, `none` or one of the host's outputs. Choosing any but `none` turns the sound on.
    pub async fn set_output(&self, output: &str, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        let (inner, output, device_id) = (self.inner.clone(), output.to_owned(), device_id.clone());
        run_to_completion(async move { inner.set_output(&output, &device_id).await }).await
    }

    pub async fn set_muted(&self, muted: bool, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        let (inner, device_id) = (self.inner.clone(), device_id.clone());
        run_to_completion(async move { inner.set_muted(muted, &device_id).await }).await
    }

    /// Whether the device is silent while an agent uses it. It stays with the device, whatever the output.
    pub async fn set_mute_for_agents(&self, mute: bool, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        let (inner, device_id) = (self.inner.clone(), device_id.clone());
        run_to_completion(async move { inner.set_mute_for_agents(mute, &device_id).await }).await
    }

    /// The agent that controls the device now and what the person knows it by; `None` when none does.
    pub async fn agent_changed(&self, agent: Option<&str>, name: Option<&str>, device_id: &DeviceId) {
        match agent {
            Some(agent) => self.inner.agent_came(agent, name, device_id).await,
            None => self.inner.agent_left(device_id),
        }
    }

    /// The agent is done for good: the person took the device over, or its silence ran out.
    pub async fn agent_finished(&self, device_id: &DeviceId) {
        let (inner, device_id) = (self.inner.clone(), device_id.clone());
        run_to_completion(async move { inner.agent_finished(&device_id, None).await }).await;
    }

    /// App processes have their own lifecycle, independent of host device discovery.
    pub async fn instance_started(&self, device_id: &DeviceId) {
        if device_id.is_instance() {
            self.inner.started(device_id).await;
        }
    }

    /// Close both the stream and the in-memory choice. No route remains to restore.
    pub async fn instance_stopped(&self, device_id: &DeviceId) {
        if !device_id.is_instance() {
            return;
        }
        let applying = self.inner.lock().devices.get(device_id).map(|d| d.applying.clone());
        let Some(applying) = applying else { return };
        let _turn = applying.lock().await;
        let device = self.inner.lock().devices.remove(device_id);
        if let Some(mut device) = device {
            device.stop_listening();
            self.inner.provider.stopped(device_id).await;
            device.observers.values().for_each(EventSender::finish);
        }
    }

    /// The host devices that are on now.
    pub async fn devices_observed(&self, started: &HashSet<DeviceId>) {
        self.inner.devices_observed(started).await;
    }

    /// The driver or the host's outputs changed: what each device can do, and where it plays, may
    /// have too.
    pub async fn host_changed(&self) {
        self.inner.host_changed().await;
    }

    /// Follows the host's outputs until its signals end.
    pub async fn follow_host(&self) {
        let Some(mut changes) = self.inner.host.changes() else { return };
        while changes.next().await.is_some() {
            self.inner.host_changed().await;
        }
    }

    /// Gives every device that is silent only for an agent its sound back: nobody will do it later.
    pub async fn shutdown(&self) {
        let devices = {
            let state = self.inner.lock();
            if state.closed {
                return;
            }
            state.devices.keys().cloned().collect::<Vec<_>>()
        };
        for device_id in &devices {
            if device_id.is_instance() {
                self.instance_stopped(device_id).await;
                continue;
            }
            self.inner.agent_finished(device_id, None).await;
            let observers = {
                let mut state = self.inner.lock();
                let device = state.device(device_id);
                device.stop_listening();
                std::mem::take(&mut device.observers)
            };
            // Outside the lock: a stream that ends tells the controller.
            observers.values().for_each(EventSender::finish);
        }
        self.inner.lock().closed = true;
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the state consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn read_host(&self) -> HostReading {
        HostReading { outputs: self.host.outputs(), default_output: self.host.default_output() }
    }

    async fn state(self: &Arc<Self>, device_id: &DeviceId) -> SoundOutputState {
        self.refresh_support(device_id).await;
        let unheard = {
            let mut state = self.lock();
            let device = state.device(device_id);
            device.started && device.listening.is_none()
        };
        if unheard && let Some(reading) = self.provider.activity(device_id).next().await {
            let now = self.clock.now();
            self.lock().device(device_id).hear(reading, now);
        }
        let host = self.read_host();
        self.lock().snapshot(device_id, &host)
    }

    fn remove_observer(&self, id: u64, device_id: &DeviceId) {
        let removed = {
            let mut state = self.lock();
            let Some(device) = state.devices.get_mut(device_id) else { return };
            let removed = device.observers.remove(&id);
            if device.observers.is_empty() {
                device.stop_listening();
            }
            removed
        };
        drop(removed);
    }

    async fn set_output(self: &Arc<Self>, output: &str, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        let support = self.require_support(device_id).await?;
        if output == SoundOutputPreference::NONE {
            require_driver(support)?;
            let now = self.clock.now();
            // The output stays, for when the sound is turned on again.
            self.change(device_id, |device| device.turn_off(now)).await?;
            return Ok(self.state(device_id).await);
        }
        let name = self.host.outputs().into_iter().find(|known| known.id == output).map(|known| known.name);
        if output != SoundOutputPreference::SYSTEM && name.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                if cfg!(target_os = "macos") {
                    "The Mac has no such sound output. List them with `trail sound status`."
                } else {
                    "The computer has no such sound output. List them with `trail sound status`."
                },
            )
            .detail("field", "output"));
        }
        // It was picked now, so it is expected to play.
        self.lock().unproven.remove(output);
        self.change(device_id, |device| {
            let preference = &mut device.saved.preference;
            preference.output = Some(output.to_owned());
            preference.output_name = name;
            preference.muted = false;
        })
        .await?;
        self.claim_output(device_id);
        Ok(self.state(device_id).await)
    }

    async fn set_muted(self: &Arc<Self>, muted: bool, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        let support = self.require_support(device_id).await?;
        if muted {
            require_driver(support)?;
        }
        let host = self.read_host();
        let only_agent_use = self.lock().policy(device_id, &host).changes_only_agent_use();
        let now = self.clock.now();
        self.change(device_id, |device| {
            if muted && !only_agent_use {
                return device.turn_off(now);
            }
            if !only_agent_use {
                device.saved.preference.muted = false;
            }
            // Turning it on during an agent's use is asking to hear that agent.
            device.unmuted_for_agent = !muted;
        })
        .await?;
        if !muted {
            self.claim_output(device_id);
        }
        Ok(self.state(device_id).await)
    }

    async fn set_mute_for_agents(self: &Arc<Self>, mute: bool, device_id: &DeviceId) -> TrailResult<SoundOutputState> {
        let support = self.require_support(device_id).await?;
        if mute {
            require_driver(support)?;
        }
        self.change(device_id, |device| {
            device.saved.preference.mute_for_agents = mute;
            device.unmuted_for_agent = false;
        })
        .await?;
        let agent_using = self.lock().device(device_id).agent.is_some();
        if !mute && agent_using {
            self.claim_output(device_id);
        }
        Ok(self.state(device_id).await)
    }

    /// Only when someone asks to hear a device: headphones another device plays on are taken from it.
    fn claim_output(&self, device_id: &DeviceId) {
        let host = self.read_host();
        let destination = self.lock().policy(device_id, &host).destination();
        let output = match destination {
            SoundOutputDestination::Silent => None,
            SoundOutputDestination::Original | SoundOutputDestination::System => host.default_output,
            SoundOutputDestination::Device { id } => Some(id),
        };
        let Some(output) = output else { return };
        if host.outputs.iter().any(|known| known.id == output && known.is_shared) {
            self.host.claim(&output);
        }
    }

    async fn agent_came(self: &Arc<Self>, agent: &str, name: Option<&str>, device_id: &DeviceId) {
        let now = self.clock.now();
        let (is_new, was_lingering) = {
            let mut state = self.lock();
            if state.closed {
                return;
            }
            let device = state.device(device_id);
            let was_lingering = device.linger.take().is_some();
            device.agent_name = name.map(str::to_owned);
            let is_new = device.agent.as_deref() != Some(agent);
            if is_new {
                device.agent = Some(agent.to_owned());
                device.unmuted_for_agent = false;
                device.played = false;
                device.window_start = now;
            }
            (is_new, was_lingering)
        };
        if is_new {
            self.settle(device_id).await;
        } else if was_lingering {
            self.publish(device_id);
        }
    }

    fn agent_left(self: &Arc<Self>, device_id: &DeviceId) {
        {
            let mut state = self.lock();
            if state.closed {
                return;
            }
            let id = state.id();
            let Some(device) = state.devices.get_mut(device_id) else { return };
            if device.agent.is_none() || device.linger.is_some() {
                return;
            }
            let (inner, clock, of_agent) = (Arc::downgrade(self), self.clock.clone(), device_id.clone());
            let wait = OwnedTask::spawn(async move {
                clock.sleep_for(SoundOutputController::AGENT_LINGER).await;
                let Some(inner) = Weak::upgrade(&inner) else { return };
                // In a task of its own: ending the agent drops this one.
                run_to_completion(async move { inner.agent_finished(&of_agent, Some(id)).await }).await;
            });
            device.linger = Some(Linger { id, _wait: wait });
        }
        self.publish(device_id);
    }

    /// `linger` names the wait that ran out: an agent that came back since then stays.
    async fn agent_finished(self: &Arc<Self>, device_id: &DeviceId, linger: Option<u64>) {
        let now = self.clock.now();
        {
            let mut state = self.lock();
            let Some(device) = state.devices.get_mut(device_id) else { return };
            let is_current = linger.is_none_or(|id| device.linger.as_ref().is_some_and(|current| current.id == id));
            if device.agent.is_none() || !is_current {
                return;
            }
            device.end_agent(now);
        }
        self.settle(device_id).await;
    }

    async fn devices_observed(self: &Arc<Self>, started: &HashSet<DeviceId>) {
        let (gone, come) = {
            let state = self.lock();
            if state.closed {
                return;
            }
            let is_started = |device_id: &DeviceId| state.devices.get(device_id).is_some_and(|device| device.started);
            let gone: Vec<DeviceId> = state
                .devices
                .keys()
                .filter(|device_id| !device_id.is_instance() && is_started(device_id) && !started.contains(*device_id))
                .cloned()
                .collect();
            let come: Vec<DeviceId> = started
                .iter()
                .filter(|device_id| !device_id.is_instance() && plays_here(device_id) && !is_started(device_id))
                .cloned()
                .collect();
            (gone, come)
        };
        for device_id in &gone {
            let now = self.clock.now();
            {
                let mut state = self.lock();
                let device = state.device(device_id);
                device.end_agent(now);
                device.started = false;
                device.applied = None;
                device.stop_listening();
            }
            self.provider.stopped(device_id).await;
            self.refresh_support(device_id).await;
            self.publish(device_id);
        }
        for device_id in &come {
            self.started(device_id).await;
        }
    }

    async fn started(self: &Arc<Self>, device_id: &DeviceId) {
        {
            let mut state = self.lock();
            if state.closed {
                return;
            }
            state.device(device_id).started = true;
        }
        self.settle(device_id).await;
        self.listen(device_id);
    }

    async fn host_changed(self: &Arc<Self>) {
        let outputs = self.host.outputs();
        let devices: Vec<DeviceId> = {
            let mut state = self.lock();
            if state.closed {
                return;
            }
            let State { devices, connected, unproven, .. } = &mut *state;
            let arrived = outputs.iter().filter(|output| output.is_shared && !connected.contains(&output.id));
            unproven.extend(arrived.map(|output| output.id.clone()));
            *connected = outputs.into_iter().map(|output| output.id).collect();
            unproven.retain(|output| connected.contains(output));
            devices.keys().cloned().collect()
        };
        for device_id in &devices {
            self.lock().device(device_id).applied = None;
            self.settle(device_id).await;
        }
    }

    /// Changes a device and applies it; a change that could not be applied is undone.
    async fn change(self: &Arc<Self>, device_id: &DeviceId, body: impl FnOnce(&mut Device)) -> TrailResult<()> {
        let before = {
            let mut state = self.lock();
            let device = state.device(device_id);
            let before = (device.saved.preference.clone(), device.unmuted_for_agent);
            body(device);
            before
        };
        if let Err(error) = self.apply(device_id).await {
            {
                let mut state = self.lock();
                let device = state.device(device_id);
                (device.saved.preference, device.unmuted_for_agent) = before;
            }
            self.publish(device_id);
            return Err(error);
        }
        self.persist(device_id);
        self.publish(device_id);
        Ok(())
    }

    /// Applies what the policy says now. A failure leaves the device as it is until the next change.
    async fn settle(self: &Arc<Self>, device_id: &DeviceId) {
        self.refresh_support(device_id).await;
        if let Err(error) = self.apply(device_id).await {
            LOG.debug("Could not route a device's sound", &[("error", LogValue::error(&error))]);
        }
        self.publish(device_id);
    }

    /// Runs to its end even when the caller goes away: what the provider replaced must be recorded.
    async fn apply(self: &Arc<Self>, device_id: &DeviceId) -> TrailResult<()> {
        let (inner, device_id) = (self.clone(), device_id.clone());
        run_to_completion(async move {
            let applying = inner.lock().device(&device_id).applying.clone();
            let _turn = applying.lock().await;
            inner.apply_now(&device_id).await
        })
        .await
    }

    async fn apply_now(&self, device_id: &DeviceId) -> TrailResult<()> {
        let host = self.read_host();
        let (wanted, before) = {
            let mut state = self.lock();
            let wanted = state.policy(device_id, &host).destination();
            let device = state.device(device_id);
            if !device.started || !device.can_route() || device.applied.as_ref() == Some(&wanted) {
                return Ok(());
            }
            (wanted, device.saved.route.clone())
        };
        let route = self.provider.apply(&wanted, before.as_ref(), device_id).await?;
        let is_changed = route != before;
        {
            let mut state = self.lock();
            let device = state.device(device_id);
            device.applied = device.started.then_some(wanted);
            device.saved.route = route;
        }
        if is_changed {
            self.persist(device_id);
        }
        Ok(())
    }

    async fn require_support(&self, device_id: &DeviceId) -> TrailResult<SoundOutputSupport> {
        let support = self.refresh_support(device_id).await;
        let Some(unsupported) = support.unsupported else { return Ok(support) };
        let message = match unsupported {
            SoundOutputUnsupported::PhysicalDevice => "A physical device plays on its own speaker.",
            SoundOutputUnsupported::StartedOutsideTrail => {
                "Another tool started this emulator, so its sound cannot be changed. Restart it with Trail."
            }
            SoundOutputUnsupported::Unavailable => {
                concat!("This device's sound output cannot be changed on ", this_host!(), ".")
            }
        };
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("reason", unsupported.as_str()))
    }

    async fn refresh_support(&self, device_id: &DeviceId) -> SoundOutputSupport {
        let support = if device_id.namespace().is_local_hardware() {
            SoundOutputSupport::unsupported(SoundOutputUnsupported::PhysicalDevice)
        } else if device_id.namespace().is_appium() {
            // Its sound plays where the server is.
            SoundOutputSupport::unsupported(SoundOutputUnsupported::Unavailable)
        } else {
            self.provider.support(device_id).await
        };
        self.lock().device(device_id).support = Some(support);
        support
    }

    fn listen(self: &Arc<Self>, device_id: &DeviceId) {
        let mut state = self.lock();
        if state.closed {
            return;
        }
        let device = state.device(device_id);
        // Whoever asked may have gone already, and nobody would stop it.
        if !device.started || device.listening.is_some() || device.observers.is_empty() || !device.can_route() {
            return;
        }
        let mut readings = self.provider.activity(device_id);
        let (inner, heard) = (Arc::downgrade(self), device_id.clone());
        device.listening = Some(OwnedTask::spawn(async move {
            while let Some(reading) = readings.next().await {
                let Some(inner) = Weak::upgrade(&inner) else { return };
                inner.heard(reading, &heard);
            }
        }));
    }

    fn heard(&self, reading: SoundOutputActivity, device_id: &DeviceId) {
        let host = self.read_host();
        let now = self.clock.now();
        let mut state = self.lock();
        if state.devices.get(device_id).is_none_or(|device| device.listening.is_none()) {
            return;
        }
        let before = state.snapshot(device_id, &host);
        state.device(device_id).hear(reading, now);
        let after = state.snapshot(device_id, &host);
        if after != before {
            send(state.device(device_id), &after);
        }
    }

    fn publish(&self, device_id: &DeviceId) {
        let mut state = self.lock();
        if state.devices.get(device_id).is_none_or(|device| device.observers.is_empty()) {
            return;
        }
        // Read under the lock, so the newest state is always the last one sent.
        let host = self.read_host();
        let snapshot = state.snapshot(device_id, &host);
        send(state.device(device_id), &snapshot);
    }

    fn persist(&self, device_id: &DeviceId) {
        if device_id.is_instance() {
            return;
        }
        let mut state = self.lock();
        let saved = state.device(device_id).saved.clone();
        if saved == SavedSoundOutput::default() {
            state.stored.remove(device_id.as_str());
        } else {
            state.stored.insert(device_id.as_str().to_owned(), saved);
        }
        if let Err(error) = self.store.save(&state.stored) {
            LOG.error("Could not save a device's sound output", &[("error", LogValue::error(&error))]);
        }
    }
}

fn send(device: &Device, state: &SoundOutputState) {
    for observer in device.observers.values() {
        observer.send(state.clone());
    }
}

/// Whether the device's sound comes out of this computer.
fn plays_here(device_id: &DeviceId) -> bool {
    !device_id.namespace().is_local_hardware() && !device_id.namespace().is_appium()
}

fn require_driver(support: SoundOutputSupport) -> TrailResult<()> {
    if !support.needs_driver {
        return Ok(());
    }
    Err(TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        concat!("Silencing a simulator needs Trail's audio driver on ", this_host!(), "."),
    )
    .detail("reason", "audio_driver_required")
    .detail(
        "remediation",
        "Ask the person to install it in Trail Desktop, Settings > Platforms, or with `trail microphone driver install`; macOS asks for an administrator password.",
    ))
}
