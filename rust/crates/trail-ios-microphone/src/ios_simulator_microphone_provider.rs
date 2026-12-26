//! The simulator owns its audio route. The application ID scopes activity reporting only.
//!
//! Every source routes the simulator to Trail Microphone, a virtual device whose input returns
//! what Trail plays into its output, so the simulator never opens one of the Mac's inputs itself.
//! `file` and `speech` play the prepared audio each time the app starts recording; `host` plays
//! the Mac's microphone, which Trail opens only while the app records; `silence` plays nothing.
//! Every source needs Trail Microphone installed, and a simulator that still has sound: one booted
//! before Core Audio last restarted has none until it restarts.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_base::{
    DeviceId, DeviceNamespace, EventStream, OnDrop, TrailError, TrailErrorCode, TrailResult, run_to_completion,
};
use trail_ios_stream::{INPUT_NOT_OFFERED, IosSimulatorAudioInput, IosSimulatorAudioRoute};
use trail_logging::LogValue;
use trail_session::DeviceSessionAccess;
use trail_tools::{
    HostMicrophone, HostMicrophoneRecording, MicrophoneEventSink, MicrophoneInput, MicrophoneProvider,
    MicrophoneProviderEvent as Event, MicrophoneSelection, monitor_host_microphone,
};

use crate::{
    LOG, MicrophoneActivityHandler, MicrophoneActivityInput, MicrophoneAudio, MicrophonePlayback,
    SimulatorMicrophoneActivity, TrailMicrophoneDriver, TrailMicrophonePlayback,
};

/// The simulator's input route: one choice of it, from the first selection to its restore.
#[async_trait]
pub trait MicrophoneRoute: Send + Sync {
    /// Selects the Mac device with `uid`. `on_change` signals that ownership should be read again.
    async fn select(&self, uid: &str, on_change: Arc<dyn Fn() + Send + Sync>) -> TrailResult<()>;
    async fn owns(&self) -> TrailResult<bool>;
    /// Puts back the input that was there before, unless someone else chose another one.
    async fn restore(&self) -> TrailResult<()>;
}

#[async_trait]
impl MicrophoneRoute for IosSimulatorAudioRoute {
    async fn select(&self, uid: &str, on_change: Arc<dyn Fn() + Send + Sync>) -> TrailResult<()> {
        let input = IosSimulatorAudioInput::Device { uid: uid.to_owned() };
        IosSimulatorAudioRoute::select(self, &input, on_change).await.map(drop)
    }

    async fn owns(&self) -> TrailResult<bool> {
        self.owns_selection().await
    }

    async fn restore(&self) -> TrailResult<()> {
        IosSimulatorAudioRoute::restore(self).await.map(drop)
    }
}

/// An observation of the app's recording; dropping it ends it.
pub type MicrophoneObservation = Box<dyn Send + Sync>;
pub type MakeMicrophoneRoute = Arc<dyn Fn(&str) -> Arc<dyn MicrophoneRoute> + Send + Sync>;
pub type ObserveMicrophone = Arc<
    dyn Fn(&str, &str, MicrophoneActivityInput, MicrophoneActivityHandler) -> TrailResult<MicrophoneObservation>
        + Send
        + Sync,
>;
pub type PrepareMicrophoneAudio =
    Arc<dyn Fn(MicrophoneSelection) -> Pin<Box<dyn Future<Output = TrailResult<Vec<u8>>> + Send>> + Send + Sync>;
pub type PlayMicrophoneAudio = Arc<dyn Fn(Vec<u8>, bool) -> Arc<dyn MicrophonePlayback> + Send + Sync>;
/// Plays the Mac's input (none: its default one), reporting its level and a capture that stops on
/// its own.
pub type PlayLiveMicrophone = Arc<
    dyn Fn(Arc<dyn HostMicrophone>, Option<String>, MicrophoneEventSink) -> Arc<dyn MicrophonePlayback> + Send + Sync,
>;

