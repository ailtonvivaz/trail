//! The engines of app instances are separate programs. Trail downloads the pinned release of each one
//! from its official source after the person accepts its license, and can update or remove it.
//! Only the setup future can publish a copy. A cancelled background extraction owns just its staging area.
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::{OpenOptionsExt, symlink};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use flate2::read::GzDecoder;
use rustix::fs::{CWD, RenameFlags, renameat_with};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncSeekExt, AsyncWriteExt};
use tokio::sync::{Mutex, OwnedRwLockReadGuard, OwnedRwLockWriteGuard, RwLock};
use tokio_util::sync::CancellationToken;
use trail_base::TrailResult;
use trail_device::{
    PlatformComponentDistribution, PlatformComponentFact, PlatformSetupFailureClass as Class, PlatformSetupPhase,
    PlatformSetupProgress, PlatformSetupProgressSink, PlatformSetupRunError, PlatformSetupRunFailure as Failure,
};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Runtime, "app-instance-engine");

/// The component id of an engine in platform setup.
pub const COMPONENT: &str = "app-instance";

const INSTALL: &str = "install";
const REMOVE: &str = "remove";

/// One release Trail knows how to check and drive.
pub struct EngineRelease {
    pub name: &'static str,
    pub version: &'static str,
    /// The only top folder of the archive, `<name>-<version>-macos-arm64`.
    pub directory: &'static str,
    pub url: &'static str,
    pub sha256: &'static str,
    pub download_bytes: i64,
    pub peak_bytes: i64,
    pub license_id: &'static str,
    pub license: fn() -> String,
    /// Checks an extracted or installed copy, from its folder.
    pub verify: fn(&Path) -> TrailResult<()>,
    /// The file a symbolic link of the release stands for. A link it does not know refuses the archive.
    pub link: fn(&Path, &Path) -> Option<PathBuf>,
}

/// The copies of one engine that Trail installs. Every open app holds a lease on them.
#[derive(Clone)]
pub struct EnginePackage {
    release: &'static EngineRelease,
    root: PathBuf,
    usage: Arc<RwLock<()>>,
    /// Held by whoever changes the copies, so a sweep never takes the folder of a running change.
    changing: Arc<Mutex<()>>,
}

/// An engine, installed by Trail or supplied by a developer. The two never mix.
#[async_trait]
pub trait PackagedEngine: Send + Sync {
    /// Present when Trail can install the engine.
    fn package(&self) -> Option<&EnginePackage>;
    fn binary(&self) -> &Path;
    /// Checks the copy in use and answers its version.
    async fn verify(&self) -> TrailResult<String>;

    /// Folders whose changes may change the component.
    fn folders(&self) -> Vec<PathBuf> {
        let mut folders: Vec<_> = self.package().map(|package| package.root.clone()).into_iter().collect();
        folders.extend(self.binary().parent().filter(|path| path.is_absolute()).map(Path::to_owned));
        folders
    }

    async fn component(&self) -> PlatformComponentFact {
        let installed = match self.verify().await {
            Ok(version) => Some(version),
            Err(error) => {
                LOG.debug("App instance engine unavailable", &[("error.code", LogValue::public(error.code))]);
                None
            }
        };
        let copies = self.package().map(EnginePackage::copies).unwrap_or_default();
        PlatformComponentFact {
            id: COMPONENT.into(),
            installed: installed.is_some(),
            path: installed.is_some().then(|| self.binary().display().to_string()),
            // The version of an unusable copy tells an update from a repair.
            version: installed.or_else(|| copies.iter().map(|(_, version)| version.clone()).max()),
            distribution: self.package().map(|package| PlatformComponentDistribution {
                source: package.release.url.into(),
                version: package.release.version.into(),
                license_id: package.release.license_id.into(),
                download_bytes: package.release.download_bytes,
                managed: !copies.is_empty(),
            }),
        }
    }
}

fn failure(class: Class, detail: impl ToString) -> Failure {
    PlatformSetupRunError::failed(class, detail.to_string()).into()
}

fn disk(error: impl ToString) -> Failure {
    failure(Class::Disk, error)
}

