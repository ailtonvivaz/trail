//! The data slot belongs to this launch. Resolve only the known app directories,
//! one component at a time relative to pinned directory handles.
use crate::{Channel, Control, LOG, Running, surface};
use async_trait::async_trait;
use rustix::fs::{Dir, Mode, OFlags, openat};
use rustix::io::Errno;
use std::{fs::File, io::Read, os::unix::fs::MetadataExt, path::PathBuf, sync::Arc};
use tokio_util::sync::CancellationToken;
use trail_android_tools::{AndroidAppDataReader, AndroidAppDataSourceToken, AndroidAppDataStorage};
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{AppDataLimits, FileTreeDepth, FileTreeWatcher, FileTreeWatching};
use trail_host::{file_identity, open_file_identity};
use trail_instance::{disconnected, invalid_reply, unavailable};
use trail_logging::LogValue;

const DIRS: [&str; 3] = ["shared_prefs", "databases", "files/mmkv"];
fn flags() -> OFlags {
    OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK
}
fn io_error() -> TrailError {
    TrailError::new(TrailErrorCode::TargetNotFound, "The selected app data is no longer available.")
}

fn directory(parent: &File, name: &str) -> Result<File, Errno> {
    if name.is_empty() || name == "." || name == ".." || name.contains('/') {
        return Err(Errno::INVAL);
    }
    openat(parent, name, flags() | OFlags::DIRECTORY, Mode::empty()).map(File::from)
}

#[derive(Clone)]
pub(crate) struct Storage {
    handle: Arc<File>,
    folder: PathBuf,
    app: String,
    ended: CancellationToken,
}

pub(crate) async fn open(running: &Running, app: &str, channel: &mut Channel) -> Option<Storage> {
    match admit(running, app, channel).await {
        Ok(storage) => Some(storage),
        Err(error) => {
            LOG.debug(
                "App storage is unavailable for this Android instance",
                &[("error.code", LogValue::public(error.code))],
            );
            None
        }
    }
}

async fn admit(running: &Running, app: &str, channel: &mut Channel) -> TrailResult<Storage> {
    AndroidAppDataSourceToken::validate_application_id(app)?;
    let journal = &running.journal;
    let stats = channel.command("stats").await?;
    let mut folder = journal.root.clone();
    let mut current =
        File::from(rustix::fs::open(&folder, flags() | OFlags::DIRECTORY, Mode::empty()).map_err(|_| io_error())?);
    if !journal.owns_directory(&current)? || surface::field(&stats, "pid")? != journal.process()?.pid.to_string() {
        return Err(disconnected());
    }
    for part in ["state", "cache", "data", app, crate::lifecycle::DATA_SLOT] {
        current = directory(&current, part).map_err(|_| io_error())?;
        folder.push(part);
    }
    if folder.to_str() != Some(surface::field(&stats, "data")?) {
        return Err(invalid_reply("android_data_slot"));
    }
    Ok(Storage { handle: Arc::new(current), folder, app: app.into(), ended: running.ended.clone() })
}

impl Control {
    pub(super) fn app_reader(&self) -> TrailResult<AndroidAppDataReader<Storage>> {
        let storage = self.data.as_ref().ok_or_else(|| unavailable("get_app_data"))?;
        storage.check()?;
        Ok(AndroidAppDataReader::new(storage.clone(), &self.app))
    }

    pub(super) fn observe_data(&self) -> TrailResult<Option<EventStream<()>>> {
        let storage = self.data.as_ref().ok_or_else(|| unavailable("get_app_data"))?;
        storage.check()?;
        let watcher = FileTreeWatcher::new(self.clock.clone());
        Ok(watcher.changes(
            &storage.folder,
            FileTreeDepth::Files { ignoring: vec!["cache/".into(), "code_cache/".into()] },
            "instance-app-data",
        ))
    }
}

impl Storage {
    fn check(&self) -> TrailResult<()> {
        if self.ended.is_cancelled() {
            return Err(disconnected());
        }
        let id = open_file_identity(&self.handle).map_err(|_| io_error())?;
        if !id.is_same_file(&file_identity(&self.folder).map_err(|_| io_error())?) {
            return Err(io_error());
        }
        Ok(())
    }

