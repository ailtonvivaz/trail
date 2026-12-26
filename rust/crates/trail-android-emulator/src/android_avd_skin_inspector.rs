//! Why an AVD's `config.ini` has, or lacks, its skin, and the confirmed repair that writes it.

use std::collections::{HashMap, HashSet};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock};

use regex::Regex;
use time::{OffsetDateTime, UtcOffset};
use trail_android::log::DEVICE_FRAME as LOG;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceShellFrameDiagnosis, DeviceShellFrameRepairPlan, DeviceShellFrameRepairResult, DeviceShellFrameState,
    DeviceShellFrameUnrepairableReason,
};
use trail_logging::LogValue;

use crate::AndroidAVDHome;
use crate::android_device_frame_resolver::{
    AndroidAVDConfig, AndroidAVDDeviceFrameResolver, AndroidDeviceFrameResolutionError, FrameFailure,
};
use crate::device_art::AndroidDeviceArtStore;
use crate::files::{is_directory, resolving_links, standardized, write_atomically};
use crate::text::trim_horizontal;

const MAXIMUM_CONFIG_BYTES: u64 = 1024 * 1024;
const SKIN_KEYS: [&str; 3] = ["skin.dynamic", "skin.name", "skin.path"];

/// The wall clock a backup is named after.
pub type AndroidAVDSkinInspectorClock = Arc<dyn Fn() -> OffsetDateTime + Send + Sync>;

/// What an [`AndroidAVDSkinInspector`] reads from; each absent part takes its default.
#[derive(Default)]
pub struct AndroidAVDSkinInspectorOptions {
    /// The AVD home; the process's own by default.
    pub avd_directory: Option<PathBuf>,
    /// The SDK roots the resolver reads, in the same order; the process's own by default.
    pub sdk_roots: Option<Vec<PathBuf>>,
    /// Android Studio's art from AOSP for a profile whose skin is not on this host; `None` =
    /// local only.
    pub art_store: Option<Arc<AndroidDeviceArtStore>>,
    pub now: Option<AndroidAVDSkinInspectorClock>,
}

/// Explains why an AVD's `config.ini` has, or lacks, its skin and, when the skin for its hardware
/// profile is on this host, writes the three `skin.*` lines Android Studio writes and `avdmanager`
/// does not. Trail's mirror needs no repair (the resolver falls back to that same skin); the lines
/// give the Emulator's own window its frame.
///
/// Diagnosis reads only `config.ini` and checks that a `layout` file exists: it never decodes
/// artwork, so the Doctor can run it for every AVD. The only file it ever writes is the AVD's own
/// `config.ini`, after copying it beside itself, and only for a confirmed repair.
pub struct AndroidAVDSkinInspector {
    avd_directory: PathBuf,
    sdk_roots: Vec<PathBuf>,
    art_store: Option<Arc<AndroidDeviceArtStore>>,
    now: AndroidAVDSkinInspectorClock,
}

impl Default for AndroidAVDSkinInspector {
    fn default() -> Self {
        Self::new(AndroidAVDSkinInspectorOptions::default())
    }
}

impl AndroidAVDSkinInspector {
    pub fn new(options: AndroidAVDSkinInspectorOptions) -> Self {
        let avd_directory = standardized(&options.avd_directory.unwrap_or_else(AndroidAVDHome::directory));
        let sdk_roots = options.sdk_roots.unwrap_or_else(AndroidAVDDeviceFrameResolver::default_sdk_roots);
        Self {
            avd_directory,
            sdk_roots: sdk_roots.iter().map(|root| standardized(root)).collect(),
            art_store: options.art_store,
            now: options.now.unwrap_or_else(|| Arc::new(OffsetDateTime::now_utc)),
        }
    }

    pub fn avd_directory(&self) -> &Path {
        &self.avd_directory
    }

    pub fn sdk_roots(&self) -> &[PathBuf] {
        &self.sdk_roots
    }

    pub fn art_store(&self) -> Option<&Arc<AndroidDeviceArtStore>> {
        self.art_store.as_ref()
    }

