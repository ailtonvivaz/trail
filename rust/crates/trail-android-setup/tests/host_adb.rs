//! The layouts here are POSIX ones: executable bits and links.
#![cfg(unix)]

mod support;

use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use support::*;
use trail_android::tooling::{HostEnvironment, HostPlatform};
use trail_android_setup::*;

fn executable(path: &Path, content: &str) {
    write(path, content);
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn environment(path: &str, home: &Path, package_managers: &[&str]) -> HostEnvironment {
    let mut environment = HostEnvironment::new(
        [("PATH", path.to_owned()), ("HOME", home.to_string_lossy().into_owned())],
        HostPlatform::Posix,
    );
    environment.package_manager_directories = package_managers.iter().map(|folder| (*folder).to_owned()).collect();
    environment
}

fn layout(revision: Option<&str>) -> (tempfile::TempDir, HostEnvironment) {
    let root = temp_directory();
    let folder = root.path().join(if revision.is_some() { "platform-tools" } else { "bin" });
    executable(&folder.join("adb"), "#!/bin/sh\n");
    if let Some(revision) = revision {
        write(&folder.join("source.properties"), format!("Pkg.Revision={revision}\n"));
    }
    let environment = environment(&folder.to_string_lossy(), &root.path().join("home"), &[]);
    (root, environment)
}

#[tokio::test]
async fn a_platform_tools_folder_is_present_without_running_adb() {
    let (_root, environment) = layout(Some("37.0.1"));
    let commands = FakeCommands::exiting(Some(1));
    let presence = host_adb_presence(&environment, &commands, &AndroidLooseAdbHealth::default()).await;
    let AndroidAdbPresence::Revisioned { path, revision } = presence else { panic!("expected revisioned") };
    assert_eq!(revision, "37.0.1");
    assert!(path.ends_with("/adb"));
    assert!(commands.commands().is_empty());
}

#[tokio::test]
async fn a_loose_adb_counts_only_when_adb_version_runs() {
    let (_root, environment) = layout(None);
    let presence = |exit| {
        let environment = environment.clone();
        async move {
            host_adb_presence(&environment, &FakeCommands::exiting(exit), &AndroidLooseAdbHealth::default()).await
        }
    };
    assert!(matches!(presence(Some(0)).await, AndroidAdbPresence::Loose { .. }));
    assert_eq!(presence(Some(1)).await, AndroidAdbPresence::None);
    assert_eq!(presence(None).await, AndroidAdbPresence::None);
}

#[tokio::test]
async fn adb_version_runs_once_per_binary_and_again_after_the_file_changes() {
    let (root, environment) = layout(None);
    let commands = FakeCommands::default();
    let health = AndroidLooseAdbHealth::default();
    for _ in 0..3 {
        host_adb_presence(&environment, &commands, &health).await;
    }
    assert_eq!(commands.commands().len(), 1);
    assert_eq!(commands.commands()[0].arguments, ["version"]);

    executable(&root.path().join("bin/adb"), "#!/bin/sh\necho changed\n");
    host_adb_presence(&environment, &commands, &health).await;
    assert_eq!(commands.commands().len(), 2);
}

#[test]
fn watch_folders_are_the_path_the_package_managers_and_the_real_adb_folder() {
    let root = temp_directory();
    let real = root.path().join("Caskroom/platform-tools");
    executable(&real.join("adb"), "#!/bin/sh\n");
    write(&real.join("source.properties"), "Pkg.Revision=37.0.1\n");
    let bin = root.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    symlink(real.join("adb"), bin.join("adb")).unwrap();
    let path = format!("{0}:relative:{0}", bin.display());
    let environment = environment(&path, root.path(), &["/opt/homebrew/bin"]);

    assert_eq!(
        host_adb_watch_folders(&environment),
        [bin, PathBuf::from("/opt/homebrew/bin"), std::fs::canonicalize(&real).unwrap()]
    );
}
