import Foundation
import TrailRuntime

/// Acting on an element the Runtime grounded in the same accessibility tree Perception reads.
///
/// Two rules, each paid for in measurement (and the AXe reference, whose
/// `AccessibilityTargetResolver` computes `frame.maxX - 31pt` instead of reading the attribute):
///
/// 1. **The activation point, never the centre of the frame.** On a Settings switch row the
///    frame spans the row and its centre is the label; tapping there toggled 0 of 4 switches
///    while the activation point toggled 4 of 4.
/// 2. **Hit-test before dispatching.** The tree has no `isHittable`: a button under the tab bar
///    reports a perfectly valid activation point, and the tap lands on the tab bar in silence.
///
/// Which element a query names is the Runtime's (`ElementQueryResolver`), not this file's.
/// Shared by the simulator and the physical-device providers.
public enum IOSAccessibilityElementTargeting {
    /// The point to tap for a grounded element, normalized to the viewport, or `nil` when there
    /// is no honest one.
    public static func normalizedActivationPoint(
        of grounding: GroundedElement,
        in geometry: ScreenGeometry
    ) -> NormalizedPoint? {
        normalizedActivationPoint(
            activation: grounding.activationPointInScreenPoints,
            frame: grounding.signature.frameInScreenPoints,
            in: geometry
        )
    }

    static func normalizedActivationPoint(
        activation: ScreenPoint?,
        frame: ScreenRect?,
        in geometry: ScreenGeometry
    ) -> NormalizedPoint? {
        IOSAccessibilityActivation.normalizedPoint(activation: activation, frame: frame, in: geometry)
    }

    /// Where an activation point falls relative to the viewport, normalized, for a refusal that
    /// says where the element is. `nil` when there is no activation point at all.
    public static func normalizedActivationPosition(
        of grounding: GroundedElement,
        in geometry: ScreenGeometry
    ) -> (x: Double, y: Double)? {
        IOSAccessibilityActivation.normalizedPosition(
            activation: grounding.activationPointInScreenPoints,
            in: geometry
        )
    }

    /// What a hit-test found, in the form the Runtime compares against the grounded element.
    public static func signature(of candidate: IOSAccessibilityCandidate) -> ElementSignature? {
        guard let frame = candidate.frameInScreenPoints else { return nil }
        return ElementSignature(
            role: IOSAccessibilityRoles.canonical(role: candidate.role, subrole: candidate.subrole),
            platformRole: candidate.role ?? "AXUnknown",
            accessibilityIdentifier: candidate.identifier,
            label: candidate.label,
            value: candidate.value,
            frameInScreenPoints: frame
        )
    }

    /// The accessibility candidate a grounded element stands for, for the text paths that still
    /// read the field back on the host (`type`, `fill`).
    public static func candidate(of grounding: GroundedElement) -> IOSAccessibilityCandidate {
        let signature = grounding.signature
        return IOSAccessibilityCandidate(
            role: signature.platformRole,
            label: signature.label,
            identifier: signature.accessibilityIdentifier,
            value: signature.value,
            frameInScreenPoints: signature.frameInScreenPoints,
            activationPointInScreenPoints: grounding.activationPointInScreenPoints,
            enabled: grounding.enabled,
            placeholder: grounding.placeholder,
            secure: signature.role == .secureTextField,
            focused: grounding.focused
        )
    }
}
