//! The screen reader steps. They take the controller, the senders and the reader, not the Session,
//! so they are tested with fakes.

use std::borrow::Cow;
use std::future::Future;
use std::sync::Arc;
use std::time::Duration;

use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceRestoreKey, PhysicalDeviceDiagnostic};
use trail_ios_device_accessibility::{IosDeviceVoiceOverSpeechFailure, IosDeviceVoiceOverSpeechFailureReason};
use trail_ios_device_contracts::{IosDeviceFailureContainment, IosDeviceInputFailure, IosDeviceVoiceOverRestore};
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_ios_shared::{VoiceOverAnnouncement, VoiceOverCursor};
use trail_logging::{LogSafe, LogValue};
use trail_runtime::{
    ConfirmableEffect, ConfirmationRequest, ScreenReaderExpectation, ScreenReaderExpectationExt, ScreenReaderKind,
    ScreenReaderState, ScreenRect, SessionComponentFailure,
};
use trail_tools::{
    AccessibilityTreePayload, ApplicationAnnouncementsProviderPayload, NormalizedRect, ScreenReaderCommand,
    ScreenReaderCommandEffect, ScreenReaderCommandPath, ScreenReaderCommandProviderPayload, ScreenReaderCursor,
    ScreenReaderCursorMatch, ScreenReaderCursorTarget, ScreenReaderOperation, ScreenReaderSpeechMark,
    ScreenReaderSpeechProviderPayload, ToolCapabilityId,
};

use super::{
    IosDeviceKeyChordSending, IosDeviceMultiTouchSending, IosDeviceScreenReaderError, IosDeviceScreenReaderReading,
    IosDeviceScreenReaderSent, IosDeviceScreenReaderTiming, IosDeviceScreenReaderWatch, IosDeviceTouchPause,
    IosDeviceVoiceOverControlling, IosDeviceVoiceOverGestures, IosDeviceVoiceOverKeys, IosDeviceVoiceOverSpeechReading,
    utterances,
};
use crate::change_guard::{IosDeviceChangeGuarding, restore_value};
use crate::tool_provider::{IosDeviceToolsProvider, SCREEN_READER_LOG};

impl IosDeviceToolsProvider {
    pub(crate) async fn read_screen_reader_state(
        controller: &dyn IosDeviceVoiceOverControlling,
    ) -> Result<ScreenReaderState, IosDeviceCallError> {
        Ok(ScreenReaderState::new(controller.is_enabled().await?, ScreenReaderKind::VoiceOver))
    }

    pub(crate) async fn switch_screen_reader(
        enabled: bool,
        controller: &dyn IosDeviceVoiceOverControlling,
        change_guard: &dyn IosDeviceChangeGuarding,
    ) -> Result<ScreenReaderState, IosDeviceCallError> {
        // The original is read first: a device that refuses to say what it has is not changed
        // (nothing could put it back).
        let original = controller.is_enabled().await?;
        if original == enabled {
            return Ok(ScreenReaderState::new(original, ScreenReaderKind::VoiceOver));
        }
        change_guard.confirm(&ConfirmationRequest::new(
            ConfirmableEffect::SCREEN_READER_TOGGLE,
            if enabled {
                "Turns VoiceOver on for this iPhone until the Session ends; Trail then puts it back."
            } else {
                "Turns VoiceOver off for this iPhone until the Session ends; Trail then puts it back."
            },
        ))?;
        // Before the change; the ledger keeps the first original of the Session, so a second toggle
        // never overwrites what the person had.
        change_guard.record_restore(
            DeviceRestoreKey::SCREEN_READER_VOICE_OVER,
            restore_value(&IosDeviceVoiceOverRestore { enabled: original })?,
        )?;
        controller.set_enabled(enabled).await?;
        Ok(ScreenReaderState::new(controller.is_enabled().await?, ScreenReaderKind::VoiceOver))
    }

