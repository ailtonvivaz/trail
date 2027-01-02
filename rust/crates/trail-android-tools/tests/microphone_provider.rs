//! The Android Emulator microphone over a Runner channel the test drives.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::{Notify, mpsc, watch};
use tokio_util::sync::CancellationToken;
use trail_android::{
    AndroidMicrophoneChannel, AndroidRunnerMicrophoneResult, AndroidRunnerMicrophoneState, AndroidRunnerSpeechRequest,
    MAXIMUM_MICROPHONE_CHUNK_BYTES,
};
use trail_android_tools::{AndroidEmulatorMicrophoneProvider, LiveMicrophone};
use trail_base::testing::FakeRuntimeClock;
use trail_base::{
    Buffering, DeviceId, DeviceNamespace, EventSender, EventStream, TrailError, TrailErrorCode, TrailResult,
    event_stream,
};
use trail_tools::MicrophoneRenderer;
use trail_tools::{
    HostMicrophone, HostMicrophoneRecording, MicrophoneProvider, MicrophoneProviderEvent as Event, MicrophoneSelection,
    PcmSink,
};

const APP: &str = "com.example.app";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Four PCM16 samples for a file and two for speech.
struct Renderer;

#[async_trait]
impl MicrophoneRenderer for Renderer {
    async fn render(&self, selection: &MicrophoneSelection) -> TrailResult<Vec<u8>> {
        Ok(vec![0; if selection.source == "file" { 8 } else { 4 }])
    }
}

/// A computer without voices: what the device spoke becomes three samples.
struct DeviceRenderer;

#[async_trait]
impl MicrophoneRenderer for DeviceRenderer {
    fn device_speaks(&self) -> bool {
        true
    }

    async fn spoken(&self, wav: Vec<u8>) -> TrailResult<Vec<u8>> {
        assert_eq!(wav, b"RIFF");
        Ok(vec![0; 6])
    }

    async fn render(&self, selection: &MicrophoneSelection) -> TrailResult<Vec<u8>> {
        assert_eq!(selection.source, "file");
        Ok(vec![0; 8])
    }
}

#[derive(Default)]
struct HostState {
    calls: Mutex<Vec<&'static str>>,
    on_pcm: Mutex<Option<PcmSink>>,
    capture_fails: AtomicBool,
}

struct FakeHost(Arc<HostState>);

struct Recording(Arc<HostState>);

impl HostMicrophoneRecording for Recording {
    fn stop(&self) {
        lock(&self.0.calls).push("stop");
    }
}

#[async_trait]
impl HostMicrophone for FakeHost {
    fn permission(&self) -> String {
        "notDetermined".to_owned()
    }

    async fn request_access(&self) -> TrailResult<()> {
        lock(&self.0.calls).push("requestAccess");
        Ok(())
    }

    fn capture(
        &self,
        _input: Option<&str>,
        _on_failure: Arc<dyn Fn() + Send + Sync>,
        on_pcm: PcmSink,
    ) -> TrailResult<Box<dyn HostMicrophoneRecording>> {
        if self.0.capture_fails.load(Ordering::SeqCst) {
            return Err(TrailError::new(TrailErrorCode::Forbidden, "No access in this test."));
        }
        lock(&self.0.calls).push("capture");
        *lock(&self.0.on_pcm) = Some(on_pcm);
        Ok(Box::new(Recording(self.0.clone())))
    }
}

#[derive(Default)]
struct ChannelState {
    calls: Vec<String>,
    recording: bool,
    recordings: i64,
    refusal: Option<&'static str>,
    clear_failure: Option<TrailErrorCode>,
    sinks: Vec<EventSender<()>>,
}

/// A Runner microphone whose state the test drives; each update pushes a change.
struct Channel {
    state: Mutex<ChannelState>,
    listening: watch::Sender<bool>,
    holding: AtomicBool,
    held: Notify,
    released: Notify,
    streamed: watch::Sender<usize>,
}

