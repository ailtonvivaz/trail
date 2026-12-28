//! `trail update`.

use crate::support;

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::{DaemonEnvironment, UpdateEnvironment, UpdateStatus};
use trail_client::installation::TrailProductVersion;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};

struct Fake {
    harness: Harness,
    installed: &'static str,
    latest: &'static str,
    minimum_system: Option<&'static str>,
    feed_fails: bool,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment);

impl DaemonEnvironment for Fake {}

#[async_trait]
impl UpdateEnvironment for Fake {
    async fn check_for_update(&self) -> TrailClientResult<UpdateStatus> {
        if self.feed_fails {
            return Err(TrailClientError::new(TrailClientErrorCode::Internal, "The update feed has no release."));
        }
        let requires_newer_system = self.minimum_system.is_some();
        Ok(UpdateStatus {
            installed: TrailProductVersion::new(self.installed),
            latest: TrailProductVersion::new(self.latest),
            is_update_available: self.installed != self.latest && !requires_newer_system,
            download_url: "https://example.com/Trail.dmg".to_owned(),
            minimum_system_version: self.minimum_system.map(str::to_owned),
            length: None,
            requires_newer_system,
        })
    }

    fn request_install(&self, application: &Path) -> TrailClientResult<()> {
        self.harness.record(application.display().to_string());
        Ok(())
    }
}

const APP_EXECUTABLE: &str = "/Applications/Trail.app/Contents/MacOS/trail";

fn fake(executable: &str) -> Fake {
    let mut harness = Harness::new();
    harness.executable = Some(PathBuf::from(executable));
    Fake { harness, installed: "0.1.0", latest: "0.1.1", minimum_system: None, feed_fails: false }
}

#[tokio::test]
async fn without_confirm_it_reports_and_changes_nothing() {
    let fake = fake(APP_EXECUTABLE);
    assert_eq!(run(&fake, &["update"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("Installed: 0.1.0"));
    assert!(output.contains("Latest:    0.1.1"));
    assert!(output.contains("Channel:   app"));
    assert!(output.contains("trail update --confirm"));
    assert!(fake.harness.calls().is_empty());
}

#[tokio::test]
async fn confirm_on_the_app_channel_asks_the_enclosing_app_to_install() {
    let fake = fake(APP_EXECUTABLE);
    assert_eq!(run(&fake, &["update", "--confirm"]).await, 0);
    assert_eq!(fake.harness.calls(), ["/Applications/Trail.app"]);
    assert!(fake.harness.output().contains("Asked Trail to install 0.1.1. It relaunches when the update is ready."));
}

#[tokio::test]
async fn a_release_that_needs_a_newer_macos_is_not_offered() {
    let mut fake = fake(APP_EXECUTABLE);
    fake.minimum_system = Some("28.0");
    assert_eq!(run(&fake, &["update", "--confirm"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("Trail 0.1.1 needs macOS 28.0"));
    assert!(!output.contains("is available"));
    assert!(fake.harness.calls().is_empty());
}

#[tokio::test]
async fn confirm_on_homebrew_prints_the_instruction_and_runs_nothing() {
    // A version that cannot be installed keeps the path literal whatever Homebrew holds here.
    let fake = fake("/opt/homebrew/Caskroom/trail/0.0.0-test/Trail.app/Contents/MacOS/trail");
    assert_eq!(run(&fake, &["update", "--confirm"]).await, 0);
    assert!(fake.harness.output().contains("brew upgrade --cask trail"));
    assert!(fake.harness.calls().is_empty());
}

#[tokio::test]
async fn confirm_on_a_standalone_install_prints_the_download_instruction() {
    let fake = fake("/usr/local/bin/trail");
    assert_eq!(run(&fake, &["update", "--confirm"]).await, 0);
    assert!(fake.harness.output().contains("Download the latest release"));
    assert!(fake.harness.calls().is_empty());
}

#[tokio::test]
async fn manual_channels_link_to_the_selected_release_and_never_to_the_mac_disk_image() {
    for executable in ["/usr/local/bin/trail", "/opt/homebrew/Cellar/trail/0.1.0/bin/trail"] {
        let fake = fake(executable);
        assert_eq!(run(&fake, &["update", "--confirm", "--json"]).await, 0);
        let report = fake.harness.json();
        assert_eq!(report["data"]["action"], "manual");
        assert_eq!(report["data"]["downloadURL"], "https://github.com/ailtonvivaz/Trail/releases/tag/v0.1.1");
        assert!(fake.harness.calls().is_empty());
    }
}

#[tokio::test]
async fn up_to_date_says_so_and_does_not_open_the_app() {
    let mut fake = fake(APP_EXECUTABLE);
    fake.installed = "0.1.1";
    assert_eq!(run(&fake, &["update", "--confirm"]).await, 0);
    assert!(fake.harness.output().contains("Trail is up to date."));
    assert!(fake.harness.calls().is_empty());
}

#[tokio::test]
async fn json_carries_the_command_name_and_the_report() {
    let fake = fake(APP_EXECUTABLE);
    assert_eq!(run(&fake, &["update", "--json"]).await, 0);
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "update");
    assert_eq!(envelope["data"]["updateAvailable"], true);
    assert_eq!(envelope["data"]["channel"], "app");
    assert_eq!(envelope["data"]["downloadURL"], "https://example.com/Trail.dmg");
    assert_eq!(envelope["data"]["action"], "none");
    assert_eq!(envelope["data"]["requiresNewerSystem"], false);
}

#[tokio::test]
async fn a_feed_failure_exits_non_zero() {
    let mut fake = fake(APP_EXECUTABLE);
    fake.feed_fails = true;
    assert_ne!(run(&fake, &["update"]).await, 0);
}