    /// Sends the command; the returned value waits for what VoiceOver says after it.
    pub(crate) async fn send_screen_reader_command(
        command: ScreenReaderCommand,
        controller: &dyn IosDeviceVoiceOverControlling,
        key_sender: &dyn IosDeviceKeyChordSending,
        reader: Arc<dyn IosDeviceVoiceOverSpeechReading>,
        timing: IosDeviceScreenReaderTiming,
    ) -> Result<IosDeviceScreenReaderSent, IosDeviceScreenReaderError> {
        require_voice_over_on(controller).await?;
        let chord = IosDeviceVoiceOverKeys::chord(command);
        SCREEN_READER_LOG.debug(
            "physical device voiceover key chord",
            &[("command", LogValue::private(command.as_str())), ("usages", LogValue::public(KeyUsages(&chord)))],
        );
        // Pressing an item or escaping can bring up another screen, which VoiceOver then reads.
        let wait = if matches!(command, ScreenReaderCommand::Activate | ScreenReaderCommand::Escape) {
            timing.navigating_wait
        } else {
            timing.wait
        };
        send(ScreenReaderCommandPath::Keyboard, wait, timing.quiet, reader, key_sender.send_key_chord(&chord)).await
    }

    /// Puts a finger on the point; the returned value waits for what VoiceOver says after it.
    pub(crate) async fn send_screen_reader_cursor_move(
        target: &ScreenReaderCursorTarget,
        controller: &dyn IosDeviceVoiceOverControlling,
        touch_sender: Arc<dyn IosDeviceMultiTouchSending>,
        voice_over_reads_host_touch: bool,
        reader: Arc<dyn IosDeviceVoiceOverSpeechReading>,
        timing: IosDeviceScreenReaderTiming,
        pause: IosDeviceTouchPause,
    ) -> Result<IosDeviceScreenReaderSent, IosDeviceScreenReaderError> {
        // The caller resolves an element target to its point.
        let ScreenReaderCursorTarget::Point(point) = target else {
            return Err(Self::screen_reader_unsupported(ScreenReaderOperation::CURSOR_MOVE).into());
        };
        // Before any device read: on iOS 26 a touch from the host never reaches VoiceOver.
        if !voice_over_reads_host_touch {
            return Err(Self::point_move_unsupported_on_ios_26().into());
        }
        require_voice_over_on(controller).await?;
        let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(*point);
        send(
            ScreenReaderCommandPath::Gesture,
            timing.wait,
            timing.quiet,
            reader,
            IosDeviceVoiceOverGestures::perform(&frames, touch_sender, &pause),
        )
        .await
    }

    /// The last cursor VoiceOver focused, `None` with VoiceOver off or before one was seen since the
    /// reader opened.
    pub(crate) async fn read_screen_reader_cursor(
        controller: &dyn IosDeviceVoiceOverControlling,
        reader: &dyn IosDeviceVoiceOverSpeechReading,
    ) -> Result<Option<VoiceOverCursor>, IosDeviceCallError> {
        if !controller.is_enabled().await? {
            return Ok(None);
        }
        start_for_read(reader, ScreenReaderOperation::CURSOR_READ).await?;
        Ok(reader.cursor())
    }

    pub(crate) async fn read_screen_reader_speech(
        mark: Option<ScreenReaderSpeechMark>,
        controller: &dyn IosDeviceVoiceOverControlling,
        reader: &dyn IosDeviceVoiceOverSpeechReading,
    ) -> Result<ScreenReaderSpeechProviderPayload, IosDeviceCallError> {
        if !controller.is_enabled().await? {
            // Nothing is said with VoiceOver off; no stream is opened to say so.
            return Ok(ScreenReaderSpeechProviderPayload {
                utterances: Vec::new(),
                next: mark.unwrap_or_else(|| ScreenReaderSpeechMark::new(0)),
            });
        }
        start_for_read(reader, ScreenReaderOperation::SPEECH_READ).await?;
        let (phrases, next) = reader.speech(mark.map(|mark| mark.value)).await;
        Ok(ScreenReaderSpeechProviderPayload {
            utterances: utterances(&phrases),
            next: ScreenReaderSpeechMark::new(next),
        })
    }

