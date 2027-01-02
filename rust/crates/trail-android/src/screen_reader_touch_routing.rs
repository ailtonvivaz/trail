//! With TalkBack exploring by touch, a touch goes to the device's own input as a person's finger
//! would, so TalkBack's filter sees it (a tap focuses, a double tap activates). Typing, keys and
//! system actions keep the Runner path; with the reader off nothing changes. The touch that
//! focuses an element before its double tap or long press is the Runtime's, sent as an element tap
//! of its own.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    GroundedElement, NormalizedPoint, PhysicalInputAction, PlatformElementInputAction, PlatformInputAction,
    PlatformInputActionRequest, ScreenRect,
};

#[derive(Debug, Clone, PartialEq)]
pub struct Plan {
    /// The physical touch to dispatch through the device's own input.
    pub request: PlatformInputActionRequest,
    /// A scroll past the reader: the swipe goes with two fingers, which TalkBack hands the app as
    /// a one-finger drag.
    pub two_fingers: bool,
}

/// `explores_touch` is read only for touches (a key never pays the read); `viewport` only for
/// element touches. A failed state read is the caller's to log and count as off.
pub async fn plan(
    request: &PlatformInputActionRequest,
    explores_touch: impl AsyncFnOnce() -> bool,
    viewport: impl AsyncFnOnce() -> TrailResult<ScreenRect>,
) -> TrailResult<Option<Plan>> {
    match &request.action {
        PlatformInputAction::Physical(action) => match action {
            PhysicalInputAction::Tap { .. }
            | PhysicalInputAction::DoubleTap { .. }
            | PhysicalInputAction::LongPress { .. }
            | PhysicalInputAction::Swipe { .. }
            | PhysicalInputAction::Drag { .. } => {
                if !explores_touch().await {
                    return Ok(None);
                }
                let two_fingers =
                    matches!(action, PhysicalInputAction::Swipe { .. }) && request.scrolls_past_screen_reader;
                Ok(Some(Plan { request: physical(action.clone(), request), two_fingers }))
            }
            PhysicalInputAction::TypeFocused { .. }
            | PhysicalInputAction::PressKey { .. }
            | PhysicalInputAction::Home
            | PhysicalInputAction::Back { .. }
            | PhysicalInputAction::AppSwitcher
            | PhysicalInputAction::Shake
            | PhysicalInputAction::PressButton { .. }
            | PhysicalInputAction::MultiTouch(_) => Ok(None),
        },
        PlatformInputAction::Element(action) => {
            let duration = match action {
                PlatformElementInputAction::Tap { .. } | PlatformElementInputAction::DoubleTap { .. } => None,
                PlatformElementInputAction::LongPress { duration, .. } => Some(*duration),
                PlatformElementInputAction::Type { .. } | PlatformElementInputAction::Fill { .. } => {
                    return Ok(None);
                }
            };
            if !explores_touch().await {
                return Ok(None);
            }
            let point = touch_point(request.grounding.as_deref(), viewport().await?)?;
            let touch = match (action, duration) {
                (PlatformElementInputAction::Tap { .. }, _) => PhysicalInputAction::Tap { point },
                (_, Some(duration)) => PhysicalInputAction::LongPress { point, duration },
                _ => PhysicalInputAction::DoubleTap { point },
            };
            Ok(Some(Plan { request: physical(touch, request), two_fingers: false }))
        }
    }
}

/// The element's activation point, its frame's centre otherwise, normalized to the viewport and
/// clamped to it.
pub fn touch_point(grounding: Option<&GroundedElement>, viewport: ScreenRect) -> TrailResult<NormalizedPoint> {
    let Some(grounding) = grounding else {
        return Err(TrailError::new(
            TrailErrorCode::Internal,
            "An element touch with the screen reader on needs the element the Runtime resolved.",
        ));
    };
    let frame = grounding.signature.frame_in_screen_points;
    let (x, y) = match grounding.activation_point_in_screen_points {
        Some(point) => (point.x, point.y),
        None => (frame.x + frame.width / 2.0, frame.y + frame.height / 2.0),
    };
    if !(viewport.width > 0.0 && viewport.height > 0.0) {
        return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The Android display has no size yet."));
    }
    NormalizedPoint::new(
        ((x - viewport.x) / viewport.width).clamp(0.0, 1.0),
        ((y - viewport.y) / viewport.height).clamp(0.0, 1.0),
    )
}

fn physical(action: PhysicalInputAction, like: &PlatformInputActionRequest) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: like.action_id.clone(),
        action: PlatformInputAction::Physical(action),
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: like.deadline,
    }
}
