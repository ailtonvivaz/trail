//! The journal binds one private scratch directory to the launcher's original process
//! identity. No recovery path accepts an arbitrary directory from a file or the APK.
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use trail_android::{AndroidAPKPackageIdentifier, AndroidBinaryManifest};
use trail_application::{ApplicationDetails, ApplicationIcon, InstalledApplication};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_host::{DaemonSecureFile, file_identity, open_file_identity};
use trail_instance::{InstanceApplication, cleanup_required, invalid_reply, require_version};
use trail_logging::LogValue;

use crate::LOG;

pub(crate) const VERSION: &str = "0.112.0";

#[derive(Clone)]
pub(crate) struct Package {
    pub binary: PathBuf,
    pub launcher: String,
    pub jar: String,
}

pub(crate) fn unavailable() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable,
        "On Apple silicon, install app-instance using platform setup. For an external package, set TRAIL_APKSIM to the absolute path of a trusted apksim executable. Set TRAIL_APKSIM_SHA256 and TRAIL_APKSIM_JAR_SHA256 to the launcher and runtime JAR digests. Restart the daemon.")
        .detail("reason","android_instance_engine_unavailable")
}

fn presentation(app: &str, apk: &[u8], manifest: &[u8]) -> TrailResult<InstanceApplication> {
    let (name, bytes) = match AndroidAPKPackageIdentifier::presentation(apk, manifest) {
        Ok(result) => result,
        Err(error) => {
            LOG.debug("APK presentation unavailable", &[("error.type", LogValue::error_type(&error))]);
            (None, None)
        }
    };
    let icon = bytes.and_then(|data| {
        let media = ApplicationIcon::detected_media_type(&data)?;
        match ApplicationIcon::new(app, media, data) {
            Ok(image) => Some(image),
            Err(error) => {
                LOG.debug("APK icon unavailable", &[("error.code", LogValue::public(error.code))]);
                None
            }
        }
    });
    let application = InstalledApplication::new(app, name.as_deref().unwrap_or(app), false, None, None, None)?;
    let mut details = AndroidBinaryManifest::application_details(manifest, application.clone()).unwrap_or_else(|| {
        LOG.debug("APK build metadata unavailable", &[]);
        ApplicationDetails::new(application)
    });
    details.bundle_size_bytes = i64::try_from(apk.len()).ok();
    Ok(InstanceApplication::from_build(details, icon))
}

fn invalid_build() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "Choose a readable Android APK with a valid application ID.")
        .detail("reason", "invalid_android_build")
}

pub(crate) fn read(path: &Path, limit: u64) -> TrailResult<Vec<u8>> {
    let bad = || invalid_reply("android_file");
    let original = file_identity(path).map_err(|_| bad())?;
    if !original.is_file || original.length > limit {
        return Err(bad());
    }
    let file = File::open(path).map_err(|_| bad())?;
    if open_file_identity(&file).map_err(|_| bad())? != original {
        return Err(bad());
    }
    let mut bytes = Vec::new();
    (&file).take(limit + 1).read_to_end(&mut bytes).map_err(|_| bad())?;
    if original.length != bytes.len() as u64 || open_file_identity(&file).map_err(|_| bad())? != original {
        return Err(bad());
    }
    Ok(bytes)
}

impl Package {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    pub(crate) fn pinned(binary: PathBuf) -> Self {
        Self {
            binary,
            launcher: "f06babf4908dfa12fc039b976e05c92eae08adbd9d14ecf8c3eb4f372fe8e4a7".into(),
            jar: "94426d34c2a214d09b06302d1bc586a17a86c7c62cec3e405e25d1e9217ea2a4".into(),
        }
    }

    pub fn configured() -> Self {
        Self {
            binary: std::env::var_os("TRAIL_APKSIM").map(PathBuf::from).unwrap_or_default(),
            launcher: std::env::var("TRAIL_APKSIM_SHA256").unwrap_or_default(),
            jar: std::env::var("TRAIL_APKSIM_JAR_SHA256").unwrap_or_default(),
        }
    }

    /// Checks the launcher and the runtime against their digests and answers the copy's version.
    pub fn verify(&self) -> TrailResult<String> {
        if !self.binary.is_absolute()
            || self.binary.file_name().and_then(|v| v.to_str()) != Some("apksim")
            || !hex(&self.launcher, 64)
            || !hex(&self.jar, 64)
        {
            return Err(unavailable());
        }
        let work = self.binary.parent().ok_or_else(unavailable)?.join("work");
        if !file_identity(&work).map_err(|_| unavailable())?.is_directory {
            return Err(unavailable());
        }
        let release = read(&work.join("release"), 64).map_err(|_| unavailable())?;
        let version = std::str::from_utf8(&release)
            .ok()
            .and_then(|release| release.strip_suffix('\n'))
            .ok_or_else(|| invalid_reply("android_engine_version"))?;
        require_version("apksim", "android_engine_version", VERSION, version)?;
        for (path, expected, limit) in
            [(&self.binary, &self.launcher, 2 * 1024 * 1024), (&work.join("apksim.jar"), &self.jar, 128 * 1024 * 1024)]
        {
            let bytes = read(path, limit).map_err(|_| unavailable())?;
            if format!("{:x}", Sha256::digest(&bytes)) != *expected {
                return Err(invalid_reply("android_engine_digest"));
            }
        }
        Ok(version.into())
    }
}