    pub fn diagnose(&self, device_id: &DeviceId) -> TrailResult<DeviceShellFrameDiagnosis> {
        let avd_root = self.avd_root(device_id)?;
        let config_path = avd_root.join("config.ini");
        let config = Self::read_config(&config_path)
            .map_err(FrameFailure::from)
            .and_then(|data| AndroidAVDConfig::parse(&data).map_err(FrameFailure::from));
        let config = match config {
            Ok(config) => config,
            Err(error) => {
                LOG.debug(
                    "AVD config unreadable for shell diagnosis",
                    &[("avd", LogValue::private(device_id.native_identifier())), ("error", LogValue::error(&error))],
                );
                return DeviceShellFrameDiagnosis::new(
                    device_id.clone(),
                    DeviceShellFrameState::ConfigUnreadable,
                    None,
                    None,
                    None,
                    Some(DeviceShellFrameUnrepairableReason::ConfigUnreadable),
                );
            }
        };

        let hardware_model = config.value("hw.device.name").filter(|value| !value.is_empty()).map(str::to_owned);
        let declared = config.value("skin.path").filter(|value| !value.is_empty()).map(str::to_owned);
        if let Some(declared) = &declared
            && Self::is_deliberately_frameless(declared)
        {
            // Android Studio's "Enable device frame" unchecked: `_no_skin`, or a bare resolution
            // skin. The person chose it; Trail neither advises nor offers a repair.
            return DeviceShellFrameDiagnosis::new(
                device_id.clone(),
                DeviceShellFrameState::FrameDisabled,
                hardware_model,
                Some(declared.clone()),
                None,
                None,
            );
        }
        let state = if let Some(declared) = &declared {
            let candidates =
                AndroidAVDDeviceFrameResolver::skin_directory_candidates(declared, &avd_root, &self.sdk_roots)
                    .map_err(|error| Self::blank_skin_path(device_id, &error))?;
            if candidates.iter().any(|candidate| Self::has_usable_layout(candidate)) {
                return DeviceShellFrameDiagnosis::new(
                    device_id.clone(),
                    DeviceShellFrameState::Available,
                    hardware_model,
                    Some(declared.clone()),
                    None,
                    None,
                );
            }
            DeviceShellFrameState::SkinPathMissing
        } else {
            DeviceShellFrameState::SkinNotDeclared
        };

        let Some(skin_folder) = hardware_model.as_deref().and_then(AndroidAVDDeviceFrameResolver::skin_folder_name)
        else {
            // A declared skin that is gone stays the state the person reads; only the repair is
            // impossible without a profile to name the art.
            return DeviceShellFrameDiagnosis::new(
                device_id.clone(),
                if declared.is_none() { DeviceShellFrameState::NoHardwareProfile } else { state },
                hardware_model,
                declared,
                None,
                Some(DeviceShellFrameUnrepairableReason::NoHardwareProfile),
            );
        };
        let (skin, art_source) = if let Some(local) = self.local_skin(&skin_folder) {
            (local, None)
        } else if let Some((skin, source)) = self.downloadable_skin(&skin_folder) {
            (skin, Some(source))
        } else {
            return DeviceShellFrameDiagnosis::new(
                device_id.clone(),
                state,
                hardware_model,
                declared,
                None,
                Some(DeviceShellFrameUnrepairableReason::SkinNotOnThisMac),
            );
        };
        let skin_path = skin.display().to_string();
        DeviceShellFrameDiagnosis::new(
            device_id.clone(),
            state,
            hardware_model,
            declared,
            Some(DeviceShellFrameRepairPlan {
                config_path: config_path.display().to_string(),
                lines: vec![
                    "skin.dynamic=yes".to_owned(),
                    format!("skin.name={skin_folder}"),
                    format!("skin.path={skin_path}"),
                ],
                skin_path,
                art_source,
            }),
            None,
        )
    }

    /// A `skin.path` that is blank once unquoted (`skin.path=" "`): no folder to look in.
    fn blank_skin_path(device_id: &DeviceId, error: &AndroidDeviceFrameResolutionError) -> TrailError {
        TrailError::new(TrailErrorCode::Internal, "The AVD declares a blank skin path.")
            .detail("deviceId", device_id.as_str())
            .detail("causeType", type_name_of(error))
    }

    /// Android Studio's art for a profile the pinned manifest knows: where the repair puts it in
    /// the SDK (`<sdk>/skins/<model>` in the first SDK root that exists on this host, where Android
    /// Studio would) and its AOSP folder. Never a new SDK folder: with no SDK on this host the
    /// repair is not offered.
    fn downloadable_skin(&self, hardware_model: &str) -> Option<(PathBuf, String)> {
        if !AndroidAVDDeviceFrameResolver::is_safe_avd_name(hardware_model) {
            return None;
        }
        let source = self.art_store.as_ref()?.manifest().folder_url(hardware_model)?;
        let sdk = self.sdk_roots.iter().find(|root| is_directory(root))?;
        Some((standardized(&sdk.join("skins").join(hardware_model)), source))
    }

    /// Unconfirmed, or for a shell that is already available, nothing is written.
    pub async fn repair(&self, device_id: &DeviceId, confirmed: bool) -> TrailResult<DeviceShellFrameRepairResult> {
        let before = self.diagnose(device_id)?;
        let Some(plan) = before.repair.clone().filter(|_| confirmed) else {
            return DeviceShellFrameRepairResult::new(before, false, None);
        };
        // Art copied into the SDK stays there whatever happens next: it is complete and checked,
        // another AVD of the same profile may already use it, and a config.ini that could not be
        // put back may point at it. The errors below say so.
        let copied_art = plan.art_source.as_ref().map(|_| PathBuf::from(&plan.skin_path));
        if let Some(copied_art) = &copied_art {
            let model = copied_art.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
            self.place_downloaded_art(&model, copied_art).await?;
        }
        self.write_lines(&plan, device_id, copied_art.as_deref())
    }