fn integrity(error: impl ToString) -> Failure {
    failure(Class::Integrity, error)
}

fn transport(error: reqwest::Error) -> Failure {
    failure(if error.is_timeout() { Class::Timeout } else { Class::Network }, error.without_url())
}

impl EnginePackage {
    pub fn new(release: &'static EngineRelease, root: PathBuf) -> Self {
        Self { release, root, usage: Arc::default(), changing: Arc::default() }
    }

    pub fn release(&self) -> &'static EngineRelease {
        self.release
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    /// The folder of the release Trail uses, installed or not.
    pub fn directory(&self) -> PathBuf {
        self.root.join(self.release.directory)
    }

    /// Keeps the engine in place while an app uses it.
    pub async fn lease(&self) -> OwnedRwLockReadGuard<()> {
        self.usage.clone().read_owned().await
    }

    /// Where a change keeps what it has not finished, with the engine's name: the folder is shared.
    fn temporary(&self, change: &str) -> Result<tempfile::TempDir, Failure> {
        tempfile::Builder::new().prefix(&self.prefix(change)).tempdir_in(&self.root).map_err(disk)
    }

    fn prefix(&self, change: &str) -> String {
        format!(".{change}-{}-", self.release.name)
    }

    /// Deletes what an interrupted change left. Nothing to do while another one runs.
    pub async fn sweep(&self) {
        if let Ok(changing) = self.changing.try_lock() {
            self.sweep_abandoned(&changing).await;
        }
    }

    async fn sweep_abandoned(&self, _changing: &tokio::sync::MutexGuard<'_, ()>) {
        let (root, prefixes) = (self.root.clone(), [self.prefix(INSTALL), self.prefix(REMOVE)]);
        let swept = tokio::task::spawn_blocking(move || {
            if let Err(error) = trail_host::secure_fs::validate_private_directory(&root) {
                LOG.debug("No engine folder to sweep", &[("error", LogValue::error(&error))]);
                return Ok(());
            }
            for entry in fs::read_dir(&root)? {
                let entry = entry?;
                let name = entry.file_name();
                let abandoned =
                    name.to_str().is_some_and(|name| prefixes.iter().any(|prefix| name.starts_with(prefix)));
                // The entry's own type: a link is never followed.
                if abandoned && entry.file_type()?.is_dir() {
                    fs::remove_dir_all(entry.path())?;
                }
            }
            Ok::<_, io::Error>(())
        })
        .await;
        match swept.map_err(io::Error::other).flatten() {
            Ok(()) => {}
            Err(error) => {
                LOG.warning("Cannot delete an interrupted engine change", &[("error", LogValue::error(&error))])
            }
        }
    }

