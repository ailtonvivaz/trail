use std::collections::BTreeMap;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::PathBuf;

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::files::write_atomically;

/// Exactly what Trail changed in one device's override store, and how to put it back.
///
/// `previous_values` carries only the labels that already had an entry, so reverting restores the
/// runtime's own `<false/>` entries instead of deleting them.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SimulatorOverrideMutation {
    pub disabled_labels: Vec<String>,
    pub previous_values: BTreeMap<String, bool>,
}

impl SimulatorOverrideMutation {
    pub fn is_empty(&self) -> bool {
        self.disabled_labels.is_empty()
    }
}

/// The per-device file `launchd_sim` reads once, when it starts, to decide which jobs stay
/// unloaded.
///
/// `<key>label</key><true/>` keeps a job from loading. The file lives on the host, outside the
/// device's data directory, and is only meaningful while the device is shut down: a booted
/// `launchd_sim` has already read it, and rewrites it from memory at shutdown, which is what makes
/// Trail's slim boot leave nothing behind.
///
/// Reading back the file Trail just wrote proves nothing. The proof is the runtime's own view,
/// which `SimulatorLaunchdControl` provides.
#[derive(Debug, Clone)]
pub struct SimulatorOverrideStore {
    pub udid: String,
    root_directory: PathBuf,
}

impl SimulatorOverrideStore {
    pub const DEFAULT_ROOT_DIRECTORY: &'static str = "/private/var/tmp";

    pub fn new(udid: impl Into<String>) -> Self {
        Self::with_root(udid, Self::DEFAULT_ROOT_DIRECTORY)
    }

    pub fn with_root(udid: impl Into<String>, root_directory: impl Into<PathBuf>) -> Self {
        Self { udid: udid.into(), root_directory: root_directory.into() }
    }

    pub fn directory(&self) -> PathBuf {
        self.root_directory.join(format!("com.apple.CoreSimulator.SimDevice.{}", self.udid))
    }

    pub fn file(&self) -> PathBuf {
        self.directory().join("disabled.plist")
    }

    pub fn exists(&self) -> bool {
        self.file().exists()
    }

    /// The store as it is now. A missing file is an empty store, not an error: a device that has
    /// never booted has no store yet.
    pub fn read(&self) -> TrailResult<BTreeMap<String, bool>> {
        if !self.exists() {
            return Ok(BTreeMap::new());
        }
        let data = std::fs::read(self.file()).map_err(|error| {
            self.failure("Could not read the Simulator override store.").detail("cause", error.to_string())
        })?;
        plist::from_bytes::<plist::Value>(&data)
            .ok()
            .and_then(|value| value.into_dictionary())
            .and_then(|entries| {
                entries.into_iter().map(|(label, value)| Some((label, boolean(&value)?))).collect()
            })
            .ok_or_else(|| self.failure("The Simulator override store is not a dictionary of booleans."))
    }

    /// What disabling `labels` would change, without touching the file.
    ///
    /// The plan is written to the journal before the store, so a daemon that dies mid-write has
    /// already recorded more than it did, never less.
    pub fn plan<S: AsRef<str>>(&self, labels: impl IntoIterator<Item = S>) -> TrailResult<SimulatorOverrideMutation> {
        let store = self.read()?;
        let mut mutation = SimulatorOverrideMutation::default();
        for label in labels {
            let label = label.as_ref();
            match store.get(label) {
                Some(true) => continue,
                Some(existing) => {
                    mutation.previous_values.insert(label.to_owned(), *existing);
                }
                None => {}
            }
            mutation.disabled_labels.push(label.to_owned());
        }
        mutation.disabled_labels.sort();
        Ok(mutation)
    }

    /// Writes a planned mutation into the store.
    ///
    /// Every entry already in the store is kept: the runtime writes its own `<false/>` entries
    /// there, and dropping them would change the device beyond what Trail asked for.
    pub fn apply(&self, mutation: &SimulatorOverrideMutation) -> TrailResult<()> {
        if mutation.is_empty() {
            return Ok(());
        }
        let mut store = self.read()?;
        for label in &mutation.disabled_labels {
            store.insert(label.clone(), true);
        }
        self.write(&store)
    }

    /// Plans and applies in one step.
    pub fn disable<S: AsRef<str>>(
        &self,
        labels: impl IntoIterator<Item = S>,
    ) -> TrailResult<SimulatorOverrideMutation> {
        let mutation = self.plan(labels)?;
        self.apply(&mutation)?;
        Ok(mutation)
    }

    /// Puts back exactly what `mutation` changed, and nothing else.
    ///
    /// Idempotent: a mutation already reverted finds its labels gone and writes nothing. Only the
    /// shut-down half of the undo goes through here; a booted device is undone with
    /// `launchctl enable`, because `launchd_sim` would overwrite the file at shutdown anyway.
    pub fn revert(&self, mutation: &SimulatorOverrideMutation) -> TrailResult<bool> {
        if mutation.is_empty() || !self.exists() {
            return Ok(false);
        }
        let mut store = self.read()?;
        let mut changed = false;
        for label in &mutation.disabled_labels {
            if let Some(&restored) = mutation.previous_values.get(label) {
                if store.get(label) != Some(&restored) {
                    store.insert(label.clone(), restored);
                    changed = true;
                }
            } else if store.remove(label).is_some() {
                changed = true;
            }
        }
        if changed {
            self.write(&store)?;
        }
        Ok(changed)
    }

    /// Atomic swap: `launchd_sim` must never read a half-written store.
    fn write(&self, store: &BTreeMap<String, bool>) -> TrailResult<()> {
        let written = || -> Result<(), Box<dyn std::error::Error>> {
            std::fs::DirBuilder::new().recursive(true).mode(0o700).create(self.directory())?;
            let mut data = Vec::new();
            plist::to_writer_xml(&mut data, store)?;
            write_atomically(&self.file(), &data)?;
            std::fs::set_permissions(self.file(), std::fs::Permissions::from_mode(0o644))?;
            Ok(())
        };
        written().map_err(|error| {
            self.failure("Could not write the Simulator override store.").detail("cause", error.to_string())
        })
    }

    fn failure(&self, message: &str) -> TrailError {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("udid", self.udid.clone())
    }
}

/// A property list's boolean, or the numbers 0 and 1 that stand for one.
pub(crate) fn boolean(value: &plist::Value) -> Option<bool> {
    value.as_boolean().or_else(|| match value.as_unsigned_integer() {
        Some(0) => Some(false),
        Some(1) => Some(true),
        _ => None,
    })
}
