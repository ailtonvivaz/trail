//! The temporary target must stay explicit even if the environment has a default device.
use crate::support;
use async_trait::async_trait;
use support::{Harness, host_path, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::{TrailCallConfirmation, TrailClientResult};
use trail_client_models::{ResponseMetadata, TrailInstanceList, TrailProtocolVersion};

struct Fake {
    harness: Harness,
}
command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn open_instance(
        &self,
        build: &str,
        options: trail_client_models::TrailInstanceOptions,
    ) -> TrailClientResult<trail_client_models::TrailInstanceResult> {
        let trail_client_models::TrailInstanceOptions { loopback_port, device_sound, metro, foldable, offline } =
            options;
        self.harness.record(format!("open:{build}:{loopback_port:?}:{device_sound:?}:{metro}:{foldable}:{offline:?}"));
        Err(trail_client::TrailClientError::new(
            trail_client::TrailClientErrorCode::InvalidArgument,
            "Stopped before launch.",
        ))
    }

    async fn discard_instance(&self, device_id: &str) -> TrailClientResult<TrailInstanceList> {
        self.harness.record(format!("discard:{device_id}:{}", TrailCallConfirmation::is_confirmed()));
        Ok(TrailInstanceList {
            instances: vec![],
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "discard".into(),
            },
        })
    }
}

#[tokio::test]
async fn open_passes_only_an_explicit_loopback_port() {
    for port in [None, Some(4001_i64)] {
        let fake = Fake { harness: Harness::new() };
        let mut args = vec!["instance", "open", "--build", "/Example.app", "--json"];
        if port.is_some() {
            args.extend(["--loopback-port", "4001"]);
        }
        assert_ne!(run(&fake, &args).await, 0);
        assert_eq!(
            fake.harness.calls(),
            [format!("open:{}:{port:?}:None:false:false:None", host_path("/Example.app"))]
        );
    }
}

#[tokio::test]
async fn the_network_is_left_to_the_daemon_unless_asked() {
    let cases: [(&[&str], &str); 3] =
        [(&[], "None"), (&["--offline", "on"], "Some(true)"), (&["--offline", "off"], "Some(false)")];
    for (flag, offline) in cases {
        let fake = Fake { harness: Harness::new() };
        let args: Vec<_> =
            ["instance", "open", "--build", "/Example.apk", "--json"].iter().chain(flag).copied().collect();
        assert_ne!(run(&fake, &args).await, 0);
        assert_eq!(
            fake.harness.calls(),
            [format!("open:{}:None:None:false:false:{offline}", host_path("/Example.apk"))]
        );
    }
}

#[tokio::test]
async fn foldable_applies_to_just_the_requested_build() {
    let fake = Fake { harness: Harness::new() };
    let args = ["instance", "open", "--build", "/Example.apk", "--foldable", "--json"];
    assert_ne!(run(&fake, &args).await, 0);
    assert_eq!(fake.harness.calls(), [format!("open:{}:None:None:false:true:None", host_path("/Example.apk"))]);
}

#[tokio::test]
async fn metro_requires_an_independent_opt_in_on_the_same_local_port() {
    let fake = Fake { harness: Harness::new() };
    let args = ["instance", "open", "--build", "/Example.app", "--loopback-port", "4001", "--metro", "--json"];
    assert_ne!(run(&fake, &args).await, 0);
    assert_eq!(fake.harness.calls(), [format!("open:{}:Some(4001):None:true:false:None", host_path("/Example.app"))]);
}

#[tokio::test]
async fn app_sound_has_an_explicit_override_independent_of_the_network() {
    for (flag, expected) in [("on", "true"), ("off", "false")] {
        let fake = Fake { harness: Harness::new() };
        let args = ["instance", "open", "--build", "/Example.app", "--device-sound", flag, "--json"];
        assert_ne!(run(&fake, &args).await, 0);
        assert_eq!(
            fake.harness.calls(),
            [format!("open:{}:None:Some({expected}):false:false:None", host_path("/Example.app"))]
        );
    }
}

#[tokio::test]
async fn discard_scopes_confirmation_to_the_explicit_target() {
    let id = "ios-instance:0123456789abcdef0123456789abcdef";
    for confirm in [false, true] {
        let fake = Fake { harness: Harness::new() };
        let mut args = vec!["instance", "discard", "--device", id, "--json"];
        if confirm {
            args.push("--confirm");
        }
        assert_eq!(run(&fake, &args).await, 0, "{}", fake.harness.errors());
        assert_eq!(fake.harness.calls(), [format!("discard:{id}:{confirm}")]);
        assert!(!TrailCallConfirmation::is_confirmed());
    }
}

#[tokio::test]
async fn system_actions_do_not_request_confirmation_for_an_instance() {
    for command in ["take-over", "forget", "delete", "release"] {
        let fake = Fake { harness: Harness::new() };
        let args = ["devices", command, "android-instance:0123456789abcdef0123456789abcdef", "--json"];
        assert_ne!(run(&fake, &args).await, 0);
        let reply = fake.harness.errors() + &fake.harness.output();
        assert!(reply.contains("instance_lifecycle"), "{command}: {reply}");
        assert!(!reply.contains("confirmation_required"));
        assert!(fake.harness.calls().is_empty());
    }
}
