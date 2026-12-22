use std::sync::Arc;

use time::OffsetDateTime;
use trail_android::adb::AdbServerError;
use trail_device::{DeviceRestoreKey, DeviceRestoreLifetime, DeviceRestoreProcess, DeviceRestoring};

use super::*;
use crate::test_support::*;
use crate::{AndroidDeviceSessionConnection, AndroidDeviceShellRunning};

struct MockState {
    app_op: String,
    refuse_gps: bool,
    /// The enable script succeeds on every provider but the app op stays as it was (silent OEM
    /// refusal).
    ignores_app_op_set: bool,
}

/// An adb shell that answers the mock location scripts as a phone does: the app op mode is state,
/// `add-test-provider` can be refused, and the restore script puts the mode back.
struct FakeMockLocationShell(std::sync::Mutex<MockState>);

impl FakeMockLocationShell {
    fn new(app_op: &str) -> Arc<Self> {
        Arc::new(Self(std::sync::Mutex::new(MockState {
            app_op: app_op.to_owned(),
            refuse_gps: false,
            ignores_app_op_set: false,
        })))
    }

    fn app_op(&self) -> String {
        lock(&self.0).app_op.clone()
    }

    fn set_refuse_gps(&self) {
        lock(&self.0).refuse_gps = true;
    }

    fn set_ignores_app_op_set(&self) {
        lock(&self.0).ignores_app_op_set = true;
    }
}

#[async_trait]
impl AndroidDeviceShellRunning for FakeMockLocationShell {
    async fn run(
        &self,
        _adb_serial: &str,
        command: &str,
        _timeout: std::time::Duration,
    ) -> Result<String, AdbServerError> {
        let mut state = lock(&self.0);
        let mut lines = Vec::new();
        for line in command.lines() {
            if line.starts_with("appops set com.android.shell android:mock_location ") {
                let mode = line.rsplit(' ').next().unwrap_or_default().to_owned();
                if !state.ignores_app_op_set || mode == "default" {
                    state.app_op = mode;
                }
            } else if line.starts_with("cmd location providers add-test-provider gps") && state.refuse_gps {
                lines.push("@@trail-rc-add-gps=1".to_owned());
            } else if let Some(start) = line.find("@@trail-rc-") {
                // `...; echo @@trail-rc-add-gps=$?` or `...set-gps=$?`: the command succeeded.
                let marker = line[start..].replace("$?", "0");
                if !(state.refuse_gps && marker.ends_with("-gps=0")) {
                    lines.push(marker);
                }
            } else if line == "echo @@trail-appop" {
                lines.push("@@trail-appop".to_owned());
            } else if line == AndroidMockLocation::READ_APP_OP_SCRIPT {
                lines.push(match state.app_op.as_str() {
                    "default" => "No operations.".to_owned(),
                    mode => format!("MOCK_LOCATION: {mode}; time=+1s ago"),
                });
            }
        }
        Ok(lines.join("\n"))
    }
}

async fn connected(
    shell: &Arc<FakeMockLocationShell>,
) -> (Arc<AndroidDeviceSessionConnection>, Arc<FakeRunner>) {
    let connection = make_connection_with(&DeviceShell::new(), |parts| parts.shell_runner = shell.clone());
    let runner = FakeRunner::new();
    connection.activate_runner(runner.clone()).await;
    (connection, runner)
}

fn entry(key: DeviceRestoreKey, original: Vec<u8>) -> DeviceRestoreEntry {
    DeviceRestoreEntry {
        key,
        original,
        lifetime: DeviceRestoreLifetime::Session,
        owner: DeviceRestoreProcess::owner().to_owned(),
        session_id: "s".to_owned(),
        recorded_at: OffsetDateTime::UNIX_EPOCH,
    }
}

fn location_entry(restore: &AndroidMockLocationRestore) -> DeviceRestoreEntry {
    entry(DeviceRestoreKey::LOCATION_SIMULATION, serde_json::to_vec(restore).expect("encodable"))
}

fn feeder(connection: &AndroidDeviceSessionConnection) -> Arc<AndroidMockLocationFeeder> {
    connection.active_mock_location().expect("a simulation").feeder
}

fn has_detail(error: &TrailError, key: &str, value: &str) -> bool {
    error.details.iter().any(|detail| detail.key == key && detail.value == value)
}

#[tokio::test]
async fn set_and_move_put_the_fused_provider_on_the_same_place_through_the_runner() {
    let (connection, runner) = connected(&FakeMockLocationShell::new("default")).await;
    connection.mock_location_original().await.expect("read");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    connection.simulate_location(-22.9, -43.2).await.expect("moved");
    assert_eq!(runner.fused_mock_calls(), ["set -23.5,-46.6", "set -22.9,-43.2"]);
    connection.shutdown().await;
}

#[tokio::test]
async fn clear_takes_the_fused_provider_out_of_mock_mode_as_well_as_the_test_providers() {
    let shell = FakeMockLocationShell::new("default");
    let (connection, runner) = connected(&shell).await;
    connection.mock_location_original().await.expect("read");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    connection.clear_simulated_location().await.expect("cleared");
    assert_eq!(runner.fused_mock_calls().last().map(String::as_str), Some("clear"));
    assert_eq!(shell.app_op(), "default");
    connection.shutdown().await;
}

