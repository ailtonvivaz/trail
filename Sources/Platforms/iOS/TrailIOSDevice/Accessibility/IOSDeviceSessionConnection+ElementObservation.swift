import Foundation
import TrailRuntime

/// The element wait reads the element on Perception, which on the phone is the remote accessibility tree the tap acts
/// on. The tree has no `isHittable`, so "is it covered" asks the same hit test the tap asks before
/// dispatching (`elementCoverage(of:atUIPoint:)`), at the same point, in the UI's own space.
///
/// `nil` when this surface cannot tell: the element is off screen, the app's screen orientation cannot be read, or
/// the session has no accessibility service. Never a guess.
extension IOSDeviceSessionConnection: ElementObservationConnection {
    package func elementCoverage(of grounding: GroundedElement) async throws -> ElementCoverage? {
        try admitInput()
        guard remoteAX != nil else { return nil }
        let applicationID = await sessionBinding.selectedApplicationID()
        let space: IOSDeviceElementSpace?
        do { space = try await elementSpace(applicationID: applicationID) } catch let error as TrailError
            where error.details.contains(where: { $0.key == "reason" && $0.value == TrailError.deviceLockedReason })
        {
            return nil
        }
        guard let space else { return nil }
        guard Self.elementPoint(of: grounding, in: try space.geometry()) != nil,
            let uiPoint = Self.elementUIPoint(of: grounding)
        else { return nil }
        do {
            return try await elementCoverage(of: grounding, atUIPoint: uiPoint, in: space)
        } catch let error as TrailError where error.details.contains(where: {
            $0.key == "reason" && $0.value == TrailError.deviceLockedReason
        }) {
            // A locked device cannot tell what covers the element, and says nothing about it.
            return nil
        }
    }
}
