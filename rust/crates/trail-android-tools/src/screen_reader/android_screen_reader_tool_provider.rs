//! TalkBack on Android: settings over adb, the command family through the device's hardware
//! keyboard, cursor moves by a finger through the host input.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_android::{
    AndroidScreenReaderConnection, AndroidSpeechRateSetting, AndroidTalkBackCursorMove, AndroidTalkBackKeymap,
    AndroidTalkBackObservation, AndroidTalkBackShortcut as Shortcut,
};
use trail_android_runner::{AndroidRunnerScreenReaderConnection, AndroidRunnerScreenReaderEvents};
use trail_base::{EventStream, RuntimeClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_device::SafeDiagnostic;
use trail_runtime::{
    NormalizedPoint, ScreenReaderExpectation, ScreenReaderExpectationExt, ScreenReaderKind, ScreenReaderState,
};
use trail_tools::{
    AccessibilityToolProvider, ApplicationAnnouncementKind, ApplicationAnnouncementsProviderPayload,
    ScreenReaderCommand as Command, ScreenReaderCommandDispatch, ScreenReaderCommandPath,
    ScreenReaderCommandProviderPayload, ScreenReaderCursor, ScreenReaderCursorMatch, ScreenReaderCursorTarget,
    ScreenReaderOperation, ScreenReaderSpeechChangeObserving, ScreenReaderSpeechMark,
    ScreenReaderSpeechProviderPayload, ScreenReaderSpeechRate, ScreenReaderSpeechRateScale, ScreenReaderToolProvider,
    ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use super::talkback_feedback::{
    TalkBackFeedback, announcements, cursor as cursor_in, effect, feedback, spoken_utterances, utterances,
};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};

/// TalkBack's own focus and speech after a shortcut (measured 40–67 ms to focus, ~150 ms to speech)
/// leave the screen settled for the next read.
const SETTLE: Duration = Duration::from_millis(120);
/// TalkBack binds a moment after its settings change.
const BIND_TIMEOUT: Duration = Duration::from_secs(8);
/// How long a receipt waits for the first phrase: 1 s, 3 s for a command that may open a screen
/// (the same split as VoiceOver's receipts on iOS).
const SPEECH_WAIT: Duration = Duration::from_secs(1);
const NAVIGATING_SPEECH_WAIT: Duration = Duration::from_secs(3);
/// The longest a receipt waits for the speech to end.
const RECEIPT_LIMIT: Duration = Duration::from_secs(6);
/// TalkBack sends the next phrase of a group ~300 ms after the last one ended.
const HAND_OVER: Duration = Duration::from_millis(500);

/// What to install and how, for an emulator image and for a phone.
pub const TALKBACK_MISSING_MESSAGE: &str = "This Android device has no TalkBack (neither Google's nor Samsung's). \
     On an emulator, use a Google APIs or Google Play system image; on a phone, install Android Accessibility Suite \
     from Google Play.";

/// What a command runs as on Android. Scroll is two fingers on the host input: TalkBack has no
/// default shortcut for it, and the gesture is internal to the command.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum TalkBackCommandPath {
    Shortcut(Shortcut),
    TwoFingerSwipe {
        from: NormalizedPoint,
        to: NormalizedPoint,
    },
    /// The system Back key: the Enhanced keymap has no escape chord, and TalkBack keeps Escape.
    SystemBack,
}

