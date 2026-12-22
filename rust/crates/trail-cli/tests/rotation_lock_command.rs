//! `trail rotation`.

#[macro_use]
mod support;

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{DeviceRotationLockResult, DeviceRotationLockState, ResponseMetadata, TrailProtocolVersion};

const DEVICE: &str = "android-device:TESTSERIAL01";

struct Fake {
    harness: Harness,
    unavailable: bool,
}

impl Fake {
    fn new(unavailable: bool) -> Self {
        Self { harness: Harness::new().with_variable("TRAIL_DEVICE", DEVICE), unavailable }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn result(state: DeviceRotationLockState) -> DeviceRotationLockResult {
    DeviceRotationLockResult {
        device_id: DEVICE.to_owned(),
        session_id: "session-rotation".to_owned(),
        generation: 1,
        state,
        metadata: ResponseMetadata {
            protocol_version: TrailProtocolVersion::CURRENT,
            correlation_id: "corr-rotation".to_owned(),
        },
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn device_rotation_lock(&self, device_id: &str) -> TrailClientResult<DeviceRotationLockResult> {
        self.harness.record(format!("read {device_id}"));
        if self.unavailable {
            return Err(TrailClientError::new(TrailClientErrorCode::CapabilityUnavailable, "No rotation lock."));
        }
        Ok(result(DeviceRotationLockState { automatic: false, changed_by_trail: true, locked_turns: Some(1) }))
    }

    async fn set_device_rotation_lock(
        &self,
        device_id: &str,
        automatic: bool,
    ) -> TrailClientResult<DeviceRotationLockResult> {
        self.harness.record(format!("set {device_id} {automatic}"));
        Ok(result(DeviceRotationLockState {
            automatic,
            changed_by_trail: !automatic,
            locked_turns: (!automatic).then_some(0),
        }))
    }
}

#[tokio::test]
async fn rotation_defaults_to_status_and_says_who_holds_the_lock() {
    let fake = Fake::new(false);
    assert_eq!(run(&fake, &["rotation"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(
        fake.harness.output(),
        format!(
            "Rotation of {DEVICE}\nAuto-rotate: off, held at 1 quarter turn; locked by Trail, restored when the \
             Session ends or with `trail rotation auto`\n"
        )
    );
    assert_eq!(fake.harness.calls(), [format!("read {DEVICE}")]);
}

#[tokio::test]
async fn status_in_json_carries_the_lock() {
    let fake = Fake::new(false);
    assert_eq!(run(&fake, &["rotation", "status", "--json"]).await, 0);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("rotation.status"));
    assert_eq!(envelope["data"]["state"], json!({"automatic": false, "changedByTrail": true, "lockedTurns": 1}));
}

#[tokio::test]
async fn lock_and_auto_set_the_setting() {
    let fake = Fake::new(false);
    assert_eq!(run(&fake, &["rotation", "lock"]).await, 0, "{}", fake.harness.errors());
    assert!(fake.harness.output().contains(&format!("Auto-rotate off for {DEVICE}")), "{}", fake.harness.output());
    assert_eq!(run(&fake, &["rotation", "auto", "--json"]).await, 0);
    assert!(fake.harness.output().contains("\"command\":\"rotation.auto\""), "{}", fake.harness.output());
    assert_eq!(fake.harness.calls(), [format!("set {DEVICE} false"), format!("set {DEVICE} true")]);
}

#[tokio::test]
async fn a_device_with_no_rotation_lock_fails_with_the_daemon_capability_error() {
    let fake = Fake::new(true);
    assert_ne!(run(&fake, &["rotation", "status", "--json"]).await, 0);
    assert_eq!(fake.harness.json()["error"]["code"], json!("capability_unavailable"));
}
