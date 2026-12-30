//! The microphone controller: one source per device, what its history and observers see, and how
//! a source is replaced, released and retried.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio_util::sync::CancellationToken;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{MicrophoneEvent, SessionClientKind, SessionOwnerRequest};
use trail_session::testing::{FakeIdGenerator, FakeSessionAdapter, FakeStageBarrier};
use trail_session::{DeviceSessionAccess, RuntimeCoordinator, RuntimeCoordinatorConfiguration, SessionHandle};
use trail_tools::{
    MicrophoneController, MicrophoneEventSink, MicrophoneHooks, MicrophoneInput, MicrophoneProvider,
    MicrophoneProviderEvent as Event, MicrophoneProviders, MicrophoneSelection, MicrophoneState,
};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "unavailable")
}

struct Provider {
    native: bool,
    barrier: FakeStageBarrier,
    driver_loaded: AtomicBool,
    failing: AtomicBool,
    rollback_failure: AtomicBool,
    initially_active: AtomicBool,
    callbacks: Mutex<Vec<MicrophoneEventSink>>,
    selections: Mutex<Vec<MicrophoneSelection>>,
    stopped: Mutex<Vec<DeviceId>>,
    discarded: Mutex<Vec<DeviceId>>,
}

impl Provider {
    fn new(native: bool) -> Arc<Self> {
        Arc::new(Self {
            native,
            barrier: FakeStageBarrier::new(true),
            driver_loaded: AtomicBool::new(true),
            failing: AtomicBool::new(false),
            rollback_failure: AtomicBool::new(false),
            initially_active: AtomicBool::new(false),
            callbacks: Mutex::default(),
            selections: Mutex::default(),
            stopped: Mutex::default(),
            discarded: Mutex::default(),
        })
    }

    fn emit_at(&self, event: Event, index: usize) {
        let callback = lock(&self.callbacks)[index].clone();
        callback(event);
    }

    fn emit(&self, event: Event) {
        self.emit_at(event, 0);
    }

    fn fail_next(&self) {
        self.failing.store(true, Ordering::SeqCst);
    }

    fn selections(&self) -> Vec<MicrophoneSelection> {
        lock(&self.selections).clone()
    }

    fn stopped(&self) -> Vec<DeviceId> {
        lock(&self.stopped).clone()
    }
}

#[async_trait]
impl MicrophoneProvider for Provider {
    fn permission(&self) -> String {
        if self.native { "managedBySimulator" } else { "notDetermined" }.to_owned()
    }

    fn supported_sources(&self, device_id: &DeviceId) -> Vec<String> {
        if device_id.namespace() == DeviceNamespace::AndroidEmulator {
            return Vec::new();
        }
        if self.native || !self.driver_loaded.load(Ordering::SeqCst) {
            return vec!["host".to_owned()];
        }
        ["silence", "host", "file", "speech"].map(str::to_owned).to_vec()
    }

    fn host_inputs(&self) -> Vec<MicrophoneInput> {
        vec![MicrophoneInput { id: "built-in".to_owned(), name: "Built-in".to_owned() }]
    }

    fn default_host_input(&self) -> Option<String> {
        Some("built-in".to_owned())
    }

    async fn set(
        &self,
        selection: &MicrophoneSelection,
        _access: &DeviceSessionAccess,
        cancelled: &CancellationToken,
        on_event: MicrophoneEventSink,
    ) -> TrailResult<()> {
        // A blocked preparation ends once the controller cancels it.
        tokio::select! {
            () = self.barrier.arrive_and_wait() => {}
            () = cancelled.cancelled() => {}
        }
        if cancelled.is_cancelled() {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "cancelled"));
        }
        if self.failing.swap(false, Ordering::SeqCst) {
            return Err(unavailable());
        }
        if self.rollback_failure.load(Ordering::SeqCst) {
            return Err(TrailError::new(TrailErrorCode::ActionOutcomeUnknown, "Could not restore the input."));
        }
        if self.initially_active.load(Ordering::SeqCst) {
            on_event(Event::Started);
        }
        lock(&self.selections).push(selection.clone());
        lock(&self.callbacks).push(on_event);
        Ok(())
    }

    async fn stop(&self, device_id: &DeviceId) -> TrailResult<()> {
        lock(&self.stopped).push(device_id.clone());
        if self.failing.swap(false, Ordering::SeqCst) {
            return Err(unavailable());
        }
        Ok(())
    }

    async fn discard(&self, device_id: &DeviceId) {
        lock(&self.discarded).push(device_id.clone());
    }
}

