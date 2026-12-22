#![cfg(target_os = "macos")]

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_ios_microphone::{
    IosSimulatorMicrophoneDependencies, IosSimulatorMicrophoneProvider, MicrophoneActivityHandler,
    MicrophonePlayback, MicrophoneRoute,
};
use trail_ios_stream::INPUT_NOT_OFFERED;
use trail_tools::{
    HostMicrophone, HostMicrophoneRecording, MicrophoneEventSink, MicrophoneProvider,
    MicrophoneProviderEvent as Event, MicrophoneSelection, PcmSink,
};

const APP: &str = "com.example.app";

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn failure() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "unavailable in this test")
}

#[derive(Default)]
struct State {
    log: Vec<String>,
    failure: Option<&'static str>,
    select_error: Option<TrailError>,
    disowned: bool,
    recording: bool,
    change: Option<Arc<dyn Fn() + Send + Sync>>,
    activity: Option<MicrophoneActivityHandler>,
    capture_failure: Option<MicrophoneEventSink>,
}

#[derive(Clone, Default)]
struct Rig(Arc<Mutex<State>>);

impl Rig {
    fn state(&self) -> MutexGuard<'_, State> {
        lock(&self.0)
    }

    fn append(&self, entry: impl Into<String>) {
        self.state().log.push(entry.into());
    }

    fn log(&self) -> Vec<String> {
        self.state().log.clone()
    }

    fn fail(&self, operation: &'static str) {
        self.state().failure = Some(operation);
    }

    fn check(&self, operation: &str) -> TrailResult<()> {
        let mut state = self.state();
        if state.failure != Some(operation) {
            return Ok(());
        }
        state.failure = None;
        Err(failure())
    }

    fn activity(&self, running: bool) {
        let activity = {
            let mut state = self.state();
            state.recording = running;
            state.activity.clone()
        };
        if let Some(activity) = activity {
            activity(running);
        }
    }

    fn external_change(&self) {
        let change = {
            let mut state = self.state();
            state.disowned = true;
            state.change.clone()
        };
        if let Some(change) = change {
            change();
        }
    }

    fn capture_failed(&self) {
        let failed = self.state().capture_failure.clone();
        if let Some(failed) = failed {
            failed(Event::Failed);
        }
    }

    fn dependencies(&self, device: Option<u32>, host: bool) -> IosSimulatorMicrophoneDependencies {
        let (route, observe, play, live) = (self.clone(), self.clone(), self.clone(), self.clone());
        IosSimulatorMicrophoneDependencies {
            make_route: Arc::new(move |udid| Arc::new(Route { rig: route.clone(), udid: udid.to_owned() })),
            observe: Arc::new(move |udid, app, _input, changed| {
                observe.check("observe")?;
                let recording = {
                    let mut state = observe.state();
                    state.log.push(format!("observe {udid} {app}"));
                    state.activity = Some(changed.clone());
                    state.recording
                };
                // Core Audio reports the current state when observation starts.
                changed(recording);
                Ok(Box::new(Observation { rig: observe.clone(), app: app.to_owned() }))
            }),
            virtual_device: Arc::new(move || device),
            lost_sound: Arc::new(|_| false),
            prepare: Arc::new(|_| Box::pin(async { Ok(vec![0; 96_000]) })),
            play: Arc::new(move |pcm, looping| {
                play.append(format!("prepare {} loop={looping}", pcm.len()));
                Arc::new(Playback(play.clone()))
            }),
            host: host.then(|| Arc::new(Host(self.clone())) as Arc<dyn HostMicrophone>),
            play_live: host.then(|| {
                Arc::new(move |_host: Arc<dyn HostMicrophone>, input: Option<String>, on_event: MicrophoneEventSink| {
                    live.append(format!("live {}", input.as_deref().unwrap_or("default")));
                    live.state().capture_failure = Some(on_event);
                    Arc::new(Playback(live.clone())) as Arc<dyn MicrophonePlayback>
                }) as _
            }),
        }
    }
}

struct Route {
    rig: Rig,
    udid: String,
}

#[async_trait]
impl MicrophoneRoute for Route {
    async fn select(&self, _uid: &str, on_change: Arc<dyn Fn() + Send + Sync>) -> TrailResult<()> {
        self.rig.state().change = Some(on_change);
        self.rig.append(format!("select {} virtual", self.udid));
        self.rig.check("select")?;
        let error = self.rig.state().select_error.clone();
        error.map_or(Ok(()), Err)
    }

