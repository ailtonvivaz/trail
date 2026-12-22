//! Fakes shared by the setup tests. Nothing here touches the network or a device.

#![allow(dead_code)]

use std::collections::VecDeque;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

use async_trait::async_trait;
use sha1::{Digest, Sha1};
use trail_android::command::{AndroidCommand, CommandError, CommandErrorKind, CommandResult, CommandTermination};
use trail_android_setup::HostCommands;

pub fn temp_directory() -> tempfile::TempDir {
    tempfile::tempdir().expect("temp directory")
}

pub fn write(path: &Path, content: impl AsRef<[u8]>) {
    std::fs::create_dir_all(path.parent().expect("parent")).expect("create parent");
    std::fs::write(path, content).expect("write file");
}

pub fn read(path: &Path) -> String {
    std::fs::read_to_string(path).expect("read file")
}

pub fn names_in(directory: &Path) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(directory) else { return Vec::new() };
    entries.map(|entry| entry.expect("entry").file_name().to_string_lossy().into_owned()).collect()
}

pub fn sha1_hex(data: &[u8]) -> String {
    Sha1::digest(data).iter().map(|byte| format!("{byte:02x}")).collect()
}

/// Records the commands and answers each with an exit status, or a timeout for `None`.
pub struct FakeCommands {
    pub exit: Option<i32>,
    recorded: Mutex<Vec<AndroidCommand>>,
}

impl FakeCommands {
    pub fn exiting(exit: Option<i32>) -> Self {
        Self { exit, recorded: Mutex::new(Vec::new()) }
    }

    pub fn commands(&self) -> Vec<AndroidCommand> {
        self.recorded.lock().expect("lock").clone()
    }
}

impl Default for FakeCommands {
    fn default() -> Self {
        Self::exiting(Some(0))
    }
}

#[async_trait]
impl HostCommands for FakeCommands {
    async fn execute(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        self.recorded.lock().expect("lock").push(command.clone());
        match self.exit {
            Some(code) => Ok(CommandResult {
                termination: CommandTermination::Exited(code),
                standard_output: String::new(),
                standard_error: String::new(),
            }),
            None => Err(CommandError::new(CommandErrorKind::TimedOut, &command, None)),
        }
    }
}

pub enum ZipEntry<'a> {
    File(&'a str, &'a [u8], u32),
    Link(&'a str, &'a str),
}

