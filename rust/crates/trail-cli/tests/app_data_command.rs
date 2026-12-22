//! `trail app-data`.

#[macro_use]
mod support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    AppDataSource, AppDataSourceKind, AppDataSourceList, ResponseMetadata, TrailProtocolVersion,
};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn list_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        Ok(AppDataSourceList {
            device_id: device_id.to_owned(),
            session_id: "session".to_owned(),
            generation: 1,
            application_id: application_id.to_owned(),
            sources: vec![AppDataSource {
                kind: AppDataSourceKind::UserDefaults,
                name: "UserDefaults".to_owned(),
                source_id: "Library/Preferences/com.example.app.plist".to_owned(),
            }],
            note: None,
            truncated: false,
            metadata: ResponseMetadata {
                protocol_version: TrailProtocolVersion::CURRENT,
                correlation_id: "app-data".to_owned(),
            },
        })
    }
}

#[tokio::test]
async fn app_data_sources_selects_the_device_and_emits_stable_json() {
    let fake = Fake { harness: Harness::new() };
    let arguments = ["app-data", "sources", "--app", "com.example.app", "--json"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    // The envelope escapes the slashes the way the output writer does, so the value is read back.
    assert_eq!(
        fake.harness.json()["data"]["sources"][0]["sourceId"],
        "Library/Preferences/com.example.app.plist"
    );
}
