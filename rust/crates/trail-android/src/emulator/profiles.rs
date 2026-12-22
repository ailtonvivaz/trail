//! The commercial names of the Android SDK's hardware profiles: the `<d:name>` ("Pixel 8") of each
//! `<d:device>` by its `<d:id>` (`pixel_8`, the AVD's `hw.device.name`). The SDK ships them as XML
//! inside `cmdline-tools/<version>/lib/sdklib/tools.sdklib.jar`
//! (`com/android/sdklib/devices/*.xml`); profiles the user made in Android Studio live in
//! `~/.android/devices.xml`, same format. A jar is a zip, read in process (no Java, no `unzip`).

use std::collections::{BTreeMap, HashMap};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::SystemTime;

use quick_xml::events::Event;

use crate::log::{DEVICE as LOG, error_field};

const ARCHIVE_ENTRY_PREFIX: &str = "com/android/sdklib/devices/";
const MAXIMUM_ENTRY_BYTES: u64 = 16 * 1024 * 1024;

pub type ProfileNames = BTreeMap<String, String>;

/// Reads the SDK's jar; tests replace it to observe the reads.
pub trait ArchiveReader: Send + Sync {
    fn entry_names(&self, archive: &Path) -> std::io::Result<Vec<String>>;
    fn read_entry(&self, archive: &Path, entry: &str) -> std::io::Result<Vec<u8>>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct ZipArchiveReader;

impl ZipArchiveReader {
    fn open(archive: &Path) -> std::io::Result<zip::ZipArchive<std::fs::File>> {
        Ok(zip::ZipArchive::new(std::fs::File::open(archive)?)?)
    }
}

impl ArchiveReader for ZipArchiveReader {
    fn entry_names(&self, archive: &Path) -> std::io::Result<Vec<String>> {
        Ok(Self::open(archive)?.file_names().filter_map(Result::ok).map(|name| name.into_owned()).collect())
    }

    fn read_entry(&self, archive: &Path, entry: &str) -> std::io::Result<Vec<u8>> {
        let mut archive = Self::open(archive)?;
        let mut data = Vec::new();
        archive.by_name(entry)?.take(MAXIMUM_ENTRY_BYTES + 1).read_to_end(&mut data)?;
        if data.len() as u64 > MAXIMUM_ENTRY_BYTES {
            return Err(std::io::Error::other("catalog entry too large"));
        }
        Ok(data)
    }
}

type Cache = Mutex<HashMap<PathBuf, (Option<SystemTime>, ProfileNames)>>;

#[derive(Debug, Default)]
pub struct DeviceProfileCatalog<A = ZipArchiveReader> {
    reader: A,
    /// The SDK catalog already read, by archive path: it only changes when cmdline-tools update,
    /// which moves the archive's modification date.
    sdk_names: Cache,
    /// The user's own profiles, by file path, read again only when the file changes.
    user_names: Cache,
}

impl<A: ArchiveReader> DeviceProfileCatalog<A> {
    pub fn new(reader: A) -> Self {
        Self { reader, sdk_names: Cache::default(), user_names: Cache::default() }
    }

    pub fn reader(&self) -> &A {
        &self.reader
    }

    /// The names of the SDK's profiles and the user's own (the user's win on the same id). Never
    /// fails: what cannot be read is logged and left out, and the AVD then shows its identifier.
    /// Blocks on file reads.
    pub fn names(&self, sdk_root: &Path, user_profiles: &Path) -> ProfileNames {
        let mut names = match catalog_archive(sdk_root) {
            Some(archive) => cached(&self.sdk_names, &archive, || self.read_archive(&archive)),
            None => {
                LOG.debug("no SDK device profile catalog; AVD models stay unnamed", &[]);
                ProfileNames::new()
            }
        };
        names.extend(cached(&self.user_names, user_profiles, || {
            std::fs::read(user_profiles)
                .inspect_err(|error| LOG.debug("no user device profiles", &[error_field(&error)]))
                .map_or_else(|_| ProfileNames::new(), |data| parse_profiles(&data))
        }));
        names
    }