/// What the provider reaches the simulator and the Mac through.
#[derive(Clone)]
pub struct IosSimulatorMicrophoneDependencies {
    pub make_route: MakeMicrophoneRoute,
    pub observe: ObserveMicrophone,
    /// Trail Microphone, when it is loaded with its feed.
    pub virtual_device: Arc<dyn Fn() -> Option<u32> + Send + Sync>,
    pub lost_sound: Arc<dyn Fn(&str) -> bool + Send + Sync>,
    pub prepare: PrepareMicrophoneAudio,
    pub play: PlayMicrophoneAudio,
    pub host: Option<Arc<dyn HostMicrophone>>,
    pub play_live: Option<PlayLiveMicrophone>,
}

impl IosSimulatorMicrophoneDependencies {
    /// `host` is the Mac's microphone the `host` source plays; without it that source is not
    /// offered.
    pub fn system(host: Option<Arc<dyn HostMicrophone>>) -> Self {
        let observe: ObserveMicrophone = Arc::new(|udid, app, input, changed| {
            SimulatorMicrophoneActivity::new(udid, app, input, changed)
                .map(|activity| Box::new(activity) as MicrophoneObservation)
        });
        Self {
            make_route: Arc::new(|udid| Arc::new(IosSimulatorAudioRoute::new(udid))),
            observe,
            // An older driver without the feed asks for an update: Trail never plays into the
            // input itself.
            virtual_device: Arc::new(|| {
                TrailMicrophoneDriver::feed_device().and_then(|_| TrailMicrophoneDriver::device())
            }),
            lost_sound: Arc::new(trail_ios_stream::IosSimulatorSound::lost_sound),
            prepare: Arc::new(|selection| Box::pin(async move { MicrophoneAudio::prepare(&selection).await })),
            play: Arc::new(|pcm, looping| {
                let feed = Arc::new(TrailMicrophoneDriver::feed_device);
                Arc::new(TrailMicrophonePlayback::prepared(feed, &pcm, looping))
            }),
            host,
            play_live: Some(Arc::new(|host, input, on_event| {
                let feed = Arc::new(TrailMicrophoneDriver::feed_device);
                Arc::new(TrailMicrophonePlayback::live(feed, host, input, on_event))
            })),
        }
    }
}

#[derive(Clone)]
struct Input {
    token: u64,
    route: Arc<dyn MicrophoneRoute>,
    /// Shared so that a copy read under the lock does not keep the observation alive once the
    /// input is closed.
    observation: Arc<Mutex<Option<MicrophoneObservation>>>,
    playback: Option<Arc<dyn MicrophonePlayback>>,
    on_event: MicrophoneEventSink,
}

impl Input {
    fn close(&self) {
        let observation = lock(&self.observation).take();
        drop(observation);
        if let Some(playback) = &self.playback {
            playback.stop();
        }
    }
}

#[derive(Default)]
struct State {
    inputs: HashMap<DeviceId, Input>,
    pending_restores: HashMap<DeviceId, Arc<dyn MicrophoneRoute>>,
    next_token: u64,
}

#[derive(Default)]
struct Inner {
    state: Mutex<State>,
}

/// Holds recording changes until a selection commits, then lets each one through once.
#[derive(Default)]
struct PlaybackGate(Mutex<(bool, bool)>);

impl PlaybackGate {
    /// Whether to act on the change now.
    fn observe(&self, running: bool) -> bool {
        let mut state = lock(&self.0);
        state.1 = running;
        state.0
    }

    /// Whether a recording started before the selection committed.
    fn arm(&self) -> bool {
        let mut state = lock(&self.0);
        state.0 = true;
        state.1
    }
}

pub struct IosSimulatorMicrophoneProvider {
    dependencies: IosSimulatorMicrophoneDependencies,
    inner: Arc<Inner>,
}

