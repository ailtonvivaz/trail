//! Acting on an element the Runtime grounded in the same accessibility tree Perception reads.
//!
//! Two rules, each paid for in measurement (and the AXe reference, whose
//! `AccessibilityTargetResolver` computes `frame.maxX - 31pt` instead of reading the attribute):
//!
//! 1. **The activation point, never the centre of the frame.** On a Settings switch row the frame
//!    spans the row and its centre is the label; tapping there toggled 0 of 4 switches while the
//!    activation point toggled 4 of 4.
//! 2. **Hit-test before dispatching.** The tree has no `isHittable`: a button under the tab bar
//!    reports a perfectly valid activation point, and the tap lands on the tab bar in silence.
//!
//! Which element a query names is the Runtime's (`ElementQueryResolver`), not this module's.

use trail_runtime::{ElementSignature, GroundedElement, NormalizedPoint, PerceptionRole, ScreenGeometry};

use super::{IosAccessibilityActivation, IosAccessibilityCandidate, IosAccessibilityRoles};

pub struct IosAccessibilityElementTargeting;

impl IosAccessibilityElementTargeting {
    /// The point to tap for a grounded element, normalized to the viewport, or `None` when there
    /// is no honest one.
    pub fn normalized_activation_point(
        grounding: &GroundedElement,
        geometry: &ScreenGeometry,
    ) -> Option<NormalizedPoint> {
        IosAccessibilityActivation::normalized_point(
            grounding.activation_point_in_screen_points,
            Some(grounding.signature.frame_in_screen_points),
            geometry,
        )
    }

    /// Where an activation point falls relative to the viewport, normalized, for a refusal that
    /// says where the element is. `None` when there is no activation point at all.
    pub fn normalized_activation_position(
        grounding: &GroundedElement,
        geometry: &ScreenGeometry,
    ) -> Option<(f64, f64)> {
        IosAccessibilityActivation::normalized_position(grounding.activation_point_in_screen_points, geometry)
    }

    /// What a hit-test found, in the form the Runtime compares against the grounded element.
    pub fn signature(candidate: &IosAccessibilityCandidate) -> Option<ElementSignature> {
        Some(ElementSignature {
            role: IosAccessibilityRoles::canonical(candidate.role.as_deref(), candidate.subrole.as_deref(), None),
            platform_role: candidate.role.clone().unwrap_or_else(|| "AXUnknown".to_owned()),
            accessibility_identifier: candidate.identifier.clone(),
            label: candidate.label.clone(),
            value: candidate.value.clone(),
            frame_in_screen_points: candidate.frame_in_screen_points?,
        })
    }

    /// The accessibility candidate a grounded element stands for, for the text paths that still
    /// read the field back on the host (`type`, `fill`).
    pub fn candidate(grounding: &GroundedElement) -> IosAccessibilityCandidate {
        let signature = &grounding.signature;
        IosAccessibilityCandidate {
            role: Some(signature.platform_role.clone()),
            subrole: None,
            label: signature.label.clone(),
            identifier: signature.accessibility_identifier.clone(),
            value: signature.value.clone(),
            frame_in_screen_points: Some(signature.frame_in_screen_points),
            activation_point_in_screen_points: grounding.activation_point_in_screen_points,
            enabled: Some(grounding.enabled),
            placeholder: grounding.placeholder.clone(),
            secure: signature.role == PerceptionRole::SecureTextField,
            focused: grounding.focused,
        }
    }
}
