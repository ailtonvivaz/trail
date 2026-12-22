//! `trail app icon`.

#[macro_use]
mod support;

use std::path::PathBuf;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::{ApplicationEnvironment, DaemonEnvironment};
use trail_client::TrailClientResult;
use trail_client_models::{
    ApplicationIconAvailability, ApplicationIconDescriptor, ApplicationIconResult, ApplicationIconUnavailableReason,
    ResponseMetadata, TrailProtocolVersion,
};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

#[async_trait]
impl ApplicationEnvironment for Fake {
    async fn icon(&self, _device_id: &str, application_id: &str) -> TrailClientResult<ApplicationIconResult> {
        let has_icon = application_id == "com.example.Sample";
        Ok(ApplicationIconResult {
            descriptor: ApplicationIconDescriptor {
                application_id: application_id.to_owned(),
                availability: if has_icon {
                    ApplicationIconAvailability::Available {}
                } else {
                    ApplicationIconAvailability::Unavailable {
                        reason: ApplicationIconUnavailableReason::IconNotDeclared,
                    }
                },
                media_type: Some("image/png".to_owned()),
                byte_count: 3,
                sha256: None,
                revision: None,
            },
            data: has_icon.then(|| vec![1, 2, 3]),
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "icon".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn app_icon_output_writes_the_image_and_fails_without_one() {
    let fake = Fake { harness: Harness::new().with_variable("TRAIL_DEVICE", "7639d677") };
    let arguments = ["app", "icon", "com.example.Sample", "--output", "icon.png"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_ne!(run(&fake, &["app", "icon", "com.example.NoIcon", "--output", "none.png"]).await, 0);

    let written: Vec<(PathBuf, Vec<u8>)> =
        locked(&fake.harness.files).iter().map(|(path, data, _)| (path.clone(), data.clone())).collect();
    assert_eq!(written, [(PathBuf::from("/Users/dev/work/icon.png"), vec![1, 2, 3])]);
}
