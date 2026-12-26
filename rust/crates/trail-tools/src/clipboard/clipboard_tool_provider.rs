use crate::clipboard::{ClipboardContract, ClipboardReadResult, ClipboardWriteResult};
use crate::toolbox::{ToolProvider, ToolSessionContext, TrailToolbox, ordered};
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_session::DeviceSessionAccess;

#[async_trait]
pub trait ClipboardToolProvider: ToolProvider {
    async fn read_clipboard(&self, context: &ToolSessionContext) -> TrailResult<String>;
    async fn write_clipboard(&self, text: &str, context: &ToolSessionContext) -> TrailResult<()>;
}

/// A clipboard provider whose device pushes a notice when the clipboard changes (a physical
/// iPhone's pasteboard service), so a view of the clipboard updates on the change instead of on a
/// timer.
///
/// Optional: a provider without it has no change signal. A signal carries no value, only "read
/// again": it may fire for a change that leaves the text the same (an image copied), but it must
/// not miss one the read would see.
#[async_trait]
pub trait ClipboardChangeObserving: ClipboardToolProvider {
    /// Signals until the stream is dropped, which closes whatever the provider holds open on the
    /// device for it. The stream ends with its source (a lost connection).
    async fn clipboard_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>>;
}

impl TrailToolbox {
    pub async fn read_clipboard(&self, access: &DeviceSessionAccess) -> TrailResult<ClipboardReadResult> {
        let context = ToolSessionContext::new(access);
        let text = self.clipboard_provider(&context)?.read_clipboard(&context).await?;
        ClipboardContract::validate(&text)?;
        Ok(ClipboardReadResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            text,
        })
    }

    pub async fn write_clipboard(&self, text: &str, access: &DeviceSessionAccess) -> TrailResult<ClipboardWriteResult> {
        ClipboardContract::validate(text)?;
        let context = ToolSessionContext::new(access);
        let provider = self.clipboard_provider(&context)?;
        let (value, session) = (text.to_owned(), context.clone());
        ordered(
            access,
            "tools.clipboard.write",
            move || async move { provider.write_clipboard(&value, &session).await },
        )
        .await?;
        Ok(ClipboardWriteResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            byte_count: text.len(),
        })
    }

    /// Opens the provider's clipboard change signal. A provider without one answers
    /// `capability_unavailable`.
    pub async fn observe_clipboard_changes(&self, access: &DeviceSessionAccess) -> TrailResult<EventStream<()>> {
        let context = ToolSessionContext::new(access);
        let (_, observing) = self.tool::<dyn ClipboardChangeObserving>(&context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not signal clipboard changes.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "clipboard")
            .detail("operation", "observe")
        })?;
        observing.clipboard_changes(&context).await
    }

    fn clipboard_provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn ClipboardToolProvider>> {
        let (_, provider) = self.tool::<dyn ClipboardToolProvider>(context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not implement clipboard access.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "clipboard")
        })?;
        Ok(provider)
    }
}
