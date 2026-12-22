//! The microphone topics.

use trail_base::TrailErrorCode;
use trail_tools::MicrophoneSelection;

use crate::support::Daemon;

#[tokio::test(start_paused = true)]
async fn the_presets_topic_sends_the_library_and_each_write() {
    let daemon = Daemon::new();
    let key = daemon.global_with("microphonePresets", &[("applicationId", "com.example.app")]);
    let mut presets = daemon.subscribe(key).await.unwrap();
    assert_eq!(presets.next().await["presets"], serde_json::json!([]));

    let mut selection = MicrophoneSelection::of("speech", Some("com.example.app"));
    selection.text = Some("Hello".to_owned());
    daemon.application.save_microphone_preset("", "Greeting", selection, true).unwrap();
    assert_eq!(presets.next().await["presets"][0]["name"], "Greeting");
}

#[tokio::test(start_paused = true)]
async fn a_host_without_a_microphone_provider_reads_as_unavailable() {
    let daemon = Daemon::new();
    let mut level = daemon.subscribe(daemon.global("microphoneInputLevel")).await.unwrap();
    assert_eq!(level.next().await["unavailableReason"], "unavailable");

    let mut microphone = daemon.subscribe(daemon.of_device("microphone")).await.unwrap();
    assert_eq!(microphone.next().await["supportedSources"], serde_json::json!([]));
}

#[tokio::test]
async fn each_microphone_topic_refuses_the_parameters_it_does_not_take() {
    let daemon = Daemon::new();
    for (key, expected) in [
        (daemon.global("microphonePresets"), "applicationId"),
        (daemon.global_with("microphoneInputLevel", &[("runId", "1")]), "input"),
        (daemon.global_with("microphoneDriver", &[("runId", "1")]), "params.runId"),
        (daemon.of_device_with("microphone", &[("runId", "1")]), "params.runId"),
    ] {
        let topic = key.topic.clone();
        let (code, _, field) = daemon.refusal(key).await;
        assert_eq!(code, TrailErrorCode::InvalidArgument, "{topic}");
        assert_eq!(field.as_deref(), Some(expected), "{topic}");
    }
}