impl Channel {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::default(),
            listening: watch::channel(false).0,
            holding: AtomicBool::new(false),
            held: Notify::new(),
            released: Notify::new(),
            streamed: watch::channel(0).0,
        })
    }

    fn calls(&self) -> Vec<String> {
        lock(&self.state).calls.clone()
    }

    fn count(&self, call: &str) -> usize {
        self.calls().iter().filter(|made| *made == call).count()
    }

    fn update(&self, recording: bool, recordings: i64) {
        let mut state = lock(&self.state);
        state.recording = recording;
        state.recordings = recordings;
        for sink in &state.sinks {
            sink.send(());
        }
    }

    fn end_changes(&self) {
        for sink in &lock(&self.state).sinks {
            sink.finish();
        }
    }

    /// Returns once the provider stopped listening to the changes.
    async fn changes_ended(&self) {
        self.listening.subscribe().wait_for(|listening| !listening).await.unwrap();
    }

    async fn streamed(&self, bytes: usize) {
        self.streamed.subscribe().wait_for(|total| *total >= bytes).await.unwrap();
    }
}

#[async_trait]
impl AndroidMicrophoneChannel for Channel {
    async fn set(&self, package_name: &str, pcm: &[u8], repeats: bool) -> TrailResult<AndroidRunnerMicrophoneResult> {
        let mut state = lock(&self.state);
        let mode = if repeats { "loop" } else { "once" };
        state.calls.push(format!("set {package_name} {} {mode}", pcm.len()));
        Ok(match state.refusal {
            Some(reason) => AndroidRunnerMicrophoneResult::new(false, Some(reason.to_owned())),
            None => AndroidRunnerMicrophoneResult::new(true, None),
        })
    }

    async fn set_live(&self, package_name: &str) -> TrailResult<AndroidRunnerMicrophoneResult> {
        lock(&self.state).calls.push(format!("setLive {package_name}"));
        Ok(AndroidRunnerMicrophoneResult::new(true, None))
    }

    async fn stream(&self, chunk: &[u8]) -> TrailResult<bool> {
        if self.holding.load(Ordering::SeqCst) {
            self.held.notify_one();
            self.released.notified().await;
        }
        self.streamed.send_modify(|total| *total += chunk.len());
        Ok(true)
    }

    async fn speak(&self, speech: &AndroidRunnerSpeechRequest) -> TrailResult<Vec<u8>> {
        lock(&self.state).calls.push(format!("speak {} {:?}", speech.text, speech.language));
        Ok(b"RIFF".to_vec())
    }

    async fn clear(&self) -> TrailResult<AndroidRunnerMicrophoneResult> {
        let mut state = lock(&self.state);
        state.calls.push("clear".to_owned());
        match state.clear_failure {
            Some(code) => Err(TrailError::new(code, "Clear failed in this test.")),
            None => Ok(AndroidRunnerMicrophoneResult::new(false, None)),
        }
    }

    async fn state(&self) -> TrailResult<AndroidRunnerMicrophoneState> {
        let state = lock(&self.state);
        Ok(AndroidRunnerMicrophoneState { active: true, recording: state.recording, recordings: state.recordings })
    }

    async fn changes(&self) -> TrailResult<EventStream<()>> {
        let (sink, stream) = event_stream(Buffering::Unbounded);
        let listening = self.listening.clone();
        sink.on_termination(move |_| {
            listening.send_replace(false);
        });
        let mut state = lock(&self.state);
        state.calls.push("changes".to_owned());
        state.sinks.push(sink);
        self.listening.send_replace(true);
        Ok(stream)
    }
}

struct Fixture {
    device_id: DeviceId,
    clock: Arc<FakeRuntimeClock>,
    channel: Arc<Channel>,
    host: Arc<HostState>,
    provider: AndroidEmulatorMicrophoneProvider,
    events: mpsc::UnboundedReceiver<Event>,
    sink: mpsc::UnboundedSender<Event>,
}

impl Fixture {
    fn new() -> Self {
        Self::build(false)
    }

    fn with_host() -> Self {
        Self::build(true)
    }

