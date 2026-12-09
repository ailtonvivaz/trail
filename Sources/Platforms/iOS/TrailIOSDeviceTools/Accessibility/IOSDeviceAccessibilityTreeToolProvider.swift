import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The accessibility tree and hit test of a physical iPhone, from the remote accessibility service of its Session
///. The nodes are read in the AX role vocabulary the canonical tree builder already consumes, so the audit
/// and the canonical tree run in the common code over this payload; nothing is decided here.
///
/// The phone's tree is the application's own (by pid), so every node belongs to the application, web content
/// processes included. A hit test may land on another process (an alert, the status bar): it is reported without
/// an owner. This is the **automation view** (`XCUIElementType`); the simulator's assistive view is not proven on
/// the phone, so the tree says "automation" where
/// the simulator tells the two apart.
extension IOSDeviceToolsProvider {
    public func accessibilityTree(
        for context: ToolSessionContext
    ) async throws -> AccessibilityTreePayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let reading = try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceAccessibilityTreeConnection).self,
            capability: .accessibility,
            operation: "tree",
            missing: .developerDiskImage,
            kind: .read
        ) { connection in
            try await connection.readAccessibilityTree(applicationID: nil)
        }
        return try Self.treePayload(reading)
    }

    public func accessibilityHitTest(
        at point: NormalizedPoint,
        for context: ToolSessionContext
    ) async throws -> AccessibilityHitTestPayload {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let reading = try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceAccessibilityTreeConnection).self,
            capability: .accessibility,
            operation: "hitTest",
            missing: .developerDiskImage,
            kind: .read
        ) { connection in
            try await connection.accessibilityHitTest(at: point)
        }
        return AccessibilityHitTestPayload(
            geometry: reading.geometry,
            node: try reading.node.map { try Self.accessibilityNode($0, applicationID: reading.applicationID) })
    }

    /// The payload the common code builds the canonical tree from. A walk longer than the payload's bound is cut at
    /// the bound (pre-order, so every kept node's parent is kept) and says so.
    static func treePayload(_ reading: IOSDeviceAccessibilityTreeReading) throws -> AccessibilityTreePayload {
        let limit = AccessibilityLimits.maximumNodeCount
        let kept = reading.nodes.prefix(limit)
        let truncation = reading.nodes.count > limit ? "node_limit" : reading.truncationReason
        return try AccessibilityTreePayload(
            geometry: reading.geometry,
            nodes: kept.map { try accessibilityNode($0, applicationID: reading.applicationID) },
            applicationID: reading.applicationID,
            truncationReason: truncation,
            keyboardFrame: reading.keyboardFrame)
    }

    static func accessibilityNode(
        _ node: IOSDeviceAccessibilityTreeNode, applicationID: String?
    ) throws -> AccessibilityNode {
        try AccessibilityNode(
            index: node.index,
            parentIndex: node.parentIndex,
            depth: node.depth,
            role: node.role,
            subrole: node.subrole,
            label: node.label,
            identifier: node.identifier,
            value: node.value,
            placeholder: node.placeholder,
            frameInScreenPoints: node.frameInScreenPoints,
            enabled: node.enabled,
            focused: node.focused,
            selected: node.selected,
            traitsRaw: node.traitsRaw,
            secure: node.secure,
            heading: node.heading,
            checkable: node.checkable,
            checked: node.checked,
            applicationID: applicationID,
            nativeRole: node.nativeRole)
    }
}
