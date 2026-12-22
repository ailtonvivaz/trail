//! The spinner a person at a terminal sees while a command waits.

#[macro_use]
mod support;

use std::time::Duration;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::ScreenInfo;

const HIDE_CURSOR: &str = "\u{1b}[?25l";
const SHOW_CURSOR: &str = "\u{1b}[?25h";
const CLEAR_LINE: &str = "\r\u{1b}[2K";

struct Fake {
    harness: Harness,
    wait: Duration,
}

impl Fake {
    fn new(milliseconds: u64) -> Self {
        let mut harness = Harness::new();
        harness.terminal = true;
        Self { harness, wait: Duration::from_millis(milliseconds) }
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn screen_info(&self, _device_id: &str) -> TrailClientResult<ScreenInfo> {
        tokio::time::sleep(self.wait).await;
        Err(TrailClientError::new(TrailClientErrorCode::Internal, "No screen."))
    }
}

const SCREEN: [&str; 3] = ["screen", "--device", "ios:a"];

#[tokio::test(start_paused = true)]
async fn fast_operations_never_flicker() {
    let fake = Fake::new(199);
    run(&fake, &SCREEN).await;
    let errors = fake.harness.errors();
    assert!(!errors.contains('\u{1b}'), "{errors:?}");
}

#[tokio::test(start_paused = true)]
async fn visible_progress_is_bounded_and_restores_the_terminal() {
    let fake = Fake::new(350);
    run(&fake, &SCREEN).await;
    let errors = fake.harness.errors();
    // A frame at 200 ms, one at 300 ms and the final clear.
    assert_eq!(errors.matches(CLEAR_LINE).count(), 3, "{errors:?}");
    assert!(errors.starts_with(HIDE_CURSOR), "{errors:?}");
    assert!(errors.contains("Reading screen…"), "{errors:?}");
    assert!(errors.contains(SHOW_CURSOR), "{errors:?}");
}

#[tokio::test(start_paused = true)]
async fn json_pipes_ci_and_dumb_terminals_disable_progress() {
    for (json, terminal, variable) in [
        (true, true, None),
        (false, false, None),
        (false, true, Some(("CI", "1"))),
        (false, true, Some(("TERM", "dumb"))),
    ] {
        let mut fake = Fake::new(350);
        fake.harness.terminal = terminal;
        if let Some((name, value)) = variable {
            fake.harness.variables.insert(name.to_owned(), value.to_owned());
        }
        let mut arguments = SCREEN.to_vec();
        if json {
            arguments.push("--json");
        }
        run(&fake, &arguments).await;
        let errors = fake.harness.errors();
        assert!(!errors.contains('\u{1b}'), "json={json} terminal={terminal} {variable:?}: {errors:?}");
    }
}
