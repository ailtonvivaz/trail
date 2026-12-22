#![cfg(target_os = "macos")]

use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{RuntimeClock, TrailResult};
use trail_ios_microphone::{
    TrailMicrophoneDriver, TrailMicrophoneDriverDependencies, TrailMicrophoneDriverStatus, VerifyDriverSignature,
};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};

fn finished() -> SimulatorCommandResult {
    SimulatorCommandResult {
        termination: SimulatorCommandTermination::Exited(0),
        standard_output: String::new(),
        standard_error: String::new(),
    }
}

/// Records the commands and runs none of them.
#[derive(Default)]
struct RecordingExecutor(Mutex<Vec<SimulatorCommand>>);

impl RecordingExecutor {
    fn commands(&self) -> Vec<SimulatorCommand> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).clone()
    }
}

struct Finished;

#[async_trait]
impl SimulatorRunningCommand for Finished {
    async fn wait(&self) -> TrailResult<SimulatorCommandResult> {
        Ok(finished())
    }

    async fn terminate(&self) -> Option<SimulatorCommandResult> {
        None
    }
}

#[async_trait]
impl SimulatorCommandExecuting for RecordingExecutor {
    async fn run(&self, command: SimulatorCommand, _timeout: Duration) -> TrailResult<SimulatorCommandResult> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner).push(command);
        Ok(finished())
    }

    fn start(&self, _command: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        Arc::new(Finished)
    }
}

struct Rig {
    root: tempfile::TempDir,
    shipped: PathBuf,
    installed: PathBuf,
    executor: Arc<RecordingExecutor>,
}

fn write(root: &Path, files: &[(&str, &str)]) {
    for (path, contents) in files {
        let file = root.join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, contents).unwrap();
    }
}

fn copy(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), target).unwrap();
        }
    }
}

impl Rig {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let shipped = root.path().join("app/TrailMicrophone.driver");
        let installed = root.path().join("HAL/TrailMicrophone.driver");
        write(
            &shipped,
            &[
                ("Contents/Info.plist", "<plist/>"),
                ("Contents/MacOS/TrailMicrophone", "binary"),
                ("Contents/Resources/TrailSourceVersion", "shipped-version"),
            ],
        );
        std::fs::create_dir_all(installed.parent().unwrap()).unwrap();
        Self { root, shipped, installed, executor: Arc::default() }
    }

    /// The advancing clock lets the wait for Core Audio end at once.
    fn driver(&self, verify_signature: VerifyDriverSignature) -> TrailMicrophoneDriver {
        let installed = self.installed.clone();
        let mut dependencies = TrailMicrophoneDriverDependencies::system(self.executor.clone());
        dependencies.install_directory = self.installed.parent().unwrap().to_owned();
        dependencies.find_device = Arc::new(move || installed.exists().then_some(7));
        dependencies.verify_signature = verify_signature;
        dependencies.clock = Arc::new(ImmediateClock(FakeRuntimeClock::new(0)));
        TrailMicrophoneDriver::with_dependencies(
            self.root.path().join("no-sources"),
            Some(self.shipped.clone()),
            self.root.path().join("cache"),
            dependencies,
        )
    }

    fn accepting(&self) -> TrailMicrophoneDriver {
        self.driver(Arc::new(|_| Ok(())))
    }
}

/// Every sleep is over as soon as it starts.
struct ImmediateClock(FakeRuntimeClock);

#[async_trait]
impl RuntimeClock for ImmediateClock {
    fn now(&self) -> u64 {
        self.0.now()
    }

    async fn sleep_until(&self, _deadline_nanoseconds: u64) {}
}

fn administrator_script(commands: &[SimulatorCommand]) -> Option<String> {
    commands.iter().find(|command| command.executable == "/usr/bin/osascript").map(|command| command.arguments.join(""))
}