    /// Cached even when empty: an unreadable archive is not read again until it changes.
    fn read_archive(&self, archive: &Path) -> ProfileNames {
        let mut names = ProfileNames::new();
        let read = self.reader.entry_names(archive).and_then(|entries| {
            for entry in catalog_entries(entries.iter().map(String::as_str)) {
                for (id, name) in parse_profiles(&self.reader.read_entry(archive, &entry)?) {
                    names.entry(id).or_insert(name);
                }
            }
            Ok(())
        });
        if let Err(error) = read {
            LOG.debug("SDK device profile catalog not read; AVD models stay unnamed", &[error_field(&error)]);
        }
        names
    }
}

fn cached(cache: &Cache, path: &Path, read: impl FnOnce() -> ProfileNames) -> ProfileNames {
    // A file that does not exist has no date; it is cached as such until it appears.
    let modified = std::fs::metadata(path).and_then(|metadata| metadata.modified()).ok();
    let mut cache = cache.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some((date, names)) = cache.get(path)
        && *date == modified
    {
        return names.clone();
    }
    let names = read();
    cache.insert(path.to_path_buf(), (modified, names.clone()));
    names
}

/// `cmdline-tools/latest`, else the newest versioned `cmdline-tools/<version>` that has it.
pub fn catalog_archive(sdk_root: &Path) -> Option<PathBuf> {
    let tools = sdk_root.join("cmdline-tools");
    let archive = |version: &str| tools.join(version).join("lib").join("sdklib").join("tools.sdklib.jar");
    let latest = archive("latest");
    if latest.exists() {
        return Some(latest);
    }
    let mut versions: Vec<String> = std::fs::read_dir(&tools)
        .inspect_err(|error| LOG.debug("no cmdline-tools", &[error_field(&error)]))
        .ok()?
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .collect();
    versions.sort_by_key(|version| std::cmp::Reverse(numeric_key(version)));
    versions.iter().map(|version| archive(version)).find(|path| path.exists())
}

/// Compares dotted versions by number ("19.0" after "9.0").
fn numeric_key(version: &str) -> Vec<(u64, String)> {
    version.split('.').map(|part| (part.parse().unwrap_or(0), part.to_owned())).collect()
}

/// The catalog's XML entries among a jar's entries.
pub fn catalog_entries<'a>(entries: impl IntoIterator<Item = &'a str>) -> Vec<String> {
    let mut matching: Vec<String> = entries
        .into_iter()
        .map(str::trim)
        .filter(|entry| {
            entry.strip_prefix(ARCHIVE_ENTRY_PREFIX).is_some_and(|name| !name.contains('/'))
                && entry.ends_with(".xml")
        })
        .map(str::to_owned)
        .collect();
    matching.sort();
    matching
}

/// `<d:id>` → `<d:name>` of each `<d:device>` in one devices XML; a device without both is
/// skipped. Only direct children of `device` count. Malformed XML yields what was read before the
/// error.
pub fn parse_profiles(data: &[u8]) -> ProfileNames {
    let mut reader = quick_xml::Reader::from_reader(data);
    let mut names = ProfileNames::new();
    let mut path: Vec<Vec<u8>> = Vec::new();
    let mut text = String::new();
    let (mut name, mut id) = (None::<String>, None::<String>);
    let mut buffer = Vec::new();
    loop {
        match reader.read_event_into(&mut buffer) {
            Ok(Event::Start(start)) => {
                let element = start.local_name().as_ref().to_vec();
                if element == b"device" {
                    (name, id) = (None, None);
                }
                path.push(element);
                text.clear();
            }
            Ok(Event::Text(content)) => text.push_str(&String::from_utf8_lossy(&content)),
            Ok(Event::CData(content)) => text.push_str(&String::from_utf8_lossy(&content)),
            Ok(Event::GeneralRef(reference)) => {
                let entity = String::from_utf8_lossy(&reference).into_owned();
                if let Ok(Some(character)) = reference.resolve_char_ref() {
                    text.push(character);
                } else if let Some(value) = quick_xml::escape::resolve_predefined_entity(&entity) {
                    text.push_str(value);
                }
            }
            Ok(Event::End(_)) => {
                let Some(element) = path.pop() else { break };
                if path.last().is_some_and(|parent| parent == b"device") {
                    let value = text.trim();
                    if !value.is_empty() {
                        match element.as_slice() {
                            b"name" => name = Some(value.to_owned()),
                            b"id" => id = Some(value.to_owned()),
                            _ => {}
                        }
                    }
                }
                if element == b"device"
                    && let (Some(id), Some(name)) = (&id, &name)
                {
                    names.entry(id.clone()).or_insert_with(|| name.clone());
                }
                text.clear();
            }
            Ok(Event::Eof) => break,
            Ok(_) => {}
            Err(error) => {
                LOG.debug("malformed device profile XML", &[error_field(&error)]);
                break;
            }
        }
        buffer.clear();
    }
    names
}
