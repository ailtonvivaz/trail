//! `trail cli`: the managed command link, with a temporary folder as the installation.
#![cfg(unix)]

use crate::support;

use std::collections::HashMap;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};

use serde_json::Value;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::installation::{TrailCommandLink, TrailCommandLinkState};

struct Fake {
    harness: Harness,
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

impl DaemonEnvironment for Fake {}

struct Sandbox {
    root: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!("trail-cli-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        let sandbox = Self { root: root.canonicalize().unwrap() };
        std::fs::create_dir_all(sandbox.executable().parent().unwrap()).unwrap();
        std::fs::create_dir_all(sandbox.link_directory()).unwrap();
        std::fs::write(sandbox.executable(), "").unwrap();
        std::fs::set_permissions(sandbox.executable(), std::fs::Permissions::from_mode(0o755)).unwrap();
        sandbox
    }

    fn link_directory(&self) -> PathBuf {
        self.root.join("bin")
    }

    fn executable(&self) -> PathBuf {
        self.root.join("Trail.app/Contents/MacOS/trail")
    }

    fn location(&self) -> PathBuf {
        self.link_directory().join("trail")
    }

    fn file(&self, relative: &str) -> PathBuf {
        let path = self.root.join(relative);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, "").unwrap();
        path
    }

    fn variables(&self) -> HashMap<String, String> {
        HashMap::from([
            (
                TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY.to_owned(),
                self.link_directory().to_string_lossy().into_owned(),
            ),
            ("PATH".to_owned(), "/usr/bin".to_owned()),
        ])
    }

    fn link(&self) -> TrailCommandLink {
        TrailCommandLink::new(&self.root, self.variables(), false, Some(&self.executable()))
    }

    /// One command run as the given `trail`: its output, its errors and whether it failed.
    async fn run_as(&self, executable: &Path, arguments: &[&str]) -> (String, String, bool) {
        let mut harness = Harness::new();
        harness.variables = self.variables();
        harness.executable = Some(executable.to_path_buf());
        let fake = Fake { harness };
        let failed = run(&fake, arguments).await != 0;
        (fake.harness.output(), fake.harness.errors(), failed)
    }

    async fn run(&self, arguments: &[&str]) -> (String, String, bool) {
        self.run_as(&self.executable(), arguments).await
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.root) {
            eprintln!("The temporary folder was not removed: {error}");
        }
    }
}

fn envelope(output: &str) -> Value {
    serde_json::from_str(output.lines().next().unwrap()).unwrap()
}

#[tokio::test]
async fn status_reads_absent_and_then_installed_as_json() {
    let sandbox = Sandbox::new();
    let (output, errors, failed) = sandbox.run(&["cli", "status", "--json"]).await;
    assert!(!failed, "{errors}");
    let absent = envelope(&output)["data"].clone();
    assert_eq!(absent["state"], "absent");
    assert_eq!(absent["directoryOnPath"], false);
    assert!(absent["pathHint"].as_str().unwrap().contains("export PATH"), "{absent}");
    let current = &absent["inventory"]["installations"][0];
    assert_eq!(current["command"], sandbox.executable().to_string_lossy().as_ref());
    assert_eq!(current["source"], "app");
    assert_eq!(current["current"], true);
    assert_eq!(current["firstOnPath"], false);

    let (output, errors, failed) = sandbox.run(&["cli", "install", "--json"]).await;
    assert!(!failed, "{errors}");
    let data = envelope(&output)["data"].clone();
    assert_eq!(data["state"], "points_here");
    assert_eq!(data["target"], sandbox.executable().to_string_lossy().as_ref());
    assert_eq!(data["inventory"]["installations"].as_array().unwrap().len(), 1);
    assert!(sandbox.location().exists());
}

#[tokio::test]
async fn the_default_subcommand_is_status_and_the_human_text_is_english() {
    let sandbox = Sandbox::new();
    let (output, errors, failed) = sandbox.run(&["cli"]).await;
    assert!(!failed, "{errors}");
    assert!(output.contains("State:   not installed"), "{output}");
    assert!(output.contains("Add to your shell profile: export PATH"), "{output}");
    assert!(output.contains("Trail Desktop") && output.contains("(current)"), "{output}");
}

