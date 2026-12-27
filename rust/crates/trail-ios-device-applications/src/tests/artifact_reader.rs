use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use plist::{Dictionary, Value};

use super::reason;
use crate::IosDeviceArtifactReader;
use crate::artifact_reader::{entry, member};

fn info_plist(identifier: &str, executable: Option<&str>, padding: usize) -> Vec<u8> {
    let mut object = Dictionary::new();
    object.insert("CFBundleIdentifier".into(), Value::String(identifier.into()));
    object.insert("CFBundleSupportedPlatforms".into(), Value::Array(vec![Value::String("iPhoneOS".into())]));
    if let Some(executable) = executable {
        object.insert("CFBundleExecutable".into(), Value::String(executable.into()));
    }
    if padding > 0 {
        object.insert("Padding".into(), Value::String("x".repeat(padding)));
    }
    let mut data = Vec::new();
    Value::Dictionary(object).to_writer_xml(&mut data).unwrap();
    data
}

/// Zips `root/Payload` into `root/App.ipa` with the system `zip`.
fn zip(root: &Path) -> PathBuf {
    zip_of(root, &["Payload"])
}

/// Zips these entries of `root`, in this order.
fn zip_of(root: &Path, entries: &[&str]) -> PathBuf {
    let ipa = root.join("App.ipa");
    let mut command = if cfg!(windows) {
        let mut tar = Command::new(trail_ios_toolchain::tar_program());
        tar.args(["--format", "zip", "-cf"]);
        tar
    } else {
        let mut zip = Command::new("/usr/bin/zip");
        zip.args(["-q", "-r"]);
        zip
    };
    let status = command.current_dir(root).arg(&ipa).args(entries).status().unwrap();
    assert!(status.success());
    ipa
}

fn app_folder(root: &Path, relative: &str, plist: &[u8]) -> PathBuf {
    let app = root.join(relative);
    fs::create_dir_all(&app).unwrap();
    fs::write(app.join("Info.plist"), plist).unwrap();
    app
}

#[test]
fn reason_values_are_the_names_the_simulator_and_the_desktop_use() {
    let root = tempfile::tempdir().unwrap();
    let text = root.path().join("notes.txt");
    fs::write(&text, "x").unwrap();
    let corrupt = root.path().join("corrupt.ipa");
    fs::write(&corrupt, "not a zip").unwrap();
    for (path, expected) in [
        (text, "unsupported_artifact"),
        (root.path().join("missing.ipa"), "artifact_missing"),
        (corrupt, "unreadable_archive"),
    ] {
        let error = IosDeviceArtifactReader::read(&path).unwrap_err();
        assert_eq!(reason(&error), Some(expected));
    }
}

#[test]
fn an_executable_name_that_climbs_out_of_the_app_is_not_read() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("secret"), "outside").unwrap();
    let app = app_folder(root.path(), "Example.app", &info_plist("com.example", Some("../secret"), 0));
    assert_eq!(IosDeviceArtifactReader::read(&app).unwrap().artifact.executable_header, None);

    fs::write(app.join("Example"), "inside").unwrap();
    fs::write(app.join("Info.plist"), info_plist("com.example", Some("Example"), 0)).unwrap();
    let header = IosDeviceArtifactReader::read(&app).unwrap().artifact.executable_header;
    assert_eq!(header, Some(b"inside".to_vec()));
}

#[cfg(unix)]
#[test]
fn a_symlinked_executable_that_leaves_the_app_is_not_read() {
    let root = tempfile::tempdir().unwrap();
    fs::write(root.path().join("secret"), "outside").unwrap();
    let app = app_folder(root.path(), "Example.app", &info_plist("com.example", Some("Example"), 0));
    std::os::unix::fs::symlink(root.path().join("secret"), app.join("Example")).unwrap();
    assert_eq!(IosDeviceArtifactReader::read(&app).unwrap().artifact.executable_header, None);
}

#[test]
fn member_names_are_escaped_so_unzip_matches_exactly_one_entry() {
    assert_eq!(member("Payload/App[1].app/Info.plist"), "Payload/App\\[1\\].app/Info.plist");
    assert_eq!(member("a*b?c\\d"), "a\\*b\\?c\\\\d");
    assert_eq!(member("plain"), "plain");
}

#[test]
fn an_app_folder_named_with_wildcard_characters_reads_its_own_info_plist() {
    let root = tempfile::tempdir().unwrap();
    // The reader picks the first app of the archive; unescaped, its pattern also matches the decoy.
    for (name, identifier) in [("A[_].app", "com.example.real"), ("A_.app", "com.example.decoy")] {
        app_folder(root.path(), &format!("Payload/{name}"), &info_plist(identifier, None, 0));
    }
    let ipa = zip_of(root.path(), &["Payload/A[_].app", "Payload/A_.app"]);
    let info = IosDeviceArtifactReader::read(&ipa).unwrap();
    assert_eq!(info.bundle_identifier.as_deref(), Some("com.example.real"));
}

#[test]
fn unzip_output_past_the_ceiling_is_refused_not_buffered() {
    let root = tempfile::tempdir().unwrap();
    app_folder(root.path(), "Payload/Big.app", &info_plist("com.example", None, 200_000));
    let ipa = zip(root.path()).display().to_string();
    let read = |ceiling| entry(&ipa, "Payload/Big.app/Info.plist", ceiling);
    assert!(read(1_000).is_err());
    assert!(read(1_000_000).unwrap().len() > 200_000);
}
