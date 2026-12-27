//! Names, versions, data folders, build identity and the rules between builds.

use std::path::{Path, PathBuf};

use trail_client::installation::{
    DaemonCoexistence, ExecutableOnDisk, Notice, Replacement, Side, TrailInstallationChannel, TrailProductVersion,
    Verdict, adb_server_record_file, build_identity_of, device_owners_directory, resolve_daemon_executable,
    resources_directory, shared_ios_device_list_file,
};
use trail_host::paths::{TrailPaths, development_key, resolve_data_home};

fn home() -> &'static Path {
    Path::new("/Users/dev")
}

fn environment<'a>(pairs: &'a [(&'a str, &'a str)]) -> impl Fn(&str) -> Option<String> + 'a {
    move |key| pairs.iter().find(|(name, _)| *name == key).map(|(_, value)| (*value).to_owned())
}

fn data_home(pairs: &[(&str, &str)], daemon: &str, development: bool) -> PathBuf {
    resolve_data_home(&environment(pairs), home(), Some(Path::new(daemon)), development)
}

#[test]
fn the_build_version_matches_the_product_version_file() {
    let file = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../VERSION");
    assert_eq!(TrailProductVersion::current().to_string(), std::fs::read_to_string(file).unwrap().trim_end());
}

#[test]
fn product_versions_compare_numerically_and_unknown_versions_sort_first() {
    let version = TrailProductVersion::new;
    assert!(version("dev") < version("0.0.0"));
    assert!(version("1.9.9") < version("1.10.0"));
    assert!(version("1.10.0") < version("2.0.0"));
    let encoded = serde_json::to_string(&version("1.10.0")).unwrap();
    assert_eq!(encoded, "\"1.10.0\"");
    assert_eq!(serde_json::from_str::<TrailProductVersion>(&encoded).unwrap(), version("1.10.0"));
}

#[test]
fn product_roots_retain_their_layout() {
    let paths = TrailPaths::new(home());
    let roots = [
        (paths.runtime(), "runtime"),
        (paths.cache(), "cache"),
        (paths.logs(), "logs"),
        (paths.captures(), "captures"),
        (paths.network_traffic(), "network-traffic"),
        (paths.sessions(), "sessions"),
        (paths.diagnostics(), "diagnostics"),
    ];
    for (root, name) in roots {
        assert_eq!(root, home().join(name));
    }
}

#[test]
fn the_override_always_wins() {
    for development in [false, true] {
        let resolved = data_home(&[("TRAIL_HOME", "/opt/trail-x")], "/a/traild", development);
        assert_eq!(resolved, std::path::absolute("/opt/trail-x").unwrap());
    }
}

#[test]
fn a_release_build_shares_one_folder_whichever_traild_it_runs() {
    let first = data_home(&[], "/Applications/Trail.app/Contents/MacOS/traild", false);
    assert_eq!(first, data_home(&[], "/elsewhere/traild", false));
    if cfg!(target_os = "macos") {
        assert_eq!(first, Path::new("/Users/dev/Library/Application Support/Trail"));
    }
}

#[test]
fn development_builds_get_stable_folders_of_their_own() {
    let one = "/w/a/Executables/.build/debug/traild";
    let a = data_home(&[], one, true);
    assert_ne!(a, data_home(&[], "/w/b/Executables/.build/debug/traild", true));
    assert_eq!(a, data_home(&[], one, true));
    if cfg!(target_os = "macos") {
        assert_eq!(a.parent().unwrap().file_name().unwrap(), "Trail-dev");
    }
    assert_eq!(development_key(Path::new(one)).len(), 16);
}

#[test]
fn a_client_and_the_daemon_it_starts_land_in_the_same_development_folder() {
    let daemon = resolve_daemon_executable(None, Some(Path::new("/w/a/Trail.app/Contents/MacOS/Trail"))).unwrap();
    assert_eq!(daemon, Path::new("/w/a/Trail.app/Contents/MacOS").join(trail_host::process::executable_name("traild")));
    assert_eq!(
        data_home(&[], &daemon.to_string_lossy(), true),
        data_home(&[], "/w/a/Trail.app/Contents/MacOS/traild", true)
    );
}

