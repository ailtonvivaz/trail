use std::path::Path;

use async_trait::async_trait;
use trail_ios_toolchain::{SimulatorCommandExecuting, SimulatorCommandResult, SimulatorRunningCommand};

use super::*;
use crate::IosSimulatorHostProcess;
use crate::test_support::{FinishedCommand, result};

/// xcrun answers the SDK queries; clang writes its `-o` file; codesign succeeds.
#[derive(Default)]
struct FakeToolchain {
    commands: std::sync::Mutex<Vec<SimulatorCommand>>,
    compile_fails: bool,
}

impl FakeToolchain {
    fn commands(&self) -> Vec<SimulatorCommand> {
        self.commands.lock().unwrap().clone()
    }

    fn compile_count(&self) -> usize {
        self.commands().iter().filter(|command| command.arguments.iter().any(|a| a == "clang")).count()
    }

    fn sign_count(&self) -> usize {
        self.commands().iter().filter(|command| command.executable.ends_with("codesign")).count()
    }
}

#[async_trait]
impl SimulatorCommandExecuting for FakeToolchain {
    async fn run(&self, command: SimulatorCommand, _timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        self.commands.lock().unwrap().push(command.clone());
        let has = |value: &str| command.arguments.iter().any(|argument| argument == value);
        if has("--show-sdk-path") {
            return Ok(result(0, "/SDKs/iPhoneSimulator.sdk\n"));
        }
        if has("--show-sdk-build-version") {
            return Ok(result(0, "24B91\n"));
        }
        if has("clang") {
            if self.compile_fails {
                return Ok(result(1, ""));
            }
            if let Some(at) = command.arguments.iter().position(|argument| argument == "-o") {
                std::fs::write(&command.arguments[at + 1], "dylib").unwrap();
            }
        }
        Ok(result(0, ""))
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        Arc::new(FinishedCommand)
    }
}

fn write_sources(root: &Path) -> PathBuf {
    let sources = root.join("TrailHooks");
    std::fs::create_dir_all(&sources).unwrap();
    for name in HOOKS_SOURCE_FILES.iter().copied().chain(["TrailHooksGate.h"]) {
        std::fs::write(sources.join(name), format!("// {name}")).unwrap();
    }
    sources
}

fn entries(cache: &Path) -> Vec<String> {
    std::fs::read_dir(cache).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect()
}

#[tokio::test]
async fn builds_once_from_the_sources_and_serves_the_cache_after() {
    let root = tempfile::tempdir().unwrap();
    let sources = write_sources(root.path());
    let executor = Arc::new(FakeToolchain::default());
    let builder = IosHooksLibraryBuilder::new(&sources, root.path().join("cache"), executor.clone());

    let first = builder.library().await.unwrap();
    let second = builder.library().await.unwrap();

    assert_eq!(first, second);
    assert_eq!(first.file_name().unwrap(), "TrailHooks.dylib");
    assert!(first.exists());
    assert_eq!(executor.compile_count(), 1);
    assert_eq!(executor.sign_count(), 1);
    let commands = executor.commands();
    let compile = commands.iter().find(|command| command.arguments.iter().any(|a| a == "clang")).unwrap();
    for argument in ["-dynamiclib", "-mios-simulator-version-min=17.0", sources.join("TrailHooks.m").to_str().unwrap()]
    {
        assert!(compile.arguments.iter().any(|a| a == argument), "{argument}");
    }
    let published = entries(&root.path().join("cache"));
    assert_eq!(published.len(), 1);
    assert!(!published[0].starts_with('.'));
}

#[tokio::test]
async fn a_changed_source_is_a_new_build() {
    let root = tempfile::tempdir().unwrap();
    let sources = write_sources(root.path());
    let executor = Arc::new(FakeToolchain::default());
    let builder = IosHooksLibraryBuilder::new(&sources, root.path().join("cache"), executor.clone());

    let first = builder.library().await.unwrap();
    std::fs::write(sources.join("TrailHooks.m"), "// changed").unwrap();
    let second = builder.library().await.unwrap();

    assert_ne!(first, second);
    assert_eq!(executor.compile_count(), 2);
}

#[tokio::test]
async fn a_failed_compile_is_an_unavailable_capability_and_publishes_nothing() {
    let root = tempfile::tempdir().unwrap();
    let sources = write_sources(root.path());
    let executor = Arc::new(FakeToolchain { compile_fails: true, ..FakeToolchain::default() });
    let builder = IosHooksLibraryBuilder::new(&sources, root.path().join("cache"), executor);

    let error = builder.library().await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(entries(&root.path().join("cache")).is_empty());
}

#[test]
fn discovery_needs_the_sources_and_the_toolchain_without_building() {
    let root = tempfile::tempdir().unwrap();
    let executor = Arc::new(FakeToolchain::default());
    let missing = IosHooksLibraryBuilder::new(root.path().join("absent"), root.path(), executor.clone());
    assert!(!missing.can_provide());
    let present = IosHooksLibraryBuilder::new(write_sources(root.path()), root.path(), executor.clone());
    assert!(present.can_provide());
    assert!(executor.commands().is_empty());
}

#[test]
fn host_liveness_accepts_only_a_live_process_of_the_simulator() {
    let me = i64::from(std::process::id());
    assert!(!IosSimulatorHostProcess::is_alive(me, "00000000-0000-0000-0000-000000000000"));
    assert!(!IosSimulatorHostProcess::is_alive(0, "x"));
    assert!(!IosSimulatorHostProcess::is_alive(i64::from(i32::MAX), "x"));
    // This test process's path holds its own folder name: a stand-in for the UDID.
    let own = std::env::current_exe().unwrap().canonicalize().unwrap();
    let folder = own.parent().unwrap().file_name().unwrap().to_string_lossy().into_owned();
    assert!(IosSimulatorHostProcess::is_alive(me, &folder));
}