struct Fixture {
    device_id: DeviceId,
    provider: Arc<Provider>,
    clock: Arc<FakeRuntimeClock>,
    controller: MicrophoneController,
    timeline: Arc<Mutex<Vec<MicrophoneEvent>>>,
    heard: Arc<Mutex<Vec<MicrophoneSelection>>>,
    runtime: Arc<RuntimeCoordinator>,
    session: SessionHandle,
}

impl Fixture {
    async fn new() -> Self {
        Self::with(Provider::new(false)).await
    }

    async fn with(provider: Arc<Provider>) -> Self {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "simulation").unwrap();
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let timeline = Arc::new(Mutex::new(Vec::new()));
        let heard = Arc::new(Mutex::new(Vec::new()));
        let (events, heard_sink) = (timeline.clone(), heard.clone());
        let hooks = MicrophoneHooks {
            on_event: Box::new(move |_, event| lock(&events).push(event.clone())),
            on_heard: Box::new(move |selection| lock(&heard_sink).push(selection.clone())),
        };
        let controller = MicrophoneController::new(Some(provider.clone()), clock.clone(), Arc::new(|| 42.0), hooks);
        let mut device =
            DeviceDescriptorInit::new(device_id.clone(), "Example", "test", DeviceObservedState::Started, 1);
        device.boot_identity = Some("boot".to_owned());
        let adapter = Arc::new(FakeSessionAdapter::new(vec![DeviceDescriptor::new(device).unwrap()]));
        let mut configuration = RuntimeCoordinatorConfiguration::new("test", vec![adapter]);
        configuration.clock = clock.clone();
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = RuntimeCoordinator::new(configuration).unwrap();
        let owner =
            SessionOwnerRequest::new(SessionClientKind::Test, "example", "tools.microphone", "test", None).unwrap();
        let session = runtime.open_session(&device_id, &owner).await.unwrap();
        Self { device_id, provider, clock, controller, timeline, heard, runtime, session }
    }

    async fn set(&self, selection: MicrophoneSelection) -> TrailResult<MicrophoneState> {
        self.controller.set(selection, self.session.access()).await
    }

    /// The observer's changes, past the state it gets at once.
    async fn observe(&self) -> EventStream<MicrophoneState> {
        let mut changes = self.controller.changes(&self.device_id);
        changes.next().await.unwrap();
        changes
    }

    fn state(&self) -> MicrophoneState {
        self.controller.state(&self.device_id)
    }

    fn snapshot(&self, source: &str, history: &[MicrophoneEvent]) -> MicrophoneState {
        let application = (source != "off").then(|| "com.example.app".to_owned());
        let selection = match source {
            "off" => None,
            "file" => Some(file()),
            "speech" => Some(speech()),
            _ => Some(MicrophoneSelection::of(source, Some("com.example.app"))),
        };
        MicrophoneState {
            device_id: self.device_id.as_str().to_owned(),
            supported_sources: self.provider.supported_sources(&self.device_id),
            unsupported_reason: None,
            source: source.to_owned(),
            application_id: application,
            injecting: false,
            completed_recordings: None,
            pending: false,
            permission: self.provider.permission(),
            history: history.to_vec(),
            level: None,
            selection,
            audio_duration: None,
            inputs: self.provider.host_inputs(),
            default_input: self.provider.default_host_input(),
        }
    }

    fn injecting(&self, source: &str, history: &[MicrophoneEvent], level: Option<f64>) -> MicrophoneState {
        MicrophoneState { injecting: true, level, ..self.snapshot(source, history) }
    }

    fn timeline(&self) -> Vec<MicrophoneEvent> {
        lock(&self.timeline).clone()
    }

    async fn finish(self) {
        self.controller.shutdown().await;
        self.session.close();
        self.runtime.shutdown().await;
    }
}