pub fn talkback_path(command: Command, keymap: AndroidTalkBackKeymap) -> TrailResult<TalkBackCommandPath> {
    let enhanced = keymap == AndroidTalkBackKeymap::Enhanced;
    let shortcut =
        |standard, in_enhanced| Ok(TalkBackCommandPath::Shortcut(if enhanced { in_enhanced } else { standard }));
    let swipe = |from: (f64, f64), to: (f64, f64)| {
        Ok(TalkBackCommandPath::TwoFingerSwipe {
            from: NormalizedPoint::new(from.0, from.1)?,
            to: NormalizedPoint::new(to.0, to.1)?,
        })
    };
    match command {
        Command::Next => shortcut(Shortcut::NEXT, Shortcut::ENHANCED_NEXT),
        Command::Previous => shortcut(Shortcut::PREVIOUS, Shortcut::ENHANCED_PREVIOUS),
        Command::First => shortcut(Shortcut::FIRST, Shortcut::ENHANCED_FIRST),
        Command::Last => shortcut(Shortcut::LAST, Shortcut::ENHANCED_LAST),
        Command::Activate => shortcut(Shortcut::ACTIVATE, Shortcut::ENHANCED_ACTIVATE),
        Command::LongPress => shortcut(Shortcut::LONG_PRESS, Shortcut::ENHANCED_LONG_PRESS),
        Command::RotorNext => shortcut(Shortcut::READING_CONTROL_NEXT, Shortcut::ENHANCED_READING_CONTROL_NEXT),
        Command::RotorPrevious => {
            shortcut(Shortcut::READING_CONTROL_PREVIOUS, Shortcut::ENHANCED_READING_CONTROL_PREVIOUS)
        }
        Command::RotorDown => {
            shortcut(Shortcut::READING_CONTROL_ITEM_NEXT, Shortcut::ENHANCED_READING_CONTROL_ITEM_NEXT)
        }
        Command::RotorUp => {
            shortcut(Shortcut::READING_CONTROL_ITEM_PREVIOUS, Shortcut::ENHANCED_READING_CONTROL_ITEM_PREVIOUS)
        }
        Command::Escape if enhanced => Ok(TalkBackCommandPath::SystemBack),
        Command::Escape => Ok(TalkBackCommandPath::Shortcut(Shortcut::BACK)),
        Command::MagicTap => shortcut(Shortcut::MAGIC_TAP, Shortcut::ENHANCED_MAGIC_TAP),
        // Content follows the fingers: "scroll down" (see what is below) moves them up.
        Command::ScrollDown => swipe((0.5, 0.7), (0.5, 0.3)),
        Command::ScrollUp => swipe((0.5, 0.3), (0.5, 0.7)),
        Command::ScrollRight => swipe((0.75, 0.5), (0.25, 0.5)),
        Command::ScrollLeft => swipe((0.25, 0.5), (0.75, 0.5)),
    }
}

fn speech_wait(command: Command) -> Duration {
    match command {
        Command::Activate | Command::LongPress | Command::Escape | Command::MagicTap => NAVIGATING_SPEECH_WAIT,
        _ => SPEECH_WAIT,
    }
}

/// TalkBack's rate as a multiple of the normal rate, read from Android's own setting, which TalkBack
/// passes with every phrase. Its range and 0.1 step are Android's slider's.
fn speech_rate(setting: i64) -> ScreenReaderSpeechRate {
    let multiple = |rate: i64| rate as f64 / AndroidSpeechRateSetting::NORMAL as f64;
    ScreenReaderSpeechRate {
        value: multiple(setting),
        scale: ScreenReaderSpeechRateScale::Multiplier,
        minimum: multiple(AndroidSpeechRateSetting::MINIMUM),
        maximum: multiple(AndroidSpeechRateSetting::MAXIMUM),
        step: 0.1,
        default_value: 1.0,
    }
}

fn require_installed(observation: &AndroidTalkBackObservation) -> TrailResult<ScreenReaderState> {
    observation.state().ok_or_else(|| {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, TALKBACK_MISSING_MESSAGE)
            .detail("capability", ToolCapabilityId::ScreenReader.as_str())
            .detail("reason", "talkback_not_installed")
    })
}

async fn require_talkback_on(
    connection: &dyn AndroidScreenReaderConnection,
) -> TrailResult<AndroidTalkBackObservation> {
    let observation = connection.talkback_observation_now().await?;
    ScreenReaderExpectation::On.check(Some(&require_installed(&observation)?))?;
    Ok(observation)
}

/// The keymap of the TalkBack that is on, from its installed version.
async fn keymap(
    observation: &AndroidTalkBackObservation,
    connection: &dyn AndroidScreenReaderConnection,
) -> TrailResult<AndroidTalkBackKeymap> {
    let Some(variant) = observation.enabled_variant else { return Ok(AndroidTalkBackKeymap::Standard) };
    Ok(AndroidTalkBackKeymap::new(connection.talkback_version_name(variant).await?.as_deref()))
}

/// Enabled means TalkBack bound and explores by touch; off means both are gone.
async fn await_talkback(
    enabled: bool,
    connection: &dyn AndroidScreenReaderConnection,
    clock: &dyn RuntimeClock,
) -> TrailResult<ScreenReaderState> {
    let deadline = monotonic_deadline(BIND_TIMEOUT, clock.now());
    loop {
        let observation = connection.talkback_observation_now().await?;
        if observation.enabled() == enabled && observation.explores_touch == enabled {
            return require_installed(&observation);
        }
        if clock.now() >= deadline {
            let mut state =
                ScreenReaderState::new(observation.enabled() && observation.explores_touch, ScreenReaderKind::TalkBack);
            state.variant = observation.preferred_variant().map(|variant| variant.id);
            state.installed_variants = Some(observation.installed_variants.iter().map(|variant| variant.id).collect());
            return Ok(state);
        }
        clock.sleep_for(Duration::from_millis(200)).await;
    }
}

