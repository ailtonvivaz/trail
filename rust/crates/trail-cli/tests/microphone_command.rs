//! `trail microphone` and `trail observe microphone`.

use crate::support;

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::{Value, json};
use support::{Harness, locked, run};
use trail_api as api;
use trail_cli::environment::{
    ApplicationEnvironment, DaemonEnvironment, Events, MicrophoneDriverAction, ObservationEnvironment,
};
use trail_client::{TrailClientResult, TrailObserved};
use trail_client_models::{
    MicrophoneDriverSimulator, MicrophoneDriverState, MicrophoneDriverStatus, MicrophoneEvent, MicrophonePreset,
    MicrophonePresetCollection, MicrophoneSelection, MicrophoneState,
};

fn state(device_id: &str, source: &str) -> MicrophoneState {
    let host = source == "host";
    MicrophoneState {
        device_id: device_id.to_owned(),
        supported_sources: if host {
            vec!["host".to_owned()]
        } else {
            vec!["silence".to_owned(), "file".to_owned(), "speech".to_owned()]
        },
        unsupported_reason: None,
        source: source.to_owned(),
        application_id: host.then(|| "com.example.app".to_owned()),
        injecting: host,
        pending: false,
        permission: if host { "authorized" } else { "notDetermined" }.to_owned(),
        history: vec![MicrophoneEvent {
            source: "speech".to_owned(),
            kind: "finished".to_owned(),
            timestamp: 1.0,
            duration: Some(2.0),
            text: Some("hello".to_owned()),
            file_name: None,
        }],
        level: None,
        selection: None,
        audio_duration: None,
        inputs: Vec::new(),
        default_input: None,
        completed_recordings: None,
    }
}

fn unsupported(device_id: &str, reason: &str) -> MicrophoneState {
    MicrophoneState {
        device_id: device_id.to_owned(),
        supported_sources: Vec::new(),
        unsupported_reason: Some(reason.to_owned()),
        source: "unsupported".to_owned(),
        application_id: None,
        injecting: false,
        pending: false,
        permission: "unavailable".to_owned(),
        history: Vec::new(),
        level: None,
        selection: None,
        audio_duration: None,
        inputs: Vec::new(),
        default_input: None,
        completed_recordings: None,
    }
}

struct MicrophoneBackend {
    harness: Harness,
    /// What `microphone get` reads instead of the silent state.
    read: Option<MicrophoneState>,
    selections: Mutex<Vec<MicrophoneSelection>>,
    deletions: Mutex<Vec<String>>,
    driver: MicrophoneDriverStatus,
    driver_actions: Mutex<Vec<MicrophoneDriverAction>>,
    driver_restarts: Mutex<Vec<bool>>,
    without_sound: Vec<MicrophoneDriverSimulator>,
}

impl MicrophoneBackend {
    fn new() -> Self {
        Self {
            harness: Harness::new().with_variable("TRAIL_DEVICE", "ios:default"),
            read: None,
            selections: Mutex::default(),
            deletions: Mutex::default(),
            driver: MicrophoneDriverStatus::Missing,
            driver_actions: Mutex::default(),
            driver_restarts: Mutex::default(),
            without_sound: Vec::new(),
        }
    }

    fn selections(&self) -> Vec<MicrophoneSelection> {
        locked(&self.selections).clone()
    }

    fn driver_actions(&self) -> Vec<MicrophoneDriverAction> {
        locked(&self.driver_actions).clone()
    }
}

fn driver_state(status: MicrophoneDriverStatus) -> MicrophoneDriverState {
    MicrophoneDriverState { status, open_simulators: Vec::new(), simulators_without_sound: Vec::new() }
}

#[async_trait]
impl DaemonEnvironment for MicrophoneBackend {
    async fn microphone(&self, device_id: &str) -> TrailClientResult<MicrophoneState> {
        Ok(self.read.clone().unwrap_or_else(|| state(device_id, "silence")))
    }