#[tokio::test]
async fn the_end_of_session_restore_takes_the_fused_provider_out_of_mock_mode() {
    let (connection, runner) = connected(&FakeMockLocationShell::new("default")).await;
    let original = connection.mock_location_original().await.expect("read");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    connection.restore(&location_entry(&original)).await.expect("restored");
    assert_eq!(runner.fused_mock_calls().last().map(String::as_str), Some("clear"));
    connection.shutdown().await;
}

#[tokio::test]
async fn a_runner_that_cannot_mock_the_fused_provider_leaves_the_test_providers_simulating() {
    let shell = FakeMockLocationShell::new("default");
    let (connection, runner) = connected(&shell).await;
    runner.fail_fused_mock(TrailError::new(TrailErrorCode::RunnerUnavailable, "gone"));
    connection.mock_location_original().await.expect("read");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    assert!(feeder(&connection).is_running());
    assert_eq!(shell.app_op(), "allow");
    connection.clear_simulated_location().await.expect("cleared");
    assert_eq!(shell.app_op(), "default");
    connection.shutdown().await;
}

#[tokio::test]
async fn an_app_op_that_stays_off_after_the_enable_script_is_refused_as_mock_location_appop() {
    let shell = FakeMockLocationShell::new("default");
    shell.set_ignores_app_op_set();
    let (connection, _) = connected(&shell).await;
    connection.mock_location_original().await.expect("read");
    let error = connection.simulate_location(-23.5, -46.6).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(has_detail(&error, "gate", "mock_location_appop"));
    assert!(has_detail(&error, "reason", "blocked_by_oem"));
    assert!(connection.active_mock_location().is_none());
    connection.shutdown().await;
}

#[tokio::test]
async fn a_gps_provider_that_android_refuses_is_mock_location_provider() {
    let shell = FakeMockLocationShell::new("default");
    shell.set_refuse_gps();
    let (connection, _) = connected(&shell).await;
    connection.mock_location_original().await.expect("read");
    let error = connection.simulate_location(-23.5, -46.6).await.unwrap_err();
    assert!(has_detail(&error, "gate", "mock_location_provider"));
    assert!(connection.active_mock_location().is_none());
    connection.shutdown().await;
}

#[tokio::test]
async fn clear_stops_the_feeder_and_puts_the_original_app_op_mode_back() {
    let shell = FakeMockLocationShell::new("ignore");
    let (connection, _) = connected(&shell).await;
    let original = connection.mock_location_original().await.expect("read");
    assert_eq!(original.app_op_mode, "ignore");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    assert_eq!(shell.app_op(), "allow");
    assert!(feeder(&connection).is_running());
    // A second call only moves the feeder: the original stays the first one.
    connection.simulate_location(-22.9, -43.2).await.expect("moved");
    assert_eq!(connection.mock_location_original().await.expect("kept").app_op_mode, "ignore");
    connection.clear_simulated_location().await.expect("cleared");
    assert_eq!(shell.app_op(), "ignore");
    assert!(connection.active_mock_location().is_none());
    connection.shutdown().await;
}

#[tokio::test]
async fn a_new_place_feeds_again_after_the_feeder_gave_up() {
    let (connection, _) = connected(&FakeMockLocationShell::new("ignore")).await;
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    let feeder = feeder(&connection);
    // The state after three failed feeds: the loop ended, the simulation is still recorded.
    feeder.stop().await;
    assert!(!feeder.is_running());
    connection.simulate_location(-22.9, -43.2).await.expect("moved");
    assert!(feeder.is_running());
    connection.shutdown().await;
}

#[tokio::test]
async fn a_ledger_entry_stops_the_feeder_and_restores_whatever_session_wrote_it() {
    let shell = FakeMockLocationShell::new("default");
    let (connection, _) = connected(&shell).await;
    let original = connection.mock_location_original().await.expect("read");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    let feeder = feeder(&connection);
    connection.restore(&location_entry(&original)).await.expect("restored");
    assert!(!feeder.is_running());
    assert_eq!(shell.app_op(), "default");
    assert!(connection.active_mock_location().is_none());

    let other = entry(DeviceRestoreKey::new("ios.unknown"), Vec::new());
    assert!(connection.restore(&other).await.is_err());
    connection.shutdown().await;
}

#[tokio::test]
async fn a_restore_that_leaves_another_mode_is_an_error_so_the_entry_stays() {
    let shell = FakeMockLocationShell::new("default");
    shell.set_ignores_app_op_set();
    let (connection, _) = connected(&shell).await;
    let restore = AndroidMockLocationRestore { app_op_mode: "ignore".to_owned(), providers: vec!["gps".to_owned()] };
    assert!(connection.restore(&location_entry(&restore)).await.is_err());
    connection.shutdown().await;
}

#[tokio::test]
async fn shutdown_ends_the_feeder() {
    let (connection, _) = connected(&FakeMockLocationShell::new("default")).await;
    connection.mock_location_original().await.expect("read");
    connection.simulate_location(-23.5, -46.6).await.expect("simulated");
    let feeder = feeder(&connection);
    assert!(feeder.is_running());
    connection.shutdown().await;
    assert!(!feeder.is_running());
}
