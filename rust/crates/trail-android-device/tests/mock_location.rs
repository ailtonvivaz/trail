//! Simulated location through the shell, over a fake shell.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_android_device::{
    AndroidLocationShell, AndroidMockLocation, AndroidMockLocationFeeder, AndroidMockLocationRestore,
};
use trail_base::{ContinuousRuntimeClock, TrailError, TrailErrorCode};

#[test]
fn app_op_modes_are_read_from_appops() {
    let parse = AndroidMockLocation::parse_app_op_mode;
    assert_eq!(parse("MOCK_LOCATION: allow; time=+1m2s ago").as_deref(), Some("allow"));
    assert_eq!(parse("No operations.").as_deref(), Some("default"));
    assert_eq!(parse("Error: nothing useful"), None);
}

#[test]
fn the_enable_script_sets_the_app_op_before_the_providers() {
    let script = AndroidMockLocation::enable_script(-23.5505, -46.6333);
    let app_op = script.find("appops set com.android.shell android:mock_location allow").expect("app op");
    assert!(app_op < script.find("add-test-provider").expect("add"));
}

#[test]
fn coordinates_use_a_dot_decimal() {
    assert_eq!(AndroidMockLocation::coordinate(-23.5505), "-23.5505000");
    assert!(AndroidMockLocation::feed_script(-23.5505, -46.6333).contains("-23.5505000,-46.6333000"));
}

#[test]
fn the_enable_receipts_are_read_from_the_markers() {
    let result = AndroidMockLocation::parse_enable(
        "@@trail-rc-add-gps=0\n@@trail-rc-set-gps=0\n@@trail-rc-add-network=0\n@@trail-rc-set-network=0\n\
         @@trail-rc-add-fused=1\n@@trail-rc-set-fused=1\n@@trail-appop\nMOCK_LOCATION: allow; time=+3s ago",
    );
    assert_eq!(result.added_providers, ["gps", "network"]);
    assert_eq!(result.fed_providers, ["gps", "network"]);
    assert_eq!(result.app_op_mode.as_deref(), Some("allow"));
}

#[test]
fn the_restore_script_removes_the_providers_trail_added_and_sets_the_mode_back() {
    let restore =
        AndroidMockLocationRestore { app_op_mode: "default".into(), providers: vec!["gps".into(), "fused".into()] };
    let script = AndroidMockLocation::restore_script(&restore);
    assert!(script.contains("remove-test-provider gps"));
    assert!(script.contains("remove-test-provider fused"));
    assert!(!script.contains("remove-test-provider network"));
    assert!(script.contains("appops set com.android.shell android:mock_location default"));
}

#[test]
fn a_restore_round_trips_through_json_with_its_keys() {
    let restore =
        AndroidMockLocationRestore { app_op_mode: "ignore".into(), providers: vec!["gps".into(), "network".into()] };
    let json = serde_json::to_value(&restore).unwrap();
    assert_eq!(json, serde_json::json!({"appOpMode": "ignore", "providers": ["gps", "network"]}));
    assert_eq!(serde_json::from_value::<AndroidMockLocationRestore>(json).unwrap(), restore);
}

/// A shell that keeps every script and answers `reply`.
fn shell(scripts: &Arc<Mutex<Vec<String>>>, reply: Result<&'static str, ()>) -> AndroidLocationShell {
    let scripts = Arc::clone(scripts);
    Arc::new(move |script| {
        scripts.lock().unwrap().push(script);
        Box::pin(async move {
            reply.map(str::to_owned).map_err(|()| TrailError::new(TrailErrorCode::HostTransportUnavailable, "shell"))
        })
    })
}

fn feeder(shell: AndroidLocationShell) -> AndroidMockLocationFeeder {
    AndroidMockLocationFeeder::with_timing(shell, 1_000_000, ContinuousRuntimeClock::shared())
}

async fn wait_until(condition: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(20), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    })
    .await
    .expect("condition not reached");
}

#[tokio::test]
async fn the_feeder_feeds_again_until_stopped() {
    let scripts = Arc::default();
    let feeder = feeder(shell(&scripts, Ok("@@trail-rc-set-gps=0")));
    feeder.start(1.0, 2.0);
    wait_until(|| scripts.lock().unwrap().len() >= 2).await;
    feeder.stop().await;
    let at_stop = scripts.lock().unwrap().len();
    tokio::time::sleep(Duration::from_millis(20)).await;
    assert_eq!(scripts.lock().unwrap().len(), at_stop);
}

#[tokio::test]
async fn the_feeder_uses_the_latest_coordinates() {
    let scripts: Arc<Mutex<Vec<String>>> = Arc::default();
    let feeder = feeder(shell(&scripts, Ok("@@trail-rc-set-gps=0")));
    feeder.start(1.0, 2.0);
    feeder.update(10.0, 20.0);
    wait_until(|| scripts.lock().unwrap().last().is_some_and(|s| s.contains("10.0000000,20.0000000"))).await;
    feeder.stop().await;
}

#[tokio::test]
async fn the_feeder_stops_after_three_failures() {
    for reply in [Ok("@@trail-rc-set-gps=1\n@@trail-rc-set-network=0"), Err(())] {
        let scripts = Arc::default();
        let feeder = feeder(shell(&scripts, reply));
        feeder.start(1.0, 2.0);
        wait_until(|| !feeder.is_running()).await;
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(scripts.lock().unwrap().len(), 3);
        feeder.stop().await;
    }
}