    pub(crate) async fn read_application_announcements(
        mark: Option<ScreenReaderSpeechMark>,
        controller: &dyn IosDeviceVoiceOverControlling,
        reader: &dyn IosDeviceVoiceOverSpeechReading,
    ) -> Result<ApplicationAnnouncementsProviderPayload, IosDeviceCallError> {
        if !controller.is_enabled().await? {
            // Nothing is announced with VoiceOver off; no stream is opened to say so.
            return Ok(ApplicationAnnouncementsProviderPayload {
                announcements: Vec::new(),
                next: mark.unwrap_or_else(|| ScreenReaderSpeechMark::new(0)),
            });
        }
        start_for_read(reader, ScreenReaderOperation::ANNOUNCEMENTS_READ).await?;
        let (items, next) = reader.announcements(mark.map(|mark| mark.value));
        Ok(ApplicationAnnouncementsProviderPayload {
            announcements: items.iter().map(VoiceOverAnnouncement::application_announcement).collect(),
            next: ScreenReaderSpeechMark::new(next),
        })
    }

    /// The signal that VoiceOver said something new or moved its cursor, from the reader's stream.
    pub(crate) async fn speech_change_signals(
        controller: &dyn IosDeviceVoiceOverControlling,
        reader: &dyn IosDeviceVoiceOverSpeechReading,
    ) -> Result<EventStream<()>, IosDeviceCallError> {
        if !controller.is_enabled().await? {
            return Err(
                TrailError::new(TrailErrorCode::CapabilityUnavailable, "VoiceOver is off: nothing to follow.").into()
            );
        }
        start_for_read(reader, ScreenReaderOperation::SPEECH_READ).await?;
        Ok(reader.changes())
    }

    /// A rotor change is spoken by VoiceOver straight to its synthesizer, without the text in its
    /// log, and the log's cursor has no rotor: the phone shows nothing of it, so such a command
    /// claims no effect rather than "nothing happened".
    pub(crate) fn changes_only_the_rotor(command: ScreenReaderCommand) -> bool {
        matches!(command, ScreenReaderCommand::RotorNext | ScreenReaderCommand::RotorPrevious)
    }

    /// The command's receipt, without the accessibility tree: the cursor keeps the label and bundle
    /// id VoiceOver logged, its frame normalized by the screen viewport read with the input (none
    /// when that was unknown or the frame is not normalizable: the receipt never fails), and no
    /// element id.
    pub(crate) fn screen_reader_payload(
        reading: IosDeviceScreenReaderReading,
        effect_known: bool,
    ) -> ScreenReaderCommandProviderPayload {
        let cursor = reading.cursor_after.as_ref().map(|cursor| ScreenReaderCursor {
            frame: normalized_frame(cursor, reading.viewport.as_ref()),
            label: cursor.label.clone(),
            application_id: cursor.bundle_id.clone(),
            ..ScreenReaderCursor::default()
        });
        // Without the cursor before the command the move is unknown: no effect claimed. Raw frames
        // are compared: no tree is needed to tell that the cursor moved.
        let spoke = !reading.utterances.is_empty();
        let effect = reading.cursor_before.as_ref().filter(|_| effect_known || spoke).map(|before| {
            let focus_moved = reading.cursor_after.as_ref().is_some_and(|after| after.frame != before.frame);
            ScreenReaderCommandEffect::observed(focus_moved, false, spoke)
        });
        ScreenReaderCommandProviderPayload { path: reading.path, cursor, utterances: reading.utterances, effect }
    }

