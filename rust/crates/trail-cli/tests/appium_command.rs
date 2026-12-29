//! The access key of an Appium server never comes from an argument.

use crate::support;
use async_trait::async_trait;
use support::{Harness, run};
use trail_api as api;
use trail_cli::environment::{DaemonEnvironment, DevicePairingEnvironment};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};

struct Fake {
    harness: Harness,
    typed: Option<&'static str>,
}
command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DevicePairingEnvironment for Fake {
    fn read_secret(&self, prompt: &str) -> TrailClientResult<Option<String>> {
        self.harness.record(format!("prompt:{prompt}"));
        Ok(self.typed.map(str::to_owned))
    }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn add_appium_server(
        &self,
        request: api::AddAppiumServerRequest,
    ) -> TrailClientResult<api::AppiumServersResponse> {
        self.harness.record(format!("add:{}:{:?}:{:?}", request.name, request.username, request.access_key));
        Err(TrailClientError::new(TrailClientErrorCode::Internal, "Only the request is read."))
    }
}

const ADD: [&str; 8] = ["appium", "server", "add", "Lab", "--url", "https://example.com", "--username", "ada"];

#[tokio::test]
async fn the_access_key_is_read_from_the_variable_or_else_typed() {
    let from_variable = Fake {
        harness: Harness::new().with_variable("TRAIL_APPIUM_ACCESS_KEY", "from-variable"),
        typed: Some("typed"),
    };
    run(&from_variable, &ADD).await;
    assert_eq!(from_variable.harness.calls(), [r#"add:Lab:Some("ada"):Some("from-variable")"#]);

    let typed = Fake { harness: Harness::new(), typed: Some("typed") };
    run(&typed, &ADD).await;
    assert_eq!(typed.harness.calls(), ["prompt:Access key: ", r#"add:Lab:Some("ada"):Some("typed")"#]);
}

#[tokio::test]
async fn a_user_without_a_key_saves_nothing() {
    let fake = Fake { harness: Harness::new(), typed: None };
    assert_ne!(run(&fake, &ADD).await, 0);
    assert_eq!(fake.harness.calls(), ["prompt:Access key: "]);
}

#[tokio::test]
async fn there_is_no_argument_for_the_key() {
    let fake = Fake { harness: Harness::new(), typed: Some("typed") };
    let mut arguments = ADD.to_vec();
    arguments.extend(["--access-key", "from-argument"]);
    assert_eq!(run(&fake, &arguments).await, 64);
    assert_eq!(fake.harness.calls(), Vec::<String>::new());
}