    fn build(with_host: bool) -> Self {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let host = Arc::new(HostState::default());
        let microphone = with_host.then(|| Arc::new(FakeHost(host.clone())) as Arc<dyn HostMicrophone>);
        let provider = AndroidEmulatorMicrophoneProvider::new(Some(Arc::new(Renderer)), microphone, clock.clone());
        let (sink, events) = mpsc::unbounded_channel();
        Self {
            device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "emulator-5554").unwrap(),
            clock,
            channel: Channel::new(),
            host,
            provider,
            events,
            sink,
        }
    }

    async fn apply(&self, selection: MicrophoneSelection) -> TrailResult<()> {
        self.apply_to(selection, self.sink.clone()).await
    }

    async fn apply_to(&self, selection: MicrophoneSelection, sink: mpsc::UnboundedSender<Event>) -> TrailResult<()> {
        let channel: Arc<dyn AndroidMicrophoneChannel> = self.channel.clone();
        let on_event = Arc::new(move |event| {
            // The receiver is gone once the test has what it wanted.
            let _ = sink.send(event);
        });
        self.provider
            .apply(&selection, &self.device_id, APP, async { Ok(channel) }, &CancellationToken::new(), on_event)
            .await
    }

    async fn next(&mut self) -> Event {
        self.events.recv().await.unwrap()
    }

    fn send_pcm(&self, bytes: usize) {
        let sink = lock(&self.host.on_pcm).clone().unwrap();
        sink(&vec![0; bytes]);
    }

    fn host_calls(&self) -> Vec<&'static str> {
        lock(&self.host.calls).clone()
    }

    async fn stop(&self) -> TrailResult<()> {
        self.provider.stop(&self.device_id).await
    }
}

fn file() -> MicrophoneSelection {
    let mut selection = MicrophoneSelection::of("file", Some(APP));
    selection.path = Some("/tmp/a.wav".to_owned());
    selection.r#loop = Some(true);
    selection
}

fn speech() -> MicrophoneSelection {
    let mut selection = MicrophoneSelection::of("speech", Some(APP));
    selection.text = Some("Hi".to_owned());
    selection
}

fn host() -> MicrophoneSelection {
    MicrophoneSelection::of("host", Some(APP))
}

const FILE_PREPARED: Event = Event::Prepared { duration: 4.0 / 48_000.0 };
const UNTIMED: Event = Event::Finished { duration: None };

#[test]
fn only_an_android_emulator_offers_sources_and_the_hosts_input_only_with_a_host_microphone() {
    let fixture = Fixture::new();
    assert_eq!(fixture.provider.permission(), "unavailable");
    assert_eq!(fixture.provider.supported_sources(&fixture.device_id), ["file", "speech", "silence"]);
    let with_host = Fixture::with_host();
    assert_eq!(with_host.provider.permission_for(&with_host.device_id), "notDetermined");
    assert_eq!(with_host.provider.supported_sources(&with_host.device_id), ["host", "file", "speech", "silence"]);
    for namespace in [DeviceNamespace::IosSimulator, DeviceNamespace::IosDevice, DeviceNamespace::AndroidDevice] {
        let other = DeviceId::new(namespace, "TESTSERIAL01").unwrap();
        assert!(with_host.provider.supported_sources(&other).is_empty());
    }
    assert!(with_host.host_calls().is_empty());
    let bare = AndroidEmulatorMicrophoneProvider::new(None, None, Arc::new(FakeRuntimeClock::new(0)));
    assert_eq!(bare.supported_sources(&fixture.device_id), ["silence"]);
}

#[tokio::test]
async fn without_voices_here_the_device_speaks_and_hears_it_as_any_other_sound() {
    let mut fixture = Fixture::new();
    fixture.provider =
        AndroidEmulatorMicrophoneProvider::new(Some(Arc::new(DeviceRenderer)), None, fixture.clock.clone());
    assert_eq!(fixture.provider.supported_sources(&fixture.device_id), ["file", "speech", "silence"]);
    let mut selection = speech();
    selection.language = Some("en-US".to_owned());

    fixture.apply(selection).await.unwrap();

    assert_eq!(
        fixture.channel.calls()[..3],
        ["speak Hi Some(\"en-US\")".to_owned(), "changes".to_owned(), format!("set {APP} 6 once")]
    );
    assert_eq!(fixture.next().await, Event::Prepared { duration: 3.0 / 48_000.0 });

    fixture.apply(file()).await.unwrap();
    assert_eq!(fixture.next().await, Event::Prepared { duration: 4.0 / 48_000.0 });
}

