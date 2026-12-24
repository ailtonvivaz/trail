//! Restore on a physical Android phone: the Runtime calls `restore` for each ledger entry at the
//! end of the Session, at the next acquisition after a lost connection, and when the daemon stops.
//! The entry says what changed: the simulated location, the clipboard text, or one accessibility
//! setting. Not admitted: it must run while the Session closes.

use std::sync::Arc;

use async_trait::async_trait;
use serde::de::DeserializeOwned;
use trail_android::device_restore::android_accessibility_setting;
use trail_android::{AndroidAccessibilityRestore, AndroidClipboardRestore};
use trail_android_runner::AndroidRunnerClipboardToolsConnection;
use trail_base::{CapabilityRequest, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoring};

use super::AndroidDeviceSessionConnection;
use crate::android_device_shell::shell_failure;
use crate::android_interface_rotation::AndroidInterfaceRotation;

/// What the device had, as the ledger entry keeps it.
pub(super) fn original<T: DeserializeOwned>(entry: &DeviceRestoreEntry) -> TrailResult<T> {
    serde_json::from_slice(&entry.original).map_err(|_| {
        TrailError::new(TrailErrorCode::Internal, "What this device had before Trail changed it could not be read.")
            .detail("restoreKey", entry.key.as_str())
    })
}

impl AndroidDeviceSessionConnection {
    pub(super) fn offer_restore_capabilities(self: &Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn DeviceRestoring>(|| self.clone());
    }

    async fn restore_clipboard(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        let original: AndroidClipboardRestore = original(entry)?;
        let expected = original.text.len();
        let written = self
            .runner_tool::<dyn AndroidRunnerClipboardToolsConnection>("clipboard")?
            .write_clipboard(original.text)
            .await?;
        if written != expected {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android Runner confirmed a different clipboard byte count while restoring.",
            )
            .retryable(true));
        }
        Ok(())
    }

    /// Runs the saved operations as one shell line and waits for its marker: the shell runner
    /// reports the output, not the exit status, so the marker is printed only when every operation
    /// succeeded.
    async fn restore_accessibility_setting(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        const MARKER: &str = "trail-accessibility-restored";
        let original: AndroidAccessibilityRestore = original(entry)?;
        if original.operations.is_empty() {
            return Ok(());
        }
        let output = self
            .shell_runner
            .run(&self.serial, &format!("{} && echo {MARKER}", original.command()), self.operation_timeout)
            .await
            .map_err(|error| shell_failure(&error, "android-accessibility-restore"))?;
        if !output.contains(MARKER) {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Android did not restore the accessibility setting.",
            )
            .retryable(true)
            .detail("setting", original.setting));
        }
        Ok(())
    }
}

#[async_trait]
impl DeviceRestoring for AndroidDeviceSessionConnection {
    async fn restore(&self, entry: &DeviceRestoreEntry) -> TrailResult<()> {
        if entry.key == DeviceRestoreKey::LOCATION_SIMULATION {
            self.restore_mock_location(entry).await
        } else if entry.key == DeviceRestoreKey::CLIPBOARD_TEXT {
            self.restore_clipboard(entry).await
        } else if android_accessibility_setting(&entry.key).is_some() {
            self.restore_accessibility_setting(entry).await
        } else {
            Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Android device cannot restore that change.",
            )
            .detail("restoreKey", entry.key.as_str()))
        }
    }

    /// The rotation Trail turned, and the route of a development app to Metro.
    fn undoes_changes_of_its_own(&self) -> bool {
        self.rotation.as_ref().is_some_and(AndroidInterfaceRotation::is_changed_by_trail)
            || self.application_provider.has_dev_server_reverses()
    }
}
