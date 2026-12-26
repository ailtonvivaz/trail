//! The clipboard of a physical iPhone, over the pasteboard service.
//! - Read: the text the pasteboard holds inline. Text the device promised but did not inline (too
//!   large, or its app has not produced it) is told, never resolved: resolving asks the owning app
//!   to render the data and can stall on a backgrounded one. A pasteboard with no text (empty, or an
//!   image) reads as empty text.
//! - Write: needs a confirmation (once per Session); the text the device had is written to the
//!   restore ledger BEFORE the first write and put back at the end of the Session. The service can
//!   only set text, so non-text content (an image, a promised item) cannot be put back: the
//!   confirmation says so.
//! - Observe: the service's `AUTONOTIFY` push as a "read again" signal.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Buffering, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_device::DeviceRestoreKey;
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceChannelEvent, IosDeviceClipboardRestore, IosDeviceStateToolsConnection,
};
use trail_ios_device_diagnostics::{IosDeviceCallError, IosDeviceMissingService, IosDeviceToolCall, IosDeviceToolsLog};
use trail_logging::LogValue;
use trail_runtime::{ConfirmableEffect, ConfirmationRequest};
use trail_tools::{ClipboardChangeObserving, ClipboardToolProvider, ToolCapabilityId, ToolSessionContext};

use crate::change_guard::{IosDeviceChangeGuarding, IosDeviceSessionChangeGuard, restore_value};
use crate::tool_provider::IosDeviceToolsProvider;

#[async_trait]
impl ClipboardToolProvider for IosDeviceToolsProvider {
    async fn read_clipboard(&self, context: &ToolSessionContext) -> TrailResult<String> {
        self.require_ios_device(context)?;
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Clipboard,
            "read",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::read_clipboard_text(connection.as_ref()).await
            },
        )
        .await
    }

    async fn write_clipboard(&self, text: &str, context: &ToolSessionContext) -> TrailResult<()> {
        self.require_ios_device(context)?;
        let change_guard = IosDeviceSessionChangeGuard::new(&context.access);
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Clipboard,
            "write",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Change,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::write_clipboard_text(text, connection.as_ref(), &change_guard).await
            },
        )
        .await
    }
}

#[async_trait]
impl ClipboardChangeObserving for IosDeviceToolsProvider {
    async fn clipboard_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.require_ios_device(context)?;
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Clipboard,
            "observe",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::open_clipboard_changes(connection.as_ref()).await
            },
        )
        .await
    }
}

/// The steps take the connection and the guard, not the Session, so they are tested with fakes.
impl IosDeviceToolsProvider {
    pub(crate) async fn read_clipboard_text(
        connection: &dyn IosDeviceStateToolsConnection,
    ) -> Result<String, IosDeviceCallError> {
        let snapshot = connection.clipboard_services()?.read_clipboard().await?;
        if let Some(text) = snapshot.text {
            return Ok(text);
        }
        if snapshot.text_promised {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The clipboard text is held by its app and was not shared with Trail yet.",
            )
            .retryable(true)
            .detail("capability", ToolCapabilityId::Clipboard.as_str())
            .detail("reason", "ios_device_clipboard_text_promised")
            .into());
        }
        Ok(String::new())
    }

    pub(crate) async fn write_clipboard_text(
        text: &str,
        connection: &dyn IosDeviceStateToolsConnection,
        change_guard: &dyn IosDeviceChangeGuarding,
    ) -> Result<(), IosDeviceCallError> {
        let services = connection.clipboard_services()?;
        // What the device holds now: the original to put back, and whether anything of it cannot
        // come back.
        let before = services.read_clipboard().await?;
        let mut summary =
            "Replaces the clipboard of this iPhone with new text until the Session ends; Trail then puts \
                           the previous text back."
                .to_owned();
        if before.has_content_text_cannot_restore() {
            summary.push_str(" The clipboard also holds content that is not text, which Trail cannot put back.");
        }
        change_guard.confirm(&ConfirmationRequest::new(ConfirmableEffect::CLIPBOARD_WRITE, summary))?;
        change_guard.record_restore(
            DeviceRestoreKey::CLIPBOARD_TEXT,
            restore_value(&IosDeviceClipboardRestore { text: before.text })?,
        )?;
        services.write_clipboard_text(text).await?;
        Ok(())
    }

    pub(crate) async fn open_clipboard_changes(
        connection: &dyn IosDeviceStateToolsConnection,
    ) -> Result<EventStream<()>, IosDeviceCallError> {
        let services = connection.clipboard_services()?;
        let (sender, stream) = event_stream::<()>(Buffering::Newest(1));
        // The channel keeps only a sender of its own; dropping the stream is what closes it.
        let events = sender.clone();
        let channel = services
            .open_clipboard_changes(Arc::new(move |event| match event {
                IosDeviceChannelEvent::Element(_) => {
                    events.send(());
                }
                IosDeviceChannelEvent::Ended(_) => events.finish(),
                IosDeviceChannelEvent::Issue(detail) => IosDeviceToolsLog::STATE
                    .debug("an unreadable clipboard change event", &[("detail", LogValue::private(detail))]),
            }))
            .await?;
        let runtime = tokio::runtime::Handle::current();
        sender.on_termination(move |_| {
            runtime.spawn(async move {
                if let Err(error) = channel.close().await {
                    IosDeviceToolsLog::STATE.debug(
                        "the clipboard change channel did not close cleanly",
                        &[("error", LogValue::error(&error))],
                    );
                }
            });
        });
        Ok(stream)
    }
}
