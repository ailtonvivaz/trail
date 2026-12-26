use std::collections::HashSet;
use std::path::{Path, PathBuf};

use trail_android::command::CommandTermination;
use trail_android::tooling::*;

struct Stub {
    executables: HashSet<String>,
}

fn stub(paths: &[&str]) -> HostToolResolver<Stub> {
    HostToolResolver::new(Stub { executables: paths.iter().map(|path| (*path).to_owned()).collect() })
}

impl HostToolFileSystem for Stub {
    fn is_executable_file(&self, path: &Path, platform: HostPlatform) -> bool {
        let path = path.to_string_lossy();
        if platform == HostPlatform::Windows {
            return self.executables.iter().any(|candidate| candidate.eq_ignore_ascii_case(&path));
        }
        self.executables.contains(path.as_ref())
    }
}

fn posix(variables: &[(&str, &str)]) -> HostEnvironment {
    HostEnvironment::new(variables.iter().copied(), HostPlatform::Posix)
}

fn paths(attempts: &[SearchAttempt]) -> Vec<String> {
    attempts.iter().map(|attempt| attempt.path.to_string_lossy().into_owned()).collect()
}

fn text(tool: &ResolvedHostTool) -> String {
    tool.executable_path.to_string_lossy().into_owned()
}

#[test]
fn explicit_tool_paths_take_precedence_over_sdk_and_path_candidates() {
    let resolution = stub(&["/configured/adb", "/configured/emulator"])
        .resolve(
            &HostToolOverrides {
                adb_path: Some("/configured/adb".into()),
                emulator_path: Some("/configured/emulator".into()),
            },
            &posix(&[("ANDROID_HOME", "/sdk"), ("PATH", "/usr/bin:/bin")]),
        )
        .unwrap();
    assert_eq!(text(&resolution.adb), "/configured/adb");
    assert_eq!(resolution.adb.source, HostToolSource::ExplicitOverride);
    assert_eq!(paths(&resolution.adb.search_attempts), ["/configured/adb"]);
    assert_eq!(text(&resolution.emulator), "/configured/emulator");
    assert_eq!(resolution.emulator.source, HostToolSource::ExplicitOverride);
}

#[test]
fn an_unavailable_explicit_override_fails_without_silently_falling_back() {
    let error = stub(&["/sdk/platform-tools/adb"])
        .resolve_tool(HostTool::Adb, Some(Path::new("/configured/missing-adb")), &posix(&[("ANDROID_HOME", "/sdk")]))
        .unwrap_err();
    assert_eq!(error.code(), "android_host_tool_override_unavailable");
    assert_eq!(paths(&error.search_attempts), ["/configured/missing-adb"]);
}

#[test]
fn android_home_precedes_android_sdk_root_and_path() {
    let resolution = stub(&[
        "/home-sdk/platform-tools/adb",
        "/home-sdk/emulator/emulator",
        "/root-sdk/platform-tools/adb",
        "/tools/adb",
    ])
    .resolve(
        &HostToolOverrides::default(),
        &posix(&[("ANDROID_HOME", "/home-sdk/"), ("ANDROID_SDK_ROOT", "/root-sdk"), ("PATH", "/tools:/usr/bin")]),
    )
    .unwrap();
    assert_eq!(text(&resolution.adb), "/home-sdk/platform-tools/adb");
    assert_eq!(resolution.adb.source, HostToolSource::AndroidHome);
    assert_eq!(text(&resolution.emulator), "/home-sdk/emulator/emulator");
    assert_eq!(resolution.emulator.source, HostToolSource::AndroidHome);
    assert_eq!(resolution.sdk_root_path(), PathBuf::from("/home-sdk"));
}

#[test]
fn android_sdk_root_is_used_when_android_home_candidates_are_unavailable() {
    let resolved = stub(&["/root-sdk/platform-tools/adb"])
        .resolve_tool(
            HostTool::Adb,
            None,
            &posix(&[("ANDROID_HOME", "/stale-sdk"), ("ANDROID_SDK_ROOT", "/root-sdk"), ("PATH", "/tools")]),
        )
        .unwrap();
    assert_eq!(text(&resolved), "/root-sdk/platform-tools/adb");
    assert_eq!(resolved.source, HostToolSource::AndroidSdkRoot);
    // The loose stub adb in an explicit SDK root wins at once.
    assert_eq!(paths(&resolved.search_attempts), ["/stale-sdk/platform-tools/adb", "/root-sdk/platform-tools/adb"]);
}

#[test]
fn path_is_searched_in_order_after_sdk_layouts() {
    let resolved = stub(&["/second/emulator"])
        .resolve_tool(HostTool::Emulator, None, &posix(&[("PATH", "/first:/second:/third")]))
        .unwrap();
    assert_eq!(text(&resolved), "/second/emulator");
    assert_eq!(resolved.source, HostToolSource::Path(1));
    assert_eq!(paths(&resolved.search_attempts), ["/first/emulator", "/second/emulator"]);
}

