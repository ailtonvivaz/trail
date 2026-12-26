//! VoiceOver on the iOS Simulator: the reader's own commands and cursor through the Session's
//! resident helper, a finger through the Session's HID.
//!
//! What VoiceOver SAYS is not read from the helper. Speech, app announcements and the receipt's
//! speech come from the log of VoiceOver's `vot` process (`simctl spawn … log stream`,
//! `IosSimulatorVoiceOver::speech_journal`): the same lines as the physical iPhone, journaled by
//! the shared `VoiceOverLogJournal` and mapped by the same code (group `r<request>`, origin, the
//! full text), pushed with no poll. A command receipt waits for the speech by the journal's signal
//! (`VoiceOverReceiptWait`, shared with the physical provider). A log stream that cannot open gives
//! empty speech and a debug log, never a second path. The cursor and the rotor still come from the
//! helper.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{ContinuousRuntimeClock, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;
use trail_ios_guest::{IosSimulatorVoiceOver, IosSimulatorVoiceOverCursor, IosSimulatorVoiceOverCursorAction};
use trail_ios_shared::{VoiceOverLogJournal, VoiceOverPhrase, VoiceOverReceiptWait};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ScreenReaderExpectation, ScreenReaderExpectationExt, ScreenReaderKind, ScreenReaderState, ScreenRect,
};
use trail_tools::{
    AccessibilityToolProvider, ApplicationAnnouncementsProviderPayload, ScreenReaderCommand,
    ScreenReaderCommandDispatch, ScreenReaderCommandEffect, ScreenReaderCommandPath,
    ScreenReaderCommandProviderPayload, ScreenReaderCursor, ScreenReaderCursorMatch, ScreenReaderCursorTarget,
    ScreenReaderOperation, ScreenReaderSpeechChangeObserving, ScreenReaderSpeechMark,
    ScreenReaderSpeechProviderPayload, ScreenReaderSpeechRate, ScreenReaderSpeechRateScale, ScreenReaderToolProvider,
    ScreenReaderUtterance, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus,
    ToolOperationAvailability, ToolSessionContext,
};

use super::connection::IosScreenReaderConnection;
use crate::provider::IosSimulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Ios, "screen-reader");

/// The speech after a command: VoiceOver speaks ~100–250 ms after the cursor moves, and a press
/// that navigates leaves the cursor empty for up to ~1.5 s before the new screen speaks. The wait
/// ends once VoiceOver has been quiet for `QUIET_SPEECH`, at most `SPEECH_WAIT`.
const QUIET_SPEECH: Duration = Duration::from_millis(300);
const SPEECH_WAIT: Duration = Duration::from_millis(1_500);
const NAVIGATING_SPEECH_WAIT: Duration = Duration::from_millis(3_000);

/// How each command of the family runs on iOS.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum VoiceOverCommandPath {
    /// A VoiceOver command by its `VOSCommand` name.
    ReaderCommand(&'static str),
    /// An accessibility action on the element under the cursor (`press`): the SPI's own activate
    /// taps `{0, 0}` and does nothing.
    CursorAction(IosSimulatorVoiceOverCursorAction),
}

pub(crate) fn voice_over_path(command: ScreenReaderCommand) -> VoiceOverCommandPath {
    use ScreenReaderCommand as Command;
    use VoiceOverCommandPath::{CursorAction, ReaderCommand};
    match command {
        Command::Next => ReaderCommand("MoveToNextElement"),
        Command::Previous => ReaderCommand("MoveToPreviousElement"),
        Command::First => ReaderCommand("MoveToFirstElement"),
        Command::Last => ReaderCommand("MoveToLastElement"),
        Command::Activate => CursorAction(IosSimulatorVoiceOverCursorAction::Press),
        // VoiceOver's own long press (double tap and hold) reaches the app; `-[AXElement
        // longPress]` returns without the app seeing it (sample Input actions).
        Command::LongPress => ReaderCommand("PerformLongPress"),
        Command::RotorNext => ReaderCommand("NextRotor"),
        Command::RotorPrevious => ReaderCommand("PreviousRotor"),
        // Swipe down in VoiceOver is the rotor's next item (or a smaller value).
        Command::RotorDown => ReaderCommand("NextRotorItem"),
        Command::RotorUp => ReaderCommand("PreviousRotorItem"),
        Command::ScrollUp => ReaderCommand("ScrollUp"),
        Command::ScrollDown => ReaderCommand("ScrollDown"),
        Command::ScrollLeft => ReaderCommand("ScrollLeft"),
        Command::ScrollRight => ReaderCommand("ScrollRight"),
        Command::Escape => ReaderCommand("Escape"),
        Command::MagicTap => ReaderCommand("MagicTap"),
    }
}

