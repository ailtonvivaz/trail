//! The microphone presets of each app. Read-modify-write is serialized per store; each file
//! belongs to one application, and paths and speech text stay in the user's private data
//! directory.
//!
//! A library holds the app's pinned presets, kept until deleted, and the sources the app heard
//! most recently (unpinned), recorded on their own and named after their text or file; only the
//! newest [`MAXIMUM_RECENT`] of those stay.

use std::collections::HashSet;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use trail_base::{ChangeSignal, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_host::DaemonSecureFile;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::MicrophoneSelection;

static LOG: Logger = Logger::new(Area::Daemon, "microphone-presets");

const MAXIMUM_PRESETS: usize = 100;
const MAXIMUM_RECENT: usize = 5;
/// A save returns the full library: leaves room for the MCP result envelope.
const MAXIMUM_BYTES: usize = 240 * 1_024;

fn pinned_unless_said() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonMicrophonePreset {
    pub id: String,
    pub name: String,
    pub selection: MicrophoneSelection,
    /// Presets saved before recents were all kept for good.
    #[serde(default = "pinned_unless_said")]
    pub pinned: bool,
    /// When the app last heard it, in seconds since the Unix epoch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used_at: Option<f64>,
}

impl DaemonMicrophonePreset {
    fn validated(&self) -> TrailResult<Self> {
        validate_id(&self.id)?;
        let name = self.name.trim();
        if name.is_empty() || name.len() > 128 || name.chars().any(char::is_control) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Enter a preset name of up to 128 UTF-8 bytes.",
            ));
        }
        Ok(Self { name: name.to_owned(), selection: self.selection.clone().validated_for_preset()?, ..self.clone() })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DaemonMicrophonePresetLibrary {
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub presets: Vec<DaemonMicrophonePreset>,
}

pub(crate) struct DaemonMicrophonePresetStore {
    directory: PathBuf,
    signal: ChangeSignal<String>,
    writes: Mutex<()>,
}

fn unreadable() -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "Could not read the saved microphone presets for this app.",
    )
}

fn unsaved() -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not save microphone presets.")
}

fn validate_id(id: &str) -> TrailResult<()> {
    let allowed = |byte: u8| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-';
    if id.is_empty() || id.len() > 128 || !id.bytes().all(allowed) {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Enter a valid microphone preset ID."));
    }
    Ok(())
}

impl DaemonMicrophonePresetStore {
    pub(crate) fn new(data_directory: &Path) -> Self {
        Self {
            directory: data_directory.join("microphone-presets"),
            signal: ChangeSignal::new(),
            writes: Mutex::new(()),
        }
    }

    pub(crate) fn changes(&self, application_id: &str) -> EventStream<()> {
        self.signal.changes(Some(application_id.to_owned()))
    }

    fn serialized(&self) -> MutexGuard<'_, ()> {
        self.writes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn list(&self, application_id: &str) -> TrailResult<DaemonMicrophonePresetLibrary> {
        let _serialized = self.serialized();
        self.read(application_id)
    }

    fn read(&self, application_id: &str) -> TrailResult<DaemonMicrophonePresetLibrary> {
        MicrophoneSelection::validate_application_id(application_id)?;
        let path = self.document(application_id);
        if let Err(error) = std::fs::symlink_metadata(&path)
            && error.kind() == ErrorKind::NotFound
        {
            return Ok(DaemonMicrophonePresetLibrary {
                application_id: application_id.to_owned(),
                presets: Vec::new(),
            });
        }
        let bytes = DaemonSecureFile::read_user_only(&path, MAXIMUM_BYTES).map_err(|error| {
            LOG.debug("Could not read microphone presets", &[("error", LogValue::error(&error))]);
            unreadable()
        })?;
        let library: DaemonMicrophonePresetLibrary = serde_json::from_slice(&bytes).map_err(|error| {
            LOG.debug("Could not read microphone presets", &[("error", LogValue::error(&error))]);
            unreadable()
        })?;
        let ids: HashSet<&str> = library.presets.iter().map(|preset| preset.id.as_str()).collect();
        let intact = library.application_id == application_id
            && library.presets.len() <= MAXIMUM_PRESETS
            && ids.len() == library.presets.len()
            && library.presets.iter().all(|preset| {
                preset.selection.application_id.as_deref() == Some(application_id)
                    && preset.validated().is_ok_and(|valid| valid == *preset)
            });
        if !intact {
            return Err(unreadable());
        }
        Ok(library)
    }