    /// The copies of this engine in the folder, of any version, with that version.
    fn copies(&self) -> Vec<(PathBuf, String)> {
        let entries = match fs::read_dir(&self.root) {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug("No engine folder", &[("error", LogValue::error(&error))]);
                return Vec::new();
            }
        };
        entries
            .flatten()
            .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
            .filter_map(|entry| {
                let name = entry.file_name().into_string().ok()?;
                let version = name.strip_prefix(self.release.name)?.strip_prefix('-')?.strip_suffix("-macos-arm64")?;
                Some((entry.path(), version.to_owned()))
            })
            .collect()
    }

    fn unused(&self, action: &str) -> Result<OwnedRwLockWriteGuard<()>, Failure> {
        self.usage.clone().try_write_owned().map_err(|_| {
            failure(Class::InUse, format!("Close the app instances that use {} before {action}.", self.release.name))
        })
    }

    /// Installs the release, in place of an older or damaged copy.
    pub async fn install(&self, licenses: &[String], progress: PlatformSetupProgressSink) -> Result<(), Failure> {
        if !licenses.iter().any(|id| id == self.release.license_id) {
            return Err(failure(Class::Tool, "License not accepted"));
        }
        trail_host::secure_fs::create_directory_in_shared_place(&self.root).map_err(disk)?;
        let changing = self.changing.lock().await;
        self.sweep_abandoned(&changing).await;
        // Say it before a long download. The copies stay usable until the new one is ready.
        drop(self.unused("installing another copy")?);
        let archive = download(self.release, &self.root, &progress).await?;
        progress(PlatformSetupProgress::new(PlatformSetupPhase::Installing));
        let stage = self.temporary(INSTALL)?;
        let cancel = CancellationToken::new();
        let _guard = cancel.clone().drop_guard();
        let release = self.release;
        let stage = tokio::task::spawn_blocking(move || {
            extract(release, GzDecoder::new(archive), stage.path(), &cancel)?;
            (release.verify)(&stage.path().join(release.directory)).map_err(integrity)?;
            Ok::<_, Failure>(stage)
        })
        .await
        .map_err(|error| failure(Class::Tool, error))??;
        let trash = self.promote(stage.path())?;
        discard(trash).await
    }

    /// Puts the staged release in place. The copies it replaces return if it cannot take their place.
    fn promote(&self, stage: &Path) -> Result<tempfile::TempDir, Failure> {
        let _unused = self.unused("installing another copy")?;
        let (trash, moved) = self.set_aside()?;
        let installed = self.directory();
        if let Err(error) =
            renameat_with(CWD, stage.join(self.release.directory), CWD, &installed, RenameFlags::NOREPLACE)
        {
            restore(moved);
            return Err(disk(error));
        }
        Ok(trash)
    }

    /// Removes every copy Trail installed.
    pub async fn remove(&self) -> Result<(), Failure> {
        let changing = self.changing.lock().await;
        self.sweep_abandoned(&changing).await;
        let trash = {
            let _unused = self.unused("removing it")?;
            trail_host::secure_fs::validate_private_directory(&self.root).map_err(disk)?;
            let (trash, moved) = self.set_aside()?;
            if moved.is_empty() {
                return Err(failure(Class::Integrity, "Expected a managed installation directory"));
            }
            trash
        };
        discard(trash).await
    }

    fn set_aside(&self) -> Result<(tempfile::TempDir, Vec<(PathBuf, PathBuf)>), Failure> {
        let trash = self.temporary(REMOVE)?;
        let mut moved = Vec::new();
        for (path, version) in self.copies() {
            let aside = trash.path().join(version);
            if let Err(error) = fs::rename(&path, &aside) {
                restore(moved);
                return Err(disk(error));
            }
            moved.push((aside, path));
        }
        Ok((trash, moved))
    }
}

fn restore(moved: Vec<(PathBuf, PathBuf)>) {
    for (aside, path) in moved {
        if let Err(error) = fs::rename(aside, path) {
            LOG.warning("Cannot put an engine copy back", &[("error", LogValue::error(&error))]);
        }
    }
}

async fn discard(trash: tempfile::TempDir) -> Result<(), Failure> {
    tokio::task::spawn_blocking(move || trash.close()).await.map_err(|error| failure(Class::Tool, error))?.map_err(disk)
}

