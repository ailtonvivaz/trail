mod support;

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

use support::*;
use trail_android_setup::*;

const HOST: AndroidRepositoryHost = AndroidRepositoryHost::APPLE_SILICON;
const IMAGE: &str = "system-images;android-36;google_apis;arm64-v8a";

fn installer() -> AndroidPackageInstaller {
    AndroidPackageInstaller::new(Arc::new(ZipExtractor), Arc::new(FakeCommands::default()), HOST)
}

/// Fails every extraction with the given error.
struct FailingExtractor(fn() -> ExtractError);

impl ArchiveExtractor for FailingExtractor {
    fn extract(&self, _: &Path, _: &Path, _: &AtomicBool) -> Result<(), ExtractError> {
        Err((self.0)())
    }
}

#[tokio::test]
async fn installs_a_system_image_into_its_nested_path() {
    let sdk = temp_directory();
    let zip = write_zip(sdk.path(), &package_zip("arm64-v8a", "new"));
    let installed = installer().install(&zip, IMAGE, sdk.path()).await.unwrap();
    let expected = sdk.path().join("system-images/android-36/google_apis/arm64-v8a");
    assert_eq!(installed, expected);
    assert!(expected.join("source.properties").exists());
    assert!(!zip.exists());
    assert!(names_in(&sdk.path().join(".temp")).is_empty());
}

#[tokio::test]
async fn replaces_an_existing_install_and_removes_the_old_one() {
    let sdk = temp_directory();
    let old = sdk.path().join("platform-tools");
    write(&old.join("marker"), "old");
    write(&old.join("stale-only"), "stale");
    let zip = write_zip(sdk.path(), &package_zip("platform-tools", "new"));
    installer().install(&zip, "platform-tools", sdk.path()).await.unwrap();
    assert_eq!(read(&old.join("marker")), "new");
    assert!(!old.join("stale-only").exists());
    assert!(names_in(&sdk.path().join(".temp")).is_empty());
}

#[tokio::test]
async fn a_package_without_source_properties_is_an_integrity_failure_and_leaves_the_sdk() {
    let sdk = temp_directory();
    write(&sdk.path().join("emulator/marker"), "old");
    let zip = write_zip(sdk.path(), &zip_of(&[ZipEntry::File("emulator/marker", b"new", 0o644)]));
    let error = installer().install(&zip, "emulator", sdk.path()).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "integrity");
    assert_eq!(read(&sdk.path().join("emulator/marker")), "old");
}

#[tokio::test]
async fn two_top_folders_are_an_integrity_failure() {
    let sdk = temp_directory();
    let zip = write_zip(
        sdk.path(),
        &zip_of(&[ZipEntry::File("a/x", b"1", 0o644), ZipEntry::File("b/x", b"1", 0o644)]),
    );
    let error = installer().install(&zip, "platform-tools", sdk.path()).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "integrity");
}

#[tokio::test]
async fn a_failed_extraction_is_a_tool_failure_and_leaves_the_sdk() {
    let sdk = temp_directory();
    write(&sdk.path().join("platform-tools/marker"), "old");
    let zip = write_zip(sdk.path(), b"not a zip");
    let error = installer().install(&zip, "platform-tools", sdk.path()).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "tool");
    assert_eq!(read(&sdk.path().join("platform-tools/marker")), "old");
    assert!(!zip.exists());
}

#[tokio::test]
async fn running_out_of_space_while_extracting_is_a_disk_failure() {
    let sdk = temp_directory();
    let zip = write_zip(sdk.path(), b"zip");
    let installer = AndroidPackageInstaller::new(
        Arc::new(FailingExtractor(|| ExtractError::Disk)),
        Arc::new(FakeCommands::default()),
        HOST,
    );
    let error = installer.install(&zip, "platform-tools", sdk.path()).await.unwrap_err();
    assert_eq!(error.failure_class_name(), "disk");
}

