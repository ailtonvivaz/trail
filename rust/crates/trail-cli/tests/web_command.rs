//! `trail web`.

use crate::support;

use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{TrailWebMirrorIssue, TrailWebMirrorStatus};

#[derive(Default)]
struct Fake {
    harness: Harness,
    waits_for_its_port: bool,
    changes: Mutex<Vec<bool>>,
}

impl Fake {
    fn status(&self, enabled: bool) -> TrailWebMirrorStatus {
        let listening = enabled && !self.waits_for_its_port;
        TrailWebMirrorStatus {
            enabled,
            listening,
            issue: (enabled && !listening).then_some(TrailWebMirrorIssue::PortUnavailable),
            port: 7413,
            url: listening.then(|| "http://127.0.0.1:7413/".to_owned()),
        }
    }
}

fn fake(waits_for_its_port: bool) -> Fake {
    Fake { harness: Harness::new(), waits_for_its_port, ..Fake::default() }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn web_mirror(&self) -> TrailClientResult<TrailWebMirrorStatus> {
        Ok(self.status(true))
    }

    async fn change_web_mirror(&self, enabled: bool) -> TrailClientResult<TrailWebMirrorStatus> {
        locked(&self.changes).push(enabled);
        Ok(self.status(enabled))
    }
}

#[tokio::test]
async fn each_subcommand_makes_its_change_and_says_where_the_page_is() {
    const ON: &str = "Web mirror: on\nhttp://127.0.0.1:7413/\n";
    const OFF: &str = "Web mirror: off. Start it with `trail web start`.\n";
    let cases: [(&[&str], &[bool], &str); 4] = [
        (&["web"], &[], ON),
        (&["web", "status"], &[], ON),
        (&["web", "start"], &[true], ON),
        (&["web", "stop"], &[false], OFF),
    ];
    for (arguments, changes, output) in cases {
        let fake = fake(false);
        assert_eq!(run(&fake, arguments).await, 0, "{arguments:?}: {}", fake.harness.errors());
        assert_eq!(*locked(&fake.changes), changes, "{arguments:?}");
        assert_eq!(fake.harness.output(), output, "{arguments:?}");
    }
}

#[tokio::test]
async fn a_page_without_its_port_says_how_to_take_another() {
    let fake = fake(true);
    assert_eq!(run(&fake, &["web", "status"]).await, 0, "{}", fake.harness.errors());
    assert_eq!(
        fake.harness.output(),
        "Web mirror: on, but port 7413 is in use. Run `trail web start` to use another one.\n"
    );
}

#[tokio::test]
async fn json_carries_the_same_state() {
    let fake = fake(false);
    assert_eq!(run(&fake, &["web", "start", "--json"]).await, 0, "{}", fake.harness.errors());
    let output: serde_json::Value = serde_json::from_str(&fake.harness.output()).unwrap();
    assert_eq!(
        output["data"],
        serde_json::json!({ "enabled": true, "listening": true, "port": 7413, "url": "http://127.0.0.1:7413/" })
    );
}
