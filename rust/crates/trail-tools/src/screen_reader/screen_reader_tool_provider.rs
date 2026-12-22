use crate::screen_reader::{
    ApplicationAnnouncementsProviderPayload, ApplicationAnnouncementsResult, ScreenReaderCommand,
    ScreenReaderCommandDispatch, ScreenReaderCommandResult, ScreenReaderCursor, ScreenReaderCursorResult,
    ScreenReaderCursorTarget, ScreenReaderOperation, ScreenReaderSpeechMark, ScreenReaderSpeechProviderPayload,
    ScreenReaderSpeechRate, ScreenReaderSpeechResult, ScreenReaderStateResult,
};
use crate::toolbox::{ToolProvider, ToolSessionContext, TrailToolbox, ordered};
use async_trait::async_trait;
use std::future::Future;
use std::sync::Arc;
use std::time::Instant;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ScreenReaderState;
use trail_session::DeviceSessionAccess;

static CAPTION_PANEL_LOG: Logger = Logger::new(Area::Tools, "screen-reader-caption-panel");
static SPEECH_RATE_LOG: Logger = Logger::new(Area::Tools, "screen-reader-speech-rate");

/// Native access to the device's real screen reader: state, on/off, the command family, cursor,
/// speech and app announcements.
///
/// Providers never turn the reader on or off on their own; only `set_screen_reader_enabled` does,
/// when someone asks for it.
#[async_trait]
pub trait ScreenReaderToolProvider: ToolProvider {
    async fn screen_reader_state(&self, context: &ToolSessionContext) -> TrailResult<ScreenReaderState>;