#[test]
fn a_configured_traild_beats_the_one_beside_the_client() {
    let configured = std::env::temp_dir().join("custom/traild");
    let resolved = resolve_daemon_executable(Some(&configured), Some(Path::new("/w/a/trail")));
    assert_eq!(resolved, Some(configured));
}

#[cfg(unix)]
#[test]
fn the_daemon_is_found_beside_the_installed_command_through_links() {
    use std::os::unix::fs::symlink;
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path().canonicalize().unwrap();
    let installation = root.join("installation");
    std::fs::create_dir_all(&installation).unwrap();
    let command = installation.join("trail");
    std::fs::write(&command, "").unwrap();
    symlink(&command, root.join("direct")).unwrap();
    symlink(root.join("direct"), root.join("chain")).unwrap();
    symlink("installation/trail", root.join("relative")).unwrap();
    for link in ["direct", "chain", "relative"] {
        let daemon = resolve_daemon_executable(None, Some(&root.join(link)));
        assert_eq!(daemon, Some(installation.join("traild")), "{link}");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn a_mach_o_binary_is_known_by_its_uuid() {
    // A universal system binary and this test process's own thin one.
    let universal = build_identity_of(Path::new("/usr/bin/true")).unwrap();
    assert!(universal.starts_with("uuid:"));
    assert_eq!(universal.len(), "uuid:".len() + 32);
    let current = build_identity_of(&std::env::current_exe().unwrap()).unwrap();
    assert!(current.starts_with("uuid:"));
    assert_ne!(current, universal);
}

enum Layout {
    App,
    Bin,
    Build,
    Bare,
}

/// A temporary installation with a small fake executable and library (not Mach-O, so each is known by
/// size and time).
fn installation(layout: &Layout) -> (tempfile::TempDir, PathBuf, PathBuf) {
    let folder = tempfile::tempdir().unwrap();
    let root = folder.path().canonicalize().unwrap();
    let (directory, library) = match layout {
        Layout::App => {
            ("Trail.app/Contents/MacOS", "Trail.app/Contents/Frameworks/TrailKit.framework/Versions/A/TrailKit")
        }
        Layout::Build => ("debug", "debug/libTrailKit.dylib"),
        Layout::Bin | Layout::Bare => ("bin", "lib/libTrailKit.dylib"),
    };
    let executable = root.join(directory).join("traild");
    let library = root.join(library);
    std::fs::create_dir_all(executable.parent().unwrap()).unwrap();
    std::fs::write(&executable, "executable").unwrap();
    if !matches!(layout, Layout::Bare) {
        std::fs::create_dir_all(library.parent().unwrap()).unwrap();
        std::fs::write(&library, "lib-one").unwrap();
    }
    (folder, executable, library)
}

/// The executable's identity and the library's, once each: what the daemon registers.
fn joined(executable: &Path, library: &Path) -> String {
    let own = |path| build_identity_of(path).unwrap().split('|').next().unwrap().to_owned();
    format!("{}|{}", own(executable), own(library))
}

#[test]
fn the_identity_covers_the_library() {
    let (_folder, executable, library) = installation(&Layout::Bin);
    let first = build_identity_of(&executable).unwrap();
    assert_eq!(build_identity_of(&executable).unwrap(), first);
    assert!(first.contains('|'));

    std::fs::write(&library, "lib-two-longer").unwrap();
    let second = build_identity_of(&executable).unwrap();
    assert_ne!(second, first);
    assert!(second.starts_with(&format!("{}|", first.split('|').next().unwrap())));
}

#[test]
fn an_executable_with_no_library_is_known_by_its_own_identity() {
    let (_folder, executable, _) = installation(&Layout::Bare);
    let alone = trail_host::identity::build_identity_of(&executable).unwrap();
    assert_eq!(build_identity_of(&executable), Some(alone.clone()));
    assert!(!alone.contains('|'));
}

#[test]
fn the_app_layout_finds_the_framework_and_its_resources_in_contents() {
    let (_folder, executable, library) = installation(&Layout::App);
    assert_eq!(build_identity_of(&executable), Some(joined(&executable, &library)));
    let resources = resources_directory(&executable).unwrap();
    assert!(resources.ends_with("Contents/Resources"));
}

#[test]
fn the_cli_only_layout_keeps_resources_in_bin_and_the_library_in_lib() {
    let (_folder, executable, library) = installation(&Layout::Bin);
    assert_eq!(build_identity_of(&executable), Some(joined(&executable, &library)));
    let resources = resources_directory(&executable).unwrap();
    assert_eq!(std::fs::canonicalize(resources).unwrap(), std::fs::canonicalize(executable.parent().unwrap()).unwrap());
}

#[test]
fn the_build_folder_layout_finds_the_library_beside_the_executable() {
    let (_folder, executable, library) = installation(&Layout::Build);
    assert_eq!(build_identity_of(&executable), Some(joined(&executable, &library)));
}

#[test]
fn a_file_that_is_not_mach_o_is_known_by_size_and_time_and_a_missing_one_by_nothing() {
    let folder = tempfile::tempdir().unwrap();
    let file = folder.path().join("identity.txt");
    std::fs::write(&file, "not a binary").unwrap();
    assert!(build_identity_of(&file).unwrap().starts_with("file:12-"));
    assert_eq!(build_identity_of(&file.with_extension("gone")), None);
}

#[test]
fn every_trail_meets_in_one_owners_folder() {
    let plain = device_owners_directory(&environment(&[]), home());
    assert_eq!(plain, device_owners_directory(&environment(&[("TRAIL_HOME", "/Users/dev/.trail-x")]), home()));
    if cfg!(target_os = "macos") {
        assert_eq!(plain, Path::new("/Users/dev/Library/Application Support/Trail-devices"));
    }
    let overridden = [("TRAIL_DEVICE_OWNERS_DIR", "/elsewhere/owners")];
    assert_eq!(device_owners_directory(&environment(&overridden), home()), Path::new("/elsewhere/owners"));
}

#[test]
fn the_shared_iphone_list_is_one_file_and_an_isolated_home_has_none() {
    let plain = shared_ios_device_list_file(&environment(&[]), home()).unwrap();
    if cfg!(target_os = "macos") {
        assert_eq!(plain, Path::new("/Users/dev/Library/Application Support/Trail-shared/ios-devices.json"));
    }
    assert_eq!(plain.file_name().unwrap(), "ios-devices.json");
    let isolated = [("TRAIL_HOME", "/Users/dev/.trail-x")];
    assert_eq!(shared_ios_device_list_file(&environment(&isolated), home()), None);
}

#[test]
fn the_adb_server_record_is_one_file_with_an_override() {
    let plain = adb_server_record_file(&environment(&[]), home());
    assert_eq!(plain, adb_server_record_file(&environment(&[("TRAIL_HOME", "/Users/dev/.trail-x")]), home()));
    if cfg!(target_os = "macos") {
        assert_eq!(plain, Path::new("/Users/dev/Library/Application Support/Trail-adb-server.json"));
    }
    let overridden = [("TRAIL_ADB_SERVER_RECORD", "/elsewhere/adb.json")];
    assert_eq!(adb_server_record_file(&environment(&overridden), home()), Path::new("/elsewhere/adb.json"));
}

// Coexistence between builds.

fn side(version: Option<&str>, major: u16, minor: u16, identity: &str, executable: Option<&str>) -> Side {
    Side {
        product_version: version.map(TrailProductVersion::new),
        protocol_major: major,
        protocol_minor: minor,
        build_identity: Some(identity.to_owned()),
        executable: executable.map(str::to_owned),
    }
}

fn installed() -> Side {
    side(Some("1.2.0"), 1, 3, "installed", Some("/installed/traild"))
}

#[test]
fn coexistence_rules_apply_in_order() {
    let client = Side { build_identity: Some("client".into()), ..installed() };
    let version = |value: &str| Side { product_version: Some(TrailProductVersion::new(value)), ..installed() };
    let major = |major: u16| Side { protocol_major: major, ..installed() };
    let cases = [
        (client.clone(), true, true, Verdict::Use),
        (version("2.0.0"), true, true, Verdict::Replace(Replacement::DevelopmentBuild)),
        (Side { protocol_major: 2, ..client.clone() }, false, false, Verdict::Use),
        (major(2), false, false, Verdict::Replace(Replacement::Orphan)),
        (major(0), false, true, Verdict::Replace(Replacement::Upgrade)),
        (major(2), false, true, Verdict::BlockedByNewer),
        (
            Side { product_version: None, executable: None, ..installed() },
            false,
            true,
            Verdict::Replace(Replacement::Upgrade),
        ),
        (Side { protocol_minor: 9, ..version("1.1.0") }, false, true, Verdict::Replace(Replacement::Upgrade)),
        (version("1.3.0"), false, true, Verdict::UseWithNotice(Notice::NewerDaemon)),
        (Side { protocol_minor: 2, ..version("1.3.0") }, false, true, Verdict::BlockedByNewer),
        (Side { protocol_minor: 4, ..installed() }, false, true, Verdict::BlockedByNewer),
        (installed(), false, true, Verdict::UseWithNotice(Notice::SameVersionOtherBuild)),
    ];
    for (index, (daemon, development, exists, expected)) in cases.into_iter().enumerate() {
        let on_disk = |_: &str| {
            if exists { ExecutableOnDisk::Present(daemon.build_identity.clone()) } else { ExecutableOnDisk::Missing }
        };
        assert_eq!(DaemonCoexistence::verdict(&client, &daemon, development, &on_disk), expected, "case {index}");
    }
}

#[test]
fn a_daemon_whose_executable_was_replaced_on_disk_is_replaced() {
    let client = Side { build_identity: Some("new".into()), ..installed() };
    let daemon = Side { build_identity: Some("old".into()), ..installed() };
    let verdict = |daemon: &Side, on_disk: Option<&str>| {
        DaemonCoexistence::verdict(&client, daemon, false, &|_| ExecutableOnDisk::Present(on_disk.map(str::to_owned)))
    };
    assert_eq!(verdict(&daemon, Some("new")), Verdict::Replace(Replacement::ReplacedOnDisk));
    // A newer daemon is replaced too when its own binary is gone from under it.
    let newer = Side { product_version: Some(TrailProductVersion::new("1.3.0")), ..daemon.clone() };
    assert_eq!(verdict(&newer, Some("other")), Verdict::Replace(Replacement::ReplacedOnDisk));
    // An unreadable identity keeps the version rules.
    assert_eq!(verdict(&daemon, None), Verdict::UseWithNotice(Notice::SameVersionOtherBuild));
}

#[test]
fn installed_releases_never_replace_one_another() {
    let mut releases = Vec::new();
    for version in ["1.1.0", "1.2.0", "1.3.0"] {
        for major in [1, 2] {
            for minor in [2, 3] {
                for identity in ["a", "b"] {
                    releases.push(side(Some(version), major, minor, identity, Some("/installed/traild")));
                }
            }
        }
    }
    let replaces = |client: &Side, daemon: &Side| {
        let verdict = DaemonCoexistence::verdict(client, daemon, false, &|_| {
            ExecutableOnDisk::Present(daemon.build_identity.clone())
        });
        matches!(verdict, Verdict::Replace(_))
    };
    for client in &releases {
        for daemon in &releases {
            assert!(!(replaces(client, daemon) && replaces(daemon, client)), "{client:?} {daemon:?}");
        }
    }
}

#[test]
fn the_channel_follows_the_installed_layout() {
    let paths = [
        ("/opt/homebrew/Cellar/trail/1.2.0/libexec/traild", TrailInstallationChannel::Homebrew),
        ("/opt/homebrew/Caskroom/trail/1.2.0/Trail.app/Contents/MacOS/traild", TrailInstallationChannel::Homebrew),
        ("/Applications/Trail.app/Contents/MacOS/traild", TrailInstallationChannel::App),
        ("/opt/trail/libexec/traild", TrailInstallationChannel::Standalone),
    ];
    for (path, expected) in paths {
        assert_eq!(TrailInstallationChannel::detect(Some(Path::new(path))), expected);
    }
    assert_eq!(
        TrailInstallationChannel::Homebrew.update_instruction(Some(Path::new(paths[1].0))),
        "brew upgrade --cask trail"
    );
}
