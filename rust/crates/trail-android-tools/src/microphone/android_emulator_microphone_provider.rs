//! The Runner registers a loop-back audio policy over the device's capture sources, so whatever
//! records (the app, or a speech recognition service recording for it) gets silence until a
//! recording starts, then the prepared audio from its start (once or in a loop), again at each
//! recording. A host microphone plays the Mac's input live instead: it opens only while the device
//! records, and its audio streams to the Runner as it is captured. The Runner pushes a signal when
//! a recording starts or stops; each push is followed by a state read whose recording count
//! reveals a start and stop that happened between two reads.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_android::{AndroidMicrophoneChannel, AndroidMicrophoneConnection, AndroidRunnerSpeechRequest};
use trail_base::{
    DeviceId, DeviceNamespace, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
};
use trail_logging::{Area, LogValue, Logger};
use trail_session::DeviceSessionAccess;
use trail_tools::{
    HostMicrophone, HostMicrophoneRecording, MicrophoneEventSink, MicrophoneInput, MicrophoneProvider,
    MicrophoneProviderEvent as Event, MicrophoneSelection, monitor_host_microphone,
};

use super::LiveMicrophone;

static LOG: Logger = Logger::new(Area::Android, "microphone");

/// Renders a file or speech selection to headerless mono signed 16-bit PCM at 48 kHz.
#[async_trait]
pub trait MicrophoneRenderer: Send + Sync {
    /// True when this computer has no voices, so the device's own speaks and `spoken` prepares it.
    fn device_speaks(&self) -> bool {
        false
    }

    /// `wav`, a file's bytes the device's voice spoke, as `render` answers.
    async fn spoken(&self, _wav: Vec<u8>) -> TrailResult<Vec<u8>> {
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The device's voice is not used on this computer."))
    }

    async fn render(&self, selection: &MicrophoneSelection) -> TrailResult<Vec<u8>>;
}

type Channel = Arc<dyn AndroidMicrophoneChannel>;

struct Input {
    token: u64,
    channel: Channel,
    _observation: Option<OwnedTask<()>>,
    live: Option<Arc<LiveMicrophone>>,
}

/// What the observation has reported so far.
#[derive(Default, Clone, Copy)]
struct Observed {
    recordings: i64,
    started_at: Option<u64>,
}

#[derive(Default)]
struct State {
    inputs: HashMap<DeviceId, Input>,
    observed: HashMap<u64, Observed>,
    /// A Runner whose clear failed; the next stop retries it.
    pending_clears: HashMap<DeviceId, Channel>,
    next_token: u64,
}

struct Inner {
    clock: SharedClock,
    state: Mutex<State>,
}

pub struct AndroidEmulatorMicrophoneProvider {
    /// Without one the host renders no audio, and the device offers no file or speech source.
    renderer: Option<Arc<dyn MicrophoneRenderer>>,
    host: Option<Arc<dyn HostMicrophone>>,
    inner: Arc<Inner>,
}

impl AndroidEmulatorMicrophoneProvider {
    pub fn new(
        renderer: Option<Arc<dyn MicrophoneRenderer>>,
        host: Option<Arc<dyn HostMicrophone>>,
        clock: SharedClock,
    ) -> Self {
        Self { renderer, host, inner: Arc::new(Inner { clock, state: Mutex::default() }) }
    }

