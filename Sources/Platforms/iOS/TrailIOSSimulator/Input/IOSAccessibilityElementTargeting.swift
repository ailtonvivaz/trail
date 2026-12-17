import Foundation
import TrailIOSAccessibility
import TrailRuntime

/// Reads the accessibility surface of one booted Simulator. Implemented in
/// `TrailIOSSimulatorTools` over AXPTranslator; injected so this module stays free of it.
///
/// The pure targeting rules for a grounded element (`IOSAccessibilityElementTargeting`) live in
/// `TrailIOSAccessibility`, shared with the physical iPhone.
public protocol IOSAccessibilitySurfaceReading: Sendable {
    /// Geometry is passed in rather than read here: the Session already owns the authority on
    /// which panel is lit and how it is rotated, and a second reader would be a second truth.
    func surface(
        deviceID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilitySurface
    /// The same read, as a tree with its process and truncation evidence: Perception's source.
    func perceptionTree(
        deviceID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilityTree
    /// What is actually on top at this point. The accessibility tree has no `isHittable`, so
    /// this is the only way to learn that something covers the element.
    func elementAtPoint(
        deviceID: String,
        point: NormalizedPoint,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilityCandidate?
}

package struct IOSSimulatorFieldIdentity: Equatable, Sendable {
    package let processID: Int32
    package let objectID: UInt64

    package init(processID: Int32, objectID: UInt64) {
        self.processID = processID
        self.objectID = objectID
    }
}

package protocol IOSAccessibilityFieldWriting: Sendable {
    func fieldIdentity(
        deviceID: String, geometry: ScreenGeometry, point: NormalizedPoint, editor: IOSFieldEditor
    ) async throws -> IOSSimulatorFieldIdentity

    /// The identity of the object holding keyboard focus when it is the field `editor` names;
    /// otherwise why it is not proven (focus elsewhere or yet to arrive).
    func focusedFieldIdentity(
        deviceID: String, geometry: ScreenGeometry, applicationID: String, editor: IOSFieldEditor
    ) async throws -> Result<IOSSimulatorFieldIdentity, IOSFocusMiss>

    /// Returns nil once the value was replaced; a miss only while focus is not proven, before any
    /// edit was attempted.
    func replaceFocusedValue(
        deviceID: String, geometry: ScreenGeometry, applicationID: String,
        editor: IOSFieldEditor, identity: IOSSimulatorFieldIdentity, text: String
    ) async throws -> IOSFocusMiss?
}
