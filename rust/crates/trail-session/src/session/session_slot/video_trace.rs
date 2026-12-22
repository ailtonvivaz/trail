//! What the videos recording a device keep of its input: every action dispatched through the
//! Session lands on their timelines, whoever sent it, and a live pointer becomes one touch with
//! its whole path when it ends.

use trail_runtime::{
    ElementInputAction, InputAction, InteractivePointerEvent, InteractivePointerPhase, PerformedTouch,
    PhysicalInputAction, ScreenTouchGesture, ScreenTouchKind, ScreenVideoAction, ScreenVideoDriver, ScreenVideoEvent,
    ScreenVideoEventKind, ScreenVideoPoint, SessionClientKind,
};

use super::{LeaseIdentity, SessionSlot, SlotState};

/// Keeps a long drag's trace bounded: once full, every other point goes (`thinned`), so the whole
/// path stays at a coarser resolution instead of its end freezing in place.
pub(super) const MAXIMUM_POINTER_TRACE_POINTS: usize = 512;
/// Gestures whose end never came (a client that went away mid-touch) cannot pile up: past this
/// many open traces, the oldest is dropped.
const MAXIMUM_OPEN_POINTER_TRACES: usize = 8;

/// One platform dispatch and the fingers it put on the screen, for the video.
#[derive(Debug, Clone)]
pub(crate) struct PerformedDispatch {
    pub(crate) started_at: u64,
    pub(crate) touches: Vec<PerformedTouch>,
}

/// A pointer gesture in progress, until it ends on a video's timeline.
#[derive(Debug, Clone)]
pub(super) struct PointerTrace {
    started_at: u64,
    driver: ScreenVideoDriver,
    points: Vec<ScreenVideoPoint>,
}

/// Every other point of a trace, keeping the first (where the finger went down) and the last;
/// each keeps its time, so the path still plays at its pace.
pub(super) fn thinned(points: &[ScreenVideoPoint]) -> Vec<ScreenVideoPoint> {
    if points.len() <= 2 {
        return points.to_vec();
    }
    let mut kept: Vec<ScreenVideoPoint> = points.iter().step_by(2).copied().collect();
    if let Some(last) = points.last()
        && kept.last() != Some(last)
    {
        kept.push(*last);
    }
    kept
}

/// The name a performed touch has on a video, as the mirror draws it.
fn touch_kind_name(kind: ScreenTouchKind) -> &'static str {
    match kind {
        ScreenTouchKind::Tap => "tap",
        ScreenTouchKind::DoubleTap => "doubleTap",
        ScreenTouchKind::LongPress => "longPress",
        ScreenTouchKind::Swipe => "swipe",
        ScreenTouchKind::Drag => "drag",
    }
}

/// Who is behind a lease: a person through the desktop, or an agent (CLI, MCP, scripts).
fn driver(state: &SlotState, lease: &LeaseIdentity) -> Option<ScreenVideoDriver> {
    let owner = &state.ready.as_ref()?.leases.get(&lease.lease_id)?.owner;
    Some(if owner.client_kind == SessionClientKind::Desktop {
        ScreenVideoDriver::Human
    } else {
        ScreenVideoDriver::Agent
    })
}

/// A person drives through the desktop's mirror; anything else (CLI, MCP, scripts) is an agent.
/// `None` when no video records the device.
fn video_driver(state: &mut SlotState, lease: &LeaseIdentity) -> Option<ScreenVideoDriver> {
    state.video_timelines.retain(|timeline| !timeline.is_closed());
    if state.video_timelines.is_empty() {
        // No video is recording: nothing is left to finish a trace for.
        state.pointer_traces.clear();
        return None;
    }
    driver(state, lease)
}

fn append_video_action(state: &SlotState, action: &ScreenVideoAction, monotonic: u64) {
    for timeline in &state.video_timelines {
        let mut event = ScreenVideoEvent::new(timeline.offset(monotonic), ScreenVideoEventKind::Action);
        event.action = Some(action.clone());
        timeline.append(&event);
    }
}

impl SessionSlot {
    pub(super) fn record_video_action(&self, action: &InputAction, lease: &LeaseIdentity) {
        let mut state = self.lock();
        let Some(driver) = video_driver(&mut state, lease) else { return };
        let summary = action.summary();
        let hold = summary.hold_duration_milliseconds.unwrap_or(0);
        let mut points = Vec::new();
        if let Some(point) = summary.point {
            points.push(ScreenVideoPoint::new(point.x, point.y, hold));
        }
        if let Some(end) = summary.end_point {
            let ms = hold.saturating_add(summary.duration_milliseconds.unwrap_or(0));
            points.push(ScreenVideoPoint::new(end.x, end.y, ms));
        }
        // Typed text is kept, as evidence keeps it (an element tap has no point until resolved).
        let text = match action {
            InputAction::Physical(PhysicalInputAction::TypeFocused { text }) => Some(text.clone()),
            InputAction::Element(element) => match element.as_ref() {
                ElementInputAction::Type { text, .. } | ElementInputAction::Fill { text, .. } => Some(text.clone()),
                _ => None,
            },
            _ => None,
        };
        let action = ScreenVideoAction {
            name: summary.kind.as_str().to_owned(),
            driver,
            points,
            duration_milliseconds: summary.duration_milliseconds,
            text,
        };
        append_video_action(&state, &action, self.clock.now());
    }