    fn require_support(&self, source: &str, device_id: &DeviceId) -> TrailResult<()> {
        if self.supported_sources(device_id).iter().any(|supported| supported == source) {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Microphone simulation is unavailable on this device.",
        ))
    }

    /// Applies a selection for an app already known to be installed.
    #[doc(hidden)]
    pub async fn apply(
        &self,
        selection: &MicrophoneSelection,
        device_id: &DeviceId,
        package_name: &str,
        open: impl Future<Output = TrailResult<Channel>> + Send,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        self.require_support(&selection.source, device_id)?;
        let is_host = selection.source == "host";
        if is_host && let Some(host) = &self.host {
            // The only place that may ask for the Mac's microphone: an explicit choice of it.
            host.request_access().await?;
        }
        let prepared = |pcm: &[u8]| {
            if cancelled.is_cancelled() {
                return Err(cancellation());
            }
            if !pcm.is_empty() {
                on_event(Event::Prepared { duration: (pcm.len() / 2) as f64 / 48_000.0 });
            }
            Ok(())
        };
        let renderer = self.renderer.as_ref().filter(|_| selection.source != "silence" && !is_host);
        let (channel, pcm) = match renderer {
            Some(renderer) if selection.source == "speech" && renderer.device_speaks() => {
                let channel = open.await?;
                let speech = AndroidRunnerSpeechRequest {
                    text: selection.text.clone().unwrap_or_default(),
                    voice: selection.voice.clone(),
                    language: selection.language.clone(),
                };
                let wav = tokio::select! {
                    wav = channel.speak(&speech) => wav?,
                    () = cancelled.cancelled() => return Err(cancellation()),
                };
                let pcm = renderer.spoken(wav).await?;
                prepared(&pcm)?;
                (channel, pcm)
            }
            _ => {
                let pcm = match renderer {
                    Some(renderer) => renderer.render(selection).await?,
                    None => Vec::new(),
                };
                prepared(&pcm)?;
                (open.await?, pcm)
            }
        };
        // Silence plays nothing and reports nothing; the others listen before the set, so a
        // recording that starts right after it is not missed.
        let changes = if selection.source == "silence" { None } else { Some(channel.changes().await?) };
        let result = if is_host {
            channel.set_live(package_name).await?
        } else {
            channel.set(package_name, &pcm, selection.r#loop == Some(true)).await?
        };
        if !result.active {
            return Err(refused(result.reason.as_deref()));
        }
        // Committed even if the caller was cancelled meanwhile: its stop then clears the Runner.

        let token = {
            let mut state = self.inner.lock();
            if let Some(previous) = state.inputs.remove(device_id) {
                previous.live.iter().for_each(|live| live.stop());
                state.observed.remove(&previous.token);
            }
            state.pending_clears.remove(device_id);
            state.next_token += 1;
            state.next_token
        };
        // The Mac's microphone opens while the device records and closes when it stops.
        let live = self.host.clone().filter(|_| is_host).map(|host| {
            let report = on_event.clone();
            Arc::new(LiveMicrophone::new(
                host,
                selection.input.clone(),
                channel.clone(),
                Arc::new(move |level| report(Event::Level(level))),
            ))
        });
        let report = match &live {
            Some(live) => opening(live.clone(), on_event),
            None => on_event,
        };
        let mut state = self.inner.lock();
        let observation = changes.map(|changes| {
            state.observed.insert(token, Observed::default());
            let (inner, device_id) = (Arc::downgrade(&self.inner), device_id.clone());
            OwnedTask::spawn(observe(inner, device_id, token, changes, report))
        });
        state.inputs.insert(device_id.clone(), Input { token, channel, _observation: observation, live });
        Ok(())
    }
}

/// Opens the Mac's microphone when a recording starts and closes it when it ends.
fn opening(live: Arc<LiveMicrophone>, on_event: MicrophoneEventSink) -> MicrophoneEventSink {
    Arc::new(move |event| {
        match event {
            Event::Started => {
                // Open first: the first audio captured after the start is the recording's.
                let failed = on_event.clone();
                let opened = live.start(Arc::new(move || failed(Event::Failed)));
                on_event(Event::Started);
                if !opened {
                    on_event(Event::Failed);
                }
                return;
            }
            Event::Finished { .. } | Event::Failed | Event::Released => live.stop(),
            _ => {}
        }
        on_event(event);
    })
}

/// Reads the Runner's state on each of its pushes until the source or the Runner generation ends.
async fn observe(
    inner: Weak<Inner>,
    device_id: DeviceId,
    token: u64,
    mut changes: EventStream<()>,
    on_event: MicrophoneEventSink,
) {
    // Each read runs on its own task: cancelling this loop must never cut a Runner exchange in the
    // middle, which closes the whole connection.
    let read = || {
        let (inner, device_id, on_event) = (inner.clone(), device_id.clone(), on_event.clone());
        tokio::spawn(async move {
            if let Some(inner) = inner.upgrade() {
                inner.read(&device_id, token, &on_event).await;
            }
        })
    };
    // A recording already counted at the set's answer comes first.
    let mut pending = read().await;
    while pending.is_ok() && changes.next().await.is_some() {
        pending = read().await;
    }
    if let Some(inner) = inner.upgrade() {
        inner.ended(&device_id, token, &on_event);
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Turns the Runner's state into recording events, in capture order.
    async fn read(&self, device_id: &DeviceId, token: u64, on_event: &MicrophoneEventSink) {
        let channel = {
            let state = self.lock();
            match state.inputs.get(device_id).filter(|input| input.token == token) {
                Some(input) => input.channel.clone(),
                None => return,
            }
        };
        let runner = match channel.state().await {
            Ok(runner) => runner,
            // The next push reads again; a Runner that is gone ends the pushes too.
            Err(error) => {
                LOG.debug("Could not read the Android microphone state", &[("error", LogValue::error(&error))]);
                return;
            }
        };
        let events = {
            let mut state = self.lock();
            if state.inputs.get(device_id).is_none_or(|input| input.token != token) {
                return;
            }
            let Some(seen) = state.observed.get_mut(&token) else { return };
            let now = self.clock.now();
            let mut events = Vec::new();
            let finished = Event::Finished { duration: None };
            if runner.recordings > seen.recordings {
                if seen.started_at.take().is_some() {
                    // The previous recording stopped between two reads.
                    events.push(finished);
                }
                // Recordings that started and stopped between two reads.
                for _ in 0..runner.recordings - seen.recordings - 1 {
                    events.extend([Event::Started, finished]);
                }
                events.push(Event::Started);
                if runner.recording {
                    seen.started_at = Some(now);
                } else {
                    events.push(finished);
                }
                seen.recordings = runner.recordings;
            } else if !runner.recording
                && let Some(started_at) = seen.started_at.take()
            {
                let duration = now.saturating_sub(started_at) as f64 / 1_000_000_000.0;
                events.push(Event::Finished { duration: Some(duration) });
            }
            events
        };
        events.into_iter().for_each(|event| on_event(event));
    }

    /// The Runner generation ended (a reboot, or a lock that replaced it) and unregistered its
    /// policy: the device records its own input again and Trail holds nothing.
    fn ended(&self, device_id: &DeviceId, token: u64, on_event: &MicrophoneEventSink) {
        let input = {
            let mut state = self.lock();
            if state.inputs.get(device_id).is_none_or(|input| input.token != token) {
                return;
            }
            state.observed.remove(&token);
            state.inputs.remove(device_id)
        };
        input.iter().flat_map(|input| &input.live).for_each(|live| live.stop());
        on_event(Event::Released);
    }

    /// Forgets the device's source, keeping its Runner to clear when `clear_later`.
    fn drop_input(&self, state: &mut State, device_id: &DeviceId, clear_later: bool) {
        if let Some(input) = state.inputs.remove(device_id) {
            input.live.iter().for_each(|live| live.stop());
            state.observed.remove(&input.token);
            if clear_later {
                state.pending_clears.insert(device_id.clone(), input.channel);
            }
        }
    }
}

fn cancellation() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The microphone change was cancelled.")
}

