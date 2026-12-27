//! Where `traild` finds the Runner sources, the Android Runner's artifacts and the microphone
//! driver: in a shipped app, in an unbundled installation and in a development build.

use std::path::{Path, PathBuf};

use trail_daemon::boot::TrailDaemonConfiguration;
use trail_host::paths::{resolving_symlinks, resources_directory};

const RESOURCES: &str = "/Applications/Trail.app/Contents/Resources";
const BUNDLED_ANDROID: &str = "/Applications/Trail.app/Contents/Resources/runners/android";
const WORKTREE_ROOT: &str = "/work/Trail";

/// `path` as this system writes an absolute path: Windows adds the drive.
fn absolute(path: &str) -> PathBuf {
    std::path::absolute(path).unwrap()
}

fn sources(name: &str, override_path: Option<&str>, exists: &dyn Fn(&Path) -> bool) -> PathBuf {
    TrailDaemonConfiguration::runner_sources(
        name,
        override_path,
        false,
        Some(Path::new(RESOURCES)),
        &TrailDaemonConfiguration::development_package_root(),
        exists,
    )
}

#[test]
fn the_environment_wins_over_everything() {
    assert_eq!(sources("ios", Some("/somewhere/else"), &|_| true), absolute("/somewhere/else"));
}

#[test]
fn a_shipped_app_takes_the_sources_it_carries_not_the_authors_worktree() {
    let resolved = sources("ios", None, &|path| {
        path.starts_with(absolute("/Applications/Trail.app")) || path.starts_with("/Applications/Trail.app")
    });
    assert_eq!(resolved, absolute("/Applications/Trail.app/Contents/Resources/runners/ios"));
}

#[test]
fn each_platform_resolves_to_its_own_folder() {
    assert!(sources("android", None, &|_| true).ends_with("Contents/Resources/runners/android"));
}

#[test]
fn a_development_build_falls_back_to_the_package_root() {
    let resolved = sources("ios", None, &|_| false);
    assert!(resolved.ends_with("ios"));
    assert!(!resolved.starts_with("/Applications/Trail.app"));
}

#[test]
fn a_debug_desktop_takes_the_worktrees_ios_runner_sources_over_its_build_copy() {
    let worktree = Path::new("/work/trail");
    let resources = Some(Path::new(RESOURCES));
    let resolve = |override_path: Option<&str>, exists: &dyn Fn(&Path) -> bool| {
        TrailDaemonConfiguration::runner_sources("ios", override_path, true, resources, worktree, exists)
    };
    assert_eq!(resolve(None, &|_| true), absolute("/work/trail/ios"));
    assert_eq!(
        resolve(None, &|path| path.starts_with(absolute("/Applications/Trail.app"))
            || path.starts_with("/Applications/Trail.app")),
        absolute("/Applications/Trail.app/Contents/Resources/runners/ios")
    );
    assert_eq!(resolve(Some("/somewhere/else"), &|_| true), absolute("/somewhere/else"));
}

#[test]
fn no_bundle_at_all_is_not_a_crash() {
    let resolved = TrailDaemonConfiguration::runner_sources(
        "ios",
        None,
        false,
        None,
        &TrailDaemonConfiguration::development_package_root(),
        &|_| true,
    );
    assert!(resolved.ends_with("ios"));
}

fn artifacts(
    source_directory: &str,
    source_override: Option<&str>,
    artifacts_override: Option<&str>,
    development: bool,
    packaged: &dyn Fn(&Path) -> bool,
) -> PathBuf {
    TrailDaemonConfiguration::android_development_artifacts(
        Path::new(source_directory),
        source_override,
        artifacts_override,
        development,
        Path::new(WORKTREE_ROOT),
        packaged,
    )
}

#[test]
fn a_development_build_prefers_the_worktree_apk_over_the_bundled_one() {
    let resolved = artifacts(BUNDLED_ANDROID, None, None, true, &|path| path.starts_with("/work/Trail/"));
    assert_eq!(resolved, PathBuf::from("/work/Trail/android/app/build/trail-artifacts"));
}

#[test]
fn without_a_packaged_worktree_apk_the_bundled_tree_answers() {
    let resolved = artifacts(BUNDLED_ANDROID, None, None, true, &|_| false);
    assert!(resolved.starts_with("/Applications/Trail.app/"));
    assert!(resolved.ends_with("app/build/trail-artifacts"));
}

#[test]
fn a_shipped_build_never_reads_the_path_baked_from_the_authors_machine() {
    assert!(artifacts(BUNDLED_ANDROID, None, None, false, &|_| true).starts_with("/Applications/Trail.app/"));
}

