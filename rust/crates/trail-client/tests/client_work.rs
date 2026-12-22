//! Work the client composes for every surface: progress, body decoding, relaunch and install.

use std::future::pending;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::{StreamExt as _, stream};
use serde_json::{Value, json};
use trail_api::{NetworkTrafficStateResponse, ProtocolVersion};
use trail_base::SharedClock;
use trail_base::testing::FakeRuntimeClock;
use trail_client::{
    ApplicationInstallLaunch, NetworkBodyDecoder, NetworkTrafficRelaunch, TrailClientError,
    TrailClientErrorCode as Code, TrailProgress, TrailProgressReporter, TrailProgressUpdate,
};
use trail_client_models::ApplicationOperationReceipt;

// Progress. The reporter follows tokio's clock, paused here.

fn recorder(heartbeat: Duration) -> (TrailProgressReporter, Arc<Mutex<Vec<TrailProgressUpdate>>>) {
    let updates = Arc::new(Mutex::new(Vec::new()));
    let recorded = updates.clone();
    let reporter = TrailProgressReporter::new(heartbeat, move |update| {
        recorded.lock().unwrap().push(update);
        async {}
    });
    (reporter, updates)
}

fn stages_of(updates: &Mutex<Vec<TrailProgressUpdate>>) -> Vec<String> {
    updates.lock().unwrap().iter().map(|update| update.stage.clone()).collect()
}

#[tokio::test(start_paused = true)]
async fn without_a_reporter_a_stage_only_runs_its_operation() {
    assert!(TrailProgress::reporter().is_none());
    assert_eq!(TrailProgress::stage("Anything", None, async { 42 }).await, 42);
}

#[tokio::test(start_paused = true)]
async fn nested_stages_report_in_order_and_progress_only_grows() {
    let (reporter, updates) = recorder(Duration::from_secs(3600));
    TrailProgress::reporting(reporter, "Calling the tool", async {
        TrailProgress::stage("Starting the device", None, async {
            TrailProgress::note("The device is booting").await;
            TrailProgress::note("The device is booting").await;
            TrailProgress::note("The device is ready").await;
        })
        .await;
        TrailProgress::stage("Waiting for the screen to settle", Some(60.0), async {}).await;
    })
    .await;

    assert_eq!(
        stages_of(&updates),
        [
            "Calling the tool",
            "Starting the device",
            "The device is booting",
            "The device is ready",
            "Calling the tool",
            "Waiting for the screen to settle",
            "Calling the tool",
        ]
    );
    let updates = updates.lock().unwrap();
    assert!(updates.windows(2).all(|pair| pair[0].elapsed_seconds < pair[1].elapsed_seconds));
    let wait = updates.iter().find(|update| update.stage.starts_with("Waiting")).unwrap();
    let total = wait.total_seconds.unwrap();
    assert!((60.0..=wait.elapsed_seconds + 60.0).contains(&total));
    assert_eq!(updates.iter().filter(|update| update.total_seconds.is_some()).count(), 1);
}

