import CoreGraphics
import Foundation
import TrailRuntime

/// Where a screen reader's cursor sits in the accessibility tree: the match is by geometry only (the Trail never
/// guesses by text), and the frame is normalized by the tree's own viewport. Shared by every iOS provider that reads
/// the cursor as a rect in screen points.
public enum ScreenReaderCursorMatch {
    /// The tree node under the cursor: the same frame (within 1 point), else the node whose frame overlaps the
    /// cursor's most (VoiceOver pads the frame of some elements), at least 80%.
    public static func node(for rect: CGRect, in nodes: [AccessibilityNode]) -> AccessibilityNode? {
        func bounds(_ node: AccessibilityNode) -> CGRect? {
            node.frameInScreenPoints.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        }
        if let exact = nodes.last(where: { node in
            guard let frame = bounds(node) else { return false }
            return abs(frame.minX - rect.minX) <= 1 && abs(frame.minY - rect.minY) <= 1
                && abs(frame.width - rect.width) <= 1 && abs(frame.height - rect.height) <= 1
        }) { return exact }
        var best: (node: AccessibilityNode, overlap: Double)?
        for node in nodes {
            guard let frame = bounds(node) else { continue }
            let shared = frame.intersection(rect)
            guard !shared.isNull, shared.width > 0, shared.height > 0 else { continue }
            let union = frame.width * frame.height + rect.width * rect.height - shared.width * shared.height
            let overlap = union > 0 ? shared.width * shared.height / union : 0
            if overlap >= 0.8, overlap >= (best?.overlap ?? 0) { best = (node, overlap) }
        }
        return best?.node
    }

    /// `rect` (screen points) as a fraction of the viewport, clamped to it. Nil when the viewport has no size.
    /// Throws when the clamped values are not a valid `NormalizedRect`.
    public static func normalizedFrame(of rect: CGRect, in viewport: ScreenRect) throws -> NormalizedRect? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
        let x = clamp((rect.minX - viewport.x) / viewport.width)
        let y = clamp((rect.minY - viewport.y) / viewport.height)
        return try NormalizedRect(
            x: x, y: y,
            width: min(clamp(rect.width / viewport.width), 1 - x),
            height: min(clamp(rect.height / viewport.height), 1 - y)
        )
    }

    /// The point a cursor move to an element aims at: its activation point, else its frame's centre, normalized by the
    /// tree's own viewport. The element is found by the tree's id (`e<index>`) or its accessibility identifier. One rule
    /// for every provider, so the CLI, the MCP and the Desktop move the cursor to the same place.
    public static func activationPoint(ofElement id: String, in tree: AccessibilityTreePayload) throws -> NormalizedPoint {
        let node = tree.nodes.first { "e\($0.index)" == id } ?? tree.nodes.first { $0.identifier == id }
        guard let node else {
            throw TrailError(
                code: .targetNotFound,
                message: "No accessibility element has that id on the screen now.",
                details: [.init(key: "elementId", value: id)]
            )
        }
        let viewport = tree.geometry.viewportInScreenPoints
        let point: ScreenPoint? = try node.activationPointInScreenPoints ?? node.frameInScreenPoints.map {
            try ScreenPoint(x: $0.x + $0.width / 2, y: $0.y + $0.height / 2)
        }
        guard let point, viewport.width > 0, viewport.height > 0 else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The element has no position on the screen.",
                details: [.init(key: "elementId", value: id)]
            )
        }
        return try NormalizedPoint(
            x: min(max((point.x - viewport.x) / viewport.width, 0), 1),
            y: min(max((point.y - viewport.y) / viewport.height, 0), 1)
        )
    }

    /// The cursor as the tool reports it: the matched node's own id (`e<index>`), the normalized frame, and the
    /// reader's label and application (the node's fill in what the reader did not say). A frame that cannot be
    /// normalized is left out and reported to `onUnnormalizable` (the caller logs it).
    public static func cursor(
        rect: CGRect,
        label: String?,
        applicationID: String?,
        rotor: String? = nil,
        in tree: AccessibilityTreePayload,
        onUnnormalizable: (any Error) -> Void
    ) -> ScreenReaderCursor {
        let node = node(for: rect, in: tree.nodes)
        var frame: NormalizedRect?
        do {
            frame = try normalizedFrame(of: rect, in: tree.geometry.viewportInScreenPoints)
        } catch {
            onUnnormalizable(error)
        }
        return ScreenReaderCursor(
            elementID: node.map { "e\($0.index)" },
            frame: frame,
            label: label ?? node?.label,
            applicationID: applicationID ?? node?.applicationID,
            rotor: rotor
        )
    }
}