    async fn set_microphone(
        &self,
        device_id: &str,
        selection: MicrophoneSelection,
    ) -> TrailClientResult<MicrophoneState> {
        let source = selection.source.clone();
        locked(&self.selections).push(selection);
        Ok(state(device_id, &source))
    }

    async fn microphone_driver(&self) -> TrailClientResult<MicrophoneDriverState> {
        Ok(MicrophoneDriverState {
            status: self.driver,
            open_simulators: self.without_sound.clone(),
            simulators_without_sound: self.without_sound.clone(),
        })
    }

    async fn change_microphone_driver(
        &self,
        action: MicrophoneDriverAction,
        restart_simulators: bool,
    ) -> TrailClientResult<MicrophoneDriverState> {
        locked(&self.driver_actions).push(action);
        locked(&self.driver_restarts).push(restart_simulators);
        Ok(driver_state(if action == MicrophoneDriverAction::Install {
            MicrophoneDriverStatus::Installed
        } else {
            MicrophoneDriverStatus::Missing
        }))
    }
}

#[async_trait]
impl ApplicationEnvironment for MicrophoneBackend {
    async fn save_microphone_preset(&self, preset: MicrophonePreset) -> TrailClientResult<MicrophonePresetCollection> {
        Ok(MicrophonePresetCollection {
            application_id: preset.selection.application_id.clone().unwrap_or_default(),
            presets: vec![preset],
        })
    }

    async fn delete_microphone_preset(
        &self,
        application_id: &str,
        preset_id: &str,
    ) -> TrailClientResult<MicrophonePresetCollection> {
        locked(&self.deletions).push(format!("{application_id}/{preset_id}"));
        Ok(MicrophonePresetCollection { application_id: application_id.to_owned(), presets: Vec::new() })
    }
}

impl ObservationEnvironment for MicrophoneBackend {
    fn microphone(&self, device_id: &str) -> Events<TrailObserved<api::MicrophoneState>> {
        let value: api::MicrophoneState = serde_json::from_value(json!({
            "deviceId": device_id,
            "supportedSources": ["silence", "file", "speech"],
            "source": "file",
            "injecting": false,
            "pending": false,
            "permission": "notDetermined",
            "history": [{"source": "speech", "kind": "finished", "timestamp": 1, "duration": 2, "text": "hello"}],
        }))
        .unwrap();
        Box::pin(futures_util::stream::iter([Ok(TrailObserved::Value { value, revision: 2 })]))
    }
}

command_environment!(MicrophoneBackend);
unused_families!(MicrophoneBackend:
    LocationEnvironment, NetworkEnvironment, ScreenReaderEnvironment, RegionalEnvironment,
    DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn envelope(backend: &MicrophoneBackend) -> (Value, Value) {
    let envelope = backend.harness.json();
    (envelope["command"].clone(), envelope["data"].clone())
}

#[tokio::test]
async fn set_forwards_the_observed_app_and_returns_the_native_microphone_state() {
    let backend = MicrophoneBackend::new();
    let arguments = ["microphone", "set", "host", "--device", "ios:one", "--app", "com.example.app", "--json"];
    assert_eq!(run(&backend, &arguments).await, 0);

    let selection = MicrophoneSelection {
        source: "host".to_owned(),
        application_id: Some("com.example.app".to_owned()),
        ..MicrophoneSelection::default()
    };
    assert_eq!(backend.selections(), [selection]);
    let (command, data) = envelope(&backend);
    assert_eq!(command, "microphone.set");
    assert_eq!(data, serde_json::to_value(state("ios:one", "host")).unwrap());
}

#[tokio::test]
async fn the_macs_microphone_shows_its_access_and_the_recording_never_a_signal_claim() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "set", "host", "--app", "com.example.app"]).await, 0);

    let text = backend.harness.output();
    assert!(text.contains(&format!("{} microphone access: authorized", trail_base::HOST_LABEL)));
    assert!(text.contains("The app is recording."));
    assert!(!text.contains("Sending audio"));
}

