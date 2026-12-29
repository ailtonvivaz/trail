//! Writes an AVD without `avdmanager`, and fetches its device-art skin.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use async_trait::async_trait;
use reqwest::Url;
use trail_android::emulator::avd;
use trail_base::OnDrop;
use trail_logging::{Area, LogValue, Logger};

use crate::archive::extract_tar_gz;
use crate::device_models::AndroidDeviceModels;
use crate::downloader::{AndroidPackageDownloadError, get_all};
use crate::files;

static LOG: Logger = Logger::new(Area::Android, "setup.avd");

/// What to write for one AVD. `skin_path` is the absolute folder of the device-art skin, when
/// present.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidAVDSpec {
    pub name: String,
    pub display_name: String,
    pub image_version: crate::ImageVersion,
    pub tag: String,
    pub abi: String,
    pub profile_id: String,
    pub screen_width: u32,
    pub screen_height: u32,
    pub density: u32,
    pub ram_mb: u32,
    pub data_partition: String,
    pub skin_path: Option<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AndroidAVDWriteError {
    #[error("disk: {detail}")]
    Disk { detail: String },
    #[error("unknown: {detail}")]
    Unknown { detail: String },
}

impl AndroidAVDWriteError {
    pub fn failure_class_name(&self) -> &'static str {
        match self {
            Self::Disk { .. } => "disk",
            Self::Unknown { .. } => "unknown",
        }
    }
}

/// Writes `<name>.avd/config.ini` first (in a temp folder, then renamed) and the `<name>.ini`
/// pointer last, so a crash never leaves an ini without its folder.
#[derive(Debug, Clone)]
pub struct AndroidAVDWriter {
    avd_home: PathBuf,
}

/// Where this process's AVDs live (`ANDROID_AVD_HOME`, `ANDROID_SDK_HOME`, `~/.android/avd`).
pub fn default_avd_home() -> PathBuf {
    let home = trail_host::paths::user_home().unwrap_or_default();
    avd::default_avd_directory(&|name| std::env::var(name).ok(), &home)
}

impl AndroidAVDWriter {
    pub fn new(avd_home: impl Into<PathBuf>) -> Self {
        Self { avd_home: avd_home.into() }
    }

    /// Returns the final AVD name (suffixed `_2`, `_3`... on collision).
    pub fn write(&self, spec: &AndroidAVDSpec) -> Result<String, AndroidAVDWriteError> {
        self.write_files(spec).map_err(|error| {
            LOG.debug(
                "AVD could not be written",
                &[("name", LogValue::private(&spec.name)), ("error", LogValue::error(&error))],
            );
            if files::is_out_of_space(&error) {
                AndroidAVDWriteError::Disk { detail: "no space left on device".to_owned() }
            } else {
                AndroidAVDWriteError::Unknown { detail: error.kind().to_string() }
            }
        })
    }