    /// Creates (empty `id`) or replaces a preset: a new name, new audio, or pinned on or off.
    pub(crate) fn save(
        &self,
        id: &str,
        name: &str,
        selection: MicrophoneSelection,
        pinned: bool,
    ) -> TrailResult<DaemonMicrophonePresetLibrary> {
        let mut preset = DaemonMicrophonePreset {
            id: if id.is_empty() { uuid::Uuid::new_v4().to_string() } else { id.to_owned() },
            name: name.to_owned(),
            selection,
            pinned,
            used_at: None,
        }
        .validated()?;
        let Some(application_id) = preset.selection.application_id.clone() else {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Choose an app for this microphone preset."));
        };
        let _serialized = self.serialized();
        let mut library = self.read(&application_id)?;
        if !id.is_empty() {
            let Some(index) = library.presets.iter().position(|saved| saved.id == id) else {
                return Err(TrailError::new(
                    TrailErrorCode::TargetNotFound,
                    "This app has no microphone preset with that ID.",
                )
                .detail("reason", "not_listed"));
            };
            preset.used_at = library.presets.remove(index).used_at;
        } else if let Some(index) =
            library.presets.iter().position(|saved| !saved.pinned && saved.selection.same_audio(&preset.selection))
        {
            // Saving audio the app heard recently keeps it once, as the saved one.
            preset.used_at = library.presets.remove(index).used_at;
        }
        if library.presets.len() >= MAXIMUM_PRESETS {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "An app can have up to 100 microphone presets.",
            ));
        }
        library.presets.insert(0, preset);
        trim_recent(&mut library);
        self.persist(library)
    }

    /// The app heard `selection` (speech or a file) at `time`: it moves to the front, or joins the
    /// recent ones named after its text or file.
    pub(crate) fn record_use(&self, selection: &MicrophoneSelection, time: f64) -> TrailResult<()> {
        let Some(application_id) = &selection.application_id else { return Ok(()) };
        if selection.source != "speech" && selection.source != "file" {
            return Ok(());
        }
        let _serialized = self.serialized();
        let mut library = self.read(application_id)?;
        let entry = match library.presets.iter().position(|saved| saved.selection.same_audio(selection)) {
            Some(index) => {
                let mut existing = library.presets.remove(index);
                existing.used_at = Some(time);
                existing
            }
            None => {
                let mut heard = selection.clone();
                heard.input = None;
                DaemonMicrophonePreset {
                    id: uuid::Uuid::new_v4().to_string(),
                    name: preset_name(&heard),
                    selection: heard,
                    pinned: false,
                    used_at: Some(time),
                }
                .validated()?
            }
        };
        library.presets.insert(0, entry);
        trim_recent(&mut library);
        if library.presets.len() <= MAXIMUM_PRESETS {
            self.persist(library)?;
        }
        Ok(())
    }

    pub(crate) fn delete(&self, application_id: &str, id: &str) -> TrailResult<DaemonMicrophonePresetLibrary> {
        validate_id(id)?;
        let _serialized = self.serialized();
        let mut library = self.read(application_id)?;
        let Some(index) = library.presets.iter().position(|saved| saved.id == id) else { return Ok(library) };
        library.presets.remove(index);
        self.persist(library)
    }

    fn persist(&self, library: DaemonMicrophonePresetLibrary) -> TrailResult<DaemonMicrophonePresetLibrary> {
        let bytes = serde_json::to_vec(&library).map_err(|error| {
            LOG.debug("Could not encode microphone presets", &[("error", LogValue::error(&error))]);
            unsaved()
        })?;
        if bytes.len() > MAXIMUM_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Microphone presets for one app can use up to 240 KB.",
            ));
        }
        DaemonSecureFile::write_atomically(&bytes, &self.document(&library.application_id)).map_err(|error| {
            LOG.debug("Could not write microphone presets", &[("error", LogValue::error(&error))]);
            unsaved()
        })?;
        self.signal.notify(&library.application_id);
        Ok(library)
    }

    fn document(&self, application_id: &str) -> PathBuf {
        let digest: String =
            Sha256::digest(application_id.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect();
        self.directory.join(format!("v1-{digest}.json"))
    }
}

/// The first line of the text or the file's name, within a preset name's limit.
fn preset_name(selection: &MicrophoneSelection) -> String {
    let full = if selection.source == "file" {
        selection.path.as_deref().and_then(|path| Path::new(path).file_name()?.to_str()).unwrap_or_default()
    } else {
        selection
            .text
            .as_deref()
            .unwrap_or_default()
            .split(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'])
            .find(|line| !line.is_empty())
            .unwrap_or_default()
    };
    let mut name: String = full.trim().chars().filter(|character| !character.is_control()).collect();
    while name.len() > 128 {
        name.pop();
    }
    if name.is_empty() { "Audio".to_owned() } else { name }
}

/// Keeps the newest [`MAXIMUM_RECENT`] unpinned presets.
fn trim_recent(library: &mut DaemonMicrophonePresetLibrary) {
    let mut recent: Vec<(f64, String)> = library
        .presets
        .iter()
        .filter(|preset| !preset.pinned)
        .map(|preset| (preset.used_at.unwrap_or_default(), preset.id.clone()))
        .collect();
    recent.sort_by(|left, right| right.0.total_cmp(&left.0));
    let dropped: HashSet<String> = recent.into_iter().skip(MAXIMUM_RECENT).map(|(_, id)| id).collect();
    library.presets.retain(|preset| !dropped.contains(&preset.id));
}