    /// Turns the reader on or off and returns the state read back afterwards.
    async fn set_screen_reader_enabled(
        &self,
        enabled: bool,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderState>;

    /// Sends the command in the device's mutation order; the returned receipt waits for the speech
    /// after it.
    async fn perform_screen_reader_command(
        &self,
        command: ScreenReaderCommand,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch>;

    /// Moves the cursor in the device's mutation order; the returned receipt waits for the speech
    /// after it.
    async fn move_screen_reader_cursor(
        &self,
        target: &ScreenReaderCursorTarget,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch>;

    async fn screen_reader_cursor(&self, context: &ToolSessionContext) -> TrailResult<Option<ScreenReaderCursor>>;

    async fn screen_reader_speech(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechProviderPayload>;

    async fn application_announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload>;

    /// The reader's speech rate in its own scale; `None` where the device cannot read and write it.
    async fn screen_reader_speech_rate(
        &self,
        _context: &ToolSessionContext,
    ) -> TrailResult<Option<ScreenReaderSpeechRate>> {
        Ok(None)
    }

    /// Writes the speech rate (already validated against the range the read reported) and returns
    /// it read back. Trail writes it only when asked; it is the person's preference, never restored
    /// when the reader goes off.
    async fn set_screen_reader_speech_rate(
        &self,
        _value: f64,
        _context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechRate> {
        Err(speech_rate_unsupported(self.provider_id()))
    }

    /// Whether the reader shows what it says in its own caption panel; `None` where the device
    /// cannot read and set it.
    async fn screen_reader_caption_panel(&self, _context: &ToolSessionContext) -> TrailResult<Option<bool>> {
        Ok(None)
    }

    /// Shows or hides the reader's caption panel and returns it read back. Like the speech rate, it
    /// is the person's preference: Trail writes it only when asked and never restores it.
    async fn set_screen_reader_caption_panel(&self, _shown: bool, _context: &ToolSessionContext) -> TrailResult<bool> {
        Err(caption_panel_unsupported(self.provider_id()))
    }
}

/// A screen reader provider that can tell when the reader said something new (or its cursor moved),
/// so the speech and cursor observations read the journal from their mark on a signal instead of on
/// a timer.
///
/// Optional: a provider without it is followed on the follower's safety interval. A signal carries
/// no value, only "read again"; it may fire with nothing new for the reader (the read returns no
/// phrase), but it must not miss a phrase the read would see.
#[async_trait]
pub trait ScreenReaderSpeechChangeObserving: ScreenReaderToolProvider {
    /// Signals until the stream is dropped; ends with its source (a Runner generation, a helper
    /// process), and the observer opens it again.
    async fn screen_reader_speech_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>>;
}

/// The failure of a device whose reader has no caption panel Trail can set.
pub fn caption_panel_unsupported(provider_id: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "This device's screen reader has no caption panel Trail can show or hide.",
    )
    .detail("providerId", provider_id)
    .detail("operation", ScreenReaderOperation::CAPTION_PANEL_SET)
}

/// The failure of a device whose reader's speech rate Trail cannot set.
pub fn speech_rate_unsupported(provider_id: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "This device cannot read or set the screen reader's speech rate.",
    )
    .detail("providerId", provider_id)
    .detail("operation", ScreenReaderOperation::SPEECH_RATE_SET)
}

type Provider = Arc<dyn ScreenReaderToolProvider>;

impl TrailToolbox {
    pub async fn screen_reader_state(&self, access: &DeviceSessionAccess) -> TrailResult<ScreenReaderStateResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.screen_reader_provider(&context)?;
        let state = provider.screen_reader_state(&context).await?;
        let speech_rate = speech_rate(&provider, &context).await;
        let caption_panel = caption_panel(&provider, &context).await;
        Ok(state_result(state, speech_rate, caption_panel, &context))
    }

    /// Writes the reader's speech rate, in the reader's own scale, and returns the state with the
    /// rate read back. A value outside the range the reader offers fails before anything runs.
    pub async fn set_screen_reader_speech_rate(
        &self,
        value: f64,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ScreenReaderStateResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.screen_reader_provider(&context)?;
        let Some(current) = provider.screen_reader_speech_rate(&context).await? else {
            return Err(speech_rate_unsupported(provider.provider_id()));
        };
        current.validate(value)?;
        let (tool, session) = (provider.clone(), context.clone());
        let confirmed = ordered(access, "tools.screenReader.speechRate.set", move || async move {
            tool.set_screen_reader_speech_rate(value, &session).await
        })
        .await?;
        let rate = confirmed.filter(|rate| (rate.value - value).abs() <= rate.step / 2.0).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The requested speech rate could not be confirmed.",
            )
            .detail("requested", format!("{value:?}"))
        })?;
        let state = provider.screen_reader_state(&context).await?;
        let caption_panel = caption_panel(&provider, &context).await;
        Ok(state_result(state, Some(rate), caption_panel, &context))
    }

    /// Shows or hides the reader's caption panel and returns the state with the panel read back.
    pub async fn set_screen_reader_caption_panel(
        &self,
        shown: bool,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ScreenReaderStateResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.screen_reader_provider(&context)?;
        if provider.screen_reader_caption_panel(&context).await?.is_none() {
            return Err(caption_panel_unsupported(provider.provider_id()));
        }
        let label =
            if shown { "tools.screenReader.captionPanel.show" } else { "tools.screenReader.captionPanel.hide" };
        let (tool, session) = (provider.clone(), context.clone());
        let confirmed = ordered(access, label, move || async move {
            tool.set_screen_reader_caption_panel(shown, &session).await
        })
        .await?;
        if confirmed != Some(shown) {
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The requested caption panel state could not be confirmed.",
            )
            .detail("requested", if shown { "on" } else { "off" }));
        }
        let state = provider.screen_reader_state(&context).await?;
        let speech_rate = speech_rate(&provider, &context).await;
        Ok(state_result(state, speech_rate, confirmed, &context))
    }

    pub async fn set_screen_reader_enabled(
        &self,
        enabled: bool,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ScreenReaderStateResult> {
        let context = ToolSessionContext::new(access);
        let provider = self.screen_reader_provider(&context)?;
        let label = if enabled { "tools.screenReader.enable" } else { "tools.screenReader.disable" };
        let (tool, session) = (provider.clone(), context.clone());
        let confirmed = ordered(access, label, move || async move {
            tool.set_screen_reader_enabled(enabled, &session).await
        })
        .await?;
        let state = confirmed.filter(|state| state.enabled == enabled).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The requested screen reader state could not be confirmed.",
            )
            .detail("requested", if enabled { "on" } else { "off" })
        })?;
        let speech_rate = speech_rate(&provider, &context).await;
        let caption_panel = caption_panel(&provider, &context).await;
        Ok(state_result(state, speech_rate, caption_panel, &context))
    }

    pub async fn perform_screen_reader_command(
        &self,
        command: ScreenReaderCommand,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ScreenReaderCommandResult> {
        let label = format!("tools.screenReader.{}", ScreenReaderOperation::command(command));
        self.screen_reader_receipt(Some(command), &label, access, move |provider, context| async move {
            provider.perform_screen_reader_command(command, &context).await
        })
        .await
    }

    pub async fn move_screen_reader_cursor(
        &self,
        target: ScreenReaderCursorTarget,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ScreenReaderCommandResult> {
        let label = format!("tools.screenReader.{}", ScreenReaderOperation::CURSOR_MOVE);
        self.screen_reader_receipt(None, &label, access, move |provider, context| async move {
            provider.move_screen_reader_cursor(&target, &context).await
        })
        .await
    }

    pub async fn screen_reader_cursor(&self, access: &DeviceSessionAccess) -> TrailResult<ScreenReaderCursorResult> {
        let context = ToolSessionContext::new(access);
        let cursor = self.screen_reader_provider(&context)?.screen_reader_cursor(&context).await?;
        Ok(ScreenReaderCursorResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            cursor,
        })
    }

    pub async fn screen_reader_speech(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ScreenReaderSpeechResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.screen_reader_provider(&context)?.screen_reader_speech(since, &context).await?;
        validate_speech_marks(payload.utterances.iter().map(|utterance| utterance.mark), since, Some(payload.next))?;
        Ok(ScreenReaderSpeechResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            utterances: payload.utterances,
            next: payload.next,
        })
    }

    pub async fn application_announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        access: &DeviceSessionAccess,
    ) -> TrailResult<ApplicationAnnouncementsResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.screen_reader_provider(&context)?.application_announcements(since, &context).await?;
        let marks = payload.announcements.iter().map(|announcement| announcement.mark);
        validate_speech_marks(marks, since, Some(payload.next))?;
        Ok(ApplicationAnnouncementsResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            announcements: payload.announcements,
            next: payload.next,
        })
    }

    /// Opens the provider's speech change signal. A provider without one answers
    /// `capability_unavailable`: the follower then reads on its safety interval only.
    pub async fn observe_screen_reader_speech_changes(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<()>> {
        let context = ToolSessionContext::new(access);
        self.screen_reader_provider(&context)?;
        let (_, observing) = self.tool::<dyn ScreenReaderSpeechChangeObserving>(&context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not signal screen reader speech.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "screenReader")
            .detail("operation", "observe")
        })?;
        observing.screen_reader_speech_changes(&context).await
    }

    /// Only sending the command holds the device's order: the wait for its speech does not, so the
    /// next command or touch reaches the reader while it still speaks, as a person's would.
    async fn screen_reader_receipt<F, Fut>(
        &self,
        command: Option<ScreenReaderCommand>,
        label: &str,
        access: &DeviceSessionAccess,
        operation: F,
    ) -> TrailResult<ScreenReaderCommandResult>
    where
        F: FnOnce(Provider, ToolSessionContext) -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<ScreenReaderCommandDispatch>> + Send + 'static,
    {
        let context = ToolSessionContext::new(access);
        let provider = self.screen_reader_provider(&context)?;
        let started = Instant::now();
        let session = context.clone();
        let dispatch = ordered(access, label, move || operation(provider, session)).await?.ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The screen reader command finished without a receipt.",
            )
        })?;
        let payload = dispatch.receipt().await?;
        let elapsed = started.elapsed();
        validate_speech_marks(payload.utterances.iter().map(|utterance| utterance.mark), None, None)?;
        Ok(ScreenReaderCommandResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            command,
            path: payload.path,
            cursor: payload.cursor,
            utterances: payload.utterances,
            effect: payload.effect,
            elapsed_milliseconds: elapsed.as_secs_f64() * 1_000.0,
        })
    }

    fn screen_reader_provider(&self, context: &ToolSessionContext) -> TrailResult<Provider> {
        let (_, provider) = self.tool::<dyn ScreenReaderToolProvider>(context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not implement the screen reader.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "screenReader")
        })?;
        Ok(provider)
    }
}