#[tokio::test]
async fn removes_apple_double_files_and_runs_the_macos_checks() {
    let sdk = temp_directory();
    let zip = write_zip(
        sdk.path(),
        &zip_of(&[
            ZipEntry::File("emulator/source.properties", b"Pkg.Revision=1\n", 0o644),
            ZipEntry::File("emulator/marker", b"new", 0o644),
            ZipEntry::File("emulator/._marker", b"0", 0o644),
            ZipEntry::File("emulator/lib/._x", b"0", 0o644),
        ]),
    );
    let commands = Arc::new(FakeCommands::default());
    let installer = AndroidPackageInstaller::new(Arc::new(ZipExtractor), commands.clone(), HOST);
    installer.install(&zip, "emulator", sdk.path()).await.unwrap();

    let emulator = sdk.path().join("emulator");
    assert!(emulator.join("marker").exists());
    assert!(!emulator.join("._marker").exists());
    assert!(!emulator.join("lib/._x").exists());
    let executables: Vec<_> = commands.commands().into_iter().map(|command| command.executable).collect();
    assert_eq!(executables, [Path::new("/usr/bin/xattr"), Path::new("/usr/bin/codesign")]);
}

#[tokio::test]
async fn other_hosts_run_no_macos_tool() {
    let sdk = temp_directory();
    let zip = write_zip(sdk.path(), &package_zip("emulator", "new"));
    let commands = Arc::new(FakeCommands::default());
    let linux = AndroidRepositoryHost::new("linux", "x64");
    let installer = AndroidPackageInstaller::new(Arc::new(ZipExtractor), commands.clone(), linux);
    installer.install(&zip, "emulator", sdk.path()).await.unwrap();
    assert!(commands.commands().is_empty());
}

#[cfg(unix)]
#[tokio::test]
async fn keeps_executable_bits_and_links() {
    use std::os::unix::fs::PermissionsExt;
    let sdk = temp_directory();
    let zip = write_zip(
        sdk.path(),
        &zip_of(&[
            ZipEntry::File("platform-tools/source.properties", b"Pkg.Revision=1\n", 0o644),
            ZipEntry::File("platform-tools/bin/adb", b"#!", 0o755),
            ZipEntry::Link("platform-tools/adb", "bin/adb"),
        ]),
    );
    installer().install(&zip, "platform-tools", sdk.path()).await.unwrap();
    let tools = sdk.path().join("platform-tools");
    let mode = std::fs::metadata(tools.join("bin/adb")).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o755);
    assert_eq!(std::fs::read_link(tools.join("adb")).unwrap(), Path::new("bin/adb"));
}

#[tokio::test]
async fn entries_and_links_that_leave_the_target_are_refused() {
    let sdk = temp_directory();
    let cases = [
        vec![ZipEntry::File("../escaped", b"1", 0o644)],
        vec![ZipEntry::File("top/../../escaped", b"1", 0o644)],
        vec![ZipEntry::File("top/a", b"1", 0o644), ZipEntry::Link("top/link", "../../escaped")],
        vec![ZipEntry::Link("top/link", "/etc")],
        // Each looks contained; together they climb out.
        vec![ZipEntry::Link("top/a/self", ".."), ZipEntry::Link("top/out", "a/self/..")],
    ];
    for entries in cases {
        let zip = write_zip(sdk.path(), &zip_of(&entries));
        let error = installer().install(&zip, "platform-tools", sdk.path()).await.unwrap_err();
        assert_eq!(error.failure_class_name(), "tool");
        assert!(!sdk.path().join("platform-tools").exists());
        assert!(!sdk.path().join(".temp/escaped").exists());
        assert!(!sdk.path().join("escaped").exists());
    }
}

#[test]
fn parses_source_properties() {
    let properties = AndroidSourceProperties::parse("# c\nPkg.Revision=7\nPkg.Dependencies=emulator#35.4.9\n\n");
    assert_eq!(properties.revision(), Some("7"));
    assert_eq!(
        properties.dependencies(),
        [AndroidSourceDependency { path: "emulator".to_owned(), revision: Some("35.4.9".to_owned()) }]
    );
}

#[test]
fn a_package_path_cannot_climb_out_of_the_sdk() {
    for path in ["system-images;..;x", "a;;b", "a/b"] {
        assert!(AndroidPackageInstaller::destination(path, Path::new("/Users/dev/sdk")).is_err(), "{path}");
    }
}
