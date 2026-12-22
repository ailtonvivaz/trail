use std::path::{Path, PathBuf};

use plist::{Dictionary, Value};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{SimulatorHomeLayoutChange, SimulatorHomeLayoutStatus};
use trail_ios_toolchain::{LOG, read_property_list};
use trail_logging::LogValue;

use crate::files::write_atomically;
use crate::poster_gallery_reaper::{DeviceDataDirectory, core_simulator_data_directory};

/// Apple's widgets on a Simulator's home screen, and the person's choice to clear them.
///
/// On a warm iOS 27.2 Simulator the default layout's Apple widgets keep six extension processes,
/// about 400 MB, running; without them one is left. Clearing them edits the person's own layout,
/// so it is never automatic: Trail offers, the person accepts, and the change lands at the next
/// boot Trail does. SpringBoard rewrites these files from memory when it stops, so they can only
/// be edited with the device down. A copy of the layout is kept for `restore`.
///
/// Only Apple's widgets go: apps, folders, the dock and other apps' widgets are left as they are,
/// and a stack loses only its Apple elements.
#[derive(Clone)]
pub struct SimulatorHomeLayoutStore {
    directory: PathBuf,
    device_data_directory: DeviceDataDirectory,
}

impl SimulatorHomeLayoutStore {
    pub const LAYOUT_FILES: [&'static str; 2] = ["IconState.plist", "DesiredIconState.plist"];

    pub fn new(data_directory: impl AsRef<Path>) -> Self {
        Self::with_device_data_directory(data_directory, std::sync::Arc::new(core_simulator_data_directory))
    }

    pub fn with_device_data_directory(
        data_directory: impl AsRef<Path>,
        device_data_directory: DeviceDataDirectory,
    ) -> Self {
        Self { directory: data_directory.as_ref().join("simulator-home-layout"), device_data_directory }
    }

    pub fn status(&self, udid: &str) -> SimulatorHomeLayoutStatus {
        SimulatorHomeLayoutStatus {
            apple_widgets: self.apple_widgets(udid),
            pending: self.pending(udid),
            can_restore: self.backup_directory(udid).exists(),
            apple_widgets_footprint_bytes: None,
        }
    }

    /// `None` before the device's first boot has written a layout.
    pub fn apple_widgets(&self, udid: &str) -> Option<i64> {
        read_property_list(&self.springboard_directory(udid).join("IconState.plist"))
            .map(|layout| Self::apple_widget_count(&layout))
    }

    pub fn pending(&self, udid: &str) -> Option<SimulatorHomeLayoutChange> {
        match std::fs::read_to_string(self.pending_file(udid)) {
            Ok(text) => SimulatorHomeLayoutChange::from_raw(text.trim()),
            Err(error) => {
                if error.kind() != std::io::ErrorKind::NotFound {
                    LOG.debug(
                        "Could not read the pending home screen change",
                        &[("udid", LogValue::id(udid)), ("cause", LogValue::error(&error))],
                    );
                }
                None
            }
        }
    }

    /// Records the change for the next boot Trail does.
    pub fn request(
        &self,
        change: SimulatorHomeLayoutChange,
        udid: &str,
    ) -> TrailResult<SimulatorHomeLayoutStatus> {
        if change == SimulatorHomeLayoutChange::Restore && !self.backup_directory(udid).exists() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "There is no copy of this Simulator's home screen to put back.",
            ));
        }
        std::fs::create_dir_all(self.device_directory(udid))
            .and_then(|()| write_atomically(&self.pending_file(udid), change.as_str().as_bytes()))
            .map_err(|error| file_failure("Could not record the home screen change.", &error))?;
        Ok(self.status(udid))
    }

    /// Takes back the waiting change, before any boot applied it.
    pub fn cancel_pending(&self, udid: &str) -> TrailResult<SimulatorHomeLayoutStatus> {
        let file = self.pending_file(udid);
        if file.exists() {
            std::fs::remove_file(file)
                .map_err(|error| file_failure("Could not cancel the home screen change.", &error))?;
        }
        Ok(self.status(udid))
    }

    /// Applies the waiting change. The caller's contract: the device is down, about to boot.
    /// A change that fails stays pending for the next boot, and the boot goes on.
    pub fn apply_pending(&self, udid: &str) -> Option<SimulatorHomeLayoutChange> {
        let change = self.pending(udid)?;
        let apply = || -> Result<(), Box<dyn std::error::Error>> {
            match change {
                SimulatorHomeLayoutChange::ClearAppleWidgets => {
                    let removed = self.clear_apple_widgets(udid)?;
                    LOG.notice(
                        "Cleared Apple widgets from a home screen, as the person asked",
                        &[("widgets", LogValue::public(removed)), ("udid", LogValue::id(udid))],
                    );
                }
                SimulatorHomeLayoutChange::Restore => {
                    self.restore(udid)?;
                    LOG.notice(
                        "Put back a home screen from before its Apple widgets were cleared",
                        &[("udid", LogValue::id(udid))],
                    );
                }
            }
            std::fs::remove_file(self.pending_file(udid))?;
            Ok(())
        };
        match apply() {
            Ok(()) => Some(change),
            Err(error) => {
                LOG.notice(
                    "Could not apply the home screen change; it stays pending",
                    &[
                        ("change", LogValue::public(change.as_str())),
                        ("udid", LogValue::id(udid)),
                        ("cause", LogValue::private(error)),
                    ],
                );
                None
            }
        }
    }

    fn clear_apple_widgets(&self, udid: &str) -> Result<i64, Box<dyn std::error::Error>> {
        let backup = self.backup_directory(udid);
        // A copy already there is the layout from before the first clear: the one to keep.
        let keeps_earlier_copy = backup.exists();
        if !keeps_earlier_copy {
            std::fs::create_dir_all(&backup)?;
        }
        let mut removed = 0;
        for name in Self::LAYOUT_FILES {
            let file = self.springboard_directory(udid).join(name);
            if !file.exists() {
                continue;
            }
            let layout = read_property_list(&file).ok_or_else(|| {
                TrailError::new(TrailErrorCode::Internal, format!("{name} is not a layout Trail can read."))
            })?;
            if !keeps_earlier_copy {
                std::fs::copy(&file, backup.join(name))?;
            }
            let (stripped, count) = Self::stripping_apple_widgets(&layout);
            if name == "IconState.plist" {
                removed = count;
            }
            let mut data = Vec::new();
            plist::to_writer_binary(&mut data, &stripped)?;
            write_atomically(&file, &data)?;
        }
        Ok(removed)
    }

    fn restore(&self, udid: &str) -> std::io::Result<()> {
        let backup = self.backup_directory(udid);
        for name in Self::LAYOUT_FILES {
            let saved = backup.join(name);
            if !saved.exists() {
                continue;
            }
            let file = self.springboard_directory(udid).join(name);
            if file.exists() {
                std::fs::remove_file(&file)?;
            }
            std::fs::copy(&saved, &file)?;
        }
        std::fs::remove_dir_all(backup)
    }

    // The layout, kept pure for tests.

    pub(crate) fn apple_widget_count(layout: &Dictionary) -> i64 {
        let pages = pages(layout).into_iter().flatten().flatten();
        let today = layout.get("today").and_then(Value::as_array).into_iter().flatten();
        pages.chain(today).map(apple_widgets_in).sum()
    }

    /// The layout without Apple's widgets, and how many were taken out.
    pub(crate) fn stripping_apple_widgets(layout: &Dictionary) -> (Dictionary, i64) {
        let mut result = layout.clone();
        let mut removed = 0;
        if let Some(pages) = pages(layout) {
            let stripped = pages.into_iter().map(|page| Value::Array(strip(page, &mut removed))).collect();
            result.insert("iconLists".to_owned(), Value::Array(stripped));
        }
        if let Some(today) = layout.get("today").and_then(Value::as_array) {
            result.insert("today".to_owned(), Value::Array(strip(today, &mut removed)));
        }
        (result, removed)
    }

    fn springboard_directory(&self, udid: &str) -> PathBuf {
        (self.device_data_directory)(udid).join("Library/SpringBoard")
    }

    fn device_directory(&self, udid: &str) -> PathBuf {
        self.directory.join(udid)
    }

    fn pending_file(&self, udid: &str) -> PathBuf {
        self.device_directory(udid).join("pending")
    }

    fn backup_directory(&self, udid: &str) -> PathBuf {
        self.device_directory(udid).join("backup")
    }
}