    /// The log's cursor matched against the tree by geometry.
    pub(crate) fn cursor_in_tree(cursor: VoiceOverCursor, tree: &AccessibilityTreePayload) -> ScreenReaderCursor {
        let rect = match screen_rect(&cursor) {
            Ok(rect) => rect,
            Err(error) => {
                log_unnormalizable(&cursor, &error);
                return ScreenReaderCursor {
                    label: cursor.label,
                    application_id: cursor.bundle_id,
                    ..ScreenReaderCursor::default()
                };
            }
        };
        let logged = cursor.clone();
        ScreenReaderCursorMatch::cursor(&rect, cursor.label, cursor.bundle_id, None, tree, |error| {
            log_unnormalizable(&logged, error);
        })
    }

    /// Opens the reader's failure for a read as a `capability_unavailable` that names the reason.
    pub(crate) fn reader_unavailable(failure: &IosDeviceVoiceOverSpeechFailure, operation: &str) -> TrailError {
        let reason: &'static str = match failure.reason {
            IosDeviceVoiceOverSpeechFailureReason::VotNotRunning => "voiceover_not_running",
            IosDeviceVoiceOverSpeechFailureReason::StreamFailed(_) => "voiceover_log_stream_failed",
            IosDeviceVoiceOverSpeechFailureReason::FormatUnknown => "voiceover_log_format_unknown",
        };
        SCREEN_READER_LOG.debug(
            "VoiceOver speech reader cannot read the device",
            &[
                ("operation", LogValue::private(operation)),
                ("reason", LogValue::public(reason)),
                ("failure", LogValue::private(failure.to_string())),
            ],
        );
        TrailError::new(TrailErrorCode::CapabilityUnavailable, failure.to_string())
            .retryable(failure.reason != IosDeviceVoiceOverSpeechFailureReason::FormatUnknown)
            .detail("reason", reason)
            .detail("capability", ToolCapabilityId::ScreenReader.as_str())
            .detail("operation", operation)
    }

    pub(crate) fn map_input_failure(
        failure: &IosDeviceInputFailure,
        operation: &str,
        device_id: &DeviceId,
    ) -> TrailError {
        SCREEN_READER_LOG.debug(
            "screen reader HID gesture failed",
            &[
                ("device", LogValue::id(device_id.as_str())),
                ("operation", LogValue::private(operation)),
                ("failure", LogValue::private(failure.message())),
            ],
        );
        let told = |code, message: &str| {
            TrailError::new(code, message)
                .detail("deviceId", device_id.as_str())
                .detail("capability", ToolCapabilityId::ScreenReader.as_str())
                .detail("operation", operation)
        };
        match failure {
            IosDeviceInputFailure::TunnelLost(_) => {
                told(TrailErrorCode::DeviceNotReady, "The connection to the physical device was lost.")
                    .retryable(true)
                    .detail("reason", PhysicalDeviceDiagnostic::DeviceDisconnected.as_str())
            }
            IosDeviceInputFailure::Timeout(_) => told(
                TrailErrorCode::ActionOutcomeUnknown,
                "The screen reader gesture may have reached the device, but its acknowledgement was not received.",
            )
            .retryable(false)
            .generation_intact(),
            IosDeviceInputFailure::Unavailable(_) => told(
                TrailErrorCode::CapabilityUnavailable,
                "The physical device's input link failed; the device itself is still connected. Retry.",
            )
            .retryable(true)
            .detail("reason", IosDeviceFailureContainment::SERVICE_LINK_LOST_REASON)
            .generation_intact(),
            IosDeviceInputFailure::Rejected(message) => {
                told(TrailErrorCode::InvalidArgument, message).generation_intact()
            }
            IosDeviceInputFailure::Other(message) => told(TrailErrorCode::CapabilityUnavailable, message)
                .retryable(true)
                .detail("reason", IosDeviceFailureContainment::DEVICE_REFUSED_REASON)
                .generation_intact(),
        }
    }

    pub(crate) fn point_move_unsupported_on_ios_26() -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "iOS 26 does not let the host focus a point with VoiceOver on: Trail's touches reach the app, not \
             VoiceOver. Move the cursor with screen-reader do next/previous (or first/last).",
        )
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", ToolCapabilityId::ScreenReader.as_str())
        .detail("operation", ScreenReaderOperation::CURSOR_MOVE)
    }

    pub(crate) fn screen_reader_unsupported(operation: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "A physical iPhone offers no channel for this screen reader operation.",
        )
        .detail("reason", PhysicalDeviceDiagnostic::PhysicalUnsupported.as_str())
        .detail("capability", ToolCapabilityId::ScreenReader.as_str())
        .detail("operation", operation)
    }
}

