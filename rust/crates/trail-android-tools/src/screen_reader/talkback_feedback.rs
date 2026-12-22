//! What TalkBack's journal says about a command: its speech, its focus and their effect.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use trail_android_runner::{AndroidRunnerScreenReaderEntry, AndroidRunnerScreenReaderFocus};
use trail_runtime::NormalizedRect;
use trail_tools::{
    AccessibilityTreePayload, ApplicationAnnouncement, ApplicationAnnouncementKind, ApplicationAnnouncementPriority,
    ScreenReaderCommandEffect, ScreenReaderCursor, ScreenReaderSpeechMark, ScreenReaderUtterance,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TalkBackFeedback {
    Speaking,
    Ended(u64),
    FollowedByAnotherGroup,
}

/// An earlier hint may enter the journal after the command starts and be cut off by the new
/// feedback. A cut group does not complete the receipt while its replacement is playing.
pub fn feedback(spoken: &[&AndroidRunnerScreenReaderEntry]) -> TalkBackFeedback {
    let mut remaining = spoken;
    while let Some(first) = remaining.first() {
        let count = remaining
            .iter()
            .take_while(|entry| entry.mark == first.mark || (first.group.is_some() && entry.group == first.group))
            .count();
        let (phrases, rest) = remaining.split_at(count);
        let Some(last) = phrases.last() else { return TalkBackFeedback::Speaking };
        if phrases.iter().any(|phrase| phrase.interrupted.is_none()) {
            return TalkBackFeedback::Speaking;
        }
        if rest.is_empty() {
            return TalkBackFeedback::Ended(last.mark);
        }
        if last.interrupted == Some(false) {
            return TalkBackFeedback::FollowedByAnotherGroup;
        }
        remaining = rest;
    }
    TalkBackFeedback::Speaking
}

/// The focus moved when the Runner reports another focused element: other bounds, view id or app.
/// Text is left out: an element whose text changes (a toggled checkbox) is the same one.
pub fn effect(
    focus_before: Option<&AndroidRunnerScreenReaderFocus>,
    focus_after: Option<&AndroidRunnerScreenReaderFocus>,
    screen_changed: bool,
    utterances: &[ScreenReaderUtterance],
) -> ScreenReaderCommandEffect {
    fn place(focus: Option<&AndroidRunnerScreenReaderFocus>) -> Option<([i64; 4], &Option<String>, &Option<String>)> {
        focus.map(|focus| ([focus.left, focus.top, focus.right, focus.bottom], &focus.view_id, &focus.package_name))
    }
    let after = place(focus_after);
    ScreenReaderCommandEffect::observed(
        after.is_some() && after != place(focus_before),
        screen_changed,
        !utterances.is_empty(),
    )
}

/// The focused element, matched to the accessibility tree by its bounds so its id is the tree's
/// own. Without a match the id is left out; Trail never guesses by text.
pub fn cursor(focus: &AndroidRunnerScreenReaderFocus, tree: &AccessibilityTreePayload) -> Option<ScreenReaderCursor> {
    // The journal can outlive the window that reported focus. A dialog may belong to a different
    // package than the foreground app, so check the visible owners too.
    if let (Some(owner), Some(application)) = (&focus.package_name, &tree.application_id)
        && owner != application
        && !tree.nodes.iter().any(|node| node.application_id.as_ref() == Some(owner))
    {
        return None;
    }
    let scale = if tree.geometry.scale > 0.0 { tree.geometry.scale } else { 1.0 };
    let points = |value: i64| value as f64 / scale;
    let (x, y) = (points(focus.left), points(focus.top));
    let (width, height) = (points(focus.right - focus.left), points(focus.bottom - focus.top));
    let node = tree.nodes.iter().rev().find(|node| {
        let same_owner = match (&focus.package_name, &node.application_id) {
            (Some(owner), Some(package)) => owner == package,
            _ => true,
        };
        same_owner
            && node.frame_in_screen_points.as_ref().is_some_and(|frame| {
                (frame.x - x).abs() <= 1.0
                    && (frame.y - y).abs() <= 1.0
                    && (frame.width - width).abs() <= 1.0
                    && (frame.height - height).abs() <= 1.0
            })
    });
    let viewport = &tree.geometry.viewport_in_screen_points;
    let frame = (viewport.width > 0.0 && viewport.height > 0.0)
        .then(|| {
            let unit = |value: f64| value.clamp(0.0, 1.0);
            let left = unit((x - viewport.x) / viewport.width);
            let top = unit((y - viewport.y) / viewport.height);
            // A frame that cannot be normalized is left out.
            NormalizedRect::new(
                left,
                top,
                unit(width / viewport.width).min(1.0 - left),
                unit(height / viewport.height).min(1.0 - top),
            )
            .ok()
        })
        .flatten();
    Some(ScreenReaderCursor {
        element_id: node.map(|node| format!("e{}", node.index)),
        frame,
        label: focus.text.clone().or_else(|| node.and_then(|node| node.label.clone())),
        application_id: focus.package_name.clone(),
        rotor: None,
    })
}

/// TalkBack sends pauses as empty phrases; they are not speech.
pub fn spoken_utterances(entries: &[AndroidRunnerScreenReaderEntry]) -> Vec<&AndroidRunnerScreenReaderEntry> {
    let is_space = |c: char| c == '\t' || (c.is_whitespace() && !c.is_control());
    entries.iter().filter(|entry| entry.kind == "utterance" && !entry.text.chars().all(is_space)).collect()
}

fn time(milliseconds: i64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(u64::try_from(milliseconds).unwrap_or(0))
}

/// TalkBack can queue a request before the device voice begins playback, or drop it while queued.
pub fn utterances(entries: &[AndroidRunnerScreenReaderEntry]) -> Vec<ScreenReaderUtterance> {
    spoken_utterances(entries)
        .into_iter()
        .map(|entry| {
            let mark = ScreenReaderSpeechMark::new(entry.mark);
            let mut utterance = ScreenReaderUtterance::new(entry.text.clone(), time(entry.time_ms), mark);
            utterance.group = entry.group.clone();
            utterance.interrupted = entry.interrupted;
            utterance.started_at = entry.start_time_ms.map(time);
            utterance.ended_at = entry.end_time_ms.map(time);
            utterance
        })
        .collect()
}

pub fn announcements(entries: &[AndroidRunnerScreenReaderEntry]) -> Vec<ApplicationAnnouncement> {
    entries
        .iter()
        .filter_map(|entry| {
            Some(ApplicationAnnouncement {
                text: entry.text.clone(),
                kind: ApplicationAnnouncementKind::from_raw(&entry.kind)?,
                priority: entry.priority.as_deref().and_then(ApplicationAnnouncementPriority::from_raw),
                application_id: entry.package_name.clone(),
                timestamp: time(entry.time_ms),
                mark: ScreenReaderSpeechMark::new(entry.mark),
            })
        })
        .collect()
}