impl IosSimulatorMicrophoneProvider {
    pub const SIMULATED_SOURCES: [&'static str; 3] = ["file", "speech", "silence"];
    pub const DRIVER_REMEDIATION: &'static str = "trail microphone driver install";
    pub const RESTART_REQUIRED: &'static str = "restartRequired";

    /// The provider of this Mac's simulators.
    pub fn system(host: Option<Arc<dyn HostMicrophone>>) -> Self {
        Self::new(IosSimulatorMicrophoneDependencies::system(host))
    }

    pub fn new(dependencies: IosSimulatorMicrophoneDependencies) -> Self {
        Self { dependencies, inner: Arc::default() }
    }

    fn require_support(&self, source: &str, device_id: &DeviceId) -> TrailResult<()> {
        if self.supported_sources(device_id).iter().any(|supported| supported == source) {
            return Ok(());
        }
        let simulator = device_id.namespace() == DeviceNamespace::IosSimulator;
        if simulator && (self.dependencies.virtual_device)().is_none() {
            return Err(unavailable("Install Trail Microphone to simulate a microphone in a simulator.")
                .detail("remediation", Self::DRIVER_REMEDIATION));
        }
        if simulator && (self.dependencies.lost_sound)(device_id.native_identifier()) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "This simulator has had no sound since the Mac's sound restarted. Restart it to simulate a microphone.",
            )
            .retryable(true)
            .detail("reason", Self::RESTART_REQUIRED)
            .detail("remediation", format!("trail devices restart {}", device_id.as_str())));
        }
        Err(unavailable("Choose a supported microphone source."))
    }

    /// Applies a selection for an app already known to be installed.
    #[doc(hidden)]
    pub async fn apply(
        &self,
        selection: &MicrophoneSelection,
        device_id: &DeviceId,
        application_id: &str,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        self.require_support(&selection.source, device_id)?;
        let Some(device) = (self.dependencies.virtual_device)() else {
            return Err(unavailable("Trail Microphone is not loaded. Check it with trail microphone driver."));
        };
        let playback = match selection.source.as_str() {
            "silence" => None,
            "host" => {
                let (Some(host), Some(play_live)) = (&self.dependencies.host, &self.dependencies.play_live) else {
                    return Err(unavailable("Choose a supported microphone source."));
                };
                check_cancelled(cancelled)?;
                // The only place that may ask for the Mac's microphone: an explicit choice of it.
                host.request_access().await?;
                Some(play_live(host.clone(), selection.input.clone(), on_event.clone()))
            }
            _ => {
                check_cancelled(cancelled)?;
                let pcm = tokio::select! {
                    pcm = (self.dependencies.prepare)(selection.clone()) => pcm?,
                    () = cancelled.cancelled() => return Err(cancellation()),
                };
                on_event(Event::Prepared { duration: MicrophoneAudio::duration(&pcm) });
                Some((self.dependencies.play)(pcm, selection.r#loop == Some(true)))
            }
        };
        self.select(device_id, application_id, device, playback, cancelled, on_event).await
    }

    async fn select(
        &self,
        device_id: &DeviceId,
        application_id: &str,
        device: u32,
        playback: Option<Arc<dyn MicrophonePlayback>>,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        check_cancelled(cancelled)?;
        self.inner.retry_restore(device_id).await?;
        let (previous_token, previous_route) = {
            let state = self.inner.state();
            let previous = state.inputs.get(device_id);
            (previous.map(|input| input.token), previous.map(|input| input.route.clone()))
        };
        let token = previous_token.unwrap_or_else(|| {
            let mut state = self.inner.state();
            state.next_token += 1;
            state.next_token
        });
        let route = previous_route.unwrap_or_else(|| (self.dependencies.make_route)(device_id.native_identifier()));
        // Recording events wait until this choice is committed and the previous one has stopped,
        // so two sources never play at once.
        let gate = Arc::new(PlaybackGate::default());
        let deliver = deliver(playback.clone(), on_event.clone());
        let observed = (gate.clone(), deliver.clone());
        let observation = (self.dependencies.observe)(
            device_id.native_identifier(),
            application_id,
            MicrophoneActivityInput::Device(device),
            Arc::new(move |running| {
                if observed.0.observe(running) {
                    (observed.1)(running);
                }
            }),
        )?;
        // A caller that stops waiting from here on leaves a first selection for off to restore.
        let abandoned = previous_token.is_none().then(|| {
            let (inner, device_id, route) = (self.inner.clone(), device_id.clone(), route.clone());
            OnDrop::new(move || {
                inner.state().pending_restores.insert(device_id, route);
            })
        });
        let selected = self.route_input(device_id, &route, previous_token, token, cancelled).await;
        if let Some(abandoned) = abandoned {
            abandoned.disarm();
        }
        if let Err(error) = selected {
            drop(observation);
            if let Some(playback) = &playback {
                playback.stop();
            }
            if previous_token.is_none() {
                self.inner.state().pending_restores.insert(device_id.clone(), route);
                if let Err(restore) = self.inner.retry_restore(device_id).await {
                    LOG.debug(
                        "Could not restore simulator input after selection",
                        &[("cause", LogValue::error(&restore))],
                    );
                    return Err(TrailError::new(
                        TrailErrorCode::ActionOutcomeUnknown,
                        "The simulator input may have changed. Use off to retry restoring it.",
                    )
                    .retryable(true));
                }
            }
            if error.detail_value("reason") == Some(INPUT_NOT_OFFERED) {
                // An older Trail Microphone that the simulator does not list as an input.
                return Err(unavailable(
                    "The simulator does not offer Trail Microphone as an input. Install it again to update it.",
                )
                .detail("remediation", Self::DRIVER_REMEDIATION));
            }
            return Err(error);
        }
        let input = Input { token, route, observation: Arc::new(Mutex::new(Some(observation))), playback, on_event };
        let previous = self.inner.state().inputs.insert(device_id.clone(), input);
        if let Some(previous) = previous {
            previous.close();
        }
        if gate.arm() {
            deliver(true);
        }
        Ok(())
    }

    async fn route_input(
        &self,
        device_id: &DeviceId,
        route: &Arc<dyn MicrophoneRoute>,
        previous_token: Option<u64>,
        token: u64,
        cancelled: &CancellationToken,
    ) -> TrailResult<()> {
        let inner: Weak<Inner> = Arc::downgrade(&self.inner);
        let runtime = tokio::runtime::Handle::current();
        let changed_device = device_id.clone();
        // A later choice keeps the input from before the first one for off.
        route
            .select(
                TrailMicrophoneDriver::DEVICE_UID,
                Arc::new(move || {
                    if let Some(inner) = inner.upgrade() {
                        let device_id = changed_device.clone();
                        runtime.spawn(async move { inner.input_changed(&device_id, token).await });
                    }
                }),
            )
            .await?;
        check_cancelled(cancelled)?;
        let owns = route.owns().await?;
        if !owns || self.inner.state().inputs.get(device_id).map(|input| input.token) != previous_token {
            return Err(unavailable("The simulator's audio input changed. Try again."));
        }
        check_cancelled(cancelled)
    }
}

fn deliver(playback: Option<Arc<dyn MicrophonePlayback>>, on_event: MicrophoneEventSink) -> MicrophoneActivityHandler {
    Arc::new(move |running| {
        let Some(playback) = &playback else {
            on_event(if running { Event::Started } else { Event::Finished { duration: None } });
            return;
        };
        if !running {
            playback.stop();
            on_event(Event::Finished { duration: Some(playback.duration()) });
            return;
        }
        match playback.start() {
            Ok(()) => on_event(Event::Started),
            Err(error) => {
                LOG.debug("Could not start Trail Microphone playback", &[("cause", LogValue::error(&error))]);
                on_event(Event::Failed);
            }
        }
    })
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        lock(&self.state)
    }

    async fn input_changed(&self, device_id: &DeviceId, token: u64) {
        let Some(route) =
            self.state().inputs.get(device_id).filter(|input| input.token == token).map(|i| i.route.clone())
        else {
            return;
        };
        match route.owns().await {
            Ok(false) => {}
            Ok(true) => return,
            Err(error) => {
                LOG.debug("Could not check simulator input", &[("cause", LogValue::error(&error))]);
                return;
            }
        }
        let current = {
            let mut state = self.state();
            if state.inputs.get(device_id).is_none_or(|input| input.token != token) {
                return;
            }
            state.inputs.remove(device_id)
        };
        let Some(current) = current else { return };
        current.close();
        (current.on_event)(Event::Released);
        // The route checks ownership before restoring. A newer choice belongs to its caller.
        if let Err(error) = current.route.restore().await {
            LOG.debug("Could not release the changed simulator input", &[("cause", LogValue::error(&error))]);
        }
    }

    async fn retry_restore(&self, device_id: &DeviceId) -> TrailResult<()> {
        let Some(route) = self.state().pending_restores.get(device_id).cloned() else { return Ok(()) };
        run_to_completion(async move { route.restore().await }).await?;
        self.state().pending_restores.remove(device_id);
        Ok(())
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn unavailable(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
}

fn cancellation() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled.")
}

fn check_cancelled(cancelled: &CancellationToken) -> TrailResult<()> {
    if cancelled.is_cancelled() { Err(cancellation()) } else { Ok(()) }
}

#[async_trait]
impl MicrophoneProvider for IosSimulatorMicrophoneProvider {
    /// The Mac's microphone authorization, which only `host` needs.
    fn permission(&self) -> String {
        self.dependencies.host.as_ref().map_or_else(|| "unavailable".to_owned(), |host| host.permission())
    }

    /// None without Trail Microphone or in a simulator without sound: `unsupported_reason` says
    /// why.
    fn supported_sources(&self, device_id: &DeviceId) -> Vec<String> {
        if device_id.namespace() != DeviceNamespace::IosSimulator
            || (self.dependencies.virtual_device)().is_none()
            || (self.dependencies.lost_sound)(device_id.native_identifier())
        {
            return Vec::new();
        }
        let host = (self.dependencies.host.is_some() && self.dependencies.play_live.is_some()).then_some("host");
        host.into_iter().chain(Self::SIMULATED_SOURCES).map(str::to_owned).collect()
    }

    fn unsupported_reason(&self, device_id: &DeviceId) -> Option<String> {
        if device_id.namespace() != DeviceNamespace::IosSimulator {
            return None;
        }
        if (self.dependencies.virtual_device)().is_none() {
            return Some("driverRequired".to_owned());
        }
        (self.dependencies.lost_sound)(device_id.native_identifier()).then(|| Self::RESTART_REQUIRED.to_owned())
    }

    fn host_inputs(&self) -> Vec<MicrophoneInput> {
        self.dependencies.host.as_ref().map(|host| host.inputs()).unwrap_or_default()
    }

    fn default_host_input(&self) -> Option<String> {
        self.dependencies.host.as_ref()?.default_input()
    }

    fn host_input_changes(&self) -> Option<EventStream<()>> {
        self.dependencies.host.as_ref()?.changes()
    }

    fn monitor_host_input(
        &self,
        input: Option<&str>,
        on_level: Arc<dyn Fn(f64) + Send + Sync>,
        on_failure: Arc<dyn Fn() + Send + Sync>,
    ) -> TrailResult<Option<Box<dyn HostMicrophoneRecording>>> {
        self.dependencies
            .host
            .as_ref()
            .map(|host| monitor_host_microphone(host.as_ref(), input, on_level, on_failure))
            .transpose()
    }

    async fn set(
        &self,
        selection: &MicrophoneSelection,
        access: &DeviceSessionAccess,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        self.require_support(&selection.source, access.device_id())?;
        let installed = match &selection.application_id {
            Some(application) => access
                .list_applications()
                .await?
                .applications
                .iter()
                .any(|app| app.application_id == *application && !app.is_system),
            None => false,
        };
        let Some(application) = selection.application_id.as_deref().filter(|_| installed) else {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Choose an installed simulator app."));
        };
        self.apply(selection, access.device_id(), application, cancelled, on_event).await
    }

    async fn stop(&self, device_id: &DeviceId) -> TrailResult<()> {
        let input = self.inner.state().inputs.remove(device_id);
        if let Some(input) = input {
            input.close();
            self.inner.state().pending_restores.insert(device_id.clone(), input.route);
        }
        self.inner.retry_restore(device_id).await
    }

    async fn discard(&self, device_id: &DeviceId) {
        let input = self.inner.state().inputs.remove(device_id);
        if let Some(input) = input {
            input.close();
        }
        self.inner.state().pending_restores.remove(device_id);
    }
}