/// `path` as this system writes an absolute path: Windows adds the drive.
fn absolute(path: &str) -> String {
    std::path::absolute(path).unwrap().to_string_lossy().into_owned()
}

fn file() -> MicrophoneSelection {
    let mut selection = MicrophoneSelection::of("file", Some("com.example.app"));
    selection.path = Some(absolute("/tmp/test.wav"));
    selection
}

fn speech() -> MicrophoneSelection {
    let mut selection = MicrophoneSelection::of("speech", Some("com.example.app"));
    selection.text = Some("Hello".to_owned());
    selection
}

fn host() -> MicrophoneSelection {
    MicrophoneSelection::of("host", Some("com.example.app"))
}

fn off() -> MicrophoneSelection {
    MicrophoneSelection::of("off", None)
}

fn event(source: &str, kind: &str, duration: Option<f64>) -> MicrophoneEvent {
    MicrophoneEvent {
        source: source.to_owned(),
        kind: kind.to_owned(),
        timestamp: 42.0,
        duration,
        text: (source == "speech").then(|| "Hello".to_owned()),
        file_name: (source == "file").then(|| "test.wav".to_owned()),
    }
}

fn kinds(state: &MicrophoneState) -> Vec<&str> {
    state.history.iter().map(|event| event.kind.as_str()).collect()
}

#[tokio::test]
async fn a_subscription_replays_the_state_and_keeps_the_source_for_the_next_recording() {
    let fixture = Fixture::new().await;
    let selected = fixture.set(file()).await.unwrap();
    let selection = event("file", "selected", None);
    assert_eq!(selected, fixture.snapshot("file", std::slice::from_ref(&selection)));
    let mut changes = fixture.controller.changes(&fixture.device_id);
    assert_eq!(changes.next().await, Some(selected));

    fixture.provider.emit(Event::Started);
    let start = event("file", "started", None);
    let mut history = vec![selection, start.clone()];
    assert_eq!(changes.next().await, Some(fixture.injecting("file", &history, None)));

    fixture.provider.emit(Event::Finished { duration: Some(2.25) });
    history.push(event("file", "finished", Some(2.25)));
    // The file stays selected and plays again for the next recording.
    assert_eq!(changes.next().await, Some(fixture.snapshot("file", &history)));
    assert_eq!(fixture.timeline(), history);

    fixture.provider.emit(Event::Started);
    history.push(start);
    assert_eq!(changes.next().await, Some(fixture.injecting("file", &history, None)));
    fixture.finish().await;
}

#[tokio::test]
async fn republishing_sends_observers_the_sources_offered_now() {
    let fixture = Fixture::new().await;
    let mut changes = fixture.controller.changes(&fixture.device_id);
    assert_eq!(changes.next().await.unwrap().supported_sources, ["silence", "host", "file", "speech"]);
    fixture.provider.driver_loaded.store(false, Ordering::SeqCst);
    fixture.controller.republish();
    assert_eq!(changes.next().await.unwrap().supported_sources, ["host"]);
    fixture.finish().await;
}