/// Only feedback reads belong here. A timeout before dispatch can be retried, but replaying a
/// command after its speech or cursor read timed out can act twice.
fn after_dispatch(
    feedback: TrailResult<ScreenReaderCommandProviderPayload>,
) -> TrailResult<ScreenReaderCommandProviderPayload> {
    feedback.map_err(|error| {
        if error.code != TrailErrorCode::Timeout {
            return error;
        }
        let mut unknown = TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The TalkBack command was sent, but its result could not be confirmed.",
        );
        unknown.details = error.details;
        unknown.causes = std::iter::once(error.code).chain(error.causes).collect();
        unknown
    })
}

async fn journal(since: Option<u64>, context: &ToolSessionContext) -> TrailResult<AndroidRunnerScreenReaderEvents> {
    context
        .access
        .with_platform_connection(|connection: Arc<dyn AndroidRunnerScreenReaderConnection>| async move {
            connection.screen_reader_events(since).await
        })
        .await
}

#[async_trait]
impl<P: AndroidToolsPlatform> ScreenReaderToolProvider for AndroidToolsBacking<P> {
    async fn screen_reader_state(&self, context: &ToolSessionContext) -> TrailResult<ScreenReaderState> {
        self.validate(context)?;
        context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                require_installed(&connection.talkback_observation_now().await?)
            })
            .await
    }

    async fn set_screen_reader_enabled(
        &self,
        enabled: bool,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderState> {
        self.validate(context)?;
        let store = self.screen_reader_restore_store.clone();
        let (device_id, clock) = (context.device_id().clone(), self.clock.clone());
        context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                let observation = connection.talkback_observation_now().await?;
                let state = require_installed(&observation)?;
                if observation.enabled() == enabled {
                    return Ok(state);
                }
                if enabled {
                    // The build the device already has (Samsung's on a Samsung); never one to
                    // install.
                    let Some(variant) = observation.preferred_variant() else { return Ok(state) };
                    let current = connection.talkback_settings().await?.without_trail_client_flag();
                    // Recorded before the change: a daemon that dies with TalkBack on restores it on
                    // the next acquisition.
                    store.preserve_if_absent(&current, &device_id)?;
                    connection.prepare_talkback(variant).await?;
                    connection.apply_talkback_settings(&current.enabling_talkback(variant)).await?;
                } else if let Some(original) = store.take(&device_id)? {
                    connection.apply_talkback_settings(&original).await?;
                } else {
                    // TalkBack was on before Trail: turning it off is still what was asked.
                    let settings = connection.talkback_settings().await?.disabling_talkback();
                    connection.apply_talkback_settings(&settings).await?;
                }
                await_talkback(enabled, &*connection, &*clock).await
            })
            .await
    }

    async fn perform_screen_reader_command(
        &self,
        command: Command,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.validate(context)?;
        let before = journal(None, context).await?;
        let clock = self.clock.clone();
        let path = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                let observation = require_talkback_on(&*connection).await?;
                let path = talkback_path(command, keymap(&observation, &*connection).await?)?;
                match path {
                    TalkBackCommandPath::Shortcut(shortcut) => connection.send_talkback_shortcut(shortcut).await?,
                    TalkBackCommandPath::TwoFingerSwipe { from, to } => {
                        connection.talkback_two_finger_swipe(from, to).await?;
                    }
                    TalkBackCommandPath::SystemBack => connection.send_system_back().await?,
                }
                clock.sleep_for(SETTLE).await;
                Ok(path)
            })
            .await?;
        let reported = match path {
            TalkBackCommandPath::Shortcut(_) | TalkBackCommandPath::SystemBack => ScreenReaderCommandPath::Keyboard,
            TalkBackCommandPath::TwoFingerSwipe { .. } => ScreenReaderCommandPath::Gesture,
        };
        let (tools, session) = (self.clone(), context.clone());
        Ok(ScreenReaderCommandDispatch::new(async move {
            let receipt = tools.receipt(reported, &before, speech_wait(command), &session).await;
            let mut payload = after_dispatch(receipt)?;
            if path == TalkBackCommandPath::SystemBack {
                // Back is the system's: it changes the screen, not necessarily the reader's focus or
                // speech, so what the reader did says nothing about whether it worked.
                payload.effect = None;
            }
            Ok(payload)
        }))
    }

    async fn move_screen_reader_cursor(
        &self,
        target: &ScreenReaderCursorTarget,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.validate(context)?;
        let point = match target {
            ScreenReaderCursorTarget::Point(point) => *point,
            ScreenReaderCursorTarget::Element { id } => {
                ScreenReaderCursorMatch::activation_point(id, &self.accessibility_tree(context).await?)?
            }
        };
        let before = journal(None, context).await?;
        let clock = self.clock.clone();
        let moved = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                require_talkback_on(&*connection).await?;
                // A finger on the element is what a person does: TalkBack focuses what is under it
                // (or, on a phone, the Runner puts the accessibility focus there).
                let moved = connection.talkback_move_cursor(point).await?;
                clock.sleep_for(SETTLE).await;
                Ok(moved)
            })
            .await?;
        let path = match moved {
            AndroidTalkBackCursorMove::Finger => ScreenReaderCommandPath::Gesture,
            AndroidTalkBackCursorMove::AccessibilityFocus { focused: true } => {
                ScreenReaderCommandPath::AccessibilityAction
            }
            AndroidTalkBackCursorMove::AccessibilityFocus { focused: false } => {
                return Err(TrailError::new(
                    TrailErrorCode::TargetNotFound,
                    "Nothing the screen reader focuses is at that point.",
                )
                .detail("x", format!("{:?}", point.x))
                .detail("y", format!("{:?}", point.y)));
            }
        };
        let (tools, session) = (self.clone(), context.clone());
        Ok(ScreenReaderCommandDispatch::new(async move {
            after_dispatch(tools.receipt(path, &before, SPEECH_WAIT, &session).await)
        }))
    }

    async fn screen_reader_cursor(&self, context: &ToolSessionContext) -> TrailResult<Option<ScreenReaderCursor>> {
        self.validate(context)?;
        let events = journal(None, context).await?;
        self.cursor_of(&events, context).await
    }

    async fn screen_reader_speech(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechProviderPayload> {
        self.validate(context)?;
        let events = journal(since.map(|mark| mark.value), context).await?;
        Ok(ScreenReaderSpeechProviderPayload {
            utterances: utterances(&events.entries),
            next: ScreenReaderSpeechMark::new(events.next),
        })
    }

    async fn application_announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload> {
        self.validate(context)?;
        let events = journal(since.map(|mark| mark.value), context).await?;
        Ok(ApplicationAnnouncementsProviderPayload {
            announcements: announcements(&events.entries),
            next: ScreenReaderSpeechMark::new(events.next),
        })
    }

    async fn screen_reader_speech_rate(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<ScreenReaderSpeechRate>> {
        self.validate(context)?;
        let rate = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                connection.speech_rate_setting().await
            })
            .await?;
        Ok(Some(speech_rate(rate)))
    }

    async fn set_screen_reader_speech_rate(
        &self,
        value: f64,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechRate> {
        self.validate(context)?;
        let requested = (value * AndroidSpeechRateSetting::NORMAL as f64).round() as i64;
        let rate = context
            .access
            .with_platform_connection(|connection: Arc<dyn AndroidScreenReaderConnection>| async move {
                connection.set_speech_rate_setting(requested).await?;
                connection.speech_rate_setting().await
            })
            .await?;
        Ok(speech_rate(rate))
    }
}

