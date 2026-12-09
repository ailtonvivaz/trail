import Foundation

struct GroundedTarget: Sendable, Hashable {
    let element: PerceptionElement
    let nativeTarget: ElementTarget
}

enum ElementTargetResolver {
    static func resolve(
        _ target: ElementTarget,
        in snapshot: PerceptionSnapshot
    ) throws -> GroundedTarget {
        let candidates = try candidates(for: target, in: snapshot)
        let selected: PerceptionElement
        if let ordinal = target.ordinal {
            guard candidates.indices.contains(ordinal) else {
                throw targetNotFound(target, snapshot: snapshot)
            }
            selected = candidates[ordinal]
        } else {
            guard let first = candidates.first else {
                throw targetNotFound(target, snapshot: snapshot)
            }
            guard candidates.count == 1 else {
                throw TrailError(
                    code: .targetAmbiguous,
                    message: "The semantic target matched more than one live element.",
                    details: [
                        .init(key: "snapshotId", value: snapshot.snapshotID),
                        .init(key: "candidateCount", value: String(candidates.count)),
                    ]
                )
            }
            selected = first
        }
        guard selected.enabled, !selected.frameInScreenPoints.isEmpty else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The live element is disabled or has a degenerate frame.",
                details: [
                    .init(key: "snapshotId", value: snapshot.snapshotID),
                    .init(key: "elementId", value: selected.elementID),
                    .init(key: "stableId", value: selected.stableID),
                ]
            )
        }
        return GroundedTarget(
            element: selected,
            nativeTarget: try nativeTarget(for: selected, in: snapshot)
        )
    }

    private static func candidates(
        for target: ElementTarget,
        in snapshot: PerceptionSnapshot
    ) throws -> [PerceptionElement] {
        if let identifier = target.accessibilityIdentifier {
            var matches = snapshot.elements.filter { $0.accessibilityIdentifier == identifier }
            matches = refine(matches, with: target, includeStableID: true)
            if !matches.isEmpty { return matches }
        }
        if let stableID = target.stableID {
            let matches = snapshot.elements.filter { $0.stableID == stableID }
            if !matches.isEmpty { return refine(matches, with: target, includeStableID: false) }
        }
        let semantic = snapshot.elements.filter { element in
            guard target.label == nil || element.label == target.label else { return false }
            guard target.title == nil || element.title == target.title else { return false }
            guard target.text == nil || Self.textMatches(target.text, element: element) else {
                return false
            }
            guard target.role == nil || element.role == target.role else { return false }
            return target.label != nil || target.title != nil || target.text != nil
                || target.role != nil
        }
        return semantic
    }

    private static func refine(
        _ candidates: [PerceptionElement],
        with target: ElementTarget,
        includeStableID: Bool
    ) -> [PerceptionElement] {
        candidates.filter { element in
            guard !includeStableID || target.stableID == nil || element.stableID == target.stableID
            else { return false }
            guard target.label == nil || element.label == target.label else { return false }
            guard target.title == nil || element.title == target.title else { return false }
            guard target.text == nil || textMatches(target.text, element: element) else {
                return false
            }
            return target.role == nil || element.role == target.role
        }
    }

    private static func textMatches(_ text: String?, element: PerceptionElement) -> Bool {
        guard let text else { return true }
        return element.label == text || element.title == text || element.value == text
            || element.placeholder == text
    }

    private static func nativeTarget(
        for element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) throws -> ElementTarget {
        if let identifier = element.accessibilityIdentifier {
            let peers = snapshot.elements.filter {
                $0.accessibilityIdentifier == identifier && $0.role == element.role
            }
            return try ElementTarget(
                accessibilityIdentifier: identifier,
                role: element.role,
                ordinal: peers.count > 1 ? peers.firstIndex(of: element) : nil
            )
        }
        if let label = element.label {
            let peers = snapshot.elements.filter { $0.label == label && $0.role == element.role }
            return try ElementTarget(
                label: label,
                role: element.role,
                ordinal: peers.count > 1 ? peers.firstIndex(of: element) : nil
            )
        }
        if let title = element.title {
            let peers = snapshot.elements.filter { $0.title == title && $0.role == element.role }
            return try ElementTarget(
                title: title,
                role: element.role,
                ordinal: peers.count > 1 ? peers.firstIndex(of: element) : nil
            )
        }
        if let value = element.value {
            let peers = snapshot.elements.filter { $0.value == value && $0.role == element.role }
            return try ElementTarget(
                text: value,
                role: element.role,
                ordinal: peers.count > 1 ? peers.firstIndex(of: element) : nil
            )
        }
        let peers = snapshot.elements.filter { $0.role == element.role }
        guard let ordinal = peers.firstIndex(of: element) else {
            throw TrailError(code: .internal, message: "The grounded element left its snapshot.")
        }
        return try ElementTarget(role: element.role, ordinal: ordinal)
    }

    private static func targetNotFound(
        _ target: ElementTarget,
        snapshot: PerceptionSnapshot
    ) -> TrailError {
        TrailError(
            code: .targetNotFound,
            message: "The semantic target is absent from the fresh perception snapshot.",
            details: [.init(key: "snapshotId", value: snapshot.snapshotID)]
        )
    }
}