/// A chord's HID usages, which are Trail's own numbers.
struct KeyUsages<'a>(&'a [u16]);

impl LogSafe for KeyUsages<'_> {
    fn log_text(&self) -> Cow<'static, str> {
        Cow::Owned(format!("{:?}", self.0))
    }
}

async fn require_voice_over_on(controller: &dyn IosDeviceVoiceOverControlling) -> Result<(), IosDeviceCallError> {
    let enabled = controller.is_enabled().await?;
    ScreenReaderExpectation::On.check(Some(&ScreenReaderState::new(enabled, ScreenReaderKind::VoiceOver)))?;
    Ok(())
}

/// Opens the reader, sends the input and keeps what the wait needs. The reader is opened BEFORE the
/// input, so the first command is heard; a reader that cannot open never blocks the input: the
/// receipt is then empty and its effect unknown.
async fn send(
    path: ScreenReaderCommandPath,
    wait: Duration,
    quiet: Duration,
    reader: Arc<dyn IosDeviceVoiceOverSpeechReading>,
    input: impl Future<Output = Result<(), IosDeviceScreenReaderError>>,
) -> Result<IosDeviceScreenReaderSent, IosDeviceScreenReaderError> {
    if let Err(error) = reader.start().await {
        SCREEN_READER_LOG.debug(
            "VoiceOver speech reader unavailable; the input is sent without a receipt",
            &[("path", LogValue::private(path.as_str())), ("error", LogValue::error(&error))],
        );
        input.await?;
        return Ok(IosDeviceScreenReaderSent { path, wait, quiet, reader: None });
    }
    let (_, since) = reader.speech(None).await;
    let cursor_before = reader.cursor();
    // Subscribed before the input: a signal it causes is never missed.
    let signals = reader.changes();
    input.await?;
    Ok(IosDeviceScreenReaderSent {
        path,
        wait,
        quiet,
        reader: Some(IosDeviceScreenReaderWatch { reader, since, cursor_before, signals }),
    })
}

/// Opens the reader for a read; its failure is a `capability_unavailable` that names the reason.
async fn start_for_read(reader: &dyn IosDeviceVoiceOverSpeechReading, operation: &str) -> TrailResult<()> {
    reader.start().await.map_err(|failure| IosDeviceToolsProvider::reader_unavailable(&failure, operation))
}

fn screen_rect(cursor: &VoiceOverCursor) -> TrailResult<ScreenRect> {
    ScreenRect::new(cursor.frame.x, cursor.frame.y, cursor.frame.width, cursor.frame.height)
}

fn log_unnormalizable(cursor: &VoiceOverCursor, error: &TrailError) {
    SCREEN_READER_LOG.debug(
        "VoiceOver cursor frame not normalizable",
        &[("rect", LogValue::private(format!("{:?}", cursor.frame))), ("error", LogValue::error(error))],
    );
}

fn normalized_frame(cursor: &VoiceOverCursor, viewport: Option<&ScreenRect>) -> Option<NormalizedRect> {
    let viewport = viewport?;
    match screen_rect(cursor).and_then(|rect| ScreenReaderCursorMatch::normalized_frame(&rect, viewport)) {
        Ok(frame) => frame,
        Err(error) => {
            log_unnormalizable(cursor, &error);
            None
        }
    }
}