/// The Runner's journal push (`runner.screen-reader.changed`): TalkBack spoke, an app announced, a
/// live region or the reader's focus moved. Ends with the Runner generation. Opened as a Session
/// signal, never as a platform operation: a cancelled or failed open must not retire the Session.
#[async_trait]
impl<P: AndroidToolsPlatform> ScreenReaderSpeechChangeObserving for AndroidToolsBacking<P> {
    async fn screen_reader_speech_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.validate(context)?;
        context.access.observe_screen_reader_speech_changes().await
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    pub fn screen_reader_capability(&self, installed: bool) -> ToolCapabilityAvailability {
        let ready_operations = [
            ScreenReaderOperation::STATE,
            ScreenReaderOperation::ENABLE,
            ScreenReaderOperation::DISABLE,
            ScreenReaderOperation::CURSOR_READ,
            ScreenReaderOperation::CURSOR_MOVE,
            ScreenReaderOperation::SPEECH_READ,
            ScreenReaderOperation::SPEECH_STREAM,
            ScreenReaderOperation::ANNOUNCEMENTS_READ,
            ScreenReaderOperation::SPEECH_RATE_SET,
        ];
        let operation_ids = ready_operations
            .into_iter()
            .map(str::to_owned)
            .chain(Command::ALL.iter().map(|command| ScreenReaderOperation::command(*command)));
        if !installed {
            let diagnostic = SafeDiagnostic::new("talkback_not_installed", TALKBACK_MISSING_MESSAGE, Vec::new());
            return ToolCapabilityAvailability::new(
                ToolCapabilityId::ScreenReader,
                ToolCapabilityStatus::Unavailable,
                operation_ids
                    .map(|id| {
                        ToolOperationAvailability::new(id, ToolCapabilityStatus::Unavailable, Some(diagnostic.clone()))
                    })
                    .collect(),
                Some(diagnostic),
            );
        }
        // Speech is read by mark; the stream is announced as not available.
        let pending = SafeDiagnostic::new(
            "screen_reader_stream_pending",
            "The speech stream is not available yet; read speech by mark.",
            Vec::new(),
        );
        let mut operations: Vec<ToolOperationAvailability> = operation_ids
            .filter(|id| id != ScreenReaderOperation::SPEECH_STREAM)
            .map(|id| ToolOperationAvailability::new(id, ToolCapabilityStatus::Ready, None))
            .collect();
        operations.push(ToolOperationAvailability::new(
            ScreenReaderOperation::SPEECH_STREAM,
            ToolCapabilityStatus::Unavailable,
            Some(pending.clone()),
        ));
        ToolCapabilityAvailability::new(
            ToolCapabilityId::ScreenReader,
            ToolCapabilityStatus::Degraded,
            operations,
            Some(pending),
        )
    }