fn hex(value: &str, size: usize) -> bool {
    value.len() == size && value.bytes().all(|c| c.is_ascii_hexdigit())
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Process {
    pub pid: u32,
    pub start: String,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Record {
    name: String,
    root: PathBuf,
    volume: u64,
    inode: u64,
    pub token: String,
    pub process: Option<Process>,
}

#[derive(Clone)]
pub(crate) struct Journal {
    pub path: PathBuf,
    pub root: PathBuf,
    pub record: Record,
}

/// Where the copies of one data folder live. On a Mac that is the home folder, which the engine's
/// sandbox closes to an app except for its own copy. Elsewhere in the system each app could read the
/// data and the control token of the others. The engine's commands take no path with spaces, which
/// rules out Application Support, and a cache may be emptied while a copy still needs its data.
fn copies_directory(records: &Path, home: Option<PathBuf>) -> TrailResult<PathBuf> {
    if !cfg!(target_os = "macos") {
        return Ok(std::env::temp_dir());
    }
    let records = records.canonicalize().map_err(|_| cleanup_required())?;
    let key = format!("{:x}", Sha256::digest(records.as_os_str().as_encoded_bytes()));
    Ok(home.ok_or_else(cleanup_required)?.join("Library/Trail/instances").join(&key[..16]))
}

fn scratch(record: &Path, name: &str) -> TrailResult<PathBuf> {
    if !hex(name, 32) {
        return Err(cleanup_required());
    }
    let directory = copies_directory(record.parent().ok_or_else(cleanup_required)?, trail_host::paths::user_home())?;
    if cfg!(target_os = "macos") {
        DaemonSecureFile::prepare_directory(&directory).map_err(|_| cleanup_required())?;
    }
    let path = directory.canonicalize().map_err(|_| cleanup_required())?.join(format!("trail-apksim-{name}"));
    if path.to_str().is_none_or(|value| value.contains(char::is_whitespace)) {
        return Err(cleanup_required());
    }
    Ok(path)
}

impl Journal {
    /// The engine's sandbox lets an app read its state folder and nothing beside it, so what the
    /// engine reads at launch goes inside. The app cannot write there.
    fn inputs(&self) -> PathBuf {
        self.root.join("state/trail")
    }

    pub fn token_file(&self) -> PathBuf {
        self.inputs().join("control.token")
    }

    pub fn build_file(&self) -> PathBuf {
        self.inputs().join("app.apk")
    }

    pub fn load(path: PathBuf) -> TrailResult<Option<Self>> {
        match path.symlink_metadata() {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Ok(meta) if meta.is_file() => {}
            _ => return Err(cleanup_required()),
        }
        let bytes = DaemonSecureFile::read_user_only(&path, 16 * 1024).map_err(|_| cleanup_required())?;
        let record: Record = serde_json::from_slice(&bytes).map_err(|_| cleanup_required())?;
        trail_instance::check_owner(&path, &record.name)?;
        if !hex(&record.token, 64)
            || record.process.as_ref().is_some_and(|p| p.pid == 0 || p.pid > i32::MAX as u32 || p.start.is_empty())
        {
            return Err(cleanup_required());
        }
        let root = scratch(&path, &record.name)?;
        // A changed folder is not evidence that the previous one is gone.
        if record.root != root {
            return Err(cleanup_required());
        }
        Ok(Some(Self { path, root, record }))
    }

    pub fn prepare(
        path: PathBuf,
        name: String,
        build: &Path,
    ) -> TrailResult<(Self, String, InstanceApplication, Vec<String>)> {
        let directory = path.parent().ok_or_else(cleanup_required)?;
        DaemonSecureFile::prepare_directory(directory).map_err(|_| cleanup_required())?;
        if Self::load(path.clone())?.is_some() {
            return Err(cleanup_required());
        }
        let apk = read(build, 512 * 1024 * 1024).map_err(|_| invalid_build())?;
        let manifest = AndroidAPKPackageIdentifier::manifest_data(&apk).map_err(|_| invalid_build())?;
        let app = AndroidAPKPackageIdentifier::package_name(&manifest).map_err(|_| invalid_build())?;
        let application = presentation(&app, &apk, &manifest)?;
        let declarations =
            AndroidAPKPackageIdentifier::requested_permissions(&manifest).map_err(|_| invalid_build())?;
        let mut bytes = [0u8; 32];
        getrandom::fill(&mut bytes).map_err(|_| unavailable())?;
        let token = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        let root = scratch(&path, &name)?;
        let mut builder = fs::DirBuilder::new();
        builder.mode(0o700);
        builder.create(&root).map_err(|_| cleanup_required())?;
        let id = file_identity(&root).map_err(|_| cleanup_required())?;
        let record = Record { name, root: root.clone(), volume: id.volume, inode: id.inode, token, process: None };
        let journal = Self { path, root, record };
        let write = || {
            journal.persist()?;
            DaemonSecureFile::prepare_directory(&journal.inputs()).map_err(|_| cleanup_required())?;
            DaemonSecureFile::write_atomically(journal.record.token.as_bytes(), &journal.token_file())
                .map_err(|_| cleanup_required())?;
            DaemonSecureFile::write_atomically(&apk, &journal.build_file()).map_err(|_| invalid_build())?;
            Ok(())
        };
        if let Err(error) = write() {
            journal.clear()?;
            return Err(error);
        }
        Ok((journal, app, application, declarations))
    }

    pub fn persist(&self) -> TrailResult<()> {
        let bytes = serde_json::to_vec(&self.record).map_err(|_| cleanup_required())?;
        DaemonSecureFile::write_atomically(&bytes, &self.path).map_err(|_| cleanup_required())
    }

    pub fn process(&self) -> TrailResult<&Process> {
        self.record.process.as_ref().ok_or_else(cleanup_required)
    }

    pub fn owns_directory(&self, file: &File) -> TrailResult<bool> {
        let id = open_file_identity(file).map_err(|_| cleanup_required())?;
        Ok(id.is_directory && id.volume == self.record.volume && id.inode == self.record.inode)
    }

    fn owned(&self) -> TrailResult<bool> {
        match file_identity(&self.root) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
            Ok(id) if id.is_directory && id.volume == self.record.volume && id.inode == self.record.inode => Ok(true),
            _ => Err(cleanup_required()),
        }
    }

    pub fn output(&self) -> TrailResult<PathBuf> {
        let output = self.root.join("state/tmp").join(self.process()?.pid.to_string());
        if !self.owned()? || output.canonicalize().map_err(|_| cleanup_required())? != output {
            return Err(cleanup_required());
        }
        Ok(output)
    }

    pub fn port(&self) -> TrailResult<Option<u16>> {
        let file = self.root.join("state/tmp").join(self.process()?.pid.to_string()).join("control.port");
        match file.symlink_metadata() {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Ok(meta) if meta.is_file() && meta.len() == 0 => return Ok(None),
            Ok(meta) if meta.is_file() => {}
            _ => return Err(invalid_reply("android_port")),
        }
        if self.output()?.join("control.port") != file {
            return Err(cleanup_required());
        }
        let bytes = read(&file, 12)?;
        let value = std::str::from_utf8(&bytes).map_err(|_| invalid_reply("android_port"))?.trim();
        let port = value.parse::<u16>().map_err(|_| invalid_reply("android_port"))?;
        if port == 0 || !value.bytes().all(|v| v.is_ascii_digit()) {
            return Err(invalid_reply("android_port"));
        }
        Ok(Some(port))
    }

    pub fn clear(&self) -> TrailResult<()> {
        if self.owned()? {
            fs::remove_dir_all(&self.root).map_err(|error| {
                LOG.debug("Android scratch removal failed", &[("errno", LogValue::public(error.raw_os_error()))]);
                cleanup_required()
            })?;
        }
        DaemonSecureFile::remove_if_present(&self.path).map_err(|_| cleanup_required())
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn copies_stay_in_the_home_folder_apart_for_each_data_folder_and_without_spaces() {
        let parent = tempfile::tempdir().unwrap();
        let [first, second] = ["Application Support/Trail", "Application Support/Other"].map(|name| {
            let records = parent.path().join(name);
            fs::create_dir_all(&records).unwrap();
            copies_directory(&records, Some("/Users/dev".into())).unwrap()
        });
        assert_ne!(first, second);
        for directory in [first, second] {
            assert!(directory.starts_with("/Users/dev/Library/Trail/instances"));
            assert!(!directory.to_str().unwrap().contains(char::is_whitespace));
        }
        assert!(copies_directory(parent.path(), None).is_err());
    }

    #[test]
    fn replacing_the_scratch_directory_keeps_the_evidence_and_the_replacement() {
        let parent = tempfile::tempdir().unwrap();
        let root = parent.path().join("scratch");
        fs::create_dir(&root).unwrap();
        let id = file_identity(&root).unwrap();
        let record = Record {
            name: "a".repeat(32),
            root: root.clone(),
            volume: id.volume,
            inode: id.inode,
            token: "b".repeat(64),
            process: None,
        };
        let journal = Journal { path: parent.path().join("owner.json"), root: root.clone(), record };
        journal.persist().unwrap();
        let original = parent.path().join("original");
        fs::rename(&root, &original).unwrap();
        fs::create_dir(&root).unwrap();
        fs::write(root.join("data"), b"other").unwrap();
        assert!(journal.clear().is_err());
        assert!(journal.path.exists());
        assert_eq!(fs::read(root.join("data")).unwrap(), b"other");
        fs::rename(&root, parent.path().join("other")).unwrap();
        fs::rename(&original, &root).unwrap();
        journal.clear().unwrap();
        assert!(!journal.path.exists());
        assert!(!root.exists());
    }
}
