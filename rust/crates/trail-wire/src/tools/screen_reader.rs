//! The screen reader: state, commands, the cursor, speech and announcements.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::NormalizedPoint;
use trail_tools::{
    ApplicationAnnouncement, ApplicationAnnouncementKind, ApplicationAnnouncementPriority,
    ApplicationAnnouncementsResult, ScreenReaderCommand, ScreenReaderCommandEffect,
    ScreenReaderCommandPath, ScreenReaderCommandResult, ScreenReaderCursor,
    ScreenReaderCursorResult, ScreenReaderCursorTarget, ScreenReaderSpeechRate,
    ScreenReaderSpeechRateScale, ScreenReaderSpeechResult, ScreenReaderStateResult,
    ScreenReaderUtterance, ScreenReaderUtteranceOrigin,
};

use crate::core::{exact_int, metadata, screen_reader_state, wire_date};

same_names!(pub fn screen_reader_command(api::ScreenReaderCommand) -> ScreenReaderCommand {
    Next, Previous, First, Last, Activate, LongPress, RotorNext, RotorPrevious, RotorDown,
    RotorUp, ScrollUp, ScrollDown, ScrollLeft, ScrollRight, Escape, MagicTap,
});
same_names!(fn command_wire(ScreenReaderCommand) -> api::ScreenReaderCommand {
    Next, Previous, First, Last, Activate, LongPress, RotorNext, RotorPrevious, RotorDown,
    RotorUp, ScrollUp, ScrollDown, ScrollLeft, ScrollRight, Escape, MagicTap,
});
same_names!(fn command_path(ScreenReaderCommandPath) -> api::ScreenReaderCommandPath {
    ReaderCommand, Keyboard, Gesture, AccessibilityAction,
});
same_names!(fn command_effect(ScreenReaderCommandEffect) -> api::ScreenReaderCommandEffect {
    FocusMoved, ScreenChanged, Spoke, None,
});
same_names!(fn rate_scale(ScreenReaderSpeechRateScale) -> api::ScreenReaderSpeechRateScale {
    Percent, Multiplier,
});
same_names!(fn utterance_origin(ScreenReaderUtteranceOrigin) -> api::ScreenReaderUtteranceOrigin {
    Element, Announcement, System,
});
same_names!(fn announcement_kind(ApplicationAnnouncementKind) -> api::ApplicationAnnouncementKind {
    Announcement, ScreenChanged, LayoutChanged, LiveRegion, PaneTitle,
});
same_names!(fn announcement_priority(ApplicationAnnouncementPriority) -> api::ApplicationAnnouncementPriority {
    Polite, Assertive,
});

/// A speech mark as the contract's signed integer, saturating.
fn mark(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

pub fn screen_reader_state_response(
    source: &ScreenReaderStateResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenReaderStateResponse> {
    Ok(api::ScreenReaderStateResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        state: screen_reader_state(&source.state),
        speech_rate: source.speech_rate.as_ref().map(screen_reader_speech_rate),
        caption_panel: source.caption_panel,
        metadata: metadata(correlation_id, version),
    })
}

pub fn screen_reader_speech_rate(source: &ScreenReaderSpeechRate) -> api::ScreenReaderSpeechRate {
    api::ScreenReaderSpeechRate {
        value: source.value,
        scale: rate_scale(source.scale),
        minimum: source.minimum,
        maximum: source.maximum,
        step: source.step,
        default_value: source.default_value,
    }
}

pub fn screen_reader_cursor_target(
    source: &api::ScreenReaderCursorTarget,
) -> TrailResult<ScreenReaderCursorTarget> {
    match (&source.element_id, &source.point) {
        (Some(id), None) => Ok(ScreenReaderCursorTarget::Element { id: id.clone() }),
        (None, Some(point)) => Ok(ScreenReaderCursorTarget::Point(NormalizedPoint::new(
            point.x, point.y,
        )?)),
        _ => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "`moveTo` takes exactly one of `elementId` or `point`.",
        )
        .detail("field", "moveTo")),
    }
}

pub fn screen_reader_command_response(
    source: &ScreenReaderCommandResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenReaderCommandResponse> {
    Ok(api::ScreenReaderCommandResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        command: source.command.map(command_wire),
        path: command_path(source.path),
        cursor: source.cursor.as_ref().map(screen_reader_cursor),
        utterances: source.utterances.iter().map(screen_reader_utterance).collect(),
        effect: source.effect.map(command_effect),
        elapsed_ms: source.elapsed_milliseconds,
        metadata: metadata(correlation_id, version),
    })
}

/// The answer to reading the reader's cursor.
pub fn screen_reader_cursor_read(
    source: &ScreenReaderCursorResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenReaderReadResponse> {
    Ok(api::ScreenReaderReadResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        read: api::ScreenReaderReadKind::Cursor,
        cursor: source.cursor.as_ref().map(screen_reader_cursor),
        utterances: None,
        announcements: None,
        next: None,
        metadata: metadata(correlation_id, version),
    })
}

/// The answer to reading what the reader spoke.
pub fn screen_reader_speech_read(
    source: &ScreenReaderSpeechResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenReaderReadResponse> {
    Ok(api::ScreenReaderReadResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        read: api::ScreenReaderReadKind::Speech,
        cursor: None,
        utterances: Some(source.utterances.iter().map(screen_reader_utterance).collect()),
        announcements: None,
        next: Some(mark(source.next.value)),
        metadata: metadata(correlation_id, version),
    })
}

/// The answer to reading what the application announced.
pub fn screen_reader_announcements_read(
    source: &ApplicationAnnouncementsResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::ScreenReaderReadResponse> {
    Ok(api::ScreenReaderReadResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        read: api::ScreenReaderReadKind::Announcements,
        cursor: None,
        utterances: None,
        announcements: Some(
            source
                .announcements
                .iter()
                .map(application_announcement)
                .collect(),
        ),
        next: Some(mark(source.next.value)),
        metadata: metadata(correlation_id, version),
    })
}

pub fn screen_reader_cursor(source: &ScreenReaderCursor) -> api::ScreenReaderCursor {
    api::ScreenReaderCursor {
        element_id: source.element_id.clone(),
        frame: source.frame.as_ref().map(|frame| api::NormalizedRect {
            x: frame.x,
            y: frame.y,
            width: frame.width,
            height: frame.height,
        }),
        label: source.label.clone(),
        application_id: source.application_id.clone(),
        rotor: source.rotor.clone(),
    }
}

pub fn screen_reader_utterance(source: &ScreenReaderUtterance) -> api::ScreenReaderUtterance {
    api::ScreenReaderUtterance {
        text: source.text.clone(),
        timestamp: wire_date(source.timestamp.into()),
        mark: mark(source.mark.value),
        group: source.group.clone(),
        interrupted: source.interrupted,
        origin: source.origin.map(utterance_origin),
        started_at: source.started_at.map(|date| wire_date(date.into())),
        ended_at: source.ended_at.map(|date| wire_date(date.into())),
    }
}

pub fn application_announcement(
    source: &ApplicationAnnouncement,
) -> api::ApplicationAnnouncement {
    api::ApplicationAnnouncement {
        text: source.text.clone(),
        kind: announcement_kind(source.kind),
        priority: source.priority.map(announcement_priority),
        application_id: source.application_id.clone(),
        timestamp: wire_date(source.timestamp.into()),
        mark: mark(source.mark.value),
    }
}
