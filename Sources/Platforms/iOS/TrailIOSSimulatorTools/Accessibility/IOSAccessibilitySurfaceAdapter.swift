import TrailIOSAccessibility
import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// Serves element targeting from the accessibility tree this module already reads.
///
/// It exists because the dependency points the other way: `TrailIOSSimulator` owns input and
/// must not import this module, so it declares `IOSAccessibilitySurfaceReading` and the
/// composition root hands it this.
public struct IOSAccessibilitySurfaceAdapter: IOSAccessibilitySurfaceReading {
    private let inspector: any IOSSimulatorAccessibilityInspecting

    public init(
        inspector: any IOSSimulatorAccessibilityInspecting = IOSSimulatorAccessibilityBridge.shared
    ) {
        self.inspector = inspector
    }

    public func surface(
        deviceID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilitySurface {
        let nodes = try await inspector.captureTree(deviceUDID: deviceID, geometry: geometry)
        return IOSAccessibilitySurface(
            geometry: geometry,
            candidates: nodes.map(Self.candidate)
        )
    }

    /// Every perception read is the automation view, read whole: it costs a plain traversal
    /// (`IOSAccessibilityTreeView`).
    public func perceptionTree(
        deviceID: String,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilityTree {
        Self.tree(
            try await inspector.capturePerceptionTreeReport(deviceUDID: deviceID, geometry: geometry),
            geometry: geometry
        )
    }

    static func tree(
        _ report: IOSSimulatorAccessibilityTreeReport,
        geometry: ScreenGeometry
    ) -> IOSAccessibilityTree {
        let nodes = zip(report.nodes, report.processIDs).map { node, processID in
            IOSAccessibilityTreeNode(
                index: node.index,
                parentIndex: node.parentIndex,
                candidate: Self.candidate(node),
                selected: node.selected,
                traitsRaw: node.traitsRaw,
                heading: node.heading,
                checkable: node.checkable,
                checked: node.checked,
                processID: processID
            )
        }
        return IOSAccessibilityTree(
            geometry: geometry,
            nodes: nodes,
            rootProcessID: report.rootProcessID,
            truncationReason: report.truncationReason
        )
    }

    public func elementAtPoint(
        deviceID: String,
        point: NormalizedPoint,
        geometry: ScreenGeometry
    ) async throws -> IOSAccessibilityCandidate? {
        let viewport = geometry.viewportInScreenPoints
        let screenPoint = CGPoint(
            x: viewport.x + point.x * viewport.width,
            y: viewport.y + point.y * viewport.height
        )
        // The same tree the element was grounded in: a part the assistive tree folds into its
        // container (a Maps button over the map) would read as covered there.
        let node = try await inspector.perceptionHitTest(
            deviceUDID: deviceID,
            pointInScreenPoints: screenPoint,
            geometry: geometry
        )
        return node.map(Self.candidate)
    }

    static func candidate(_ node: AccessibilityNode) -> IOSAccessibilityCandidate {
        IOSAccessibilityCandidate(
            role: node.role,
            subrole: node.subrole,
            label: node.label,
            identifier: node.identifier,
            value: node.value,
            frameInScreenPoints: node.frameInScreenPoints,
            activationPointInScreenPoints: node.activationPointInScreenPoints,
            enabled: node.enabled,
            placeholder: node.placeholder,
            secure: node.secure,
            focused: node.focused
        )
    }
}

extension IOSAccessibilitySurfaceAdapter: IOSAccessibilityFieldWriting {
    package func fieldIdentity(
        deviceID: String, geometry: ScreenGeometry, point: NormalizedPoint, editor: IOSFieldEditor
    ) async throws -> IOSSimulatorFieldIdentity {
        guard let writer = inspector as? any IOSAccessibilityFieldWriting else { throw IOSFieldEditor.unsupported }
        return try await writer.fieldIdentity(deviceID: deviceID, geometry: geometry, point: point, editor: editor)
    }

    package func focusedFieldIdentity(
        deviceID: String, geometry: ScreenGeometry, applicationID: String, editor: IOSFieldEditor
    ) async throws -> Result<IOSSimulatorFieldIdentity, IOSFocusMiss> {
        guard let writer = inspector as? any IOSAccessibilityFieldWriting else { throw IOSFieldEditor.unsupported }
        return try await writer.focusedFieldIdentity(
            deviceID: deviceID, geometry: geometry, applicationID: applicationID, editor: editor)
    }

    package func replaceFocusedValue(
        deviceID: String, geometry: ScreenGeometry, applicationID: String,
        editor: IOSFieldEditor, identity: IOSSimulatorFieldIdentity, text: String
    ) async throws -> IOSFocusMiss? {
        guard let writer = inspector as? any IOSAccessibilityFieldWriting else { throw IOSFieldEditor.unsupported }
        return try await writer.replaceFocusedValue(
            deviceID: deviceID, geometry: geometry, applicationID: applicationID,
            editor: editor, identity: identity, text: text)
    }
}
