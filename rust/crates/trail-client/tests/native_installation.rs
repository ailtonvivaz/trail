//! Installer and client agree on a persistent command, including paths with spaces and Unicode.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};
use trail_client::installation::{
    NativeInstallation, TrailCommandLink, TrailCommandLinkState, TrailInstallationChannel, TrailStableExecutable,
};
use trail_host::paths::canonicalize;
use trail_host::process::executable_name;

const ACTIVE: &str = "0123456789abcdef0123456789abcdef";
const PREVIOUS: &str = "ffffffffffffffffffffffffffffffff";

struct NativeHome {
    _temp: tempfile::TempDir,
    home: PathBuf,
    root: PathBuf,
    record: PathBuf,
    command: PathBuf,
    launcher: PathBuf,
}

fn executable(path: &Path) {
    fs::write(path, b"fixture").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }
}

impl NativeHome {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = canonicalize(temp.path()).unwrap().join("Test é [1]");
        let root = if cfg!(windows) { home.join("Programs").join("Trail") } else { home.join(".local/lib/trail") };
        let payload = root.join("versions").join(ACTIVE);
        fs::create_dir_all(&payload).unwrap();
        let command = payload.join(executable_name("trail"));
        executable(&command);
        executable(&payload.join(executable_name("traild")));
        let launcher = root.join(executable_name("trail"));
        #[cfg(windows)]
        executable(&launcher);
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            symlink(format!("versions/{ACTIVE}"), root.join("current")).unwrap();
            symlink("current/installation.json", root.join("installation.json")).unwrap();
            symlink("current/trail", &launcher).unwrap();
            fs::create_dir_all(home.join(".local/bin")).unwrap();
            symlink(&launcher, home.join(".local/bin/trail")).unwrap();
        }
        let record = if cfg!(windows) { &root } else { &payload }.join("installation.json");
        let fixture = Self { _temp: temp, home, root, record, command, launcher };
        fixture.write(&Self::receipt());
        fixture
    }

    fn receipt() -> Value {
        json!({
            "schemaVersion": 1, "source": "native", "active": ACTIVE, "previous": PREVIOUS,
            "version": "1.2.3", "archiveSha256": "a".repeat(64),
            "cliRequested": true, "desktopRequested": false, "pathAdded": cfg!(windows),
        })
    }

    fn write(&self, record: &Value) {
        fs::write(&self.record, serde_json::to_vec(record).unwrap()).unwrap();
    }

    fn link(&self) -> TrailCommandLink {
        let bin = if cfg!(windows) { self.root.clone() } else { self.home.join(".local/bin") };
        let path = std::env::join_paths([bin.as_path(), self.root.as_path(), self.command.parent().unwrap()]).unwrap();
        let mut env = HashMap::new();
        env.insert(if cfg!(windows) { "Path" } else { "PATH" }.to_owned(), path.into_string().unwrap());
        if cfg!(windows) {
            env.insert("LocalAppData".to_owned(), self.home.to_str().unwrap().to_owned());
        } else if cfg!(target_os = "macos") {
            // Keep the host's real apps and Homebrew out of the simulated Linux installation.
            env.insert(TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY.to_owned(), bin.to_str().unwrap().to_owned());
        }
        TrailCommandLink::new(&self.home, env, false, Some(&self.command))
    }
}

#[test]
fn the_launcher_and_physical_command_are_one_installation() {
    let home = NativeHome::new();
    let native = NativeInstallation::at(&home.root).unwrap();
    assert_eq!(native.command(), home.command);
    assert_eq!(native.launcher(), home.launcher);
    let link = home.link();
    let location = link.location().unwrap();
    for path in [&home.command, &home.launcher, &location] {
        assert_eq!(NativeInstallation::for_executable(path).as_ref(), Some(&native));
    }
    assert_eq!(link.state(), TrailCommandLinkState::PointsHere);
    assert!(link.directory_is_on_path());
    assert_eq!(link.first_on_path(), Some(location.clone()));
    let registration = TrailStableExecutable::ensure_command_link(&link, Some(&location), Some(&home.command));
    assert_eq!(registration.path, home.launcher.to_string_lossy());
    assert!(registration.warning.is_none());
    let report = link.report(None);
    assert_eq!(report.target_version.as_deref(), Some("1.2.3"));
    assert_eq!(report.inventory.installations.len(), 1);
    let copy = &report.inventory.installations[0];
    assert!(copy.current && copy.first_on_path);
    assert_eq!(copy.source, "native");
    assert_eq!(copy.command, home.command.to_string_lossy());
    assert_eq!(copy.launcher.as_deref(), home.launcher.to_str());
    assert_eq!(copy.cli_requested, Some(true));
    assert_eq!(copy.desktop_requested, Some(false));
    assert_eq!(copy.path_added, Some(cfg!(windows)));
    assert!(report.inventory.warnings.is_empty());
    assert!(TrailInstallationChannel::Standalone.update_instruction(Some(&home.command)).contains("installer"));
}