    async fn cursor_of(
        &self,
        events: &AndroidRunnerScreenReaderEvents,
        context: &ToolSessionContext,
    ) -> TrailResult<Option<ScreenReaderCursor>> {
        let Some(focus) = &events.focus else { return Ok(None) };
        Ok(cursor_in(focus, &self.accessibility_tree(context).await?))
    }

    /// What the command produced: the speech since `before` and the cursor after it, and whether
    /// either changed (a shortcut or gesture TalkBack never received changes neither).
    ///
    /// The receipt is the first piece of feedback the command caused, whole: TalkBack sends its
    /// phrases (name, then role) one after the other with one group id, each when the last ended.
    /// Done when its last phrase ended (completed or cut) and no phrase of the same group followed
    /// within the hand-over beat. Its hint is another piece, left to `read speech`. `silence` when
    /// nothing was said at all (longer for a command that opens a screen: TalkBack speaks the new
    /// screen after its transition).
    async fn receipt(
        &self,
        path: ScreenReaderCommandPath,
        before: &AndroidRunnerScreenReaderEvents,
        silence: Duration,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandProviderPayload> {
        let started = self.clock.now();
        let since = |instant: u64| Duration::from_nanos(self.clock.now().saturating_sub(instant));
        let mut events = journal(Some(before.next), context).await?;
        // The last ended phrase and when it was seen to have ended.
        let mut ended: Option<(u64, u64)> = None;
        while since(started) < RECEIPT_LIMIT {
            let spoken = spoken_utterances(&events.entries);
            if spoken.is_empty() {
                if since(started) >= silence {
                    break;
                }
            } else {
                match feedback(&spoken) {
                    TalkBackFeedback::FollowedByAnotherGroup => break,
                    TalkBackFeedback::Ended(mark) => {
                        let (_, at) =
                            *ended.insert(ended.filter(|(last, _)| *last == mark).unwrap_or((mark, self.clock.now())));
                        if since(at) >= HAND_OVER {
                            break;
                        }
                    }
                    TalkBackFeedback::Speaking => ended = None,
                }
            }
            self.clock.sleep_for(Duration::from_millis(60)).await;
            events = journal(Some(before.next), context).await?;
        }
        let utterances = utterances(&events.entries);
        let cursor = self.cursor_of(&events, context).await?;
        let screen_changed =
            events.entries.iter().any(|entry| entry.kind == ApplicationAnnouncementKind::ScreenChanged.as_str());
        let effect = effect(
            before.focus.as_ref(),
            events.focus.as_ref().filter(|_| cursor.is_some()),
            screen_changed,
            &utterances,
        );
        Ok(ScreenReaderCommandProviderPayload { path, cursor, utterances, effect: Some(effect) })
    }
}

#[cfg(test)]
#[path = "../tests/screen_reader_provider.rs"]
mod tests;