    async fn owns(&self) -> TrailResult<bool> {
        Ok(!self.rig.state().disowned)
    }

    async fn restore(&self) -> TrailResult<()> {
        self.rig.append("restore");
        self.rig.check("restore")
    }
}

struct Observation {
    rig: Rig,
    app: String,
}

impl Drop for Observation {
    fn drop(&mut self) {
        self.rig.append(format!("close {}", self.app));
    }
}

struct Playback(Rig);

impl MicrophonePlayback for Playback {
    fn start(&self) -> TrailResult<()> {
        self.0.append("play");
        Ok(())
    }

    fn stop(&self) {
        self.0.append("stop");
    }

    fn duration(&self) -> f64 {
        1.5
    }
}

struct Host(Rig);

#[async_trait]
impl HostMicrophone for Host {
    fn permission(&self) -> String {
        "notDetermined".to_owned()
    }

    async fn request_access(&self) -> TrailResult<()> {
        self.0.append("requestAccess");
        Ok(())
    }

    fn capture(
        &self,
        _input: Option<&str>,
        _on_failure: Arc<dyn Fn() + Send + Sync>,
        _on_pcm: PcmSink,
    ) -> TrailResult<Box<dyn HostMicrophoneRecording>> {
        Err(failure())
    }
}

struct Fixture {
    device_id: DeviceId,
    rig: Rig,
    provider: IosSimulatorMicrophoneProvider,
    events: mpsc::UnboundedReceiver<Event>,
    sink: MicrophoneEventSink,
}

impl Fixture {
    fn new() -> Self {
        Self::build(Some(42), false)
    }

    fn build(device: Option<u32>, host: bool) -> Self {
        let rig = Rig::default();
        let dependencies = rig.dependencies(device, host);
        Self::with(rig, dependencies)
    }

    fn with(rig: Rig, dependencies: IosSimulatorMicrophoneDependencies) -> Self {
        let (sender, events) = mpsc::unbounded_channel();
        Self {
            device_id: DeviceId::new(DeviceNamespace::IosSimulator, "SIMULATOR").unwrap(),
            rig,
            provider: IosSimulatorMicrophoneProvider::new(dependencies),
            events,
            sink: Arc::new(move |event| {
                // The receiver is gone once the test has what it wanted.
                let _ = sender.send(event);
            }),
        }
    }

    async fn apply(&self, selection: MicrophoneSelection) -> TrailResult<()> {
        self.provider
            .apply(&selection, &self.device_id, APP, &CancellationToken::new(), self.sink.clone())
            .await
    }

    /// Silence plays nothing, so the route and the app monitor are all a choice changes.
    async fn select(&self, app: &str) -> TrailResult<()> {
        let selection = MicrophoneSelection::of("silence", Some(app));
        self.provider.apply(&selection, &self.device_id, app, &CancellationToken::new(), self.sink.clone()).await
    }

    async fn stop(&self) -> TrailResult<()> {
        self.provider.stop(&self.device_id).await
    }

    async fn next(&mut self) -> Event {
        self.events.recv().await.unwrap()
    }
}

fn speech() -> MicrophoneSelection {
    MicrophoneSelection { text: Some("hello".into()), ..MicrophoneSelection::of("speech", Some(APP)) }
}

fn of_source(source: &str) -> MicrophoneSelection {
    MicrophoneSelection { path: Some("/tmp/a.wav".into()), ..MicrophoneSelection::of(source, Some(APP)) }
}

#[tokio::test]
async fn only_an_ios_simulator_offers_sources_and_reading_them_changes_nothing() {
    let fixture = Fixture::new();
    let provider = &fixture.provider;

    assert_eq!(provider.permission(), "unavailable");
    assert_eq!(provider.supported_sources(&fixture.device_id), ["file", "speech", "silence"]);
    assert_eq!(provider.unsupported_reason(&fixture.device_id), None);
    for namespace in [DeviceNamespace::AndroidEmulator, DeviceNamespace::IosDevice, DeviceNamespace::AndroidDevice] {
        let id = DeviceId::new(namespace, "TESTSERIAL01").unwrap();
        assert_eq!(provider.supported_sources(&id), Vec::<String>::new());
    }
    assert_eq!(fixture.rig.log(), Vec::<String>::new());
}