#[tokio::test(start_paused = true)]
async fn a_heartbeat_repeats_the_current_stage_and_stops_after() {
    let (reporter, updates) = recorder(Duration::from_millis(20));
    TrailProgress::reporting(reporter, "Installing the app", async {
        while updates.lock().unwrap().len() < 3 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
    let finished = updates.lock().unwrap().len();
    tokio::time::sleep(Duration::from_millis(80)).await;

    assert_eq!(updates.lock().unwrap().len(), finished);
    assert!(stages_of(&updates).iter().all(|stage| stage == "Installing the app"));
}

#[tokio::test(start_paused = true)]
async fn a_stage_that_fails_still_ends() {
    let (reporter, updates) = recorder(Duration::from_secs(3600));
    TrailProgress::reporting(reporter, "Outer", async {
        let failed: Result<(), ()> = TrailProgress::stage("Inner", None, async { Err(()) }).await;
        assert!(failed.is_err());
        TrailProgress::note("Outer again").await;
    })
    .await;
    assert_eq!(stages_of(&updates), ["Outer", "Inner", "Outer", "Outer again"]);
}

// Body decoding.

const PLAIN: &[u8] = b"hello trail";
/// gzip (mtime 0) and zlib encodings of `PLAIN`.
const GZIP: &str = "H4sIAAAAAAAC/8tIzcnJVygpSszMAQBJhVWFCwAAAA==";
const ZLIB: &str = "eJzLSM3JyVcoKUrMzAEAGdcEUQ==";

fn bytes(base64: &str) -> Vec<u8> {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD.decode(base64).unwrap()
}

#[test]
fn a_body_without_content_encoding_is_left_untouched() {
    let decoded = NetworkBodyDecoder::decode(PLAIN, None);
    assert_eq!(decoded.data, PLAIN);
    assert!(decoded.decoded_encodings.is_empty() && decoded.undecoded_encoding.is_none());
    assert_eq!(NetworkBodyDecoder::decode(PLAIN, Some("identity")).data, PLAIN);
}

#[test]
fn gzip_is_decoded_and_reported() {
    let decoded = NetworkBodyDecoder::decode(&bytes(GZIP), Some("gzip"));
    assert_eq!(decoded.data, PLAIN);
    assert_eq!(decoded.decoded_encodings, ["gzip"]);
    assert!(!decoded.incomplete);
}

#[test]
fn deflate_accepts_the_zlib_wrapper_and_raw_deflate() {
    let zlib = bytes(ZLIB);
    assert_eq!(NetworkBodyDecoder::decode(&zlib, Some("deflate")).data, PLAIN);
    assert_eq!(NetworkBodyDecoder::decode(&zlib[2..zlib.len() - 4], Some("deflate")).data, PLAIN);
}

#[test]
fn a_truncated_gzip_stream_says_incomplete() {
    let gzip = bytes(GZIP);
    let decoded = NetworkBodyDecoder::decode(&gzip[..gzip.len() - 12], Some("gzip"));
    assert!(decoded.incomplete || decoded.undecoded_encoding.as_deref() == Some("gzip"));
}

#[test]
fn an_encoding_without_a_decoder_is_named_and_the_bytes_stay() {
    let decoded = NetworkBodyDecoder::decode(PLAIN, Some("zstd"));
    assert_eq!(decoded.data, PLAIN);
    assert_eq!(decoded.undecoded_encoding.as_deref(), Some("zstd"));
}

// Relaunch and attach.

fn metadata() -> Value {
    json!({ "protocolVersion": ProtocolVersion::CURRENT, "correlationId": "corr" })
}

fn traffic(lifecycle: &str, verified: Option<bool>, application: &str) -> NetworkTrafficStateResponse {
    let mut state = json!({
        "deviceId": "ios:one",
        "lifecycle": lifecycle,
        "trafficId": "traffic-1",
        "applicationId": application,
        "openConnectionCount": 0,
        "metadata": metadata(),
    });
    if let Some(verified) = verified {
        state["verified"] = verified.into();
    }
    serde_json::from_value(state).unwrap()
}

fn state(lifecycle: &str) -> NetworkTrafficStateResponse {
    traffic(lifecycle, None, "app.one")
}

/// A relaunch whose observation says `readings` and then nothing more, or ends; `state` answers the
/// finite read. The deadline passes as soon as the wait parks on it.
async fn relaunch(
    readings: Vec<NetworkTrafficStateResponse>,
    ends: bool,
    last: Option<NetworkTrafficStateResponse>,
    relaunched: &Mutex<usize>,
) -> Result<NetworkTrafficStateResponse, TrailClientError> {
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let shared: SharedClock = clock.clone();
    let observed = stream::iter(readings.into_iter().map(Ok));
    let observed = if ends { observed.boxed() } else { observed.chain(stream::pending()).boxed() };
    let run = NetworkTrafficRelaunch::run(
        "app.one",
        async {
            *relaunched.lock().unwrap() += 1;
            Ok(())
        },
        observed,
        async move {
            match last {
                Some(state) => Ok(state),
                None => {
                    pending::<()>().await;
                    unreachable!()
                }
            }
        },
        NetworkTrafficRelaunch::DEFAULT_TIMEOUT,
        &shared,
    );
    let deadline = async {
        clock.wait_for_pending_sleeps(1).await;
        clock.advance_by(10_000_000_000);
        pending::<()>().await;
    };
    tokio::select! {
        biased;
        result = run => result,
        () = deadline => unreachable!(),
    }
}

#[tokio::test]
async fn a_relaunch_happens_once_and_returns_the_traffic_that_intercepts_unrefuted() {
    let relaunched = Mutex::new(0);
    let readings = vec![
        state("reattach-required"),
        traffic("intercepting", Some(false), "app.one"),
        traffic("intercepting", Some(true), "app.one"),
    ];
    let result = relaunch(readings, false, None, &relaunched).await.unwrap();
    assert_eq!(result.lifecycle.as_str(), "intercepting");
    assert_eq!(result.verified, Some(true));
    assert_eq!(*relaunched.lock().unwrap(), 1);
}

#[tokio::test]
async fn a_traffic_that_ends_while_the_app_relaunches_is_an_error() {
    let readings = vec![state("reattach-required"), state("off")];
    let error = relaunch(readings, false, Some(state("off")), &Mutex::new(0)).await.unwrap_err();
    assert_eq!(error.code, Code::CapabilityUnavailable);
}

#[tokio::test]
async fn a_traffic_that_moved_to_another_application_is_an_error() {
    let readings = vec![traffic("intercepting", None, "app.two")];
    let error = relaunch(readings, false, Some(state("off")), &Mutex::new(0)).await.unwrap_err();
    assert_eq!(error.code, Code::ApplicationContextChanged);
}

#[tokio::test]
async fn an_app_that_never_attaches_times_out_with_the_last_lifecycle() {
    let readings = vec![state("reattach-required")];
    let last = Some(state("reattach-required"));
    let error = relaunch(readings, false, last, &Mutex::new(0)).await.unwrap_err();
    assert_eq!(error.code, Code::Timeout);
    assert!(error.retryable);
    assert_eq!(error.detail_value("lifecycle"), Some("reattach-required"));
}

#[tokio::test]
async fn past_the_deadline_one_finite_read_that_finds_the_traffic_attached_is_the_answer() {
    let last = Some(traffic("intercepting", Some(true), "app.one"));
    let result = relaunch(Vec::new(), false, last, &Mutex::new(0)).await.unwrap();
    assert_eq!(result.lifecycle.as_str(), "intercepting");
}

#[tokio::test]
async fn an_observation_that_ends_without_attaching_is_decided_by_the_finite_read() {
    let last = Some(traffic("intercepting", Some(true), "app.one"));
    let result = relaunch(Vec::new(), true, last, &Mutex::new(0)).await.unwrap();
    assert_eq!(result.verified, Some(true));
}

// Install then launch.

fn receipt(operation: &str, application: Option<&str>) -> ApplicationOperationReceipt {
    let mut receipt = json!({
        "operation": operation,
        "deviceID": "ios:one",
        "sessionID": "session",
        "generation": 1,
        "sequence": 1,
        "metadata": metadata(),
    });
    if let Some(application) = application {
        receipt["applicationID"] = application.into();
    }
    serde_json::from_value(receipt).unwrap()
}

#[tokio::test]
async fn the_identifier_the_install_reported_is_launched_and_both_receipts_return() {
    let mut launched = Vec::new();
    let result = ApplicationInstallLaunch::perform(async { Ok(receipt("install", Some("com.example.app"))) }, |id| {
        launched.push(id.clone());
        async move { Ok(receipt("launch", Some(&id))) }
    })
    .await
    .unwrap();
    assert_eq!(launched, ["com.example.app"]);
    assert_eq!(result.install.operation.as_str(), "install");
    assert_eq!(result.launch.operation.as_str(), "launch");
}

#[tokio::test]
async fn a_failed_install_or_one_without_an_identifier_never_launches() {
    let failed = Err(TrailClientError::new(Code::DeviceNotReady, "no"));
    for install in [failed, Ok(receipt("install", None))] {
        let mut launched = 0;
        let result = ApplicationInstallLaunch::perform(async { install }, |id| {
            launched += 1;
            async move { Ok(receipt("launch", Some(&id))) }
        })
        .await;
        assert!(result.is_err());
        assert_eq!(launched, 0);
    }
}