pub(crate) fn voice_over_command_names() -> Vec<String> {
    ScreenReaderCommand::ALL
        .iter()
        .filter_map(|command| match voice_over_path(*command) {
            VoiceOverCommandPath::ReaderCommand(name) => Some(name.to_owned()),
            VoiceOverCommandPath::CursorAction(_) => None,
        })
        .collect()
}

/// iOS 27.2 has every command of the family (`VOSCommand`). App announcements are read from the
/// `vot` log (a `Received note: Announcement.` line before the speech).
pub fn screen_reader_availability() -> ToolCapabilityAvailability {
    let stream = SafeDiagnostic::new(
        "screen_reader_stream_pending",
        "The speech stream is not available yet; read speech by mark.",
        Vec::new(),
    );
    let ready = [
        ScreenReaderOperation::STATE,
        ScreenReaderOperation::ENABLE,
        ScreenReaderOperation::DISABLE,
        ScreenReaderOperation::CURSOR_READ,
        ScreenReaderOperation::CURSOR_MOVE,
        ScreenReaderOperation::SPEECH_READ,
        ScreenReaderOperation::ANNOUNCEMENTS_READ,
        ScreenReaderOperation::SPEECH_RATE_SET,
        ScreenReaderOperation::CAPTION_PANEL_SET,
    ];
    let mut operations: Vec<ToolOperationAvailability> = ready
        .into_iter()
        .map(str::to_owned)
        .chain(ScreenReaderCommand::ALL.iter().map(|command| ScreenReaderOperation::command(*command)))
        .map(|id| ToolOperationAvailability::new(id, ToolCapabilityStatus::Ready, None))
        .collect();
    operations.push(ToolOperationAvailability::new(
        ScreenReaderOperation::SPEECH_STREAM,
        ToolCapabilityStatus::Unavailable,
        Some(stream.clone()),
    ));
    ToolCapabilityAvailability::new(
        ToolCapabilityId::ScreenReader,
        ToolCapabilityStatus::Degraded,
        operations,
        Some(stream),
    )
}

/// VoiceOver's speaking rate in percent of its own slider: the helper reads 0...1, the rotor and
/// Settings say 0%...100% with 50% the default. 5 is the rotor's own step.
pub(crate) fn speech_rate(rate: f64) -> ScreenReaderSpeechRate {
    ScreenReaderSpeechRate {
        value: (rate * 100.0).round(),
        scale: ScreenReaderSpeechRateScale::Percent,
        minimum: 0.0,
        maximum: 100.0,
        step: 5.0,
        default_value: 50.0,
    }
}

pub(crate) fn utterances(phrases: &[VoiceOverPhrase]) -> Vec<ScreenReaderUtterance> {
    phrases.iter().map(VoiceOverPhrase::screen_reader_utterance).collect()
}

/// What a command waits on: the journal, the mark before the command and its change signal,
/// subscribed before the command so a signal it causes is never missed.
struct SpeechWatch {
    journal: VoiceOverLogJournal,
    since: u64,
    signals: EventStream<()>,
}

fn state(enabled: bool) -> ScreenReaderState {
    ScreenReaderState::new(enabled, ScreenReaderKind::VoiceOver)
}