fn choose_installed_app() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "Choose an installed app.").detail("field", "applicationId")
}

fn refused(reason: Option<&str>) -> TrailError {
    if reason == Some("app_not_found") {
        return choose_installed_app();
    }
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "The device refused to route its microphone to Trail.")
        .detail("reason", reason.unwrap_or("routing_refused"))
}

#[async_trait]
impl MicrophoneProvider for AndroidEmulatorMicrophoneProvider {
    /// The Mac's microphone authorization, which only the host microphone needs.
    fn permission(&self) -> String {
        self.host.as_ref().map_or_else(|| "unavailable".to_owned(), |host| host.permission())
    }

    fn supported_sources(&self, device_id: &DeviceId) -> Vec<String> {
        if device_id.namespace() != DeviceNamespace::AndroidEmulator {
            return Vec::new();
        }
        let mut sources = Vec::new();
        if self.host.is_some() {
            sources.push("host");
        }
        if self.renderer.is_some() {
            sources.extend(["file", "speech"]);
        }
        sources.push("silence");
        sources.into_iter().map(str::to_owned).collect()
    }

    fn host_inputs(&self) -> Vec<MicrophoneInput> {
        self.host.as_ref().map(|host| host.inputs()).unwrap_or_default()
    }

    fn default_host_input(&self) -> Option<String> {
        self.host.as_ref()?.default_input()
    }

    fn host_input_changes(&self) -> Option<EventStream<()>> {
        self.host.as_ref()?.changes()
    }

    fn monitor_host_input(
        &self,
        input: Option<&str>,
        on_level: Arc<dyn Fn(f64) + Send + Sync>,
        on_failure: Arc<dyn Fn() + Send + Sync>,
    ) -> TrailResult<Option<Box<dyn HostMicrophoneRecording>>> {
        self.host.as_ref().map(|host| monitor_host_microphone(host.as_ref(), input, on_level, on_failure)).transpose()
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
            Some(package) => access
                .list_applications()
                .await?
                .applications
                .iter()
                .any(|app| app.application_id == *package && !app.is_system),
            None => false,
        };
        let Some(package) = selection.application_id.as_deref().filter(|_| installed) else {
            return Err(choose_installed_app());
        };
        let open = access.with_platform_connection(|connection: Arc<dyn AndroidMicrophoneConnection>| async move {
            connection.microphone_channel().await
        });
        self.apply(selection, access.device_id(), package, open, cancelled, on_event).await
    }

    async fn stop(&self, device_id: &DeviceId) -> TrailResult<()> {
        let channel = {
            let mut state = self.inner.lock();
            self.inner.drop_input(&mut state, device_id, true);
            state.pending_clears.get(device_id).cloned()
        };
        let Some(channel) = channel else { return Ok(()) };
        match channel.clear().await {
            Ok(result) if result.active => {
                return Err(TrailError::new(
                    TrailErrorCode::ActionOutcomeUnknown,
                    "The device still routes its microphone to Trail. Use off to try again.",
                )
                .retryable(true));
            }
            Ok(_) => {}
            // The Runner unregisters its policy when its connection closes.
            Err(error) if error.code == TrailErrorCode::RunnerUnavailable => {
                LOG.debug(
                    "The Android Runner closed before the microphone was cleared",
                    &[("error", LogValue::error(&error))],
                );
            }
            Err(error) => return Err(error),
        }
        self.inner.lock().pending_clears.remove(device_id);
        Ok(())
    }

    async fn discard(&self, device_id: &DeviceId) {
        let mut state = self.inner.lock();
        self.inner.drop_input(&mut state, device_id, false);
        state.pending_clears.remove(device_id);
    }
}