// Measured: an app opened from the Dock gets launchd's environment (HOME, a minimal PATH, no
// ANDROID_HOME) and reported "Android: not configured" with the SDK in ~/Library/Android/sdk.
#[test]
fn the_android_studio_default_sdk_is_found_when_the_environment_names_none() {
    let resolution =
        stub(&["/Users/u/Library/Android/sdk/platform-tools/adb", "/Users/u/Library/Android/sdk/emulator/emulator"])
            .resolve(&HostToolOverrides::default(), &posix(&[("HOME", "/Users/u"), ("PATH", "/usr/bin:/bin")]))
            .unwrap();
    assert_eq!(text(&resolution.adb), "/Users/u/Library/Android/sdk/platform-tools/adb");
    assert_eq!(resolution.adb.source, HostToolSource::KnownLocation);
    assert_eq!(text(&resolution.emulator), "/Users/u/Library/Android/sdk/emulator/emulator");
    assert_eq!(
        paths(&resolution.emulator.search_attempts),
        ["/usr/bin/emulator", "/bin/emulator", "/Users/u/Library/Android/sdk/emulator/emulator"]
    );
}

#[test]
fn the_environment_and_path_still_precede_the_known_location() {
    let resolution = stub(&[
        "/custom-sdk/platform-tools/adb",
        "/Users/u/Library/Android/sdk/platform-tools/adb",
        "/tools/emulator",
        "/Users/u/Library/Android/sdk/emulator/emulator",
    ])
    .resolve(
        &HostToolOverrides::default(),
        &posix(&[("HOME", "/Users/u"), ("ANDROID_HOME", "/custom-sdk"), ("PATH", "/tools")]),
    )
    .unwrap();
    assert_eq!(resolution.adb.source, HostToolSource::AndroidHome);
    assert_eq!(text(&resolution.emulator), "/tools/emulator");
    assert_eq!(resolution.emulator.source, HostToolSource::Path(0));
}

#[test]
fn linux_and_windows_known_locations_follow_android_studios_defaults() {
    let linux = stub(&["/home/u/Android/Sdk/platform-tools/adb"])
        .resolve_tool(HostTool::Adb, None, &posix(&[("HOME", "/home/u")]))
        .unwrap();
    assert_eq!(text(&linux), "/home/u/Android/Sdk/platform-tools/adb");
    assert_eq!(linux.source, HostToolSource::KnownLocation);

    let environment = HostEnvironment::new([("LocalAppData", "C:\\Users\\u\\AppData\\Local")], HostPlatform::Windows);
    let windows = stub(&["C:\\Users\\u\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe"])
        .resolve_tool(HostTool::Adb, None, &environment)
        .unwrap();
    assert_eq!(text(&windows), "C:\\Users\\u\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe");
    assert_eq!(windows.source, HostToolSource::KnownLocation);
}

#[test]
fn windows_uses_case_insensitive_environment_keys_separators_and_exe_names() {
    let environment = HostEnvironment::new(
        [("android_home", "C:\\Android\\Sdk\\"), ("Path", "C:\\Windows\\System32;D:\\Tools")],
        HostPlatform::Windows,
    );
    let resolution = stub(&["C:\\Android\\Sdk\\platform-tools\\adb.exe", "D:\\Tools\\emulator.exe"])
        .resolve(&HostToolOverrides::default(), &environment)
        .unwrap();
    assert_eq!(text(&resolution.adb), "C:\\Android\\Sdk\\platform-tools\\adb.exe");
    assert_eq!(resolution.adb.source, HostToolSource::AndroidHome);
    assert_eq!(text(&resolution.emulator), "D:\\Tools\\emulator.exe");
    assert_eq!(resolution.emulator.source, HostToolSource::Path(1));
}