#[tokio::test]
async fn replacing_the_observed_app_keeps_the_original_route_until_off() {
    let mut fixture = Fixture::new();

    fixture.select(APP).await.unwrap();
    fixture.rig.activity(true);
    fixture.rig.activity(false);
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(fixture.next().await, Event::Finished { duration: None });
    fixture.select("com.example.other").await.unwrap();
    fixture.stop().await.unwrap();
    fixture.stop().await.unwrap();

    assert_eq!(
        fixture.rig.log(),
        [
            "observe SIMULATOR com.example.app",
            "select SIMULATOR virtual",
            "observe SIMULATOR com.example.other",
            "select SIMULATOR virtual",
            "close com.example.app",
            "close com.example.other",
            "restore",
        ]
    );
}

#[tokio::test]
async fn a_failed_observer_leaves_the_current_app_and_route_intact() {
    let fixture = Fixture::new();
    fixture.select(APP).await.unwrap();
    fixture.rig.fail("observe");

    assert_eq!(fixture.select("com.example.other").await, Err(failure()));
    fixture.stop().await.unwrap();

    assert_eq!(
        fixture.rig.log(),
        ["observe SIMULATOR com.example.app", "select SIMULATOR virtual", "close com.example.app", "restore"]
    );
}

#[tokio::test]
async fn a_failed_route_change_releases_the_observer_and_rolls_back() {
    let fixture = Fixture::new();
    fixture.rig.fail("select");

    assert_eq!(fixture.select(APP).await, Err(failure()));

    assert_eq!(
        fixture.rig.log(),
        ["observe SIMULATOR com.example.app", "select SIMULATOR virtual", "close com.example.app", "restore"]
    );
}

#[tokio::test]
async fn a_failed_restore_remains_retryable_without_reopening_the_app_monitor() {
    let fixture = Fixture::new();
    fixture.select(APP).await.unwrap();
    fixture.rig.fail("restore");

    assert_eq!(fixture.stop().await, Err(failure()));
    fixture.stop().await.unwrap();

    assert!(fixture.rig.log().ends_with(&["close com.example.app".into(), "restore".into(), "restore".into()]));
}

#[tokio::test]
async fn an_external_change_releases_the_monitor_and_reports_lost_ownership() {
    let mut fixture = Fixture::new();
    fixture.select(APP).await.unwrap();

    fixture.rig.external_change();

    assert_eq!(fixture.next().await, Event::Released);
    assert!(fixture.rig.log().contains(&"close com.example.app".to_owned()));
}

#[tokio::test]
async fn cancellation_before_selection_opens_no_audio_resources() {
    let fixture = Fixture::new();
    let cancelled = CancellationToken::new();
    cancelled.cancel();

    let selection = MicrophoneSelection::of("silence", Some(APP));
    let error = fixture
        .provider
        .apply(&selection, &fixture.device_id, APP, &cancelled, fixture.sink.clone())
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Cancelled);
    assert_eq!(fixture.rig.log(), Vec::<String>::new());
}

#[tokio::test]
async fn every_source_is_offered_only_with_trail_microphone_loaded() {
    let without = Fixture::build(None, false);
    assert_eq!(without.provider.supported_sources(&without.device_id), Vec::<String>::new());
    let with = Fixture::new();
    assert_eq!(with.provider.supported_sources(&with.device_id), ["file", "speech", "silence"]);
}

#[tokio::test]
async fn each_recording_plays_the_prepared_audio_from_the_start_and_reports_its_duration() {
    let mut fixture = Fixture::new();

    fixture.apply(speech()).await.unwrap();
    fixture.rig.activity(true);
    fixture.rig.activity(false);
    assert_eq!(fixture.next().await, Event::Prepared { duration: 1.0 });
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(fixture.next().await, Event::Finished { duration: Some(1.5) });
    fixture.stop().await.unwrap();

    assert_eq!(
        fixture.rig.log(),
        [
            "prepare 96000 loop=false",
            "observe SIMULATOR com.example.app",
            "select SIMULATOR virtual",
            "play",
            "stop",
            "close com.example.app",
            "stop",
            "restore",
        ]
    );
}