/// The journal of the `vot` log, opened; `None` (debug-logged) when the log stream cannot open:
/// speech is then empty.
async fn journal(voice_over: &IosSimulatorVoiceOver, operation: &str) -> Option<VoiceOverLogJournal> {
    match voice_over.speech_journal().await {
        Ok(journal) => Some(journal),
        Err(error) => {
            LOG.debug(
                "VoiceOver log stream unavailable; speech reads empty",
                &[("operation", LogValue::private(operation)), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

async fn watch_speech(voice_over: &IosSimulatorVoiceOver, operation: &str) -> Option<SpeechWatch> {
    let journal = journal(voice_over, operation).await?;
    let since = journal.speech(None).1;
    let signals = journal.changes();
    Some(SpeechWatch { journal, since, signals })
}

/// The cursor before a command, only to tell whether it moved: a failed read never stops the
/// command, it leaves the receipt's effect unknown.
async fn cursor_before(voice_over: &IosSimulatorVoiceOver) -> Option<IosSimulatorVoiceOverCursor> {
    match voice_over.cursor().await {
        Ok(cursor) => Some(cursor),
        Err(error) => {
            LOG.debug("VoiceOver cursor before command unreadable", &[("cause", LogValue::error(&error))]);
            None
        }
    }
}

#[async_trait]
impl ScreenReaderToolProvider for IosSimulatorToolsProvider {
    async fn screen_reader_state(&self, context: &ToolSessionContext) -> TrailResult<ScreenReaderState> {
        self.require_screen_reader_context(context)?;
        Ok(state(self.voice_over(context).await?.observed_enabled()))
    }

    async fn set_screen_reader_enabled(
        &self,
        enabled: bool,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderState> {
        self.require_screen_reader_context(context)?;
        let confirmed = context
            .access
            .with_platform_connection(|connection: Arc<dyn IosScreenReaderConnection>| async move {
                connection.set_voice_over_enabled(enabled).await
            })
            .await?;
        Ok(state(confirmed))
    }

    async fn screen_reader_speech_rate(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<ScreenReaderSpeechRate>> {
        self.require_screen_reader_context(context)?;
        Ok(Some(speech_rate(self.voice_over(context).await?.speech_rate().await?)))
    }

    async fn set_screen_reader_speech_rate(
        &self,
        value: f64,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechRate> {
        self.require_screen_reader_context(context)?;
        let confirmed = self.voice_over(context).await?.set_speech_rate(value / 100.0).await?;
        Ok(speech_rate(confirmed))
    }

    async fn screen_reader_caption_panel(&self, context: &ToolSessionContext) -> TrailResult<Option<bool>> {
        self.require_screen_reader_context(context)?;
        Ok(Some(self.voice_over(context).await?.caption_panel().await?))
    }

    async fn set_screen_reader_caption_panel(&self, shown: bool, context: &ToolSessionContext) -> TrailResult<bool> {
        self.require_screen_reader_context(context)?;
        self.voice_over(context).await?.set_caption_panel(shown).await
    }

    async fn perform_screen_reader_command(
        &self,
        command: ScreenReaderCommand,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.require_screen_reader_context(context)?;
        let voice_over = self.voice_over_on(context).await?;
        // The log stream opens and is subscribed BEFORE the command, so the first command is heard.
        let watch = watch_speech(&voice_over, &ScreenReaderOperation::command(command)).await;
        let before = cursor_before(&voice_over).await;
        let reported = match voice_over_path(command) {
            VoiceOverCommandPath::ReaderCommand(name) => {
                let supported = voice_over.supported_commands(&voice_over_command_names()).await?;
                if !supported.contains(name) {
                    return Err(TrailError::new(
                        TrailErrorCode::CapabilityUnavailable,
                        "This iOS runtime's VoiceOver has no such command.",
                    )
                    .detail("command", command.as_str()));
                }
                if !voice_over.command(name).await? {
                    return Err(TrailError::new(
                        TrailErrorCode::TargetNotActionable,
                        "VoiceOver did not take the command.",
                    )
                    .detail("command", command.as_str()));
                }
                ScreenReaderCommandPath::ReaderCommand
            }
            VoiceOverCommandPath::CursorAction(action) => {
                voice_over.perform(action).await?;
                ScreenReaderCommandPath::AccessibilityAction
            }
        };
        let wait = match command {
            ScreenReaderCommand::Activate | ScreenReaderCommand::Escape => NAVIGATING_SPEECH_WAIT,
            _ => SPEECH_WAIT,
        };
        Ok(self.dispatch(reported, watch, before, wait, voice_over, context))
    }

    async fn move_screen_reader_cursor(
        &self,
        target: &ScreenReaderCursorTarget,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.require_screen_reader_context(context)?;
        let voice_over = self.voice_over_on(context).await?;
        let point = match target {
            ScreenReaderCursorTarget::Point(point) => *point,
            ScreenReaderCursorTarget::Element { id } => {
                ScreenReaderCursorMatch::activation_point(id, &self.accessibility_tree(context).await?)?
            }
        };
        let watch = watch_speech(&voice_over, ScreenReaderOperation::CURSOR_MOVE).await;
        let before = cursor_before(&voice_over).await;
        // A finger on the element is what a person does: VoiceOver focuses what is under it.
        context
            .access
            .with_platform_connection(|connection: Arc<dyn IosScreenReaderConnection>| async move {
                connection.voice_over_tap(point).await
            })
            .await?;
        Ok(self.dispatch(ScreenReaderCommandPath::Gesture, watch, before, SPEECH_WAIT, voice_over, context))
    }

    async fn screen_reader_cursor(&self, context: &ToolSessionContext) -> TrailResult<Option<ScreenReaderCursor>> {
        self.require_screen_reader_context(context)?;
        let voice_over = self.voice_over_on(context).await?;
        self.cursor_of(voice_over.cursor().await?, context).await
    }

    async fn screen_reader_speech(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechProviderPayload> {
        self.require_screen_reader_context(context)?;
        let voice_over = self.voice_over(context).await?;
        let none = ScreenReaderSpeechProviderPayload {
            utterances: Vec::new(),
            next: since.unwrap_or(ScreenReaderSpeechMark::new(0)),
        };
        // Nothing is said with VoiceOver off; no helper is started to say so.
        if !voice_over.observed_enabled() {
            return Ok(none);
        }
        let Some(journal) = journal(&voice_over, ScreenReaderOperation::SPEECH_READ).await else { return Ok(none) };
        let (phrases, next) = journal.speech(since.map(|mark| mark.value));
        Ok(ScreenReaderSpeechProviderPayload {
            utterances: utterances(&phrases),
            next: ScreenReaderSpeechMark::new(next),
        })
    }

    async fn application_announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload> {
        self.require_screen_reader_context(context)?;
        let voice_over = self.voice_over(context).await?;
        let none = ApplicationAnnouncementsProviderPayload {
            announcements: Vec::new(),
            next: since.unwrap_or(ScreenReaderSpeechMark::new(0)),
        };
        // Nothing is announced with VoiceOver off; no log stream is opened to say so.
        if !voice_over.observed_enabled() {
            return Ok(none);
        }
        let Some(journal) = journal(&voice_over, ScreenReaderOperation::ANNOUNCEMENTS_READ).await else {
            return Ok(none);
        };
        let (items, next) = journal.announcements(since.map(|mark| mark.value));
        Ok(ApplicationAnnouncementsProviderPayload {
            announcements: items.iter().map(|item| item.application_announcement()).collect(),
            next: ScreenReaderSpeechMark::new(next),
        })
    }
}

#[async_trait]
impl ScreenReaderSpeechChangeObserving for IosSimulatorToolsProvider {
    /// The journal's signal (a new phrase, announcement or cursor line, and the log stream's end),
    /// from the `vot` log (see `IosSimulatorVoiceOver::speech_journal`). With VoiceOver off the log
    /// stream is not opened: no signal until the observer reopens after the reader is turned on (the
    /// state topic reopens the speech observation then). A log stream that cannot open fails, so the
    /// observer retries; it never reads from the helper.
    async fn screen_reader_speech_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.require_screen_reader_context(context)?;
        let voice_over = self.voice_over(context).await?;
        if !voice_over.observed_enabled() {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "VoiceOver is off: nothing to follow."));
        }
        Ok(voice_over.speech_journal().await?.changes())
    }
}

impl IosSimulatorToolsProvider {
    fn dispatch(
        &self,
        path: ScreenReaderCommandPath,
        watch: Option<SpeechWatch>,
        before: Option<IosSimulatorVoiceOverCursor>,
        wait: Duration,
        voice_over: Arc<IosSimulatorVoiceOver>,
        context: &ToolSessionContext,
    ) -> ScreenReaderCommandDispatch {
        let (tools, context) = (self.clone(), context.clone());
        ScreenReaderCommandDispatch::new(async move {
            tools.receipt(path, watch, before, wait, &voice_over, &context).await
        })
    }

    /// The speech since the command, once VoiceOver has been quiet for `QUIET_SPEECH` (at most
    /// `wait`), and the cursor after it. Without a log stream the receipt has no speech.
    async fn receipt(
        &self,
        path: ScreenReaderCommandPath,
        watch: Option<SpeechWatch>,
        before: Option<IosSimulatorVoiceOverCursor>,
        wait: Duration,
        voice_over: &IosSimulatorVoiceOver,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandProviderPayload> {
        let phrases = match watch {
            Some(watch) => {
                VoiceOverReceiptWait::await_speech(
                    watch.since,
                    wait,
                    QUIET_SPEECH,
                    &watch.journal,
                    watch.signals,
                    &ContinuousRuntimeClock,
                )
                .await
            }
            None => Vec::new(),
        };
        let after = voice_over.cursor().await?;
        let utterances = utterances(&phrases);
        // Without the cursor before the command the move is unknown: no effect claimed.
        let effect = before.map(|before| {
            ScreenReaderCommandEffect::observed(
                after.frame.is_some() && after.frame != before.frame,
                false,
                // VoiceOver says the new rotor straight to its synthesizer, not in its log (rotor
                // speech stays out of the speech read): a changed rotor is what it said.
                !utterances.is_empty() || after.rotor != before.rotor,
            )
        });
        let cursor = self.cursor_of(after, context).await?;
        Ok(ScreenReaderCommandProviderPayload { path, cursor, utterances, effect })
    }

    /// The cursor's element, matched to the accessibility tree by its frame so its id is the tree's
    /// own. Without a match the id is left out; Trail never guesses by text.
    async fn cursor_of(
        &self,
        cursor: IosSimulatorVoiceOverCursor,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<ScreenReaderCursor>> {
        let Some(frame) = cursor.frame else {
            if cursor.label.is_none() && cursor.bundle_id.is_none() && cursor.rotor.is_none() {
                return Ok(None);
            }
            return Ok(Some(ScreenReaderCursor {
                element_id: None,
                frame: None,
                label: cursor.label,
                application_id: cursor.bundle_id,
                rotor: cursor.rotor,
            }));
        };
        let rect = ScreenRect::new(frame.x, frame.y, frame.width, frame.height)?;
        let tree = self.accessibility_tree(context).await?;
        Ok(Some(ScreenReaderCursorMatch::cursor(&rect, cursor.label, cursor.bundle_id, cursor.rotor, &tree, |error| {
            LOG.debug(
                "VoiceOver cursor frame not normalizable",
                &[("rect", LogValue::private(format_args!("{rect:?}"))), ("cause", LogValue::error(error))],
            );
        })))
    }

    async fn voice_over(&self, context: &ToolSessionContext) -> TrailResult<Arc<IosSimulatorVoiceOver>> {
        context
            .access
            .with_platform_connection(|connection: Arc<dyn IosScreenReaderConnection>| async move {
                connection.voice_over_controller().await
            })
            .await
    }

    /// The Session's VoiceOver, refusing with `screen_reader_state_mismatch` when it is off.
    async fn voice_over_on(&self, context: &ToolSessionContext) -> TrailResult<Arc<IosSimulatorVoiceOver>> {
        let voice_over = self.voice_over(context).await?;
        ScreenReaderExpectation::On.check(Some(&state(voice_over.observed_enabled())))?;
        Ok(voice_over)
    }

    fn require_screen_reader_context(&self, context: &ToolSessionContext) -> TrailResult<()> {
        if context.device_id().namespace() == self.namespace_of_devices() {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator Tools provider cannot serve this device namespace.",
        )
        .detail("deviceId", context.device_id().as_str()))
    }
}