    fn write_lines(
        &self,
        plan: &DeviceShellFrameRepairPlan,
        device_id: &DeviceId,
        copied_art: Option<&Path>,
    ) -> TrailResult<DeviceShellFrameRepairResult> {
        // Said in every failure after the copy, so nobody reads "nothing was written" literally.
        let art_note = copied_art
            .map(|art| format!(" Android Studio's art was copied to {} and stays there.", art.display()))
            .unwrap_or_default();
        // A linked config.ini is rewritten at its target, so the link and what it shares stay.
        let config_path = resolving_links(Path::new(&plan.config_path));
        let original = Self::read_config(&config_path).map_err(|error| {
            TrailError::new(
                TrailErrorCode::Internal,
                format!("The AVD configuration could not be read; nothing was written.{art_note}"),
            )
            .detail("deviceId", device_id.as_str())
            .detail("causeType", type_name_of(&error))
        })?;
        let Ok(text) = std::str::from_utf8(&original) else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("The AVD configuration is not UTF-8 text; Trail does not rewrite it.{art_note}"),
            )
            .detail("deviceId", device_id.as_str()));
        };
        let backup_path = self.backup(&original, &config_path, &art_note)?;
        let backup = backup_path.display().to_string();
        let permissions = match std::fs::metadata(&config_path) {
            Ok(metadata) => Some(metadata.permissions()),
            Err(error) => {
                // The rewrite still happens; the file then gets the default permissions.
                LOG.debug("AVD config permissions unreadable", &[("error", LogValue::error(&error))]);
                None
            }
        };
        if let Err(error) = Self::write(Self::rewrite(text, &plan.lines).as_bytes(), &config_path, permissions.as_ref())
        {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                format!("The AVD configuration could not be written; the backup is untouched.{art_note}"),
            )
            .detail("deviceId", device_id.as_str())
            .detail("backupPath", backup.as_str())
            .detail("causeType", type_name_of(&error)));
        }
        LOG.notice(
            "Wrote AVD skin lines",
            &[
                ("avd", LogValue::private(device_id.native_identifier())),
                ("skin", LogValue::private(&plan.skin_path)),
                ("backup", LogValue::private(&backup)),
            ],
        );

        // Never leave the AVD pointing at a skin that does not work, nor rewritten after a check
        // that could not run: put the original back, with its permissions.
        let (failed_state, cause) = match self.diagnose(device_id) {
            Ok(after) if after.state == DeviceShellFrameState::Available => {
                return DeviceShellFrameRepairResult::new(after, true, Some(backup));
            }
            Ok(after) => (after.state.as_str().to_owned(), None),
            Err(error) => {
                LOG.notice("AVD repair post-check failed", &[("error", LogValue::error(&error))]);
                ("unchecked".to_owned(), Some(type_name_of(&error)))
            }
        };
        let restored = match Self::write(&original, &config_path, permissions.as_ref()) {
            Ok(()) => true,
            Err(error) => {
                LOG.notice("AVD config not restored after a failed repair", &[("error", LogValue::error(&error))]);
                false
            }
        };
        let message = Self::failed_repair_message(cause.is_none(), restored);
        let mut error = TrailError::new(TrailErrorCode::Internal, format!("{message}{art_note}"))
            .detail("deviceId", device_id.as_str())
            .detail("state", failed_state)
            .detail("backupPath", backup);
        if let Some(cause) = cause {
            error = error.detail("causeType", cause);
        }
        Err(error)
    }

    fn failed_repair_message(checked: bool, restored: bool) -> &'static str {
        match (checked, restored) {
            (true, true) => {
                "The AVD still had no usable skin after the repair, so its previous configuration was put back."
            }
            (true, false) => {
                "The AVD still has no usable skin after the repair; the backup holds the previous configuration."
            }
            (false, true) => "The repair could not be checked, so the AVD's previous configuration was put back.",
            (false, false) => {
                "The repair could not be checked and the previous configuration could not be put back; the backup holds it."
            }
        }
    }

    fn write(data: &[u8], path: &Path, permissions: Option<&std::fs::Permissions>) -> std::io::Result<()> {
        write_atomically(path, data)?;
        if let Some(permissions) = permissions {
            std::fs::set_permissions(path, permissions.clone())?;
        }
        Ok(())
    }

    /// Copies the profile's downloaded art (downloading it first if needed) to `skin`, the SDK
    /// folder the lines point at, before any line is written.
    async fn place_downloaded_art(&self, model: &str, skin: &Path) -> TrailResult<()> {
        if Self::has_usable_layout(skin) {
            return Ok(());
        }
        let art = match &self.art_store {
            Some(art_store) => art_store.ensure(model, true).await,
            None => None,
        };
        let Some(art) = art else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The device's art could not be downloaded from AOSP; nothing was written. Try again with network access.",
            )
            .detail("hardwareModel", model));
        };
        // Copied beside the target and swapped in, so the SDK never holds half a skin; a folder
        // already there without a layout (an earlier partial copy) cannot be drawn and is replaced.
        let skins = skin.parent().map_or_else(|| PathBuf::from("/"), Path::to_path_buf);
        let staging = skins.join(format!(".trail-{model}-{}", uuid::Uuid::new_v4().to_string().to_uppercase()));
        let placed = std::fs::create_dir_all(&skins).and_then(|()| copy_item(&art, &staging)).and_then(|()| {
            if skin.exists() {
                LOG.notice(
                    "Replacing an SDK skin folder without a layout",
                    &[("skin", LogValue::private(skin.display()))],
                );
                replace_item(skin, &staging)
            } else {
                move_item(&staging, skin)
            }
        });
        if let Err(error) = placed {
            if staging.exists()
                && let Err(cleanup) = std::fs::remove_dir_all(&staging)
            {
                LOG.debug("Device art staging copy not removed", &[("error", LogValue::error(&cleanup))]);
            }
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "The device's art could not be copied into the SDK; nothing was written.",
            )
            .detail("skinPath", skin.display().to_string())
            .detail("causeType", type_name_of(&error)));
        }
        LOG.notice(
            "Copied device art into the SDK",
            &[("model", LogValue::private(model)), ("skin", LogValue::private(skin.display()))],
        );
        Ok(())
    }

    /// `_no_skin` and `<width>x<height>`: the AVD runs without a device frame by choice.
    pub fn is_deliberately_frameless(skin_path: &str) -> bool {
        static RESOLUTION: LazyLock<Regex> =
            LazyLock::new(|| Regex::new(r"^\d+x\d+$").expect("the resolution pattern is valid"));
        let value = trim_horizontal(skin_path);
        value == "_no_skin" || RESOLUTION.is_match(value)
    }

    fn avd_root(&self, device_id: &DeviceId) -> TrailResult<PathBuf> {
        let name = device_id.native_identifier();
        if device_id.namespace() != DeviceNamespace::AndroidEmulator
            || !AndroidAVDDeviceFrameResolver::is_safe_avd_name(name)
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The device is not an Android Virtual Device Trail can read.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        Ok(standardized(&trail_android::emulator::avd::avd_folder(name, &self.avd_directory)))
    }

    fn read_config(link: &Path) -> std::io::Result<Vec<u8>> {
        let path = resolving_links(link);
        let metadata = std::fs::symlink_metadata(&path)?;
        if !(metadata.is_file() && metadata.len() <= MAXIMUM_CONFIG_BYTES) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "not a regular file within the configuration size limit",
            ));
        }
        std::fs::read(&path)
    }

    /// `<sdk>/skins/<hardware_model>` in the SDK roots the resolver reads, in the same order.
    fn local_skin(&self, hardware_model: &str) -> Option<PathBuf> {
        if !AndroidAVDDeviceFrameResolver::is_safe_avd_name(hardware_model) {
            return None;
        }
        self.sdk_roots
            .iter()
            .map(|root| standardized(&root.join("skins").join(hardware_model)))
            .find(|skin| Self::has_usable_layout(skin))
    }

    /// The resolver's rule: a flat skin has `layout` at its root; a foldable one has a layout in a
    /// posture folder (`closed/`, `default/`) the resolver picks by posture.
    pub(crate) fn has_usable_layout(directory: &Path) -> bool {
        fn is_file(path: &Path) -> bool {
            if !path.exists() {
                return false;
            }
            match std::fs::symlink_metadata(path) {
                Ok(metadata) => metadata.is_file(),
                Err(error) => {
                    LOG.debug(
                        "Skin layout unreadable",
                        &[("path", LogValue::private(path.display())), ("error", LogValue::error(&error))],
                    );
                    false
                }
            }
        }
        if is_file(&directory.join("layout")) {
            return true;
        }
        ["closed", "default"].iter().any(|posture| is_file(&directory.join(posture).join("layout")))
    }

    /// `config.ini.trail-backup-<UTC>`, never overwriting an earlier backup.
    fn backup(&self, data: &[u8], config_path: &Path, note: &str) -> TrailResult<PathBuf> {
        let stem = format!("config.ini.trail-backup-{}", Self::timestamp((self.now)()));
        let directory = config_path.parent().map_or_else(|| PathBuf::from("/"), Path::to_path_buf);
        let mut candidate = directory.join(&stem);
        let mut suffix = 1;
        while candidate.exists() {
            candidate = directory.join(format!("{stem}-{suffix}"));
            suffix += 1;
        }
        let written = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
            .and_then(|mut file| file.write_all(data));
        if let Err(error) = written {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                format!("The AVD configuration could not be backed up, so it was not changed.{note}"),
            )
            .detail("backupPath", candidate.display().to_string())
            .detail("causeType", type_name_of(&error)));
        }
        Ok(candidate)
    }

    /// `yyyyMMdd'T'HHmmss'Z'` in UTC.
    fn timestamp(now: OffsetDateTime) -> String {
        let utc = now.to_offset(UtcOffset::UTC);
        format!(
            "{:04}{:02}{:02}T{:02}{:02}{:02}Z",
            utc.year(),
            u8::from(utc.month()),
            utc.day(),
            utc.hour(),
            utc.minute(),
            utc.second()
        )
    }

    /// Replaces each `skin.*` key in place (dropping repeats), appends the absent ones, and keeps
    /// every other line and its order. Ends with a newline when the file did or lines were added.
    pub fn rewrite(text: &str, lines: &[String]) -> String {
        let replacements: HashMap<&str, &str> =
            lines.iter().map(|line| (line.split('=').next().unwrap_or_default(), line.as_str())).collect();
        let mut written: HashSet<String> = HashSet::new();
        let mut output = String::new();
        // Every line keeps its own ending (a config.ini copied from Windows uses CRLF, a
        // hand-edited one may mix both); appended lines take the file's CRLF if it has any.
        let newline = if text.contains("\r\n") { "\r\n" } else { "\n" };
        let mut source: Vec<&str> = if text.is_empty() { Vec::new() } else { text.split('\n').collect() };
        let had_trailing_newline = text.as_bytes().last() == Some(&b'\n');
        if had_trailing_newline {
            source.pop();
        }
        let count = source.len();
        for (index, raw_line) in source.iter().enumerate() {
            let is_last = index + 1 == count;
            let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
            let ending = if raw_line.ends_with('\r') {
                "\r\n"
            } else if is_last && !had_trailing_newline {
                ""
            } else {
                "\n"
            };
            let key = trim_horizontal(line.split('=').next().unwrap_or_default());
            let replacement = if line.contains('=') { replacements.get(key) } else { None };
            let Some(replacement) = replacement else {
                output.push_str(line);
                output.push_str(ending);
                continue;
            };
            if written.insert(key.to_owned()) {
                output.push_str(replacement);
                output.push_str(ending);
            }
        }
        for key in SKIN_KEYS {
            if written.contains(key) {
                continue;
            }
            if let Some(line) = replacements.get(key) {
                if !output.is_empty() && !output.ends_with('\n') {
                    output.push_str(newline);
                }
                output.push_str(line);
                output.push_str(newline);
            }
        }
        output
    }
}