pub fn zip_of(entries: &[ZipEntry<'_>]) -> Vec<u8> {
    let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    let options = zip::write::SimpleFileOptions::default();
    for entry in entries {
        match entry {
            ZipEntry::File(name, content, mode) => {
                zip.start_file(*name, options.unix_permissions(*mode)).expect("start file");
                zip.write_all(content).expect("zip content");
            }
            ZipEntry::Link(name, target) => zip.add_symlink(*name, *target, options).expect("link"),
        }
    }
    zip.finish().expect("finish zip").into_inner()
}

/// A package zip with one top folder holding `source.properties` and a marker.
pub fn package_zip(top: &str, marker: &str) -> Vec<u8> {
    let properties = format!("{top}/source.properties");
    let marker_name = format!("{top}/marker");
    zip_of(&[
        ZipEntry::File(&properties, b"Pkg.Revision=37.0.1\n", 0o644),
        ZipEntry::File(&marker_name, marker.as_bytes(), 0o644),
    ])
}

pub fn write_zip(directory: &Path, data: &[u8]) -> PathBuf {
    let path = directory.join("pkg.zip");
    write(&path, data);
    path
}

/// Takes the values of a queue, repeating the last one.
pub fn next_of<T: Clone>(queue: &Mutex<VecDeque<T>>) -> T {
    let mut queue = queue.lock().expect("lock");
    if queue.len() > 1 { queue.pop_front().expect("not empty") } else { queue[0].clone() }
}

use trail_android_setup::{
    AndroidAdbPresence, AndroidLicenseStore, AndroidRepositoryArchive, AndroidRepositoryDependency,
    AndroidRepositoryHost, AndroidRepositoryManifest, AndroidRepositoryPackage, AndroidRepositoryRevision,
    AndroidSetupDetector, ManifestSource,
};

pub const GIGABYTE: i64 = 1_000_000_000;
pub const HOST: AndroidRepositoryHost = AndroidRepositoryHost::APPLE_SILICON;
pub const IMAGE_FOLDER: &str = "system-images/android-36/google_apis/arm64-v8a";
pub const IMAGE_PACKAGE: &str = "system-images;android-36;google_apis;arm64-v8a";

pub struct FixedManifest(pub Option<AndroidRepositoryManifest>);

#[async_trait]
impl ManifestSource for FixedManifest {
    async fn manifest(&self) -> Option<AndroidRepositoryManifest> {
        self.0.clone()
    }
}

/// A manifest with the three packages.
pub fn sample_manifest() -> AndroidRepositoryManifest {
    let package = |path: &str, bytes: i64, license: &str, dependencies: Vec<AndroidRepositoryDependency>| {
        let url = format!("https://dl.google.com/android/repository/{}.zip", path.replace(';', "_"));
        AndroidRepositoryPackage {
            path: path.to_owned(),
            revision: AndroidRepositoryRevision::new(37, 0, 1),
            channel: AndroidRepositoryManifest::STABLE_CHANNEL.to_owned(),
            license_id: Some(license.to_owned()),
            dependencies,
            archives: vec![AndroidRepositoryArchive {
                url: url.parse().expect("url"),
                size_bytes: bytes,
                sha1: "a".repeat(40),
                host_os: None,
                host_arch: None,
            }],
        }
    };
    let minimum = AndroidRepositoryDependency {
        path: "emulator".to_owned(),
        min_revision: Some(AndroidRepositoryRevision::new(35, 4, 9)),
    };
    let mut manifest = AndroidRepositoryManifest {
        packages: vec![
            package("platform-tools", 15_000_000, "android-sdk-license", Vec::new()),
            package("emulator", 400_000_000, "android-sdk-license", Vec::new()),
            package(IMAGE_PACKAGE, 1_900_000_000, "android-sdk-arm-dbt-license", vec![minimum]),
        ],
        ..AndroidRepositoryManifest::default()
    };
    manifest.licenses.insert("android-sdk-license".to_owned(), "SDK terms".to_owned());
    manifest.licenses.insert("android-sdk-arm-dbt-license".to_owned(), "ARM terms".to_owned());
    manifest
}

/// A temp SDK and AVD folder.
pub struct SdkFixture {
    pub root: tempfile::TempDir,
    pub sdk: PathBuf,
    pub avd_home: PathBuf,
}

impl SdkFixture {
    pub fn new() -> Self {
        let root = temp_directory();
        let sdk = root.path().join("sdk");
        let avd_home = root.path().join("avd");
        std::fs::create_dir_all(&avd_home).expect("avd home");
        Self { root, sdk, avd_home }
    }

    pub fn install(&self, relative: &str, revision: &str, extra: &str) {
        let properties = format!("Pkg.Revision={revision}\n{extra}");
        write(&self.sdk.join(relative).join("source.properties"), properties);
    }

    pub fn accept_licenses(&self) {
        AndroidLicenseStore
            .accept(&["android-sdk-license", "android-sdk-arm-dbt-license"], &self.sdk)
            .expect("accept");
    }

    /// A complete AVD (`.ini` + folder with `config.ini` naming `system_directory`).
    pub fn avd(&self, name: &str, system_directory: &str) {
        let folder = self.avd_home.join(format!("{name}.avd"));
        let config = format!("image.sysdir.1={system_directory}\nhw.device.name=pixel_9\n");
        write(&folder.join("config.ini"), config);
        let pointer = format!("path={}\ntarget=android-36\n", folder.display());
        write(&self.avd_home.join(format!("{name}.ini")), pointer);
    }

    /// An `.ini` whose folder is gone.
    pub fn orphan_ini(&self, name: &str) {
        let pointer = format!("path={}/{name}.avd\ntarget=android-36\n", self.avd_home.display());
        write(&self.avd_home.join(format!("{name}.ini")), pointer);
    }

    pub fn detector(&self, has_sdk: bool, manifest: Option<AndroidRepositoryManifest>) -> AndroidSetupDetector {
        let sdk = self.sdk.clone();
        let mut detector = AndroidSetupDetector::new(
            std::sync::Arc::new(move || has_sdk.then(|| sdk.clone())),
            self.sdk.clone(),
            self.avd_home.clone(),
            std::sync::Arc::new(FixedManifest(manifest)),
        );
        detector.host = HOST;
        detector.free_disk_bytes = std::sync::Arc::new(|_| Some(100 * GIGABYTE));
        detector
    }
}

pub fn with_adb(detector: &mut AndroidSetupDetector, presence: AndroidAdbPresence) {
    detector.adb = std::sync::Arc::new(move || {
        let presence = presence.clone();
        Box::pin(async move { presence })
    });
}