#[tokio::test]
async fn an_active_native_stream_is_in_the_answer_without_inventing_a_duration() {
    let fixture = Fixture::with(Provider::new(true)).await;
    fixture.provider.initially_active.store(true, Ordering::SeqCst);
    let initial = fixture.set(host()).await.unwrap();
    assert!(initial.injecting);
    assert_eq!(kinds(&initial), ["selected", "started"]);
    let mut changes = fixture.controller.changes(&fixture.device_id);
    assert_eq!(changes.next().await, Some(initial));

    fixture.clock.advance_by(3_500_000_000);
    fixture.provider.emit(Event::Finished { duration: None });
    let idle = changes.next().await.unwrap();
    assert_eq!(kinds(&idle), ["selected", "started", "finished"]);
    assert_eq!(idle.history.last().unwrap().duration, None);
    assert!(!idle.injecting);
    fixture.provider.emit(Event::Failed);
    let external = changes.next().await.unwrap();
    assert_eq!(external.source, "off");
    assert_eq!(external.application_id, None);
    assert_eq!(external.history.last().unwrap().kind, "failed");
    fixture.finish().await;
}

#[tokio::test]
async fn a_failed_first_rollback_stays_visible_and_off_retries_it() {
    let fixture = Fixture::with(Provider::new(true)).await;
    fixture.provider.rollback_failure.store(true, Ordering::SeqCst);

    fixture.set(host()).await.unwrap_err();
    let pending = fixture.state();
    assert_eq!(pending.source, "releasing");
    assert!(pending.pending);
    let result = fixture.set(off()).await.unwrap();
    assert_eq!(result.source, "off");
    assert!(!result.pending);
    assert_eq!(fixture.provider.stopped(), std::slice::from_ref(&fixture.device_id));
    fixture.finish().await;
}

#[tokio::test]
async fn a_lost_session_leaves_no_phantom_selection() {
    let fixture = Fixture::with(Provider::new(true)).await;
    fixture.set(host()).await.unwrap();
    fixture.provider.fail_next();

    fixture.controller.stop(&fixture.device_id, true).await;
    let state = fixture.state();
    assert_eq!(state.source, "off");
    assert!(!state.pending);
    assert_eq!(state.history.last().unwrap().kind, "failed");
    assert_eq!(*lock(&fixture.provider.discarded), std::slice::from_ref(&fixture.device_id));
    fixture.finish().await;
}

#[tokio::test]
async fn levels_are_live_only_during_a_capture_and_do_not_fill_the_history() {
    let fixture = Fixture::new().await;
    fixture.set(host()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Level(0.75));
    fixture.provider.emit(Event::Started);
    let mut history = vec![event("host", "selected", None), event("host", "started", None)];
    assert_eq!(changes.next().await, Some(fixture.injecting("host", &history, None)));

    fixture.provider.emit(Event::Level(f64::NAN));
    for (sample, level) in [(-0.1, 0.0), (0.375, 0.375), (1.1, 1.0)] {
        fixture.provider.emit(Event::Level(sample));
        assert_eq!(changes.next().await, Some(fixture.injecting("host", &history, Some(level))));
    }
    fixture.provider.emit(Event::Finished { duration: Some(1.0) });
    history.push(event("host", "finished", Some(1.0)));
    assert_eq!(changes.next().await, Some(fixture.snapshot("host", &history)));
    fixture.finish().await;
}

#[tokio::test]
async fn one_selection_serves_two_recordings_and_stays_idle_between_them() {
    let fixture = Fixture::new().await;
    let selected = fixture.set(host()).await.unwrap();
    let mut changes = fixture.controller.changes(&fixture.device_id);
    assert_eq!(changes.next().await, Some(selected));
    let mut history = vec![event("host", "selected", None)];
    for duration in [1.0, 2.5] {
        fixture.provider.emit(Event::Started);
        history.push(event("host", "started", None));
        assert_eq!(changes.next().await, Some(fixture.injecting("host", &history, None)));
        fixture.provider.emit(Event::Finished { duration: Some(duration) });
        history.push(event("host", "finished", Some(duration)));
        assert_eq!(changes.next().await, Some(fixture.snapshot("host", &history)));
    }
    let released = fixture.set(off()).await.unwrap();
    history.push(event("off", "selected", None));
    assert_eq!(released, fixture.snapshot("off", &history));
    assert_eq!(fixture.timeline(), history);
    assert_eq!(fixture.provider.selections(), [host()]);
    assert_eq!(fixture.provider.stopped(), std::slice::from_ref(&fixture.device_id));
    fixture.finish().await;
}