#[tokio::test]
async fn a_fixed_microphone_reports_the_app_recorder_without_a_host_grant() {
    let mut backend = MicrophoneBackend::new();
    backend.read = Some(MicrophoneState {
        source: "testSignal".into(),
        unsupported_reason: None,
        application_id: Some("com.example.app".into()),
        completed_recordings: Some(2),
        injecting: true,
        ..unsupported("ios:one", "unavailable")
    });
    assert_eq!(run(&backend, &["microphone", "get", "--device", "ios:one"]).await, 0);
    let text = backend.harness.output();
    assert!(text.contains("simulated test signal (read-only)"));
    assert!(text.contains("The app is recording."));
    assert!(text.contains("Completed recordings since launch: 2"));
    assert!(!text.contains("microphone access"));
}

#[tokio::test]
async fn a_simulator_without_trail_microphone_says_how_to_install_it() {
    let mut backend = MicrophoneBackend::new();
    backend.read = Some(unsupported("ios:one", "driverRequired"));
    assert_eq!(run(&backend, &["microphone", "get"]).await, 0);

    assert!(backend.harness.output().contains("trail microphone driver install"));
}

#[tokio::test]
async fn driver_status_is_the_default_and_describes_what_to_do_for_each_state() {
    for (status, line) in [
        (MicrophoneDriverStatus::Installed, "Trail Microphone: installed."),
        (MicrophoneDriverStatus::Missing, "Run trail microphone driver install."),
        (MicrophoneDriverStatus::Outdated, "Run trail microphone driver install."),
        (MicrophoneDriverStatus::NotLoaded, "Restart the Mac if it stays not loaded."),
    ] {
        let mut backend = MicrophoneBackend::new();
        backend.driver = status;
        assert_eq!(run(&backend, &["microphone", "driver"]).await, 0);

        assert!(backend.harness.output().contains(line), "{line}");
        assert_eq!(backend.driver_actions(), []);
    }
}

#[tokio::test]
async fn driver_status_names_the_simulators_without_sound_and_how_to_restart_them() {
    let mut backend = MicrophoneBackend::new();
    backend.driver = MicrophoneDriverStatus::Installed;
    backend.without_sound =
        vec![MicrophoneDriverSimulator { device_id: "ios-simulator:A".to_owned(), name: "iPhone A".to_owned() }];
    assert_eq!(run(&backend, &["microphone", "driver"]).await, 0);

    let output = backend.harness.output();
    assert!(output.contains("iPhone A (ios-simulator:A)"));
    assert!(output.contains("trail devices restart <device>"));
}

#[tokio::test]
async fn a_simulator_without_sound_says_to_restart_it() {
    let mut backend = MicrophoneBackend::new();
    backend.read = Some(unsupported("ios-simulator:A", "restartRequired"));
    assert_eq!(run(&backend, &["microphone", "get"]).await, 0);

    assert!(backend.harness.output().contains("trail devices restart ios-simulator:A"));
}

#[tokio::test]
async fn driver_install_and_remove_pass_restart_simulators_off_by_default() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "driver", "install", "--json"]).await, 0);
    assert_eq!(run(&backend, &["microphone", "driver", "install", "--restart-simulators", "--json"]).await, 0);
    let remove = ["microphone", "driver", "remove", "--confirm", "--restart-simulators", "--json"];
    assert_eq!(run(&backend, &remove).await, 0);

    assert_eq!(
        backend.driver_actions(),
        [MicrophoneDriverAction::Install, MicrophoneDriverAction::Install, MicrophoneDriverAction::Remove]
    );
    assert_eq!(*locked(&backend.driver_restarts), [false, true, true]);
}

#[tokio::test]
async fn driver_status_emits_the_stable_envelope() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "driver", "status", "--json"]).await, 0);

    let (command, data) = envelope(&backend);
    assert_eq!(command, "microphone.driver.status");
    assert_eq!(data, serde_json::to_value(driver_state(MicrophoneDriverStatus::Missing)).unwrap());
}