#[tokio::test]
async fn without_a_host_microphone_its_input_is_refused_before_the_runner_hears_of_it() {
    let fixture = Fixture::new();
    let error = fixture.apply(host()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(fixture.channel.calls().is_empty());
}

#[tokio::test]
async fn the_hosts_input_asks_for_access_then_opens_only_while_the_device_records() {
    let mut fixture = Fixture::with_host();
    fixture.apply(host()).await.unwrap();
    assert_eq!(fixture.host_calls(), ["requestAccess"]);
    assert_eq!(fixture.channel.calls()[..2], ["changes".to_owned(), format!("setLive {APP}")]);

    fixture.channel.update(true, 1);
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(fixture.host_calls(), ["requestAccess", "capture"]);
    fixture.send_pcm(6);
    fixture.channel.streamed(6).await;

    fixture.channel.update(false, 1);
    assert_eq!(fixture.next().await, Event::Finished { duration: Some(0.0) });
    assert_eq!(fixture.host_calls(), ["requestAccess", "capture", "stop"]);
}

#[tokio::test]
async fn a_recording_that_stops_while_audio_is_on_its_way_never_cuts_that_exchange() {
    let mut fixture = Fixture::with_host();
    fixture.apply(host()).await.unwrap();
    fixture.channel.update(true, 1);
    assert_eq!(fixture.next().await, Event::Started);
    fixture.channel.holding.store(true, Ordering::SeqCst);
    fixture.send_pcm(4);
    fixture.channel.held.notified().await;

    fixture.channel.update(false, 1);
    assert_eq!(fixture.next().await, Event::Finished { duration: Some(0.0) });
    fixture.channel.released.notify_one();
    // The exchange that was on its way completes.
    fixture.channel.streamed(4).await;
}

#[tokio::test]
async fn a_capture_that_cannot_open_reports_a_failed_recording() {
    let mut fixture = Fixture::with_host();
    fixture.host.capture_fails.store(true, Ordering::SeqCst);
    fixture.apply(host()).await.unwrap();
    fixture.channel.update(true, 1);
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(fixture.next().await, Event::Failed);
}

#[test]
fn live_audio_is_cut_into_whole_samples_within_the_runners_chunk_limit() {
    let sizes = |bytes: usize| LiveMicrophone::parts(&vec![0; bytes]).map(<[u8]>::len).collect::<Vec<_>>();
    assert_eq!(sizes(5), [4]);
    assert_eq!(sizes(MAXIMUM_MICROPHONE_CHUNK_BYTES + 2), [MAXIMUM_MICROPHONE_CHUNK_BYTES, 2]);
    assert!(sizes(1).is_empty());
}

#[tokio::test]
async fn each_start_and_stop_of_the_apps_recordings_becomes_an_event_in_order() {
    let mut fixture = Fixture::new();
    fixture.apply(file()).await.unwrap();
    assert_eq!(fixture.next().await, FILE_PREPARED);
    assert_eq!(fixture.channel.calls()[..2], ["changes".to_owned(), format!("set {APP} 8 loop")]);

    fixture.channel.update(true, 1);
    assert_eq!(fixture.next().await, Event::Started);
    fixture.clock.advance_by(1_500_000_000);
    fixture.channel.update(false, 1);
    assert_eq!(fixture.next().await, Event::Finished { duration: Some(1.5) });
}

#[tokio::test]
async fn a_stop_missed_between_two_reads_closes_the_open_recording_before_the_next_start() {
    let mut fixture = Fixture::new();
    fixture.apply(file()).await.unwrap();
    assert_eq!(fixture.next().await, FILE_PREPARED);
    fixture.channel.update(true, 1);
    assert_eq!(fixture.next().await, Event::Started);
    // Recording 1 stopped, 2 started and stopped, 3 is running: all between two reads.
    fixture.channel.update(true, 3);
    for expected in [UNTIMED, Event::Started, UNTIMED, Event::Started] {
        assert_eq!(fixture.next().await, expected);
    }
}

#[tokio::test]
async fn a_recording_counted_at_the_sets_answer_is_reported_without_a_push() {
    let mut fixture = Fixture::new();
    {
        let mut state = lock(&fixture.channel.state);
        state.recording = true;
        state.recordings = 1;
    }
    fixture.apply(file()).await.unwrap();
    assert_eq!(fixture.next().await, FILE_PREPARED);
    assert_eq!(fixture.next().await, Event::Started);
}

#[tokio::test]
async fn stop_clears_the_runner_and_ignores_the_pushes_after_it() {
    let mut fixture = Fixture::new();
    fixture.apply(file()).await.unwrap();
    fixture.stop().await.unwrap();
    fixture.channel.changes_ended().await;
    fixture.channel.update(true, 1);
    assert_eq!(fixture.channel.count("clear"), 1);
    assert_eq!(fixture.next().await, FILE_PREPARED);
    assert!(fixture.events.try_recv().is_err());
    // Nothing left to clear.
    fixture.stop().await.unwrap();
    assert_eq!(fixture.channel.count("clear"), 1);
}

#[tokio::test]
async fn a_failed_clear_ends_the_observation_and_stays_retryable() {
    let fixture = Fixture::new();
    fixture.apply(file()).await.unwrap();
    lock(&fixture.channel.state).clear_failure = Some(TrailErrorCode::Timeout);
    assert_eq!(fixture.stop().await.unwrap_err().code, TrailErrorCode::Timeout);
    fixture.channel.changes_ended().await;
    lock(&fixture.channel.state).clear_failure = None;
    fixture.stop().await.unwrap();
    assert_eq!(fixture.channel.count("clear"), 2);
}

#[tokio::test]
async fn a_runner_that_closed_already_let_the_app_go() {
    let fixture = Fixture::new();
    fixture.apply(file()).await.unwrap();
    lock(&fixture.channel.state).clear_failure = Some(TrailErrorCode::RunnerUnavailable);
    fixture.stop().await.unwrap();
    lock(&fixture.channel.state).clear_failure = None;
    fixture.stop().await.unwrap();
    assert_eq!(fixture.channel.count("clear"), 1);
}

#[tokio::test]
async fn the_end_of_the_runner_generation_releases_the_input_once() {
    let mut fixture = Fixture::new();
    fixture.apply(file()).await.unwrap();
    assert_eq!(fixture.next().await, FILE_PREPARED);
    fixture.channel.end_changes();
    assert_eq!(fixture.next().await, Event::Released);
    fixture.stop().await.unwrap();
    assert_eq!(fixture.channel.count("clear"), 0);
}

#[tokio::test]
async fn a_refused_set_maps_the_runners_reason_and_keeps_nothing() {
    let fixture = Fixture::new();
    lock(&fixture.channel.state).refusal = Some("app_not_found");
    let not_found = fixture.apply(file()).await.unwrap_err();
    assert_eq!(not_found.code, TrailErrorCode::InvalidArgument);
    assert_eq!(not_found.message, "Choose an installed app.");
    lock(&fixture.channel.state).refusal = Some("routing_refused");
    assert_eq!(fixture.apply(file()).await.unwrap_err().code, TrailErrorCode::CapabilityUnavailable);
    fixture.stop().await.unwrap();
    assert_eq!(fixture.channel.count("clear"), 0);
}

#[tokio::test]
async fn silence_sets_the_runner_with_no_audio_and_does_not_observe() {
    let fixture = Fixture::new();
    fixture.apply(MicrophoneSelection::of("silence", Some(APP))).await.unwrap();
    let set = format!("set {APP} 0 once");
    assert_eq!(fixture.channel.calls(), std::slice::from_ref(&set));
    fixture.stop().await.unwrap();
    assert_eq!(fixture.channel.calls(), [set, "clear".to_owned()]);
}

#[tokio::test]
async fn a_new_set_replaces_the_observation_of_the_previous_one() {
    let mut fixture = Fixture::new();
    let (first, mut first_events) = mpsc::unbounded_channel();
    fixture.apply_to(file(), first).await.unwrap();
    fixture.apply(speech()).await.unwrap();
    assert_eq!(fixture.next().await, Event::Prepared { duration: 2.0 / 48_000.0 });
    fixture.channel.update(true, 1);
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(first_events.recv().await, Some(FILE_PREPARED));
    assert!(first_events.try_recv().is_err());
    assert_eq!(fixture.channel.count("clear"), 0);
}