#[test]
fn the_manifest_matches_what_the_administrator_step_computes_with_shasum_and_sort() {
    let folder = tempfile::tempdir().unwrap();
    let bundle = folder.path().join("TrailMicrophone.driver");
    write(
        &bundle,
        &[
            ("Contents/Info.plist", "plist"),
            ("Contents/MacOS/TrailMicrophone", "binary"),
            ("Contents/Resources/TrailSourceVersion", "abc"),
            ("Contents/_CodeSignature/CodeResources", "signature"),
        ],
    );

    let output = std::process::Command::new("/bin/sh")
        .args([
            "-c",
            "cd \"$1\" && /usr/bin/find . -type f -exec /usr/bin/shasum -a 256 {} + | LC_ALL=C /usr/bin/sort -k2",
            "sh",
        ])
        .arg(&bundle)
        .output()
        .unwrap();
    let expected = String::from_utf8_lossy(&output.stdout).trim_end_matches('\n').to_owned();

    assert_eq!(TrailMicrophoneDriver::manifest(&bundle).unwrap(), expected);
}

#[test]
fn a_link_inside_the_bundle_is_refused() {
    let folder = tempfile::tempdir().unwrap();
    std::os::unix::fs::symlink("/etc/hosts", folder.path().join("link")).unwrap();

    assert!(TrailMicrophoneDriver::manifest(folder.path()).is_err());
}

#[test]
fn shell_and_applescript_quoting_keep_paths_and_text_literal() {
    assert_eq!(TrailMicrophoneDriver::quoted("/a b/it's"), "'/a b/it'\\''s'");
    assert_eq!(TrailMicrophoneDriver::apple_script_string(r#"say "hi" \ ok"#), r#""say \"hi\" \\ ok""#);
}

#[tokio::test]
async fn a_shipped_driver_installs_as_signed_without_compiling() {
    let rig = Rig::new();
    let checked: Arc<Mutex<Vec<String>>> = Arc::default();
    let seen = checked.clone();
    let driver = rig.driver(Arc::new(move |bundle: &Path| {
        let name = bundle.file_name().unwrap().to_string_lossy().into_owned();
        seen.lock().unwrap_or_else(PoisonError::into_inner).push(name);
        Ok(())
    }));

    assert_eq!(driver.status(), TrailMicrophoneDriverStatus::Missing);
    let status = driver.install().await.unwrap();

    assert_eq!(*checked.lock().unwrap(), ["TrailMicrophone.driver"]);
    let commands = rig.executor.commands();
    assert!(!commands.iter().any(|command| command.arguments.iter().any(|argument| argument == "clang")));
    let script = administrator_script(&commands).unwrap();
    // No access control list reaches the installed driver.
    assert!(script.contains("ditto --noqtn --noacl "));
    assert!(script.contains("/bin/chmod -R -N \\\"$T/b\\\" && /usr/sbin/chown -R root:wheel"));
    assert!(script.contains("/usr/bin/ditto --noacl \\\"$T/b\\\""));
    assert!(script.contains("chmod -R u=rwX,go=rX"));
    assert!(script.contains("chmod 755"));
    // `launchctl kickstart` is refused under System Integrity Protection.
    assert!(script.contains("/usr/bin/killall coreaudiod"));
    assert!(!script.contains("kickstart"));
    // The fake administrator step does not copy, so put the shipped driver where it would land.
    copy(&rig.shipped, &rig.installed);
    assert_eq!(status, TrailMicrophoneDriverStatus::Missing);
    assert_eq!(driver.status(), TrailMicrophoneDriverStatus::Installed);
}

#[tokio::test]
async fn a_shipped_driver_with_a_bad_signature_is_never_installed() {
    let rig = Rig::new();
    let driver = rig.driver(Arc::new(|_| Err(io::Error::other("corrupt"))));

    assert!(driver.install().await.is_err());
    assert_eq!(administrator_script(&rig.executor.commands()), None);
}

#[test]
fn an_installed_driver_of_another_version_is_outdated() {
    let rig = Rig::new();
    copy(&rig.shipped, &rig.installed);
    std::fs::write(rig.installed.join("Contents/Resources/TrailSourceVersion"), "older").unwrap();

    assert_eq!(rig.accepting().status(), TrailMicrophoneDriverStatus::Outdated);
}

#[test]
fn an_unsigned_bundle_fails_the_signature_check() {
    let rig = Rig::new();

    assert!(TrailMicrophoneDriver::verify_signature(&rig.shipped).is_err());
}