/// GitHub serves the archive through a signed redirect. Never store that URL or follow a redirect
/// to an arbitrary origin. The digest covers the exact compressed bytes, before parsing any entry.
async fn download(release: &EngineRelease, root: &Path, progress: &PlatformSetupProgressSink) -> Result<File, Failure> {
    let client = reqwest::Client::builder()
        .https_only(true)
        .connect_timeout(Duration::from_secs(30))
        .read_timeout(Duration::from_secs(60))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let url = attempt.url();
            if attempt.previous().len() == 1
                && url.scheme() == "https"
                && url.host_str() == Some("release-assets.githubusercontent.com")
                && url.port().is_none()
                && url.username().is_empty()
                && url.password().is_none()
            {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
        .build()
        .map_err(transport)?;
    let mut response =
        client.get(release.url).header(reqwest::header::ACCEPT_ENCODING, "identity").send().await.map_err(transport)?;
    if response.status() != reqwest::StatusCode::OK {
        return Err(failure(Class::Server, response.status()));
    }
    if response.content_length().is_some_and(|size| size != release.download_bytes as u64) {
        return Err(integrity("Unexpected archive length"));
    }
    let file = tokio::fs::File::from_std(tempfile::tempfile_in(root).map_err(disk)?);
    let mut output = tokio::io::BufWriter::with_capacity(1 << 20, file);
    let mut digest = Sha256::new();
    let mut done = 0;
    let mut reported = 0;
    let mut report = PlatformSetupProgress::new(PlatformSetupPhase::Downloading);
    report.bytes_total = Some(release.download_bytes);
    report.bytes_done = Some(0);
    progress(report.clone());
    while let Some(chunk) = response.chunk().await.map_err(transport)? {
        done += chunk.len() as i64;
        if done > release.download_bytes {
            return Err(integrity("Archive exceeds the release size"));
        }
        digest.update(&chunk);
        output.write_all(&chunk).await.map_err(disk)?;
        if done - reported >= 1 << 20 || done == release.download_bytes {
            reported = done;
            report.bytes_done = Some(done);
            progress(report.clone());
        }
    }
    verify_download(release, done, digest)?;
    output.rewind().await.map_err(disk)?;
    Ok(output.into_inner().into_std().await)
}

fn verify_download(release: &EngineRelease, done: i64, digest: Sha256) -> Result<(), Failure> {
    if done != release.download_bytes || format!("{:x}", digest.finalize()) != release.sha256 {
        return Err(integrity("Archive does not match the pinned release"));
    }
    Ok(())
}

fn checked_path(release: &EngineRelease, path: &Path) -> Result<(), Failure> {
    if !path.starts_with(release.directory) || !path.components().all(|part| matches!(part, Component::Normal(_))) {
        return Err(integrity("Unexpected archive path"));
    }
    Ok(())
}

fn extract(release: &EngineRelease, input: impl Read, stage: &Path, cancel: &CancellationToken) -> Result<(), Failure> {
    let mut archive = tar::Archive::new(input);
    let mut remaining = (release.peak_bytes - release.download_bytes) as u64;
    let mut links = Vec::new();
    for entry in archive.entries().map_err(integrity)? {
        if cancel.is_cancelled() {
            return Err(failure(Class::Tool, "Installation cancelled"));
        }
        let mut entry = entry.map_err(integrity)?;
        let path = entry.path().map_err(integrity)?.into_owned();
        checked_path(release, &path)?;
        let output = stage.join(&path);
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            fs::create_dir_all(&output).map_err(disk)?;
        } else if kind.is_file() {
            let size = entry.size();
            remaining = remaining.checked_sub(size).ok_or_else(|| integrity("Expanded archive exceeds size limit"))?;
            let mode = if entry.header().mode().map_err(integrity)? & 0o111 != 0 { 0o700 } else { 0o600 };
            let mut file = File::options().write(true).create_new(true).mode(mode).open(output).map_err(disk)?;
            if io::copy(&mut entry, &mut file).map_err(disk)? != size {
                return Err(integrity("Incomplete archive entry"));
            }
        } else if kind.is_symlink() {
            let target = entry.link_name().map_err(integrity)?.ok_or_else(|| integrity("Missing link target"))?;
            let original = (release.link)(&path, &target).ok_or_else(|| integrity("Unexpected archive link"))?;
            links.push((output, target.into_owned(), stage.join(original)));
        } else {
            return Err(integrity("Unsupported archive entry type"));
        }
    }
    // No archive write can traverse a symlink, including a link to a directory in the same tree.
    for (output, target, original) in links {
        if !fs::symlink_metadata(original).map_err(integrity)?.is_file() {
            return Err(integrity("Invalid link target"));
        }
        symlink(target, output).map_err(disk)?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tar::{Builder, EntryType, Header};

    static RELEASE: EngineRelease = EngineRelease {
        name: "engine",
        version: "2.0",
        directory: "engine-2.0-macos-arm64",
        url: "https://example.com/engine.tar.gz",
        sha256: "00",
        download_bytes: 10,
        peak_bytes: 1000,
        license_id: "engine-2.0",
        license: || "Terms".into(),
        verify: |path| {
            if path.join("engine").is_file() { Ok(()) } else { Err(crate::unavailable("engine")) }
        },
        link: |_, target| (target == Path::new("notice")).then(|| Path::new(RELEASE.directory).join("notice")),
    };

    struct Engine(EnginePackage, PathBuf);

    #[async_trait]
    impl PackagedEngine for Engine {
        fn package(&self) -> Option<&EnginePackage> {
            Some(&self.0)
        }
        fn binary(&self) -> &Path {
            &self.1
        }
        async fn verify(&self) -> TrailResult<String> {
            (RELEASE.verify)(&self.0.directory()).map(|()| RELEASE.version.into())
        }
    }

    fn fixture() -> (tempfile::TempDir, Engine) {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().join("engines");
        trail_host::secure_fs::create_directory_in_shared_place(&root).unwrap();
        let package = EnginePackage::new(&RELEASE, root);
        let binary = package.directory().join("engine");
        (home, Engine(package, binary))
    }

    fn copy(engine: &Engine, version: &str, file: &str) {
        let directory = engine.0.root.join(format!("engine-{version}-macos-arm64"));
        fs::create_dir(&directory).unwrap();
        fs::write(directory.join(file), version).unwrap();
    }

    fn stage(engine: &Engine) -> tempfile::TempDir {
        let stage = tempfile::tempdir_in(&engine.0.root).unwrap();
        fs::create_dir(stage.path().join(RELEASE.directory)).unwrap();
        fs::write(stage.path().join(RELEASE.directory).join("engine"), "new").unwrap();
        stage
    }

    fn archive(target: &str) -> Vec<u8> {
        let mut builder = Builder::new(Vec::new());
        let root = Path::new(RELEASE.directory);
        let mut header = Header::new_gnu();
        header.set_entry_type(EntryType::Directory);
        header.set_size(0);
        builder.append_data(&mut header, root, io::empty()).unwrap();
        let mut link = Header::new_gnu();
        link.set_entry_type(EntryType::Symlink);
        link.set_size(0);
        builder.append_link(&mut link, root.join("link"), target).unwrap();
        let mut file = Header::new_gnu();
        file.set_entry_type(EntryType::Regular);
        file.set_size(4);
        file.set_mode(0o644);
        builder.append_data(&mut file, root.join("notice"), &b"text"[..]).unwrap();
        builder.into_inner().unwrap()
    }

    #[test]
    fn correct_length_does_not_authorize_a_different_digest() {
        assert!(matches!(
            verify_download(&RELEASE, RELEASE.download_bytes, Sha256::new()),
            Err(Failure::Step(PlatformSetupRunError::Failed { class: Class::Integrity, .. }))
        ));
    }

    #[test]
    fn entries_cannot_write_outside_the_pinned_directory() {
        for path in ["/private/file", "../file", "other/file", "engine-2.0-macos-arm64/../file"] {
            assert!(checked_path(&RELEASE, Path::new(path)).is_err(), "{path}");
        }
    }

    #[test]
    fn only_a_link_of_the_release_is_restored_even_if_it_precedes_its_target() {
        let stage = tempfile::tempdir().unwrap();
        let link = stage.path().join(RELEASE.directory).join("link");
        let cancel = CancellationToken::new();
        assert!(extract(&RELEASE, archive("../../outside").as_slice(), stage.path(), &cancel).is_err());
        assert!(!link.is_symlink());
        let stage = tempfile::tempdir().unwrap();
        extract(&RELEASE, archive("notice").as_slice(), stage.path(), &cancel).unwrap();
        assert_eq!(fs::read_to_string(stage.path().join(RELEASE.directory).join("link")).unwrap(), "text");
    }

    #[test]
    fn cancelled_extraction_writes_no_entries() {
        let stage = tempfile::tempdir().unwrap();
        let cancel = CancellationToken::new();
        cancel.cancel();
        assert!(extract(&RELEASE, archive("notice").as_slice(), stage.path(), &cancel).is_err());
        assert!(!stage.path().join(RELEASE.directory).exists());
    }

    #[tokio::test]
    async fn the_component_tells_missing_outdated_damaged_and_installed_copies_apart() {
        let (_home, engine) = fixture();
        let state = async || {
            let fact = engine.component().await;
            (fact.installed, fact.version, fact.distribution.unwrap().managed)
        };
        assert_eq!(state().await, (false, None, false));
        copy(&engine, "1.0", "engine");
        assert_eq!(state().await, (false, Some("1.0".into()), true));
        copy(&engine, "2.0", "damaged");
        assert_eq!(state().await, (false, Some("2.0".into()), true));
        fs::write(engine.0.directory().join("engine"), "").unwrap();
        assert_eq!(state().await, (true, Some("2.0".into()), true));
    }

    #[tokio::test]
    async fn a_new_release_replaces_old_and_damaged_copies_once_no_app_uses_them() {
        let (_home, engine) = fixture();
        copy(&engine, "1.0", "engine");
        copy(&engine, "2.0", "damaged");
        let staged = stage(&engine);
        let lease = engine.0.lease().await;
        assert!(engine.0.promote(staged.path()).is_err());
        assert_eq!(engine.0.copies().len(), 2);
        drop(lease);
        discard(engine.0.promote(staged.path()).unwrap()).await.unwrap();
        assert_eq!(engine.0.copies(), [(engine.0.directory(), "2.0".to_owned())]);
        assert_eq!(fs::read_to_string(engine.binary()).unwrap(), "new");
        drop(staged);
        let left: Vec<_> = fs::read_dir(engine.0.root()).unwrap().map(|entry| entry.unwrap().path()).collect();
        assert_eq!(left, [engine.0.directory()]);
    }

    #[test]
    fn a_failed_replacement_keeps_the_previous_copy() {
        let (_home, engine) = fixture();
        copy(&engine, "1.0", "engine");
        let empty = tempfile::tempdir_in(&engine.0.root).unwrap();
        assert!(engine.0.promote(empty.path()).is_err());
        assert_eq!(engine.0.copies().len(), 1);
    }

    #[tokio::test]
    async fn installing_needs_the_license_and_removal_waits_for_open_apps() {
        let (_home, engine) = fixture();
        assert!(engine.0.install(&[], Arc::new(|_| panic!("unexpected progress"))).await.is_err());
        copy(&engine, "1.0", "engine");
        let lease = engine.0.lease().await;
        let licenses = [RELEASE.license_id.to_owned()];
        for refused in
            [engine.0.remove().await, engine.0.install(&licenses, Arc::new(|_| panic!("unexpected progress"))).await]
        {
            let Err(Failure::Step(error)) = refused else { panic!("expected a refusal") };
            assert_eq!(error.failure_class(), Class::InUse);
        }
        assert_eq!(engine.0.copies().len(), 1);
        drop(lease);
        engine.0.remove().await.unwrap();
        assert!(engine.0.copies().is_empty());
        assert!(engine.0.remove().await.is_err());
    }

    #[tokio::test]
    async fn an_interrupted_change_is_swept_without_touching_a_running_one_or_the_other_engine() {
        let (home, engine) = fixture();
        copy(&engine, "2.0", "engine");
        let outside = home.path().join("outside");
        fs::create_dir(&outside).unwrap();
        fs::write(outside.join("file"), "kept").unwrap();
        let root = engine.0.root();
        for abandoned in [".install-engine-a", ".remove-engine-b", ".install-other-c"] {
            fs::create_dir(root.join(abandoned)).unwrap();
            fs::write(root.join(abandoned).join("file"), "part").unwrap();
        }
        symlink(&outside, root.join(".remove-engine-link")).unwrap();
        let names = || {
            let mut names: Vec<_> =
                fs::read_dir(root).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
            names.sort();
            names
        };
        let before = names();
        let changing = engine.0.changing.lock().await;
        engine.0.sweep().await;
        assert_eq!(names(), before);
        drop(changing);
        engine.0.sweep().await;
        assert_eq!(names(), [".install-other-c", ".remove-engine-link", RELEASE.directory]);
        assert_eq!(fs::read_to_string(outside.join("file")).unwrap(), "kept");

        fs::create_dir(root.join(".install-engine-d")).unwrap();
        engine.0.remove().await.unwrap();
        assert_eq!(names(), [".install-other-c", ".remove-engine-link"]);
    }
}