#[tokio::test]
async fn status_explains_path_precedence_without_suggesting_a_second_link() {
    let sandbox = Sandbox::new();
    let other = sandbox.file("Cellar/trail/1.2.3/libexec/trail");
    std::fs::set_permissions(&other, std::fs::Permissions::from_mode(0o755)).unwrap();
    let mut harness = Harness::new();
    harness.variables = sandbox.variables();
    harness.variables.insert("PATH".to_owned(), other.parent().unwrap().to_string_lossy().into_owned());
    harness.executable = Some(sandbox.executable());
    let fake = Fake { harness };
    assert_eq!(run(&fake, &["cli", "status"]).await, 0);
    let output = fake.harness.output();
    assert!(output.contains("Homebrew") && output.contains("(first on PATH)"), "{output}");
    assert!(output.contains("PATH selects another Trail installation."), "{output}");
    assert!(!output.contains("Add to your shell profile"), "{output}");
    assert!(!sandbox.location().exists());
}

#[tokio::test]
async fn install_refuses_another_live_trail_until_replace() {
    let sandbox = Sandbox::new();
    let other = sandbox.file("Other/Trail.app/Contents/MacOS/trail");
    symlink(&other, sandbox.location()).unwrap();

    let (output, errors, failed) = sandbox.run(&["cli", "install", "--json"]).await;
    assert!(failed);
    assert_ne!(envelope(&output)["status"], "success");
    assert!(errors.contains("--replace"), "{errors}");
    assert_eq!(
        sandbox.link().state(),
        TrailCommandLinkState::PointsToAnotherTrail { target: other.to_string_lossy().into_owned(), exists: true }
    );

    let (_, errors, failed) = sandbox.run(&["cli", "install", "--replace", "--json"]).await;
    assert!(!failed, "{errors}");
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::PointsHere);
}

#[tokio::test]
async fn remove_takes_away_only_what_points_here() {
    let sandbox = Sandbox::new();
    sandbox.link().install(false).unwrap();
    let (output, errors, failed) = sandbox.run(&["cli", "remove", "--json"]).await;
    assert!(!failed, "{errors}");
    assert_eq!(envelope(&output)["data"]["state"], "absent");

    std::fs::write(sandbox.location(), "mine").unwrap();
    let (_, errors, failed) = sandbox.run(&["cli", "remove"]).await;
    assert!(failed);
    assert!(errors.contains("not Trail's"), "{errors}");
    assert!(sandbox.location().exists());
}

#[tokio::test]
async fn install_refuses_a_translocated_app() {
    let sandbox = Sandbox::new();
    let translocated = sandbox.file("AppTranslocation/X/d/Trail.app/Contents/MacOS/trail");
    let (_, errors, failed) = sandbox.run_as(&translocated, &["cli", "install"]).await;
    assert!(failed);
    assert!(errors.contains("Move Trail to Applications"), "{errors}");
}

#[tokio::test]
async fn install_refuses_a_homebrew_install() {
    let sandbox = Sandbox::new();
    let cellar = sandbox.file("Cellar/trail/1.0/libexec/trail");
    let (_, errors, failed) = sandbox.run_as(&cellar, &["cli", "install"]).await;
    assert!(failed);
    assert!(errors.contains("Homebrew"), "{errors}");
    assert_eq!(sandbox.link().state(), TrailCommandLinkState::Absent);
}

#[tokio::test]
async fn status_shows_a_broken_link() {
    let sandbox = Sandbox::new();
    symlink(sandbox.root.join("Gone/Trail.app/Contents/MacOS/trail"), sandbox.location()).unwrap();
    let (output, _, _) = sandbox.run(&["cli", "status", "--json"]).await;
    let data = envelope(&output)["data"].clone();
    assert_eq!(data["state"], "points_to_another_trail");
    assert_eq!(data["targetExists"], false);
    assert!(data["inventory"]["warnings"][0].as_str().unwrap().contains("missing Trail"));
}
