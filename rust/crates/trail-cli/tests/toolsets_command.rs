//! `trail integrations toolsets`.

#[macro_use]
mod support;

use std::collections::BTreeSet;
use std::sync::Mutex;

use async_trait::async_trait;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{TrailToolset, TrailToolsetSettings};
use trail_mcp::agent_integration::{self, TrailAgent};

struct Fake {
    harness: Harness,
    stored: Mutex<BTreeSet<TrailToolset>>,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn toolsets(&self) -> TrailClientResult<TrailToolsetSettings> {
        Ok(TrailToolsetSettings::new(locked(&self.stored).iter().copied()))
    }

    async fn set_toolsets(&self, toolsets: BTreeSet<TrailToolset>) -> TrailClientResult<TrailToolsetSettings> {
        let settings = TrailToolsetSettings::new(toolsets);
        *locked(&self.stored) = settings.enabled.clone();
        Ok(settings)
    }
}

fn fake(stored: &[TrailToolset]) -> Fake {
    Fake { harness: Harness::new(), stored: Mutex::new(stored.iter().copied().collect()) }
}

fn stored(fake: &Fake) -> BTreeSet<TrailToolset> {
    locked(&fake.stored).clone()
}

#[tokio::test]
async fn get_is_the_default_with_one_line_per_toolset() {
    let fake = fake(&[TrailToolset::Basic, TrailToolset::Network]);
    assert_eq!(run(&fake, &["integrations", "toolsets"]).await, 0);
    let output = fake.harness.output();
    let lines: Vec<&str> = output.lines().collect();
    assert_eq!(lines.len(), TrailToolset::ALL.len());
    assert!(lines[0].starts_with("\u{2713}  basic"));
    assert!(lines.iter().any(|line| line.starts_with("\u{2713}  network")));
    assert!(lines.iter().any(|line| line.starts_with("\u{2013}  logs")));
}

#[tokio::test]
async fn get_json_carries_the_toolsets_in_the_envelope() {
    let fake = fake(&[TrailToolset::Basic]);
    assert_eq!(run(&fake, &["integrations", "toolsets", "get", "--json"]).await, 0);
    assert!(fake.harness.output().contains("integrations.toolsets.get"));
    assert!(fake.harness.output().contains("\"fixed\""));
}

#[tokio::test]
async fn set_enable_and_disable_change_only_what_they_name() {
    let fake = fake(&[TrailToolset::Basic, TrailToolset::Logs]);
    let arguments = ["integrations", "toolsets", "set", "--enable", "network", "--disable", "logs"];
    assert_eq!(run(&fake, &arguments).await, 0);
    assert_eq!(stored(&fake), BTreeSet::from([TrailToolset::Basic, TrailToolset::Network]));
    assert!(fake.harness.output().contains("Agents pick this up now in clients that reload the tool list"));
}

#[tokio::test]
async fn set_only_replaces_the_list_and_keeps_basic() {
    let fake = fake(&[TrailToolset::Basic, TrailToolset::Logs]);
    let arguments = ["integrations", "toolsets", "set", "--only", "capture", "--only", "device"];
    assert_eq!(run(&fake, &arguments).await, 0);
    let expected = BTreeSet::from([TrailToolset::Basic, TrailToolset::Capture, TrailToolset::Device]);
    assert_eq!(stored(&fake), expected);
}

#[tokio::test]
async fn set_refuses_conflicting_unknown_and_empty_requests() {
    let fake = fake(&[TrailToolset::Basic]);
    let refused: [&[&str]; 5] = [
        &["--enable", "logs", "--only", "network"],
        &["--disable", "basic"],
        &["--enable", "logs", "--disable", "logs"],
        &[],
        &["--enable", "nope"],
    ];
    for options in refused {
        let mut arguments = vec!["integrations", "toolsets", "set"];
        arguments.extend(options);
        assert_eq!(run(&fake, &arguments).await, 64, "{options:?}");
    }
    assert_eq!(stored(&fake), BTreeSet::from([TrailToolset::Basic]));
}

#[test]
fn the_registered_mcp_command_line_carries_no_profile_or_toolset_flag() {
    for agent in TrailAgent::ALL {
        let line = agent_integration::manual_command(agent, "/usr/local/bin/trail");
        assert!(line.ends_with("/usr/local/bin/trail mcp"));
        assert!(!line.contains("--profile"));
        assert!(!line.contains("--toolset"));
    }
}