#[tokio::test]
async fn a_pause_silences_the_meter_and_is_left_out_of_the_recording() {
    let fixture = Fixture::new().await;
    fixture.set(host()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Started);
    let mut history = vec![event("host", "selected", None), event("host", "started", None)];
    assert_eq!(changes.next().await, Some(fixture.injecting("host", &history, None)));
    let paused =
        |history: &[MicrophoneEvent]| MicrophoneState { level: Some(0.0), ..fixture.snapshot("host", history) };
    fixture.provider.emit(Event::Level(0.5));
    assert_eq!(changes.next().await, Some(fixture.injecting("host", &history, Some(0.5))));
    fixture.clock.advance_by(250_000_000);
    fixture.provider.emit(Event::Paused);
    assert_eq!(changes.next().await, Some(paused(&history)));
    fixture.clock.advance_by(5_000_000_000);
    fixture.provider.emit(Event::Level(0.75));
    fixture.provider.emit(Event::Resumed);
    assert_eq!(changes.next().await, Some(fixture.injecting("host", &history, Some(0.0))));
    fixture.clock.advance_by(500_000_000);
    fixture.provider.emit(Event::Paused);
    assert_eq!(changes.next().await, Some(paused(&history)));
    fixture.clock.advance_by(1_000_000_000);
    let released = fixture.set(off()).await.unwrap();
    history.push(event("host", "finished", Some(0.75)));
    history.push(event("off", "selected", None));
    assert_eq!(released, fixture.snapshot("off", &history));
    assert_eq!(fixture.timeline(), history);
    fixture.finish().await;
}

#[tokio::test]
async fn a_failed_capture_falls_back_to_silence() {
    let fixture = Fixture::new().await;
    fixture.set(host()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Started);
    changes.next().await.unwrap();
    fixture.clock.advance_by(500_000_000);
    fixture.provider.emit(Event::Failed);
    let history = [event("host", "selected", None), event("host", "started", None), event("host", "failed", Some(0.5))];
    assert_eq!(changes.next().await, Some(fixture.snapshot("silence", &history)));
    fixture.finish().await;
}

#[test]
fn presets_need_an_app_and_a_replayable_selection() {
    assert_eq!(file().validated_for_preset().unwrap(), file());
    assert_eq!(speech().validated_for_preset().unwrap(), speech());
    host().validated_for_preset().unwrap_err();
    let mut anonymous = speech();
    anonymous.application_id = None;
    anonymous.validated_for_preset().unwrap_err();
    MicrophoneSelection::of("file", Some("com.example.app")).validated_for_preset().unwrap_err();
}

#[tokio::test]
async fn changing_the_source_ignores_a_late_callback_of_the_old_one() {
    let fixture = Fixture::new().await;
    fixture.set(host()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Started);
    changes.next().await.unwrap();
    fixture.clock.advance_by(500_000_000);
    fixture.set(speech()).await.unwrap();
    changes.next().await.unwrap();
    fixture.provider.emit_at(Event::Finished { duration: Some(9.0) }, 0);
    fixture.provider.emit_at(Event::Started, 1);
    let history = [
        event("host", "selected", None),
        event("host", "started", None),
        event("host", "finished", Some(0.5)),
        event("speech", "selected", None),
        event("speech", "started", None),
    ];
    assert_eq!(changes.next().await, Some(fixture.injecting("speech", &history, None)));
    assert_eq!(fixture.timeline(), history);
    fixture.finish().await;
}