#[test]
fn the_artifacts_override_always_wins_shipped_or_not() {
    for development in [true, false] {
        let resolved = artifacts(BUNDLED_ANDROID, None, Some("/custom/artifacts"), development, &|_| true);
        assert_eq!(resolved, absolute("/custom/artifacts"));
    }
}

#[test]
fn the_source_override_pins_one_tree_and_turns_the_worktree_preference_off() {
    let resolved = artifacts("/pinned/android", Some("/pinned/android"), None, true, &|_| true);
    assert_eq!(resolved, PathBuf::from("/pinned/android/app/build/trail-artifacts"));
}

#[test]
fn a_shipped_app_installs_the_microphone_driver_it_carries() {
    let resources = Some(Path::new(RESOURCES));
    assert_eq!(
        TrailDaemonConfiguration::microphone_driver_bundle(None, resources, &|_| true),
        Some(absolute("/Applications/Trail.app/Contents/Library/Audio/TrailMicrophone.driver"))
    );
    assert_eq!(TrailDaemonConfiguration::microphone_driver_bundle(None, resources, &|_| false), None);
    assert_eq!(
        TrailDaemonConfiguration::microphone_driver_bundle(None, Some(Path::new("/usr/local/bin")), &|_| true),
        None
    );
    assert_eq!(
        TrailDaemonConfiguration::microphone_driver_bundle(Some("/tmp/driver"), resources, &|_| false),
        Some(absolute("/tmp/driver"))
    );
}

/// An unbundled installation: the executables and the Runner sources in `libexec/trail`, the
/// command linked from `bin`.
struct Prefix {
    _root: tempfile::TempDir,
    libexec: PathBuf,
    command: PathBuf,
    #[cfg_attr(not(unix), expect(dead_code, reason = "only Unix links the command"))]
    link: PathBuf,
}

impl Prefix {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let base = resolving_symlinks(root.path());
        let libexec = base.join("libexec").join("trail");
        for directory in ["runners/ios", "runners/android/Artifacts"] {
            std::fs::create_dir_all(libexec.join(directory)).unwrap();
        }
        let command = libexec.join("trail");
        std::fs::write(&command, "#!/bin/sh\n").unwrap();
        std::fs::write(libexec.join("traild"), "#!/bin/sh\n").unwrap();
        let bin = base.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let link = bin.join("trail");
        #[cfg(unix)]
        std::os::unix::fs::symlink("../libexec/trail/trail", &link).unwrap();
        #[cfg(not(unix))]
        std::fs::copy(&command, &link).unwrap();
        Self { _root: root, libexec, command, link }
    }
}

#[test]
fn without_a_bundle_the_resources_folder_is_the_folder_of_the_real_executable() {
    let prefix = Prefix::new();
    assert_eq!(resources_directory(Some(&prefix.command)), Some(prefix.libexec.clone()));
    #[cfg(unix)]
    assert_eq!(resources_directory(Some(&prefix.link)), Some(prefix.libexec.clone()));
    assert_eq!(resources_directory(None), None);
}

#[cfg(unix)]
#[test]
fn the_runner_sources_are_found_under_libexec_through_the_link() {
    let prefix = Prefix::new();
    let resources = resources_directory(Some(&prefix.link));
    let root = TrailDaemonConfiguration::development_package_root();
    let ios = TrailDaemonConfiguration::runner_sources(
        "ios",
        None,
        false,
        resources.as_deref(),
        &root,
        &TrailDaemonConfiguration::directory_exists,
    );
    let android = TrailDaemonConfiguration::runner_sources(
        "android",
        None,
        false,
        resources.as_deref(),
        &root,
        &TrailDaemonConfiguration::directory_exists,
    );
    assert_eq!(ios, prefix.libexec.join("runners/ios"));
    assert_eq!(android, prefix.libexec.join("runners/android"));
}

#[cfg(unix)]
#[test]
fn the_packaged_android_artifacts_come_from_beside_the_sources_in_a_shipped_build() {
    let prefix = Prefix::new();
    let resources = resources_directory(Some(&prefix.link));
    let root = TrailDaemonConfiguration::development_package_root();
    let android = TrailDaemonConfiguration::runner_sources(
        "android",
        None,
        false,
        resources.as_deref(),
        &root,
        &TrailDaemonConfiguration::directory_exists,
    );
    let artifacts = TrailDaemonConfiguration::android_development_artifacts(
        &android,
        None,
        None,
        false,
        &root,
        &TrailDaemonConfiguration::has_packaged_android_artifact,
    );
    assert_eq!(artifacts, android.join("app/build/trail-artifacts"));
}