fn file_failure(message: &str, error: &std::io::Error) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, message).detail("cause", error.to_string())
}

/// The home screen pages; `None` unless every one of them is a list.
fn pages(layout: &Dictionary) -> Option<Vec<&Vec<Value>>> {
    layout.get("iconLists")?.as_array()?.iter().map(Value::as_array).collect()
}

fn custom_widget(entry: &Value) -> Option<&Dictionary> {
    entry.as_dictionary().filter(|widget| widget.get("iconType").and_then(Value::as_string) == Some("custom"))
}

/// A stack's widgets; `None` unless the entry holds a list of dictionaries.
fn elements(widget: &Dictionary) -> Option<Vec<&Dictionary>> {
    widget.get("elements")?.as_array()?.iter().map(Value::as_dictionary).collect()
}

fn is_apple(widget: &Dictionary) -> bool {
    widget
        .get("containerBundleIdentifier")
        .and_then(Value::as_string)
        .or_else(|| widget.get("bundleIdentifier").and_then(Value::as_string))
        .is_some_and(|owner| owner.starts_with("com.apple."))
}

fn apple_widgets_in(entry: &Value) -> i64 {
    let Some(widget) = custom_widget(entry) else { return 0 };
    match elements(widget) {
        Some(elements) => elements.into_iter().filter(|element| is_apple(element)).count() as i64,
        None => i64::from(is_apple(widget)),
    }
}

fn strip(list: &[Value], removed: &mut i64) -> Vec<Value> {
    list.iter()
        .filter_map(|entry| {
            let Some(widget) = custom_widget(entry) else { return Some(entry.clone()) };
            if let Some(elements) = elements(widget) {
                let kept: Vec<Value> = elements
                    .iter()
                    .filter(|element| !is_apple(element))
                    .map(|element| Value::Dictionary((*element).clone()))
                    .collect();
                *removed += (elements.len() - kept.len()) as i64;
                if kept.is_empty() {
                    return None;
                }
                let mut widget = widget.clone();
                widget.insert("elements".to_owned(), Value::Array(kept));
                return Some(Value::Dictionary(widget));
            }
            if !is_apple(widget) {
                return Some(entry.clone());
            }
            *removed += 1;
            None
        })
        .collect()
}