#[tokio::test]
async fn silence_uses_the_previously_selected_app() {
    let fixture = Fixture::new().await;
    fixture.set(file()).await.unwrap();
    let result = fixture.set(MicrophoneSelection::of("silence", None)).await.unwrap();
    let history = [event("file", "selected", None), event("silence", "selected", None)];
    assert_eq!(result, fixture.snapshot("silence", &history));
    let silence = MicrophoneSelection::of("silence", Some("com.example.app"));
    assert_eq!(fixture.provider.selections(), [file(), silence]);
    fixture.finish().await;
}

#[tokio::test]
async fn silence_chosen_during_a_recording_reports_no_capture() {
    let fixture = Fixture::new().await;
    fixture.provider.initially_active.store(true, Ordering::SeqCst);
    let result = fixture.set(MicrophoneSelection::of("silence", Some("com.example.app"))).await.unwrap();
    assert!(!result.injecting);
    assert_eq!(kinds(&result), ["selected"]);
    fixture.finish().await;
}

#[tokio::test]
async fn turning_simulation_off_releases_the_provider_exactly_once() {
    let fixture = Fixture::new().await;
    fixture.set(file()).await.unwrap();
    let result = fixture.set(off()).await.unwrap();
    let history = [event("file", "selected", None), event("off", "selected", None)];
    assert_eq!(result, fixture.snapshot("off", &history));
    assert_eq!(fixture.set(off()).await.unwrap(), result);
    assert_eq!(fixture.provider.selections(), [file()]);
    assert_eq!(fixture.provider.stopped(), std::slice::from_ref(&fixture.device_id));
    fixture.finish().await;
}

#[tokio::test]
async fn a_release_that_fails_stops_the_capture_and_off_can_be_retried() {
    let fixture = Fixture::new().await;
    assert_eq!(fixture.state(), fixture.snapshot("off", &[]));
    fixture.set(host()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Started);
    changes.next().await.unwrap();
    fixture.clock.advance_by(500_000_000);
    fixture.provider.fail_next();
    assert_eq!(fixture.set(off()).await.unwrap_err(), unavailable());
    let mut history = vec![
        event("host", "selected", None),
        event("host", "started", None),
        event("host", "finished", Some(0.5)),
        event("off", "failed", None),
    ];
    assert_eq!(changes.next().await, Some(fixture.snapshot("silence", &history)));
    let result = fixture.set(off()).await.unwrap();
    history.push(event("off", "selected", None));
    assert_eq!(result, fixture.snapshot("off", &history));
    assert_eq!(changes.next().await, Some(result));
    assert_eq!(fixture.timeline(), history);
    assert_eq!(fixture.provider.stopped(), [fixture.device_id.clone(), fixture.device_id.clone()]);
    fixture.finish().await;
}

#[tokio::test]
async fn a_failed_preparation_keeps_the_previous_selection() {
    let fixture = Fixture::new().await;
    let original = fixture.set(file()).await.unwrap();
    fixture.provider.fail_next();
    assert_eq!(fixture.set(speech()).await.unwrap_err(), unavailable());
    assert_eq!(fixture.state(), original);
    fixture.set(speech()).await.unwrap();
    assert_eq!(fixture.provider.selections(), [file(), speech()]);
    fixture.finish().await;
}

#[tokio::test]
async fn a_failed_producer_returns_to_silence() {
    let fixture = Fixture::new().await;
    fixture.set(speech()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Failed);
    let history = [event("speech", "selected", None), event("speech", "failed", None)];
    assert_eq!(changes.next().await, Some(fixture.snapshot("silence", &history)));
    fixture.finish().await;
}

#[tokio::test]
async fn an_input_chosen_elsewhere_turns_the_source_off() {
    let fixture = Fixture::new().await;
    fixture.set(file()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Released);
    let history = [event("file", "selected", None), event("file", "failed", None)];
    assert_eq!(changes.next().await, Some(fixture.snapshot("off", &history)));
    fixture.finish().await;
}