    fn write_files(&self, spec: &AndroidAVDSpec) -> std::io::Result<String> {
        std::fs::create_dir_all(&self.avd_home)?;
        let (name, display_name) = self.available_name(&spec.name, &spec.display_name);
        let folder = self.avd_home.join(format!("{name}.avd"));
        let pointer = self.avd_home.join(format!("{name}.ini"));

        let temp = self.avd_home.join(format!(".{name}.avd.tmp-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp)?;
        std::fs::write(temp.join("config.ini"), config_ini(spec, &name, &display_name))
            .and_then(|()| std::fs::rename(&temp, &folder))
            .inspect_err(|_| files::remove_scratch(&temp, &LOG, "AVD temp folder after a failed write"))?;
        files::write_atomically(&pointer, pointer_ini(&folder, &name, spec.image_version).as_bytes(), &LOG)
            .inspect_err(|_| files::remove_scratch(&folder, &LOG, "AVD folder after a failed pointer"))?;
        Ok(name)
    }

    /// The name an AVD of `name` would get now (`_2`, `_3`... when taken), with its display name;
    /// what `write` will use.
    pub fn available_name(&self, name: &str, display_name: &str) -> (String, String) {
        let taken = |name: &str| {
            self.avd_home.join(format!("{name}.ini")).exists() || self.avd_home.join(format!("{name}.avd")).exists()
        };
        if !taken(name) {
            return (name.to_owned(), display_name.to_owned());
        }
        let mut index = 2u32;
        while taken(&format!("{name}_{index}")) {
            index += 1;
        }
        (format!("{name}_{index}"), format!("{display_name} {index}"))
    }
}

fn pointer_ini(folder: &Path, name: &str, image_version: crate::ImageVersion) -> String {
    format!(
        "avd.ini.encoding=UTF-8\npath={}\npath.rel=avd/{name}.avd\ntarget=android-{image_version}\n",
        folder.display()
    )
}

/// Control and invisible format characters.
fn is_control(c: char) -> bool {
    c.is_control()
        || matches!(c,
            '\u{AD}' | '\u{600}'..='\u{605}' | '\u{61C}' | '\u{6DD}' | '\u{70F}' | '\u{8E2}' | '\u{180E}'
            | '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{2064}'
            | '\u{2066}'..='\u{206F}' | '\u{FEFF}' | '\u{FFF9}'..='\u{FFFB}' | '\u{110BD}'
            | '\u{1D173}'..='\u{1D17A}' | '\u{E0001}' | '\u{E0020}'..='\u{E007F}')
}

/// Values land in `key=value` lines: control characters (CR, LF, NUL…) would start a new key.
fn ini_value(value: &str) -> String {
    value.chars().filter(|&c| !is_control(c)).collect()
}

fn config_ini(spec: &AndroidAVDSpec, name: &str, display_name: &str) -> String {
    let display_name = ini_value(display_name);
    let name = ini_value(name);
    let AndroidAVDSpec { tag, abi, image_version, .. } = spec;
    let cpu_arch = match abi.as_str() {
        "arm64-v8a" => "arm64",
        other => other,
    };
    let tag_display = match tag.as_str() {
        "google_apis" => "Google APIs",
        "google_apis_playstore" => "Google Play",
        "default" => "Default Android System Image",
        other => other,
    };
    let mut lines = vec![
        format!("AvdId={name}"),
        format!("avd.ini.displayname={display_name}"),
        "avd.ini.encoding=UTF-8".to_owned(),
        format!("PlayStore.enabled={}", tag == "google_apis_playstore"),
        format!("abi.type={abi}"),
        format!("hw.cpu.arch={cpu_arch}"),
        "hw.cpu.ncore=4".to_owned(),
        format!("hw.ramSize={}", spec.ram_mb),
        format!("disk.dataPartition.size={}", spec.data_partition),
        format!("image.sysdir.1=system-images/android-{image_version}/{tag}/{abi}/"),
        format!("tag.id={tag}"),
        format!("tag.display={tag_display}"),
        format!("target=android-{image_version}"),
        format!("hw.lcd.width={}", spec.screen_width),
        format!("hw.lcd.height={}", spec.screen_height),
        format!("hw.lcd.density={}", spec.density),
        "hw.keyboard=yes".to_owned(),
        "hw.gpu.enabled=yes".to_owned(),
        "hw.gpu.mode=auto".to_owned(),
        // Output on: the guest's sound (TalkBack's speech included) reaches the host and the
        // Emulator's `streamAudio`, which records it. Without it the Emulator has no audio device to
        // stream from. Input stays off: Trail never opens the host's microphone for a device.
        "hw.audioInput=no".to_owned(),
        "hw.audioOutput=yes".to_owned(),
        "fastboot.forceColdBoot=no".to_owned(),
        format!("hw.device.name={}", spec.profile_id),
        "hw.device.manufacturer=Google".to_owned(),
    ];
    lines.extend(AndroidDeviceModels::fold_settings(&spec.profile_id).iter().copied().map(str::to_owned));
    if let Some(skin) = &spec.skin_path {
        let skin_name = skin.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
        let skin_path: PathBuf = skin.components().collect();
        lines.push(format!("skin.name={skin_name}"));
        lines.push(format!("skin.path={}", skin_path.display()));
        lines.push("showDeviceFrame=yes".to_owned());
    } else {
        lines.push("showDeviceFrame=no".to_owned());
    }
    lines.join("\n") + "\n"
}

/// Fetches a skin archive.
#[async_trait]
pub trait SkinSource: Send + Sync {
    async fn fetch(&self, url: Url) -> Result<Vec<u8>, AndroidPackageDownloadError>;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct HttpSkinSource;

#[async_trait]
impl SkinSource for HttpSkinSource {
    async fn fetch(&self, url: Url) -> Result<Vec<u8>, AndroidPackageDownloadError> {
        get_all(url).await
    }
}

/// Downloads the official AOSP device-art skin (`back`, `mask`, `layout`) for a device profile into
/// `<sdk>/skins/<profile>`. Fail-soft: any error is logged and yields `None` (the AVD then has no
/// frame).
#[derive(Clone)]
pub struct AndroidSkinFetcher {
    source: Arc<dyn SkinSource>,
}

impl Default for AndroidSkinFetcher {
    fn default() -> Self {
        Self::new(Arc::new(HttpSkinSource))
    }
}

impl AndroidSkinFetcher {
    pub fn new(source: Arc<dyn SkinSource>) -> Self {
        Self { source }
    }

    pub fn archive_url(profile: &str) -> Option<Url> {
        let text = format!(
            "https://android.googlesource.com/platform/tools/adt/idea/+archive/refs/heads/mirror-goog-studio-main/artwork/resources/device-art-resources/{profile}.tar.gz"
        );
        Url::parse(&text).inspect_err(|error| LOG.debug("Skin URL invalid", &[("error", LogValue::error(error))])).ok()
    }

    /// The skin folder, or `None` when it could not be obtained.
    pub async fn fetch_skin(&self, profile: &str, sdk_root: &Path) -> Option<PathBuf> {
        let valid = !profile.is_empty() && profile.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
        let Some(url) = valid.then(|| Self::archive_url(profile)).flatten() else {
            LOG.debug("Skin profile rejected", &[("profile", LogValue::private(profile))]);
            return None;
        };
        let skin = sdk_root.join("skins").join(profile);
        if skin.join("layout").exists() {
            return Some(skin);
        }

        let temp = sdk_root.join(".temp");
        let token = uuid::Uuid::new_v4();
        let archive = temp.join(format!("skin-{profile}-{token}.tar.gz"));
        let extraction = temp.join(format!("skin-x-{profile}-{token}"));
        let _cleanup = OnDrop::new(|| {
            files::remove_scratch(&archive, &LOG, "skin archive");
            files::remove_scratch(&extraction, &LOG, "skin extraction");
        });
        let failed = |error: &dyn std::fmt::Display| {
            LOG.debug(
                "Skin could not be fetched",
                &[("profile", LogValue::private(profile)), ("error", LogValue::private(error))],
            );
        };

        if let Err(error) = std::fs::create_dir_all(&extraction) {
            failed(&error);
            return None;
        }
        let data = self.source.fetch(url).await.inspect_err(|error| failed(error)).ok()?;
        std::fs::write(&archive, data).inspect_err(|error| failed(error)).ok()?;
        let (from, into) = (archive.clone(), extraction.clone());
        match tokio::task::spawn_blocking(move || extract_tar_gz(&from, &into)).await {
            Ok(Ok(())) => {}
            Ok(Err(error)) => {
                LOG.debug(
                    "Skin extraction failed",
                    &[("profile", LogValue::private(profile)), ("error", LogValue::private(&error))],
                );
                return None;
            }
            Err(error) => {
                failed(&error);
                return None;
            }
        }
        if !extraction.join("layout").exists() {
            LOG.debug("Skin archive has no layout", &[("profile", LogValue::private(profile))]);
            return None;
        }
        let install = || -> std::io::Result<()> {
            std::fs::create_dir_all(sdk_root.join("skins"))?;
            if skin.exists() {
                std::fs::remove_dir_all(&skin)?;
            }
            std::fs::rename(&extraction, &skin)
        };
        install().inspect_err(|error| failed(error)).ok()?;
        Some(skin)
    }
}
