//! `trail app links`.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::{ApplicationEnvironment, DaemonEnvironment};
use trail_client::TrailClientResult;
use trail_client_models::{ResponseMetadata, SavedDeepLinkCollection, TrailProtocolVersion};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

#[async_trait]
impl ApplicationEnvironment for Fake {
    async fn save_deep_link(
        &self,
        application_id: &str,
        name: &str,
        url: &str,
    ) -> TrailClientResult<SavedDeepLinkCollection> {
        self.harness.record(format!("{application_id} {name} {url}"));
        Ok(SavedDeepLinkCollection {
            application_id: application_id.to_owned(),
            links: Vec::new(),
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "links".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn app_links_save_forwards_the_application_name_and_url() {
    let fake = Fake { harness: Harness::new() };
    let arguments = [
        "app",
        "links",
        "save",
        "com.example.Sample",
        "--name",
        "Checkout",
        "--url",
        "sample://checkout",
        "--json",
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["com.example.Sample Checkout sample://checkout"]);
}