#[test]
fn not_found_errors_retain_every_inspected_path_for_diagnostics() {
    let error = stub(&[])
        .resolve_tool(HostTool::Adb, None, &posix(&[("ANDROID_HOME", "/sdk"), ("PATH", "/one:/two")]))
        .unwrap_err();
    assert_eq!(error.code(), "android_host_tool_not_found");
    assert_eq!(error.tool, HostTool::Adb);
    assert_eq!(
        paths(&error.search_attempts),
        ["/sdk/platform-tools/adb", "/one/adb", "/two/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
    );
    assert!(error.to_string().contains("/sdk/platform-tools/adb"));
}

#[test]
fn only_exit_status_zero_succeeds() {
    assert!(CommandTermination::Exited(0).succeeded());
    assert!(!CommandTermination::Exited(1).succeeded());
    assert!(!CommandTermination::Signaled(9).succeeded());
}

#[test]
fn package_manager_folders_are_a_fallback_after_the_path_for_adb_only() {
    let resolver = stub(&["/opt/homebrew/bin/adb", "/opt/homebrew/bin/emulator"]);
    let environment = posix(&[("PATH", "/usr/bin:/bin")]);
    let adb = resolver.resolve_tool(HostTool::Adb, None, &environment).unwrap();
    assert_eq!(text(&adb), "/opt/homebrew/bin/adb");
    assert_eq!(adb.source, HostToolSource::PackageManager(0));
    assert!(resolver.resolve_tool(HostTool::Emulator, None, &environment).is_err());
}

fn failure(variables: &[(&str, &str)], executables: &[&str], adb_override: Option<&str>) -> HostToolResolutionError {
    stub(executables)
        .resolve(
            &HostToolOverrides { adb_path: adb_override.map(PathBuf::from), emulator_path: None },
            &posix(variables),
        )
        .unwrap_err()
}

#[test]
fn no_adb_anywhere_and_no_sdk_root_is_an_absent_sdk() {
    let variables = [("PATH", "/usr/bin")];
    assert!(failure(&variables, &[], None).indicates_absent_sdk(&posix(&variables), |_| false));
}

#[test]
fn an_existing_sdk_root_without_adb_a_bad_override_or_a_missing_emulator_is_broken() {
    let rooted = [("ANDROID_HOME", "/sdk")];
    let exists = |path: &str| path == "/sdk";
    assert!(!failure(&rooted, &[], None).indicates_absent_sdk(&posix(&rooted), exists));
    let overridden = failure(&[], &[], Some("/missing/adb"));
    assert!(!overridden.indicates_absent_sdk(&posix(&[]), |_| false));
    let partial = failure(&rooted, &["/sdk/platform-tools/adb"], None);
    assert!(!partial.indicates_absent_sdk(&posix(&rooted), exists));
}

#[test]
fn the_known_sdk_location_on_disk_without_the_emulator_is_a_partial_sdk() {
    let variables = [("HOME", "/Users/u"), ("PATH", "/usr/bin")];
    let error = failure(&variables, &["/Users/u/Library/Android/sdk/platform-tools/adb"], None);
    assert!(!error.indicates_absent_sdk(&posix(&variables), |path| path == "/Users/u/Library/Android/sdk"));
    assert!(error.indicates_absent_sdk(&posix(&variables), |_| false));
}

// Measured: Homebrew's android-platform-tools gives adb in /opt/homebrew/bin while ANDROID_HOME
// still names a removed SDK; that host has no Android emulator.
#[test]
fn adb_alone_on_the_path_with_no_sdk_root_on_disk_is_no_emulator_sdk() {
    let variables = [("ANDROID_HOME", "/gone/sdk"), ("PATH", "/opt/homebrew/bin")];
    let error = failure(&variables, &["/opt/homebrew/bin/adb"], None);
    assert!(error.indicates_absent_sdk(&posix(&variables), |_| false));
}

/// adb layouts on a temp disk: Homebrew cask (symlink into the Caskroom), loose binary, SDK. Unix
/// only: they need the executable bit and symlinks.
#[cfg(unix)]
mod on_disk {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    fn write_adb(folder: &Path, revision: Option<&str>) -> PathBuf {
        std::fs::create_dir_all(folder).unwrap();
        let adb = folder.join("adb");
        std::fs::write(&adb, "binary").unwrap();
        std::fs::set_permissions(&adb, std::fs::Permissions::from_mode(0o755)).unwrap();
        if let Some(revision) = revision {
            let properties = format!("Pkg.UserSrc=false\nPkg.Revision={revision}\n");
            std::fs::write(folder.join("source.properties"), properties).unwrap();
        }
        adb
    }

    fn resolve(variables: &[(&str, &str)]) -> ResolvedHostTool {
        let mut environment = posix(variables);
        // The real package managers of the machine must not take part.
        environment.package_manager_directories.clear();
        HostToolResolver::<LocalHostToolFileSystem>::default().resolve_tool(HostTool::Adb, None, &environment).unwrap()
    }

    fn folder_of(path: &Path) -> &str {
        path.parent().unwrap().to_str().unwrap()
    }

    #[test]
    fn a_symlink_into_a_platform_tools_folder_with_source_properties_is_revisioned() {
        let root = tempfile::tempdir().unwrap();
        let real = write_adb(&root.path().join("Caskroom/37.0.1/platform-tools"), Some("37.0.1"));
        std::fs::create_dir_all(root.path().join("bin")).unwrap();
        let link = root.path().join("bin/adb");
        std::os::unix::fs::symlink(real, &link).unwrap();
        assert_eq!(AdbInstallation::inspect(&link).revision(), Some("37.0.1"));
    }

    #[test]
    fn a_loose_adb_and_a_missing_one_are_loose() {
        let root = tempfile::tempdir().unwrap();
        let adb = write_adb(&root.path().join("tools"), None);
        assert_eq!(AdbInstallation::inspect(&adb), AdbInstallation::Loose);
        assert_eq!(AdbInstallation::inspect(&root.path().join("nowhere/adb")), AdbInstallation::Loose);
    }

    #[test]
    fn a_source_properties_of_another_package_does_not_make_the_folder_platform_tools() {
        let root = tempfile::tempdir().unwrap();
        let adb = write_adb(&root.path().join("x"), None);
        std::fs::write(root.path().join("x/source.properties"), "Pkg.Path=emulator\nPkg.Revision=35.4.9\n").unwrap();
        assert_eq!(AdbInstallation::inspect(&adb), AdbInstallation::Loose);
    }

    #[test]
    fn an_adb_in_a_real_folder_beats_a_loose_one_that_comes_first_on_the_path() {
        let root = tempfile::tempdir().unwrap();
        let loose = write_adb(&root.path().join("loose"), None);
        let sdk = write_adb(&root.path().join("home/Library/Android/sdk/platform-tools"), Some("37.0.1"));
        let home = root.path().join("home");
        let resolved = resolve(&[("PATH", folder_of(&loose)), ("HOME", home.to_str().unwrap())]);
        assert_eq!(resolved.executable_path, sdk);
        assert_eq!(resolved.source, HostToolSource::KnownLocation);
    }

    #[test]
    fn a_loose_adb_alone_is_used_and_the_first_on_the_path_wins() {
        let root = tempfile::tempdir().unwrap();
        let first = write_adb(&root.path().join("a"), None);
        let second = write_adb(&root.path().join("b"), None);
        let path = format!("{}:{}", folder_of(&first), folder_of(&second));
        let home = root.path().join("home");
        let resolved = resolve(&[("PATH", &path), ("HOME", home.to_str().unwrap())]);
        assert_eq!(resolved.executable_path, first);
        assert_eq!(resolved.source, HostToolSource::Path(0));
    }

    #[test]
    fn android_home_stays_explicit() {
        let root = tempfile::tempdir().unwrap();
        let sdk = write_adb(&root.path().join("sdk/platform-tools"), None);
        let other = write_adb(&root.path().join("other"), Some("36.0.0"));
        let home = root.path().join("sdk");
        let resolved = resolve(&[("ANDROID_HOME", home.to_str().unwrap()), ("PATH", folder_of(&other))]);
        assert_eq!(resolved.executable_path, sdk);
        assert_eq!(resolved.source, HostToolSource::AndroidHome);
    }
}

/// Binds a process-wide value, so both cases are one test. Unix only: it reads the environment a
/// child got through `/usr/bin/env`.
#[cfg(unix)]
#[tokio::test]
async fn adb_mdns_follows_the_users_wifi_gesture() {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::Duration;
    use trail_android::command::*;

    async fn environment(extra: &[(&str, &str)]) -> String {
        let mut command = AndroidCommand::new("/usr/bin/env", Vec::<String>::new());
        command.environment = extra.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
        SubprocessRunner.run(command, Duration::from_secs(10)).await.unwrap().standard_output
    }

    // Nothing bound means off.
    assert!(environment(&[]).await.contains("ADB_MDNS=0"));
    let granted = Arc::new(AtomicBool::new(false));
    let intent = Arc::clone(&granted);
    bind_mdns_intent(move || intent.load(Ordering::SeqCst));

    let overrides: Vec<(String, String)> = mdns_overrides().into_iter().collect();
    assert_eq!(overrides, [("ADB_MDNS".into(), "0".into()), ("ADB_MDNS_OPENSCREEN".into(), "0".into())]);
    let before = environment(&[]).await;
    assert!(before.contains("ADB_MDNS=0"));
    assert!(before.contains("ADB_MDNS_OPENSCREEN=0"));
    let own = environment(&[("ADB_MDNS", "1")]).await;
    assert!(own.contains("ADB_MDNS=1"));
    assert!(!own.contains("ADB_MDNS=0"));

    granted.store(true, Ordering::SeqCst);
    assert!(mdns_overrides().is_empty());
    assert!(!environment(&[]).await.contains("ADB_MDNS=0"));
}

#[test]
fn commands_preserve_the_executable_and_argv_as_separate_values() {
    let arguments = ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"];
    let mut command = trail_android::command::AndroidCommand::new("/sdk/platform-tools/adb", arguments);
    command.environment.insert("ADB_TRACE".to_owned(), "transport".to_owned());

    assert_eq!(command.executable, Path::new("/sdk/platform-tools/adb"));
    assert_eq!(command.arguments, arguments);
    assert_eq!(command.environment.into_iter().collect::<Vec<_>>(), [("ADB_TRACE".to_owned(), "transport".to_owned())]);
}