#[test]
fn retaining_only_desktop_keeps_the_runtime_and_removing_both_disables_it() {
    let home = NativeHome::new();
    let mut record = NativeHome::receipt();
    record["cliRequested"] = json!(false);
    record["desktopRequested"] = json!(true);
    home.write(&record);
    assert_eq!(NativeInstallation::at(&home.root).unwrap().command(), home.command);
    record["desktopRequested"] = json!(false);
    home.write(&record);
    assert!(NativeInstallation::at(&home.root).is_err());
    assert!(NativeInstallation::for_executable(&home.launcher).is_none());
    assert!(home.command.is_file());
    assert!(
        !home.link().report(None).inventory.warnings.iter().any(|message| message.contains("incomplete or unreadable"))
    );
}

#[test]
fn a_receipt_cannot_choose_an_arbitrary_path_or_hide_invalid_metadata() {
    let home = NativeHome::new();
    for (field, value) in [
        ("active", json!("../other")),
        ("active", json!(ACTIVE.to_uppercase())),
        ("previous", json!(ACTIVE)),
        ("previous", json!("outside")),
        ("source", json!("unknown")),
        ("version", json!("v1.2.3")),
        ("version", json!("1.02.3")),
        ("archiveSha256", json!("g".repeat(64))),
        ("schemaVersion", json!(2)),
        ("extra", json!("unexpected")),
        ("cliRequested", json!(1)),
        ("pathAdded", Value::Null),
    ] {
        let mut record = NativeHome::receipt();
        record[field] = value;
        home.write(&record);
        assert!(NativeInstallation::at(&home.root).is_err(), "accepted {record}");
    }
    let receipt = NativeHome::receipt().to_string();
    fs::write(&home.record, receipt.replacen('{', r#"{"source":"native","#, 1)).unwrap();
    assert!(NativeInstallation::at(&home.root).is_err());
    fs::write(&home.record, receipt + &" ".repeat(16_384)).unwrap();
    assert!(NativeInstallation::at(&home.root).is_err());
    #[cfg(any(target_os = "linux", windows))]
    assert!(
        home.link().report(None).inventory.warnings.iter().any(|message| message.contains("incomplete or unreadable"))
    );
}

#[test]
fn a_generation_requires_its_own_daemon_and_must_be_active() {
    let home = NativeHome::new();
    let old = home.root.join("versions").join(PREVIOUS);
    fs::create_dir(&old).unwrap();
    let stale = old.join(executable_name("trail"));
    executable(&stale);
    executable(&old.join(executable_name("traild")));
    assert!(NativeInstallation::for_executable(&stale).is_none());
    fs::remove_file(home.command.with_file_name(executable_name("traild"))).unwrap();
    assert!(NativeInstallation::at(&home.root).is_err());
}

#[cfg(unix)]
#[test]
fn the_terminal_link_can_be_removed_and_restored_without_pinning_one_generation() {
    let home = NativeHome::new();
    let link = home.link();
    assert_eq!(link.remove().unwrap(), TrailCommandLinkState::Absent);
    let stable = TrailStableExecutable::ensure_command_link(&link, None, Some(&home.command));
    assert_eq!(stable.path, home.launcher.to_string_lossy());
    assert_eq!(link.state(), TrailCommandLinkState::Absent);
    assert_eq!(link.install(false).unwrap(), TrailCommandLinkState::PointsHere);
    assert_eq!(fs::read_link(link.location().unwrap()).unwrap(), home.launcher);
}

#[cfg(unix)]
#[test]
fn a_redirected_daemon_or_selector_is_rejected() {
    use std::os::unix::fs::symlink;
    let home = NativeHome::new();
    let daemon = home.command.with_file_name("traild");
    fs::remove_file(&daemon).unwrap();
    symlink(&home.command, &daemon).unwrap();
    assert!(NativeInstallation::at(&home.root).is_err());
    fs::remove_file(&daemon).unwrap();
    executable(&daemon);
    let current = home.root.join("current");
    fs::remove_file(&current).unwrap();
    symlink("../trail/versions/0123456789abcdef0123456789abcdef", &current).unwrap();
    assert!(NativeInstallation::at(&home.root).is_err());
}

#[cfg(windows)]
#[test]
fn managing_a_link_never_removes_the_windows_launcher() {
    let home = NativeHome::new();
    let link = home.link();
    assert!(link.remove().is_err());
    assert_eq!(link.install(false).unwrap(), TrailCommandLinkState::PointsHere);
    assert_eq!(fs::read(&home.launcher).unwrap(), b"fixture");
    assert_eq!(home.link().location().as_deref(), Some(home.launcher.as_path()));
}
