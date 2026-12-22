//! The tolerant re-grounding for providers that match element input exactly on the device.

use trail_base::{TrailError, TrailErrorCode};

use super::*;
use crate::perception::PerceptionSnapshot;

/// A Session connection whose `accessibility` element input resolves on the very tree Perception
/// reads (Android: one AccessibilityService answers both). The Runtime may then ground a query on
/// Perception itself when the platform's own exact search finds nothing: the tolerant search
/// without a second matcher on the device.
pub trait PerceptionTreeElementInput: Send + Sync {}

pub struct TolerantElementRegrounding;

impl TolerantElementRegrounding {
    /// The request to dispatch again after the platform answered `target_not_found`: the query
    /// resolved on Perception, tolerantly and uniquely, then sent as the element's exact native
    /// target. `None` when Perception has no tolerant match either (the original error stands) or
    /// finds an exact one the platform missed (the tree moved; retrying would hide that). A
    /// tolerant search left with several candidates fails with `target_ambiguous`.
    pub fn retry_request(
        request: &InputActionRequest,
        application_id: &str,
        snapshot: &PerceptionSnapshot,
    ) -> Result<Option<PlatformInputActionRequest>, TrailError> {
        let InputAction::Element(action) = &request.action else {
            return Ok(None);
        };
        // A multi-touch element action is grounded in the Runtime to a physical gesture: the
        // platform never resolves its query, so there is nothing to retry. A text edit must never
        // acquire a new destination when the original one disappears.
        if matches!(
            **action,
            ElementInputAction::MultiTouch { .. }
                | ElementInputAction::Fill { .. }
                | ElementInputAction::Type { .. }
        ) {
            return Ok(None);
        }
        let resolved = match ElementQueryResolver::resolve(action.query(), snapshot) {
            Ok(resolved) => resolved,
            Err(error) if error.code == TrailErrorCode::TargetNotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        if resolved.matched_by != ElementMatchKind::Tolerant {
            return Ok(None);
        }
        Ok(
            Self::platform_action(action, application_id, resolved.native_target).map(|action| {
                PlatformInputActionRequest {
                    action_id: request.action_id.clone(),
                    action: PlatformInputAction::Element(action),
                    grounding: None,
                    scrolls_past_screen_reader: false,
                }
            }),
        )
    }

    /// How a grounded query matched in `snapshot`, for the receipt of a path that grounded on it.
    pub fn match_kind(
        query: &ElementQuery,
        snapshot: &PerceptionSnapshot,
    ) -> Option<ElementMatchKind> {
        match ElementQueryResolver::select(query, snapshot) {
            Selection::Found { matched_by, .. } => Some(matched_by),
            _ => None,
        }
    }

    /// `None` for a multi-touch element action, which is grounded to a physical request.
    pub fn platform_action(
        action: &ElementInputAction,
        application_id: &str,
        target: ElementTarget,
    ) -> Option<PlatformElementInputAction> {
        let application_id = application_id.to_owned();
        Some(match action {
            ElementInputAction::Tap { .. } => PlatformElementInputAction::Tap {
                application_id,
                target,
            },
            ElementInputAction::DoubleTap { .. } => PlatformElementInputAction::DoubleTap {
                application_id,
                target,
            },
            ElementInputAction::LongPress { duration, .. } => {
                PlatformElementInputAction::LongPress {
                    application_id,
                    target,
                    duration: *duration,
                }
            }
            ElementInputAction::Type { text, .. } => PlatformElementInputAction::Type {
                application_id,
                target,
                text: text.clone(),
            },
            ElementInputAction::Fill { text, .. } => PlatformElementInputAction::Fill {
                application_id,
                target,
                text: text.clone(),
            },
            ElementInputAction::MultiTouch { .. } => return None,
        })
    }
}
