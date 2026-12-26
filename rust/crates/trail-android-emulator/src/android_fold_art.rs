//! The art an Android fold's 3D model is built from, packed in one file so the daemon serves it as it
//! serves the foldable iPhone's model: content-addressed, in chunks, to any client. Only this computer
//! has the skin (the Android SDK's or the art Trail downloaded); a client builds the model from the
//! package.

use std::path::{Path, PathBuf};
use std::time::SystemTime;

use sha2::{Digest, Sha256};
use trail_logging::{Area, LogValue, Logger};

use crate::AndroidAVDDeviceFrameResolver;
use crate::files::{is_readable_file, standardized, write_atomically};

static LOG: Logger = Logger::new(Area::Daemon, "device-model");

/// The folds with a model of their own, by the AVD's `hw.device.name`, which is also the name of
/// their skin. Never an approximate model.
const FOLDS: [&str; 3] = ["pixel_9_pro_fold", "pixel_fold", "pixel_10_pro_fold"];

/// What the model reads inside the skin's folder: the cover and the inner face.
const ART: [&str; 2] = ["closed/back.webp", "default/back.webp"];

const MAGIC: &[u8] = b"TRAILFA1";
const MAXIMUM_ENTRY_BYTES: usize = 32 * 1_024 * 1_024;

/// One fold's packed art, written in the cache.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidFoldArtFile {
    pub path: PathBuf,
    pub skin_name: &'static str,
}

/// Where the skins of the folds are looked for.
#[derive(Debug, Clone, Default)]
pub struct AndroidFoldArtSources {
    /// `TRAIL_ANDROID_FOLD_SKIN`: one skin folder. It stands only for the fold its folder is named
    /// after, so another fold never draws its art with that fold's measurements.
    pub skin_override: Option<PathBuf>,
    /// The Android SDKs, in order.
    pub sdk_roots: Vec<PathBuf>,
    /// `<data>/device-art`: the art Trail downloaded, one folder per pinned commit.
    pub downloaded: Option<PathBuf>,
}

impl AndroidFoldArtSources {
    /// The sources of this process, with the art downloaded into `data_directory`.
    pub fn process(data_directory: &Path) -> Self {
        Self {
            skin_override: std::env::var_os("TRAIL_ANDROID_FOLD_SKIN")
                .filter(|path| !path.is_empty())
                .map(PathBuf::from),
            sdk_roots: AndroidAVDDeviceFrameResolver::default_sdk_roots(),
            downloaded: Some(data_directory.join("device-art")),
        }
    }

    /// The first folder with both faces of `skin`.
    fn locate(&self, skin: &str) -> Option<PathBuf> {
        let mut candidates = Vec::new();
        if let Some(folder) = &self.skin_override {
            if standardized(folder).file_name().is_some_and(|name| name == skin) {
                candidates.push(folder.clone());
            } else {
                LOG.notice(
                    "TRAIL_ANDROID_FOLD_SKIN ignored for this fold: its folder must be named after the skin",
                    &[("skin", LogValue::private(skin)), ("override", LogValue::private(folder.display()))],
                );
            }
        }
        candidates.extend(self.sdk_roots.iter().map(|root| root.join("skins").join(skin)));
        candidates.extend(self.downloaded.iter().flat_map(|root| downloaded_skins(skin, root)));
        candidates.into_iter().find(|folder| ART.iter().all(|art| is_readable_file(&folder.join(art))))
    }

