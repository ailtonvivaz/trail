use std::sync::Arc;

use async_trait::async_trait;
use trail_android::AndroidClipboardRestore;
use trail_android_runner::AndroidRunnerClipboardToolsConnection;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceRestoreKey, SafeDiagnostic};
use trail_runtime::ConfirmableEffect;
use trail_tools::{
    ClipboardContract, ClipboardToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus,
    ToolOperationAvailability, ToolSessionContext,
};

use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

async fn read(context: &ToolSessionContext) -> TrailResult<String> {
    context
        .access
        .with_platform_connection(|connection: Arc<dyn AndroidRunnerClipboardToolsConnection>| async move {
            connection.read_clipboard().await
        })
        .await
}

#[async_trait]
impl<P: AndroidToolsPlatform> ClipboardToolProvider for AndroidToolsBacking<P> {
    async fn read_clipboard(&self, context: &ToolSessionContext) -> TrailResult<String> {
        self.validate(context)?;
        let text = read(context).await?;
        ClipboardContract::validate(&text)?;
        Ok(text)
    }

    async fn write_clipboard(&self, text: &str, context: &ToolSessionContext) -> TrailResult<()> {
        self.validate(context)?;
        ClipboardContract::validate(text)?;
        if self.platform.guards_device_changes() {
            self.confirm_device_change(
                ConfirmableEffect::CLIPBOARD_WRITE,
                "Replaces the clipboard of this Android device with new text until the Session ends; \
                 Trail then puts the previous text back. Content that is not text (an image, a file) \
                 cannot be put back.",
                context,
            )?;
            // What the device holds now, never a cache: the original to put back. A clipboard
            // Trail cannot read is not overwritten, because it could not come back.
            let before = read(context).await?;
            self.record_device_restore(
                DeviceRestoreKey::CLIPBOARD_TEXT,
                &AndroidClipboardRestore::new(before),
                context,
            )?;
        }
        let owned = text.to_owned();
        let confirmed = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidRunnerClipboardToolsConnection>| async move {
                connection.write_clipboard(owned).await
            })
            .await?;
        if confirmed != text.len() {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The Android Runner confirmed a different clipboard byte count.",
            )
            .detail("expectedByteCount", text.len().to_string())
            .detail("actualByteCount", confirmed.to_string()));
        }
        Ok(())
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    /// The clipboard is advertised only as far as this Session's Runner proved it can go.
    pub fn clipboard_capability(&self, ready: bool, write_ready: bool) -> ToolCapabilityAvailability {
        let runner_diagnostic = SafeDiagnostic::new(
            "android_clipboard_runner_unavailable",
            "The active Android Session does not expose the Runner clipboard capability.",
            Vec::new(),
        );
        let write_diagnostic = SafeDiagnostic::new(
            "android_clipboard_write_unavailable",
            "The active Android Session did not prove a bounded Runner clipboard write path. Android 12 or newer is required.",
            Vec::new(),
        );
        let write_ready = ready && write_ready;
        let status = match (ready, write_ready) {
            (false, _) => ToolCapabilityStatus::Unavailable,
            (true, true) => ToolCapabilityStatus::Ready,
            (true, false) => ToolCapabilityStatus::Degraded,
        };
        let diagnostic = match (ready, write_ready) {
            (false, _) => Some(runner_diagnostic.clone()),
            (true, true) => None,
            (true, false) => Some(write_diagnostic),
        };
        let availability = |ready| {
            if ready { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable }
        };
        ToolCapabilityAvailability::new(
            ToolCapabilityId::Clipboard,
            status,
            vec![
                ToolOperationAvailability::new("read", availability(ready), (!ready).then_some(runner_diagnostic)),
                ToolOperationAvailability::new(
                    "write",
                    availability(write_ready),
                    diagnostic.clone().filter(|_| !write_ready),
                ),
            ],
            diagnostic,
        )
    }
}
