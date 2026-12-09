import TrailIOSAccessibility
import Foundation
import TrailRuntime

/// The element wait (D7) reads the element on Perception, which on iOS is the host
/// accessibility tree the tap acts on. The tree has no `isHittable`, so "is it
/// covered" asks the same host hit-test the tap asks before dispatching.
extension IOSSimulatorSessionConnection: ElementObservationConnection {
    func elementCoverage(of grounding: GroundedElement) async throws -> ElementCoverage? {
        try requireAvailable()
        guard let reader = accessibilitySurface else { return nil }
        let geometry = try await screenGeometry()
        guard let point = IOSAccessibilityElementTargeting.normalizedActivationPoint(
            of: grounding,
            in: geometry
        ) else { return nil }
        let occupant = try await reader.elementAtPoint(
            deviceID: deviceID.nativeIdentifier,
            point: point,
            geometry: geometry
        )
        // Nothing accessible at the point does not refute the element (a drawn control); the
        // tap goes ahead in that case too.
        guard let occupant, let signature = IOSAccessibilityElementTargeting.signature(of: occupant),
              let touch = TapHitTest.touchPoint(of: grounding)
        else {
            IOSSimulatorLog.runtime.debug(
                "Coverage probe has no comparable occupant or touch point; treating it as clear. occupant=\(occupant != nil, privacy: .public)"
            )
            return .clear
        }
        // The same rule the tap applies: an answer that does not hold the point refutes nothing.
        return TapHitTest.coverage(of: TapHitTest.judge(
            grounding,
            occupant: signature,
            name: occupant.label ?? occupant.identifier ?? occupant.role ?? "an unnamed element",
            at: touch
        ))
    }
}
