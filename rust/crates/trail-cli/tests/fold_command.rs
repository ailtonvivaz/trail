//! `trail fold`.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    DeviceDescriptor, DeviceEnvironment, DeviceFoldChangeResult, DeviceFoldResult, DeviceFoldState, DeviceFoldTarget,
    DeviceList, DeviceObservedState, DevicePhysicalOrientation, DevicePlatform, DevicePose, DevicePosture,
    ResponseMetadata, SessionReadiness, TrailProtocolVersion,
};

const DEVICE: &str = "ios-simulator:DUO";

struct Fake {
    harness: Harness,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new().with_variable("TRAIL_DEVICE", DEVICE) }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-fold".to_owned() }
}

fn folded() -> DeviceFoldState {
    DeviceFoldState {
        posture: DevicePosture::Folded,
        hinge_angle_degrees: Some(0.0),
        display_identifier: 1,
        panel_count: 2,
        orientation: None,
        pose: Some(DevicePose::Closed),
        supported_poses: DevicePose::ALL.to_vec(),
    }
}

fn unfolded() -> DeviceFoldState {
    DeviceFoldState {
        posture: DevicePosture::Unfolded,
        hinge_angle_degrees: Some(110.0),
        display_identifier: 3,
        panel_count: 2,
        orientation: Some(DevicePhysicalOrientation::LandscapeLeft),
        pose: Some(DevicePose::Laptop),
        supported_poses: DevicePose::ALL.to_vec(),
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn devices(&self) -> TrailClientResult<DeviceList> {
        Ok(DeviceList {
            devices: vec![DeviceDescriptor {
                device_id: DEVICE.to_owned(),
                reference: DEVICE.to_owned(),
                platform: DevicePlatform::Ios,
                environment: DeviceEnvironment::Simulator,
                name: "iPhone Duo".to_owned(),
                runtime: "iOS 27.2".to_owned(),
                hardware_model: None,
                model_name: None,
                manufacturer: None,
                observed_state: DeviceObservedState::Started,
                boot_identity: Some("boot-duo".to_owned()),
                session_readiness: SessionReadiness::Ready,
                diagnostic: None,
                screen_reader: None,
                physical_connection: None,
                observed_monotonic_nanoseconds: 1,
                holder: None,
                presence: None,
                is_known: false,
                last_seen_milliseconds: None,
                last_transport: None,
                display_state: None,
                usage: None,
            }],
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
            metadata: metadata(),
        })
    }

    async fn device_fold(&self, device_id: &str) -> TrailClientResult<DeviceFoldResult> {
        self.harness.record(format!("status:{device_id}"));
        Ok(DeviceFoldResult {
            device_id: device_id.to_owned(),
            session_id: "session-fold".to_owned(),
            generation: 1,
            state: folded(),
            metadata: metadata(),
        })
    }

    async fn change_device_fold(
        &self,
        device_id: &str,
        target: DeviceFoldTarget,
        orientation: Option<trail_api::DevicePhysicalOrientation>,
        sweep_milliseconds: Option<i64>,
    ) -> TrailClientResult<DeviceFoldChangeResult> {
        let held = orientation.map_or_else(|| "nil".to_owned(), |value| format!("{value:?}"));
        let sweep = sweep_milliseconds.map_or_else(|| "nil".to_owned(), |value| value.to_string());
        self.harness.record(format!("set:{device_id}:{target:?}:held={held}:{sweep}"));
        Ok(DeviceFoldChangeResult {
            device_id: device_id.to_owned(),
            session_id: "session-fold".to_owned(),
            generation: 1,
            sequence: 1,
            before: folded(),
            after: unfolded(),
            duration_milliseconds: 1_500,
            metadata: metadata(),
        })
    }
}

fn set(target: &str, held: &str, sweep: &str) -> String {
    format!("set:{DEVICE}:{target}:held={held}:{sweep}")
}

#[tokio::test]
async fn fold_defaults_to_status_and_set_takes_a_posture_or_an_angle_with_a_sweep() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["fold"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(run(&fake, &["fold", "set", "unfolded"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(run(&fake, &["fold", "set", "--angle", "95", "--sweep-ms", "0", "--json"]).await, 0);
    assert_eq!(
        fake.harness.calls(),
        [format!("status:{DEVICE}"), set("Posture(Unfolded)", "nil", "nil"), set("Angle(95.0)", "nil", "0"),]
    );
    let output = fake.harness.output();
    for expected in ["Posture: folded", "Hinge: 0.0°", "After:\nPosture: unfolded", "\"command\":\"fold.set\""] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}

#[tokio::test]
async fn set_refuses_an_ambiguous_target_before_reaching_the_device() {
    let fake = Fake::new();
    assert_ne!(run(&fake, &["fold", "set", "folded", "--angle", "10", "--json"]).await, 0);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
    assert!(fake.harness.output().contains("invalid_argument"));
}

#[tokio::test]
async fn set_takes_a_named_pose_and_an_orientation_and_status_shows_both() {
    let fake = Fake::new();
    let laptop = ["fold", "set", "--pose", "laptop", "--sweep-ms", "400"];
    assert_eq!(run(&fake, &laptop).await, 0, "{}", fake.harness.errors());
    let open = ["fold", "set", "--pose", "open", "--orientation", "landscapeLeft", "--json"];
    assert_eq!(run(&fake, &open).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [set("Pose(Laptop)", "nil", "400"), set("Pose(Open)", "LandscapeLeft", "nil")]);
    let output = fake.harness.output();
    for expected in [
        "Pose laptop for ios-simulator:DUO",
        "After:\nPosture: unfolded\nHinge: 110.0°\nOrientation: landscapeLeft\nPose: laptop",
        "Before:\nPosture: folded\nHinge: 0.0°\nOrientation: unknown\nPose: closed",
        "\"command\":\"fold.set\"",
    ] {
        assert!(output.contains(expected), "{expected}: {output}");
    }
}

#[tokio::test]
async fn set_holds_a_posture_or_an_angle_in_an_orientation_too() {
    let fake = Fake::new();
    let arguments = ["fold", "set", "unfolded", "--orientation", "portraitUpsideDown"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), [set("Posture(Unfolded)", "PortraitUpsideDown", "nil")]);
}

#[tokio::test]
async fn set_refuses_a_pose_with_a_posture_or_an_angle_before_reaching_the_device() {
    for arguments in [
        &["fold", "set", "unfolded", "--pose", "open", "--json"][..],
        &["fold", "set", "--pose", "book", "--angle", "120", "--json"],
        &["fold", "set", "--orientation", "portrait", "--json"],
    ] {
        let fake = Fake::new();
        assert_ne!(run(&fake, arguments).await, 0, "{arguments:?}");
        assert_eq!(fake.harness.calls(), Vec::<String>::new(), "{arguments:?}");
        assert!(fake.harness.output().contains("invalid_argument"), "{arguments:?}");
    }
}

#[tokio::test]
async fn set_refuses_an_unknown_pose_or_orientation_before_reaching_the_device() {
    for arguments in [
        &["fold", "set", "--pose", "openWide", "--json"][..],
        &["fold", "set", "--pose", "open", "--orientation", "faceUp", "--json"],
        &["fold", "pose", "open", "--json"],
    ] {
        let fake = Fake::new();
        assert_ne!(run(&fake, arguments).await, 0, "{arguments:?}");
        assert_eq!(fake.harness.calls(), Vec::<String>::new(), "{arguments:?}");
    }
}