#[tokio::test]
async fn long_utterances_evict_old_entries_before_they_overflow_the_response() {
    let fixture = Fixture::new().await;
    // 256 four-byte characters fill 1 KiB per event: the byte limit is reached before the count.
    let utterance = "\u{1F600}".repeat(MicrophoneSelection::SPEECH_LIMIT);
    let mut choice = speech();
    choice.text = Some(utterance.clone());
    fixture.set(file()).await.unwrap();
    for _ in 0..32 {
        fixture.set(choice.clone()).await.unwrap();
    }
    let selected = MicrophoneEvent { text: Some(utterance), ..event("speech", "selected", None) };
    assert_eq!(fixture.state().history, vec![selected; 32]);
    fixture.finish().await;
}

#[tokio::test]
async fn a_choice_made_while_another_prepares_replaces_it() {
    let fixture = Fixture::new().await;
    fixture.provider.barrier.close();
    let (controller, access) = (fixture.controller.clone(), fixture.session.access().clone());
    let first = tokio::spawn(async move { controller.set(file(), &access).await });
    fixture.provider.barrier.wait_for_arrivals(1).await;
    let (controller, access) = (fixture.controller.clone(), fixture.session.access().clone());
    let second = tokio::spawn(async move { controller.set(speech(), &access).await });
    let replaced = first.await.unwrap().unwrap_err();
    assert_eq!(replaced.code, TrailErrorCode::Cancelled);
    assert_eq!(replaced.message, "A newer microphone choice replaced this one.");
    fixture.provider.barrier.open();
    assert_eq!(second.await.unwrap().unwrap().source, "speech");
    assert_eq!(fixture.provider.selections(), [speech()]);
    fixture.finish().await;
}