    async fn use_slot<T: Send + 'static>(
        &self,
        application: &str,
        task: impl FnOnce(&Self) -> TrailResult<T> + Send + 'static,
    ) -> TrailResult<T> {
        if application != self.app {
            return Err(io_error());
        }
        let slot = self.clone();
        tokio::task::spawn_blocking(move || {
            slot.check()?;
            let value = task(&slot)?;
            slot.check()?;
            Ok(value)
        })
        .await
        .map_err(|_| io_error())?
    }

    fn parent(&self, name: &str) -> TrailResult<Option<File>> {
        if !DIRS.contains(&name) {
            return Err(io_error());
        }
        let mut folder = self.handle.try_clone().map_err(|_| io_error())?;
        for part in name.split('/') {
            folder = match directory(&folder, part) {
                Ok(file) => file,
                Err(Errno::NOENT) => return Ok(None),
                Err(_) => return Err(io_error()),
            };
        }
        Ok(Some(folder))
    }

    fn list(&self, relative: &str) -> TrailResult<String> {
        let Some(parent) = self.parent(relative)? else { return Ok(String::new()) };
        let entries = Dir::read_from(&parent).map_err(|_| io_error())?;
        let mut names = Vec::new();
        for item in entries.take(4097) {
            let item = item.map_err(|_| io_error())?;
            let Ok(name) = item.file_name().to_str() else { continue };
            if name == "."
                || name == ".."
                || name.contains('/')
                || name.trim() != name
                || name.len() > AppDataLimits::MAXIMUM_NAME_BYTES
                || AndroidAppDataSourceToken::validate(name).is_err()
            {
                continue;
            }
            let info = rustix::fs::statat(&parent, name, rustix::fs::AtFlags::SYMLINK_NOFOLLOW);
            match info {
                Ok(stat)
                    if rustix::fs::FileType::from_raw_mode(stat.st_mode) == rustix::fs::FileType::RegularFile
                        && stat.st_nlink == 1 =>
                {
                    names.push(name.to_owned())
                }
                Ok(_) | Err(Errno::NOENT) => continue,
                Err(_) => return Err(io_error()),
            }
            if names.len() > AppDataLimits::MAXIMUM_SOURCES {
                break;
            }
        }
        names.sort();
        Ok(names.join("\n"))
    }

    fn file(&self, relative: &str) -> TrailResult<Option<File>> {
        AndroidAppDataSourceToken::validate(relative)?;
        let (folder, name) = relative.rsplit_once('/').ok_or_else(io_error)?;
        let Some(parent) = self.parent(folder)? else { return Ok(None) };
        let file = match openat(&parent, name, flags(), Mode::empty()) {
            Ok(fd) => File::from(fd),
            Err(Errno::NOENT) => return Ok(None),
            Err(_) => return Err(io_error()),
        };
        let meta = file.metadata().map_err(|_| io_error())?;
        if !meta.is_file() || meta.nlink() != 1 {
            return Err(io_error());
        }
        Ok(Some(file))
    }

    fn bytes(&self, relative: &str, bound: usize) -> TrailResult<Vec<u8>> {
        let file = self.file(relative)?.ok_or_else(io_error)?;
        let mut bytes = Vec::new();
        file.take(bound.min(AppDataLimits::MAXIMUM_FILE_BYTES) as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| io_error())?;
        if bytes.len() > bound.min(AppDataLimits::MAXIMUM_FILE_BYTES) {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The app data file exceeds the supported size.",
            )
            .detail("reason", "output_bound"));
        }
        Ok(bytes)
    }
}

#[async_trait]
impl AndroidAppDataStorage for Storage {
    async fn list_sources(&self, app: &str) -> TrailResult<Option<[String; 3]>> {
        self.use_slot(app, |s| Ok(Some([s.list(DIRS[0])?, s.list(DIRS[1])?, s.list(DIRS[2])?]))).await
    }
    async fn preferences(&self, app: &str) -> TrailResult<Option<String>> {
        self.use_slot(app, |s| s.list(DIRS[0]).map(Some)).await
    }
    async fn read_binary(&self, relative: &str, app: &str, maximum: usize) -> TrailResult<Vec<u8>> {
        let relative = relative.to_owned();
        self.use_slot(app, move |s| s.bytes(&relative, maximum)).await
    }
    async fn remote_file_exists(&self, relative: &str, app: &str) -> TrailResult<bool> {
        let relative = relative.to_owned();
        self.use_slot(app, move |s| Ok(s.file(&relative)?.is_some())).await
    }
    async fn verify_boot_fence(&self) -> TrailResult<()> {
        self.check()
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};
    #[tokio::test]
    async fn data_is_scoped_to_one_slot_and_skips_links_and_overlong_reads() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("slot");
        let prefs = folder.join("shared_prefs");
        fs::create_dir_all(&prefs).unwrap();
        let sample = br#"<map><string name="key">value</string></map>"#;
        fs::write(prefs.join("sample.xml"), sample).unwrap();
        let other = dir.path().join("other.xml");
        fs::write(&other, "outside").unwrap();
        symlink(&other, prefs.join("link.xml")).unwrap();
        fs::hard_link(&other, prefs.join("other.xml")).unwrap();
        symlink(dir.path(), folder.join("databases")).unwrap();
        let app = "com.example.app";
        let slot = Storage {
            handle: Arc::new(File::open(&folder).unwrap()),
            folder: folder.clone(),
            app: app.into(),
            ended: CancellationToken::new(),
        };
        assert_eq!(slot.list("shared_prefs").unwrap(), "sample.xml");
        assert!(slot.file("databases/other.xml").is_err());
        for path in ["shared_prefs/other.xml", "shared_prefs/link.xml", "../other.xml", "files/other.xml"] {
            assert!(slot.file(path).is_err());
        }
        assert!(slot.read_binary("shared_prefs/sample.xml", "com.example.other", 200).await.is_err());
        assert!(slot.read_binary("shared_prefs/sample.xml", app, 3).await.is_err());
        let reader = AndroidAppDataReader::new(slot.clone(), app);
        let result = reader.read_content("shared_prefs").await.unwrap();
        let trail_diagnostics::AppDataContent::KeyValue { groups, .. } = result else { panic!("expected preferences") };
        assert_eq!(groups[0].entries[0].value, "value");
        fs::rename(&folder, dir.path().join("detached")).unwrap();
        fs::create_dir(&folder).unwrap();
        assert!(slot.check().is_err());
    }
}