/// The caption panel is a detail of the state read, like the speech rate.
async fn caption_panel(provider: &Provider, context: &ToolSessionContext) -> Option<bool> {
    match provider.screen_reader_caption_panel(context).await {
        Ok(panel) => panel,
        Err(error) => {
            CAPTION_PANEL_LOG.debug(
                "Caption panel read failed; the state answers without it",
                &[("provider", LogValue::id(provider.provider_id())), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

/// The rate is a detail of the state read: a device whose rate read fails still answers on/off.
async fn speech_rate(provider: &Provider, context: &ToolSessionContext) -> Option<ScreenReaderSpeechRate> {
    match provider.screen_reader_speech_rate(context).await {
        Ok(rate) => rate,
        Err(error) => {
            SPEECH_RATE_LOG.debug(
                "Speech rate read failed; the state answers without it",
                &[("provider", LogValue::id(provider.provider_id())), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

fn state_result(
    state: ScreenReaderState,
    speech_rate: Option<ScreenReaderSpeechRate>,
    caption_panel: Option<bool>,
    context: &ToolSessionContext,
) -> ScreenReaderStateResult {
    ScreenReaderStateResult {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
        state,
        speech_rate,
        caption_panel,
    }
}

/// Marks must strictly increase, come after `since`, and never pass `next`: reading again after
/// `next` must never return the same phrase twice. With no mark returned, a `next` before `since`
/// is a journal that started over (the Runner or the helper was replaced): that is where to read
/// from now on.
fn validate_speech_marks(
    marks: impl Iterator<Item = ScreenReaderSpeechMark>,
    since: Option<ScreenReaderSpeechMark>,
    next: Option<ScreenReaderSpeechMark>,
) -> TrailResult<()> {
    let mut previous = since;
    let mut last = None;
    for mark in marks {
        if previous.is_some_and(|previous| mark <= previous) {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Screen reader speech marks must strictly increase after the requested mark.",
            ));
        }
        previous = Some(mark);
        last = Some(mark);
    }
    // `next` is read "after": it is at least the last returned mark.
    if next.zip(last).is_some_and(|(next, last)| next < last) {
        return Err(TrailError::new(
            TrailErrorCode::Internal,
            "The next screen reader speech mark must follow every returned mark.",
        ));
    }
    Ok(())
}