#[tokio::test]
async fn the_state_carries_the_choice_and_what_an_app_hears_is_told() {
    let fixture = Fixture::new().await;
    fixture.set(speech()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.provider.emit(Event::Prepared { duration: 2.5 });
    let prepared = changes.next().await.unwrap();
    assert_eq!(prepared.selection, Some(speech()));
    assert_eq!(prepared.audio_duration, Some(2.5));
    assert!(lock(&fixture.heard).is_empty());
    fixture.provider.emit(Event::Started);
    let state = changes.next().await.unwrap();
    assert!(state.injecting);
    assert_eq!(state.audio_duration, Some(2.5));
    assert_eq!(*lock(&fixture.heard), [speech()]);

    let selected = fixture.set(host()).await.unwrap();
    assert_eq!(changes.next().await, Some(selected));
    fixture.provider.emit_at(Event::Started, 1);
    assert!(changes.next().await.unwrap().injecting);
    // The Mac's microphone never joins the recent sources.
    assert_eq!(*lock(&fixture.heard), [speech()]);
    fixture.finish().await;
}

#[tokio::test]
async fn the_macs_inputs_show_only_where_a_host_source_is_offered() {
    let fixture = Fixture::new().await;
    let state = fixture.state();
    assert_eq!(state.inputs, fixture.provider.host_inputs());
    assert_eq!(state.default_input.as_deref(), Some("built-in"));
    let emulator = DeviceId::new(DeviceNamespace::AndroidEmulator, "TESTSERIAL01").unwrap();
    assert!(fixture.controller.state(&emulator).inputs.is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn shutdown_stops_the_provider_once_and_ends_the_observation() {
    let fixture = Fixture::new().await;
    let selected = fixture.set(host()).await.unwrap();
    let mut changes = fixture.observe().await;
    fixture.controller.shutdown().await;
    fixture.controller.stop(&fixture.device_id, false).await;
    assert_eq!(changes.next().await, Some(fixture.snapshot("off", &selected.history)));
    assert_eq!(changes.next().await, None);
    assert_eq!(fixture.provider.stopped(), std::slice::from_ref(&fixture.device_id));
    assert_eq!(fixture.set(file()).await.unwrap_err().code, TrailErrorCode::Cancelled);
    fixture.finish().await;
}

#[tokio::test]
async fn an_unavailable_source_says_why() {
    let fixture = Fixture::new().await;
    for (namespace, reason) in [
        (DeviceNamespace::IosDevice, "physicalDevice"),
        (DeviceNamespace::AndroidDevice, "physicalDevice"),
        (DeviceNamespace::AndroidEmulator, "androidCaptureUnavailable"),
    ] {
        let other = DeviceId::new(namespace, "test").unwrap();
        let expected = MicrophoneState {
            device_id: other.as_str().to_owned(),
            supported_sources: Vec::new(),
            unsupported_reason: Some(reason.to_owned()),
            source: "unsupported".to_owned(),
            application_id: None,
            injecting: false,
            completed_recordings: None,
            pending: false,
            permission: "unavailable".to_owned(),
            history: Vec::new(),
            level: None,
            selection: None,
            audio_duration: None,
            inputs: Vec::new(),
            default_input: None,
        };
        assert_eq!(fixture.controller.state(&other), expected);
    }
    fixture.finish().await;
}

#[tokio::test]
async fn an_invalid_selection_never_reaches_the_provider() {
    let fixture = Fixture::new().await;
    let selection = |source: &str, app: Option<&str>| MicrophoneSelection::of(source, app);
    let app = Some("com.example.app");
    let with_path =
        |source: &str, path: &str| MicrophoneSelection { path: Some(path.to_owned()), ..selection(source, app) };
    let with_text = |text: String| MicrophoneSelection { text: Some(text), ..selection("speech", app) };
    let with_input = |mut base: MicrophoneSelection, input: &str| {
        base.input = Some(input.to_owned());
        base
    };
    for invalid in [
        selection("host", None),
        with_path("host", &absolute("/tmp/input.wav")),
        selection("host", Some("com.example.app,other")),
        with_path("file", "relative"),
        with_text(" ".to_owned()),
        with_text("x".repeat(257)),
        with_input(with_path("file", &absolute("/tmp/a.wav")), "built-in"),
        with_input(selection("host", app), ""),
    ] {
        let error = fixture.set(invalid.clone()).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{invalid:?}");
    }
    assert!(fixture.provider.selections().is_empty());
    fixture.finish().await;
}

#[tokio::test]
async fn each_namespace_answers_from_its_own_provider() {
    let ios = Provider::new(true);
    let android = Provider::new(false);
    let providers = MicrophoneProviders::new(
        [
            (DeviceNamespace::IosSimulator, ios.clone() as Arc<dyn MicrophoneProvider>),
            (DeviceNamespace::AndroidEmulator, android.clone() as Arc<dyn MicrophoneProvider>),
        ],
        Some(ios.clone()),
    );
    let simulator = DeviceId::new(DeviceNamespace::IosSimulator, "SIMULATOR").unwrap();
    let emulator = DeviceId::new(DeviceNamespace::AndroidEmulator, "emulator-5554").unwrap();
    let phone = DeviceId::new(DeviceNamespace::AndroidDevice, "TESTSERIAL01").unwrap();

    assert_eq!(providers.permission(), "managedBySimulator");
    assert_eq!(providers.permission_for(&simulator), "managedBySimulator");
    assert_eq!(providers.permission_for(&emulator), "notDetermined");
    assert_eq!(providers.permission_for(&phone), "unavailable");
    assert!(providers.supported_sources(&phone).is_empty());

    providers.stop(&emulator).await.unwrap();
    providers.discard(&simulator).await;
    providers.stop(&phone).await.unwrap();
    assert_eq!(*lock(&ios.discarded), [simulator]);
    assert!(ios.stopped().is_empty());
    assert_eq!(android.stopped(), [emulator]);
    assert_eq!(MicrophoneProviders::new([], None).permission(), "unavailable");
}