#[tokio::test]
async fn driver_install_runs_the_install_action() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "driver", "install", "--json"]).await, 0);

    assert_eq!(backend.driver_actions(), [MicrophoneDriverAction::Install]);
    let (command, data) = envelope(&backend);
    assert_eq!(command, "microphone.driver.install");
    assert_eq!(data, serde_json::to_value(driver_state(MicrophoneDriverStatus::Installed)).unwrap());
}

#[tokio::test]
async fn driver_remove_stops_without_confirm_and_removes_with_it() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "driver", "remove"]).await, 1);
    assert_eq!(backend.driver_actions(), []);
    locked(&backend.harness.stdout).clear();

    assert_eq!(run(&backend, &["microphone", "driver", "remove", "--confirm", "--json"]).await, 0);
    assert_eq!(backend.driver_actions(), [MicrophoneDriverAction::Remove]);
    assert_eq!(envelope(&backend).0, "microphone.driver.remove");
}

#[tokio::test]
async fn get_reads_the_default_device_and_includes_recent_activity() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "get"]).await, 0);

    let text = backend.harness.output();
    assert!(text.contains("Microphone for ios:default"));
    assert!(text.contains("speech finished (2.0 s) \"hello\""));
    assert_eq!(backend.selections(), []);
}

#[tokio::test]
async fn turning_off_simulation_leaves_no_audio_waiting_for_a_recording() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["microphone", "set", "off"]).await, 0);

    let text = backend.harness.output();
    assert!(text.contains("Source: off"));
    assert!(!text.contains("Waiting for the app to record"));
}

#[tokio::test]
async fn observe_reports_the_current_source_from_the_selected_device() {
    let backend = MicrophoneBackend::new();
    assert_eq!(run(&backend, &["observe", "microphone", "--device", "ios:one", "--once"]).await, 0);

    assert_eq!(
        backend.harness.output(),
        "microphone rev=2 device=ios:one source=file injecting=false pending=false permission=notDetermined\n"
    );
}

#[tokio::test]
async fn saving_a_multiline_speech_preset_keeps_its_voice_and_does_not_start_playback() {
    let backend = MicrophoneBackend::new();
    let text = "Hello\nTrail";
    let arguments = [
        "microphone",
        "presets",
        "save",
        "speech",
        "--app",
        "com.example.app",
        "--name",
        "Greeting",
        "--text",
        text,
        "--language",
        "en-US",
        "--voice",
        "Example",
        "--json",
    ];
    assert_eq!(run(&backend, &arguments).await, 0);

    let preset = MicrophonePreset {
        id: String::new(),
        name: "Greeting".to_owned(),
        selection: MicrophoneSelection {
            source: "speech".to_owned(),
            application_id: Some("com.example.app".to_owned()),
            text: Some(text.to_owned()),
            voice: Some("Example".to_owned()),
            language: Some("en-US".to_owned()),
            ..MicrophoneSelection::default()
        },
        pinned: true,
        used_at: None,
    };
    let collection = MicrophonePresetCollection { application_id: "com.example.app".to_owned(), presets: vec![preset] };
    let (command, data) = envelope(&backend);
    assert_eq!(command, "microphone.presets.save");
    assert_eq!(data, serde_json::to_value(collection).unwrap());
    assert_eq!(backend.selections(), []);
}

#[tokio::test]
async fn deleting_a_microphone_preset_without_confirmation_leaves_it_in_the_library() {
    let backend = MicrophoneBackend::new();
    let arguments = ["microphone", "presets", "delete", "one", "--app", "com.example.app", "--json"];
    assert_eq!(run(&backend, &arguments).await, 1);

    assert!(backend.harness.errors().contains("confirmation_required"));
    assert!(locked(&backend.deletions).is_empty());
}

#[tokio::test]
async fn a_confirmed_deletion_passes_both_the_app_and_preset_identifier() {
    let backend = MicrophoneBackend::new();
    let arguments = ["microphone", "presets", "delete", "one", "--app", "com.example.app", "--confirm"];
    assert_eq!(run(&backend, &arguments).await, 0);

    assert_eq!(backend.harness.output(), "No microphone presets saved for com.example.app.\n");
    assert_eq!(*locked(&backend.deletions), ["com.example.app/one"]);
}