    /// The art of the fold `hardware_model`, packed into `cache_directory`; nothing for a device that
    /// is not one of them, or whose skin is not on this computer.
    ///
    /// The file is named by its content: the same art keeps the same file and its identity, so it is
    /// hashed once and a client keeps it across launches.
    pub fn pack(&self, hardware_model: &str, cache_directory: &Path) -> Option<AndroidFoldArtFile> {
        let skin_name = FOLDS.into_iter().find(|fold| *fold == hardware_model)?;
        let Some(skin) = self.locate(skin_name) else {
            LOG.debug("Android fold skin not on this computer", &[("skin", LogValue::private(skin_name))]);
            return None;
        };
        match write_package(&skin, cache_directory) {
            Ok(path) => Some(AndroidFoldArtFile { path, skin_name }),
            Err(error) => {
                LOG.debug(
                    "Android fold art not packed",
                    &[("skin", LogValue::private(skin_name)), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }
}

/// `<root>/<commit>/<skin>` for every pinned commit downloaded, most recently written first. The skin
/// folder's own date: a commit folder's changes whenever any device lands in it.
fn downloaded_skins(skin: &str, root: &Path) -> Vec<PathBuf> {
    let commits = match std::fs::read_dir(root) {
        Ok(commits) => commits,
        Err(error) => {
            LOG.debug(
                "No downloaded device art",
                &[("root", LogValue::private(root.display())), ("cause", LogValue::error(&error))],
            );
            return Vec::new();
        }
    };
    let mut dated: Vec<(SystemTime, PathBuf)> = commits
        .flatten()
        .filter(|commit| !commit.file_name().to_string_lossy().starts_with('.'))
        .map(|commit| {
            let folder = commit.path().join(skin);
            let written = std::fs::metadata(&folder).and_then(|metadata| metadata.modified());
            (written.unwrap_or(SystemTime::UNIX_EPOCH), folder)
        })
        .collect();
    dated.sort_by_key(|one| std::cmp::Reverse(one.0));
    dated.into_iter().map(|(_, folder)| folder).collect()
}

fn write_package(skin: &Path, cache_directory: &Path) -> std::io::Result<PathBuf> {
    let mut entries = Vec::with_capacity(ART.len());
    for art in ART {
        entries.push((art, std::fs::read(skin.join(art))?));
    }
    let package = encode(&entries)?;
    let name: String = Sha256::digest(&package).iter().map(|byte| format!("{byte:02x}")).collect();
    let path = cache_directory.join(format!("{name}.androidFoldArt"));
    if !path.exists() {
        std::fs::create_dir_all(cache_directory)?;
        write_atomically(&path, &package)?;
    }
    Ok(path)
}

/// All integers big-endian: the magic, an entry count (16 bits), then per entry the path's byte count
/// (16 bits), the path (relative to the skin's folder), the data's byte count (32 bits) and the data.
/// The same art always packs to the same bytes, so its SHA-256 names it.
fn encode(entries: &[(&str, Vec<u8>)]) -> std::io::Result<Vec<u8>> {
    let too_large = || std::io::Error::other("the package does not hold that much");
    let mut package = MAGIC.to_vec();
    package.extend(u16::try_from(entries.len()).map_err(|_| too_large())?.to_be_bytes());
    for (path, data) in entries {
        if data.len() > MAXIMUM_ENTRY_BYTES {
            return Err(too_large());
        }
        package.extend(u16::try_from(path.len()).map_err(|_| too_large())?.to_be_bytes());
        package.extend(path.as_bytes());
        package.extend(u32::try_from(data.len()).map_err(|_| too_large())?.to_be_bytes());
        package.extend(data);
    }
    Ok(package)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_skin(folder: &Path, seed: u8) {
        for (index, art) in ART.iter().enumerate() {
            let path = folder.join(art);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, vec![seed + index as u8; 3]).unwrap();
        }
    }

    #[test]
    fn packs_the_layout_clients_read() {
        let package = encode(&[("a/b", vec![1, 2, 3])]).unwrap();
        assert_eq!(package, b"TRAILFA1\x00\x01\x00\x03a/b\x00\x00\x00\x03\x01\x02\x03");
    }

    #[test]
    fn the_same_art_keeps_the_same_file() {
        let folder = tempfile::tempdir().unwrap();
        write_skin(&folder.path().join("sdk/skins/pixel_fold"), 1);
        let sources = AndroidFoldArtSources { sdk_roots: vec![folder.path().join("sdk")], ..Default::default() };
        let cache = folder.path().join("cache");
        let packed = sources.pack("pixel_fold", &cache).unwrap();
        assert_eq!(packed.skin_name, "pixel_fold");
        assert_eq!(sources.pack("pixel_fold", &cache), Some(packed));
        assert_eq!(std::fs::read_dir(&cache).unwrap().count(), 1);
    }

    #[test]
    fn a_device_without_a_model_or_a_skin_has_no_art() {
        let folder = tempfile::tempdir().unwrap();
        write_skin(&folder.path().join("sdk/skins/pixel_9"), 1);
        let sources = AndroidFoldArtSources { sdk_roots: vec![folder.path().join("sdk")], ..Default::default() };
        assert_eq!(sources.pack("pixel_9", folder.path()), None);
        assert_eq!(sources.pack("pixel_fold", folder.path()), None);
        std::fs::create_dir_all(folder.path().join("sdk/skins/pixel_fold/closed")).unwrap();
        std::fs::write(folder.path().join("sdk/skins/pixel_fold/closed/back.webp"), [1]).unwrap();
        assert_eq!(sources.pack("pixel_fold", folder.path()), None, "both faces are needed");
    }

    #[test]
    fn the_override_stands_only_for_the_fold_it_is_named_after() {
        let folder = tempfile::tempdir().unwrap();
        let named = folder.path().join("elsewhere/pixel_fold");
        write_skin(&named, 1);
        let downloaded = folder.path().join("device-art");
        write_skin(&downloaded.join("abc123/pixel_9_pro_fold"), 5);
        let sources = AndroidFoldArtSources {
            skin_override: Some(named.clone()),
            sdk_roots: Vec::new(),
            downloaded: Some(downloaded.clone()),
        };
        assert_eq!(sources.locate("pixel_fold"), Some(named));
        assert_eq!(sources.locate("pixel_9_pro_fold"), Some(downloaded.join("abc123/pixel_9_pro_fold")));
        assert_eq!(sources.locate("pixel_10_pro_fold"), None);
    }
}