fn type_name_of<T>(_: &T) -> String {
    std::any::type_name::<T>().to_owned()
}

/// Copies a file or a whole folder to `destination`, which must not exist.
fn copy_item(source: &Path, destination: &Path) -> std::io::Result<()> {
    if !std::fs::metadata(source)?.is_dir() {
        if destination.exists() {
            return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "the destination already exists"));
        }
        return std::fs::copy(source, destination).map(|_| ());
    }
    std::fs::create_dir(destination)?;
    for entry in std::fs::read_dir(source)? {
        let entry = entry?;
        copy_item(&entry.path(), &destination.join(entry.file_name()))?;
    }
    Ok(())
}

/// Moves `source` to `destination`, refusing an existing destination.
fn move_item(source: &Path, destination: &Path) -> std::io::Result<()> {
    if destination.exists() {
        return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "the destination already exists"));
    }
    std::fs::rename(source, destination)
}

/// Puts `replacement` where `original` is and removes the original; on a failed swap the original
/// stays in place and the replacement where it was.
fn replace_item(original: &Path, replacement: &Path) -> std::io::Result<()> {
    let parent = original.parent().map_or_else(|| PathBuf::from("/"), Path::to_path_buf);
    let set_aside = parent.join(format!(".trail-replaced-{}", uuid::Uuid::new_v4().to_string().to_uppercase()));
    std::fs::rename(original, &set_aside)?;
    if let Err(error) = std::fs::rename(replacement, original) {
        if let Err(restore) = std::fs::rename(&set_aside, original) {
            LOG.notice(
                "Replaced SDK skin folder not put back",
                &[("skin", LogValue::private(original.display())), ("error", LogValue::error(&restore))],
            );
        }
        return Err(error);
    }
    let removed = if std::fs::symlink_metadata(&set_aside).is_ok_and(|metadata| metadata.is_dir()) {
        std::fs::remove_dir_all(&set_aside)
    } else {
        std::fs::remove_file(&set_aside)
    };
    if let Err(error) = removed {
        LOG.debug("Replaced SDK skin folder not removed", &[("error", LogValue::error(&error))]);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use trail_android_runner::AndroidRunnerArtifactDigest;
    use trail_base::testing::FakeRuntimeClock;

    use super::*;
    use crate::device_art::{AndroidDeviceArtFetching, AndroidDeviceArtManifest, AndroidDeviceArtManifestFile};
    use crate::test_support::StaticArtFetcher;

    const UNSKINNED_CONFIG: &str = "avd.ini.encoding=UTF-8\nhw.device.name=pixel_8\nhw.lcd.width=1080\n# comment stays\nskin.dynamic=no\ntarget=android-36\n";

    struct Fixture {
        root: tempfile::TempDir,
        avd_root: PathBuf,
        config_path: PathBuf,
        device_id: DeviceId,
        inspector: AndroidAVDSkinInspector,
    }

    impl Fixture {
        fn new(config: Option<&str>, skins: &[&str]) -> Self {
            Self::with(config, skins, &[], None)
        }

        fn with(
            config: Option<&str>,
            skins: &[&str],
            foldable_skins: &[&str],
            art: Option<(AndroidDeviceArtManifest, Arc<dyn AndroidDeviceArtFetching>)>,
        ) -> Self {
            let root = tempfile::tempdir().unwrap();
            let avd_directory = root.path().join("avd");
            let sdk = root.path().join("sdk");
            let avd_root = avd_directory.join("Trail_Pixel.avd");
            let config_path = avd_root.join("config.ini");
            std::fs::create_dir_all(&avd_root).unwrap();
            std::fs::create_dir_all(&sdk).unwrap();
            if let Some(config) = config {
                std::fs::write(&config_path, config).unwrap();
            }
            for name in skins {
                let directory = sdk.join("skins").join(name);
                std::fs::create_dir_all(&directory).unwrap();
                std::fs::write(directory.join("layout"), "parts {}").unwrap();
            }
            for name in foldable_skins {
                for posture in ["closed", "default"] {
                    let directory = sdk.join("skins").join(name).join(posture);
                    std::fs::create_dir_all(&directory).unwrap();
                    std::fs::write(directory.join("layout"), "parts {}").unwrap();
                }
            }
            let data_directory = root.path().join("data");
            let inspector = AndroidAVDSkinInspector::new(AndroidAVDSkinInspectorOptions {
                avd_directory: Some(avd_directory),
                sdk_roots: Some(vec![sdk]),
                art_store: art.map(|(manifest, fetcher)| {
                    AndroidDeviceArtStore::with(
                        &data_directory,
                        manifest,
                        fetcher,
                        AndroidDeviceArtStore::RETRY_DELAY,
                        Arc::new(FakeRuntimeClock::new(1_000_000_000)),
                    )
                }),
                // 2026-11-21T12:00:00Z
                now: Some(Arc::new(|| OffsetDateTime::from_unix_timestamp(1_795_262_400).unwrap())),
            });
            Self {
                root,
                avd_root,
                config_path,
                device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "Trail_Pixel").unwrap(),
                inspector,
            }
        }

        fn skin(&self, name: &str) -> PathBuf {
            standardized(&self.root.path().join("sdk/skins").join(name))
        }

        fn config(&self) -> String {
            std::fs::read_to_string(&self.config_path).unwrap()
        }
    }

    fn layout_manifest(path: &str, data: &[u8]) -> AndroidDeviceArtManifest {
        AndroidDeviceArtManifest::new(
            "abc123",
            HashMap::from([(
                "pixel_8".to_owned(),
                vec![AndroidDeviceArtManifestFile::new(
                    path,
                    data.len(),
                    AndroidRunnerArtifactDigest::hex_digest(data),
                )],
            )]),
        )
    }

    fn fetcher(path: &str, data: &[u8]) -> Arc<dyn AndroidDeviceArtFetching> {
        Arc::new(StaticArtFetcher::new(HashMap::from([(path.to_owned(), data.to_vec())])))
    }

    /// No skin.path with local art: repairable, plan points at the SDK skin.
    #[test]
    fn not_declared_repairable() {
        let fixture = Fixture::new(Some(UNSKINNED_CONFIG), &["pixel_8"]);
        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::SkinNotDeclared);
        assert_eq!(diagnosis.hardware_model.as_deref(), Some("pixel_8"));
        let plan = diagnosis.repair.expect("a repair");
        let skin = fixture.skin("pixel_8").display().to_string();
        assert_eq!(plan.skin_path, skin);
        assert_eq!(
            plan.lines,
            vec!["skin.dynamic=yes".to_owned(), "skin.name=pixel_8".to_owned(), format!("skin.path={skin}")]
        );
    }

    /// No skin.path and no local art: skinNotOnThisMac.
    #[test]
    fn not_declared_not_on_host() {
        let fixture = Fixture::new(Some(UNSKINNED_CONFIG), &[]);
        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::SkinNotDeclared);
        assert_eq!(diagnosis.repair, None);
        assert_eq!(diagnosis.unrepairable_reason, Some(DeviceShellFrameUnrepairableReason::SkinNotOnThisMac));
    }

    /// A skin.path without layout is skinPathMissing.
    #[test]
    fn path_missing() {
        let fixture = Fixture::new(Some("hw.device.name=pixel_8\nskin.path=pixel_6_pro\n"), &["pixel_8"]);
        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::SkinPathMissing);
        assert_eq!(diagnosis.declared_skin_path.as_deref(), Some("pixel_6_pro"));
        assert!(diagnosis.repair.is_some());
    }

    /// No hardware profile and unreadable config are unrepairable.
    #[test]
    fn unrepairable() {
        let no_profile = Fixture::new(Some("target=android-36\n"), &["pixel_8"]);
        let diagnosis = no_profile.inspector.diagnose(&no_profile.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::NoHardwareProfile);
        assert_eq!(diagnosis.unrepairable_reason, Some(DeviceShellFrameUnrepairableReason::NoHardwareProfile));

        let missing = Fixture::new(None, &["pixel_8"]);
        let unreadable = missing.inspector.diagnose(&missing.device_id).unwrap();
        assert_eq!(unreadable.state, DeviceShellFrameState::ConfigUnreadable);
        assert_eq!(unreadable.unrepairable_reason, Some(DeviceShellFrameUnrepairableReason::ConfigUnreadable));
    }

    /// A foldable skin (closed/ + default/) counts as local art and as available.
    #[tokio::test]
    async fn foldable() {
        let fixture = Fixture::with(Some("hw.device.name=pixel_9_pro_fold\n"), &[], &["pixel_9_pro_fold"], None);
        let before = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(
            before.repair.map(|plan| plan.skin_path),
            Some(fixture.skin("pixel_9_pro_fold").display().to_string())
        );
        let result = fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
        assert_eq!(result.diagnosis.state, DeviceShellFrameState::Available);
    }

    /// Confirmed repair writes the lines, keeps the rest and backs up the original.
    #[tokio::test]
    async fn confirmed_repair() {
        let fixture = Fixture::new(Some(UNSKINNED_CONFIG), &["pixel_8"]);
        let result = fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
        assert!(result.applied);
        assert_eq!(result.diagnosis.state, DeviceShellFrameState::Available);

        let backup = result.backup_path.expect("a backup");
        assert!(backup.ends_with("config.ini.trail-backup-20261121T120000Z"));
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), UNSKINNED_CONFIG);

        let skin = fixture.skin("pixel_8").display().to_string();
        assert_eq!(
            fixture.config(),
            format!(
                "avd.ini.encoding=UTF-8\nhw.device.name=pixel_8\nhw.lcd.width=1080\n# comment stays\nskin.dynamic=yes\ntarget=android-36\nskin.name=pixel_8\nskin.path={skin}\n"
            )
        );
    }

    /// Unconfirmed repair and repair of an available skin write nothing.
    #[tokio::test]
    async fn no_write() {
        let fixture = Fixture::new(Some(UNSKINNED_CONFIG), &["pixel_8"]);
        let plan = fixture.inspector.repair(&fixture.device_id, false).await.unwrap();
        assert!(!plan.applied && plan.backup_path.is_none() && plan.diagnosis.repair.is_some());
        assert_eq!(fixture.config(), UNSKINNED_CONFIG);

        fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
        let again = fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
        assert!(!again.applied && again.backup_path.is_none());
        let backups = std::fs::read_dir(&fixture.avd_root)
            .unwrap()
            .filter(|entry| {
                entry.as_ref().unwrap().file_name().to_string_lossy().starts_with("config.ini.trail-backup-")
            })
            .count();
        assert_eq!(backups, 1);
    }

    /// Unsafe AVD names are rejected.
    #[tokio::test]
    async fn unsafe_name() {
        let fixture = Fixture::new(Some(UNSKINNED_CONFIG), &["pixel_8"]);
        let unsafe_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "../escape").unwrap();
        assert_eq!(fixture.inspector.diagnose(&unsafe_id).unwrap_err().code, TrailErrorCode::InvalidArgument);
        assert_eq!(fixture.inspector.repair(&unsafe_id, true).await.unwrap_err().code, TrailErrorCode::InvalidArgument);
    }

    /// A frame turned off on purpose (`_no_skin`, a bare resolution) is a choice, never repaired.
    #[tokio::test]
    async fn frame_disabled() {
        for declared in ["_no_skin", "1080x2400"] {
            let fixture = Fixture::new(Some(&format!("hw.device.name=pixel_8\nskin.path={declared}\n")), &["pixel_8"]);
            let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
            assert_eq!(diagnosis.state, DeviceShellFrameState::FrameDisabled);
            assert!(!diagnosis.needs_attention() && diagnosis.repair.is_none());
            let result = fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
            assert!(!result.applied);
        }
    }

    /// A declared foldable skin with only one posture folder is available, as the resolver reads
    /// it.
    #[test]
    fn partial_foldable() {
        let fixture = Fixture::new(Some("hw.device.name=pixel_9_pro_fold\n"), &[]);
        let directory = fixture.skin("pixel_9_pro_fold").join("default");
        std::fs::create_dir_all(&directory).unwrap();
        std::fs::write(directory.join("layout"), "parts {}").unwrap();
        std::fs::write(
            &fixture.config_path,
            format!("hw.device.name=pixel_9_pro_fold\nskin.path={}\n", fixture.skin("pixel_9_pro_fold").display()),
        )
        .unwrap();
        assert_eq!(fixture.inspector.diagnose(&fixture.device_id).unwrap().state, DeviceShellFrameState::Available);
    }

    /// An AVD whose <name>.ini points elsewhere (avdmanager -p) is read and repaired there.
    #[tokio::test]
    async fn avd_outside_directory() {
        let fixture = Fixture::new(None, &["pixel_8"]);
        let elsewhere = fixture.root.path().join("ext/Trail_Pixel.avd");
        std::fs::create_dir_all(&elsewhere).unwrap();
        let config = elsewhere.join("config.ini");
        std::fs::write(&config, "hw.device.name=pixel_8\n").unwrap();
        std::fs::write(
            fixture.avd_root.parent().unwrap().join("Trail_Pixel.ini"),
            format!("path={}\n", elsewhere.display()),
        )
        .unwrap();
        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::SkinNotDeclared);
        assert_eq!(diagnosis.repair.map(|plan| plan.config_path), Some(standardized(&config).display().to_string()));
        assert!(fixture.inspector.repair(&fixture.device_id, true).await.unwrap().applied);
    }

    /// A stale absolute path= (an .ini restored from another host) falls back to <name>.avd.
    #[test]
    fn stale_declared_path() {
        let fixture = Fixture::new(Some("hw.device.name=pixel_8\n"), &["pixel_8"]);
        std::fs::write(
            fixture.avd_root.parent().unwrap().join("Trail_Pixel.ini"),
            "path=/Users/someone-else/.android/avd/Trail_Pixel.avd\n",
        )
        .unwrap();
        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::SkinNotDeclared);
        assert_eq!(
            diagnosis.repair.map(|plan| plan.config_path),
            Some(standardized(&fixture.config_path).display().to_string())
        );
    }

    /// A linked config.ini stays a link; its target gets the lines.
    #[cfg(unix)]
    #[tokio::test]
    async fn symlinked_config() {
        let fixture = Fixture::new(None, &["pixel_8"]);
        let target = fixture.root.path().join("dotfiles-config.ini");
        std::fs::write(&target, UNSKINNED_CONFIG).unwrap();
        std::os::unix::fs::symlink(&target, &fixture.config_path).unwrap();
        assert!(fixture.inspector.repair(&fixture.device_id, true).await.unwrap().applied);
        assert!(std::fs::symlink_metadata(&fixture.config_path).unwrap().file_type().is_symlink());
        assert!(std::fs::read_to_string(&target).unwrap().contains("skin.name=pixel_8"));
    }

    fn lines(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).to_owned()).collect()
    }

    /// Rewrite keeps CRLF line endings.
    #[test]
    fn rewrite_crlf() {
        assert_eq!(
            AndroidAVDSkinInspector::rewrite("a=1\r\nskin.name=x\r\n", &lines(&["skin.name=p", "skin.dynamic=yes"])),
            "a=1\r\nskin.name=p\r\nskin.dynamic=yes\r\n"
        );
    }

    /// Rewrite with mixed line endings replaces in place, each line keeping its own ending.
    #[test]
    fn rewrite_mixed_endings() {
        assert_eq!(
            AndroidAVDSkinInspector::rewrite(
                "a=1\nskin.path=old\r\nb=2\r\n",
                &lines(&["skin.path=/s/p", "skin.name=p"])
            ),
            "a=1\nskin.path=/s/p\r\nb=2\r\nskin.name=p\r\n"
        );
    }

    /// Rewrite replaces in place, drops repeats and appends the absent keys.
    #[test]
    fn rewrite() {
        let skin_lines = lines(&["skin.dynamic=yes", "skin.name=p", "skin.path=/s/p"]);
        assert_eq!(
            AndroidAVDSkinInspector::rewrite("a=1\nskin.name=x\nskin.name=y\nb=2", &skin_lines),
            "a=1\nskin.name=p\nb=2\nskin.dynamic=yes\nskin.path=/s/p\n"
        );
        assert_eq!(
            AndroidAVDSkinInspector::rewrite("", &skin_lines),
            "skin.dynamic=yes\nskin.name=p\nskin.path=/s/p\n"
        );
    }

    /// No local art but Android Studio's art is pinned: repairable from AOSP, copied before the
    /// lines.
    #[tokio::test]
    async fn downloadable_art() {
        let layout = b"parts {}";
        let fixture = Fixture::with(
            Some(UNSKINNED_CONFIG),
            &[],
            &[],
            Some((layout_manifest("layout", layout), fetcher("layout", layout))),
        );

        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert!(diagnosis.trail_shows_frame());
        let plan = diagnosis.repair.expect("a repair");
        assert_eq!(plan.skin_path, fixture.skin("pixel_8").display().to_string());
        assert!(
            plan.art_source
                .as_deref()
                .is_some_and(|source| source.contains("/abc123/artwork/resources/device-art-resources/pixel_8/"))
        );

        let result = fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
        assert!(result.applied);
        assert_eq!(result.diagnosis.state, DeviceShellFrameState::Available);
        assert_eq!(std::fs::read(fixture.skin("pixel_8").join("layout")).unwrap(), layout);
    }

    /// A download that fails writes nothing: no art copied, config.ini untouched.
    #[tokio::test]
    async fn failed_download_writes_nothing() {
        let manifest = AndroidDeviceArtManifest::new(
            "abc123",
            HashMap::from([(
                "pixel_8".to_owned(),
                vec![AndroidDeviceArtManifestFile::new("layout", 3, "0".repeat(64))],
            )]),
        );
        let fixture = Fixture::with(Some(UNSKINNED_CONFIG), &[], &[], Some((manifest, fetcher("layout", b"bad"))));
        let original = fixture.config();

        assert!(fixture.inspector.repair(&fixture.device_id, true).await.is_err());
        assert_eq!(fixture.config(), original);
        assert!(!fixture.skin("pixel_8").exists());
    }

    /// Art without a layout is never offered: nothing Trail could draw.
    #[test]
    fn layoutless_art_is_not_offered() {
        let back = b"back";
        let fixture = Fixture::with(
            Some(UNSKINNED_CONFIG),
            &[],
            &[],
            Some((layout_manifest("back.webp", back), fetcher("back.webp", back))),
        );

        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.repair, None);
        assert_eq!(diagnosis.unrepairable_reason, Some(DeviceShellFrameUnrepairableReason::SkinNotOnThisMac));
    }

    /// A skin folder left without a layout is replaced by the downloaded art.
    #[tokio::test]
    async fn stale_skin_folder_is_replaced() {
        let layout = b"parts {}";
        let fixture = Fixture::with(
            Some(UNSKINNED_CONFIG),
            &[],
            &[],
            Some((layout_manifest("layout", layout), fetcher("layout", layout))),
        );
        std::fs::create_dir_all(fixture.skin("pixel_8")).unwrap();
        std::fs::write(fixture.skin("pixel_8").join("port_back.webp"), "old").unwrap();

        let result = fixture.inspector.repair(&fixture.device_id, true).await.unwrap();
        assert!(result.applied);
        assert_eq!(std::fs::read(fixture.skin("pixel_8").join("layout")).unwrap(), layout);
        let leftovers: Vec<String> = std::fs::read_dir(fixture.skin("pixel_8").parent().unwrap())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(leftovers, vec!["pixel_8".to_owned()]);
    }

    /// Without an SDK folder on this host the download repair is not offered.
    #[test]
    fn no_sdk_no_download_repair() {
        let layout = b"parts {}";
        let fixture = Fixture::with(
            Some(UNSKINNED_CONFIG),
            &[],
            &[],
            Some((layout_manifest("layout", layout), fetcher("layout", layout))),
        );
        std::fs::remove_dir_all(fixture.root.path().join("sdk")).unwrap();

        assert_eq!(fixture.inspector.diagnose(&fixture.device_id).unwrap().repair, None);
        assert!(!fixture.root.path().join("sdk").exists());
    }

    /// A legacy profile id (Nexus 5) finds its skin folder (nexus_5).
    #[test]
    fn legacy_profile_id() {
        let fixture = Fixture::new(Some("hw.device.name=Nexus 5\n"), &["nexus_5"]);
        let plan = fixture.inspector.diagnose(&fixture.device_id).unwrap().repair.expect("a repair");
        assert_eq!(plan.skin_path, fixture.skin("nexus_5").display().to_string());
        assert!(plan.lines.contains(&"skin.name=nexus_5".to_owned()));
    }

    /// A declared skin that is gone stays skinPathMissing even without a hardware profile.
    #[test]
    fn missing_skin_without_profile() {
        let fixture = Fixture::new(Some("skin.path=/gone/skins/pixel_6\n"), &[]);
        let diagnosis = fixture.inspector.diagnose(&fixture.device_id).unwrap();
        assert_eq!(diagnosis.state, DeviceShellFrameState::SkinPathMissing);
        assert_eq!(diagnosis.unrepairable_reason, Some(DeviceShellFrameUnrepairableReason::NoHardwareProfile));
    }
}
