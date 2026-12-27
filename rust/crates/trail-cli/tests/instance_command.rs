//! The temporary target must stay explicit even if the environment has a default device.
use crate::support;
use async_trait::async_trait;
use support::{Harness, run};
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