    /// Keeps in the video what the platform touched for an action whose touch the action itself
    /// does not carry, each at the moment its finger went down (the dispatch's start plus its
    /// own).
    pub(super) fn record_performed_touches(
        &self,
        dispatches: &[PerformedDispatch],
        action: &InputAction,
        lease: &LeaseIdentity,
    ) {
        if ScreenTouchGesture::is_known_before_dispatch(action) {
            return;
        }
        let mut state = self.lock();
        if state.video_timelines.is_empty() {
            return;
        }
        let Some(driver) = video_driver(&mut state, lease) else { return };
        for dispatch in dispatches {
            for touch in &dispatch.touches {
                let action = ScreenVideoAction {
                    // Its kind, so the video draws a double tap as two taps, as the mirror does.
                    name: touch_kind_name(touch.kind).to_owned(),
                    driver,
                    points: touch
                        .points
                        .iter()
                        .map(|point| ScreenVideoPoint::new(point.x, point.y, point.ms))
                        .collect(),
                    duration_milliseconds: Some(touch.duration_milliseconds),
                    text: None,
                };
                let down_at = dispatch.started_at.wrapping_add(touch.start_milliseconds.wrapping_mul(1_000_000));
                append_video_action(&state, &action, down_at);
            }
        }
    }

    /// A pointer gesture becomes one `touch` action when it ends, with its whole path.
    pub(super) fn record_video_pointer_in(
        &self,
        state: &mut SlotState,
        event: &InteractivePointerEvent,
        lease: &LeaseIdentity,
    ) {
        let now = self.clock.now();
        let phase = event.phase();
        let point = event.point();
        if phase == InteractivePointerPhase::Began {
            let Some(driver) = video_driver(state, lease) else { return };
            while state.pointer_traces.len() >= MAXIMUM_OPEN_POINTER_TRACES {
                let oldest =
                    state.pointer_traces.iter().min_by_key(|(_, trace)| trace.started_at).map(|(id, _)| id.clone());
                let Some(oldest) = oldest else { break };
                state.pointer_traces.remove(&oldest);
            }
            state.pointer_traces.insert(
                event.gesture_id.clone(),
                PointerTrace { started_at: now, driver, points: vec![ScreenVideoPoint::new(point.x, point.y, 0)] },
            );
            return;
        }
        if video_driver(state, lease).is_none() {
            return;
        }
        let Some(mut trace) = state.pointer_traces.remove(&event.gesture_id) else { return };
        let point = ScreenVideoPoint::new(point.x, point.y, now.wrapping_sub(trace.started_at) / 1_000_000);
        if trace.points.len() >= MAXIMUM_POINTER_TRACE_POINTS {
            trace.points = thinned(&trace.points);
        }
        trace.points.push(point);
        if phase == InteractivePointerPhase::Moved {
            state.pointer_traces.insert(event.gesture_id.clone(), trace);
            return;
        }
        let action = ScreenVideoAction {
            name: if phase == InteractivePointerPhase::Ended { "touch" } else { "touchCancelled" }.to_owned(),
            driver: trace.driver,
            points: trace.points,
            duration_milliseconds: Some(point.ms),
            text: None,
        };
        append_video_action(state, &action, trace.started_at);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_full_trace_keeps_the_whole_path_at_half_the_resolution() {
        let points: Vec<ScreenVideoPoint> = (0..MAXIMUM_POINTER_TRACE_POINTS as u64)
            .map(|index| ScreenVideoPoint::new(index as f64 / 512.0, 0.5, index * 8))
            .collect();
        let kept = thinned(&points);
        assert_eq!(kept.first(), points.first());
        assert_eq!(kept.last(), points.last());
        assert_eq!(kept.len(), 257);
        assert!(kept.windows(2).all(|pair| pair[0].ms < pair[1].ms));
    }

    #[test]
    fn a_short_trace_is_left_alone() {
        let points = vec![ScreenVideoPoint::new(0.0, 0.0, 0), ScreenVideoPoint::new(1.0, 1.0, 10)];
        assert_eq!(thinned(&points), points);
    }
}