#[tokio::test]
async fn a_trail_microphone_the_simulator_does_not_offer_asks_for_a_reinstall_and_plays_nothing() {
    let fixture = Fixture::new();
    fixture.rig.state().select_error = Some(
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "not offered").detail("reason", INPUT_NOT_OFFERED),
    );

    let error = fixture.apply(speech()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("remediation"), Some("trail microphone driver install"));
    assert!(!fixture.rig.log().contains(&"play".to_owned()));
}

#[tokio::test]
async fn a_new_source_during_a_recording_plays_only_after_the_previous_one_stops() {
    let fixture = Fixture::new();
    fixture.apply(speech()).await.unwrap();
    fixture.rig.activity(true);

    fixture.apply(of_source("file")).await.unwrap();

    assert_eq!(
        fixture.rig.log(),
        [
            "prepare 96000 loop=false",
            "observe SIMULATOR com.example.app",
            "select SIMULATOR virtual",
            "play",
            "prepare 96000 loop=false",
            "observe SIMULATOR com.example.app",
            "select SIMULATOR virtual",
            "close com.example.app",
            "stop",
            "play",
        ]
    );
}

#[tokio::test]
async fn without_trail_microphone_a_simulated_source_says_how_to_install_it() {
    let fixture = Fixture::build(None, false);
    for source in ["file", "host"] {
        let error = fixture.apply(of_source(source)).await.unwrap_err();

        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("remediation"), Some("trail microphone driver install"));
    }
    assert_eq!(fixture.rig.log(), Vec::<String>::new());
}

#[tokio::test]
async fn the_macs_microphone_plays_through_trail_microphone_asked_for_only_on_its_choice() {
    let mut fixture = Fixture::build(Some(42), true);
    assert_eq!(fixture.provider.permission(), "notDetermined");
    assert_eq!(fixture.provider.supported_sources(&fixture.device_id), ["host", "file", "speech", "silence"]);
    assert_eq!(fixture.rig.log(), Vec::<String>::new(), "Reading the sources never asks for the microphone.");

    let selection =
        MicrophoneSelection { input: Some("usb-mic".into()), ..MicrophoneSelection::of("host", Some(APP)) };
    fixture.apply(selection).await.unwrap();
    fixture.rig.activity(true);
    fixture.rig.activity(false);
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(fixture.next().await, Event::Finished { duration: Some(1.5) });
    fixture.rig.activity(true);
    fixture.rig.capture_failed();
    assert_eq!(fixture.next().await, Event::Started);
    assert_eq!(fixture.next().await, Event::Failed);
    fixture.stop().await.unwrap();

    assert_eq!(
        fixture.rig.log(),
        [
            "requestAccess",
            "live usb-mic",
            "observe SIMULATOR com.example.app",
            "select SIMULATOR virtual",
            "play",
            "stop",
            "play",
            "close com.example.app",
            "stop",
            "restore",
        ]
    );
}

#[tokio::test]
async fn without_trail_microphone_the_simulator_offers_nothing_and_says_why() {
    let fixture = Fixture::build(None, true);

    assert_eq!(fixture.provider.supported_sources(&fixture.device_id), Vec::<String>::new());
    assert_eq!(fixture.provider.unsupported_reason(&fixture.device_id).as_deref(), Some("driverRequired"));
    let emulator = DeviceId::new(DeviceNamespace::AndroidEmulator, "TESTSERIAL01").unwrap();
    assert_eq!(fixture.provider.unsupported_reason(&emulator), None);
}

#[tokio::test]
async fn a_simulator_without_sound_says_to_restart_it_and_refuses_a_source_without_touching_its_route() {
    let rig = Rig::default();
    let mut dependencies = rig.dependencies(Some(42), false);
    dependencies.lost_sound = Arc::new(|udid| udid == "SIMULATOR");
    let fixture = Fixture::with(rig, dependencies);

    assert_eq!(fixture.provider.supported_sources(&fixture.device_id), Vec::<String>::new());
    assert_eq!(fixture.provider.unsupported_reason(&fixture.device_id).as_deref(), Some("restartRequired"));
    let other = DeviceId::new(DeviceNamespace::IosSimulator, "OTHER").unwrap();
    assert_eq!(fixture.provider.supported_sources(&other), ["file", "speech", "silence"]);
    let error = fixture.select(APP).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(error.detail_value("reason"), Some("restartRequired"));
    assert_eq!(fixture.rig.log(), Vec::<String>::new());
}
