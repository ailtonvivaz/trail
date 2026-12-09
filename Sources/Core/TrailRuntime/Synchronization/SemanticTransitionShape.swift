import Foundation

/// What changed between two reads of a screen, for the settle's diagnostics: whether anything
/// but geometry changed, and how far the elements that only moved went.
///
/// A settle restarts its quiet window on any change of the semantic fingerprint, and the
/// fingerprint counts half a point of movement. A spring animation's tail moves elements a
/// point or two for a few hundred milliseconds; this tells such a restart from a real one
/// without deciding anything.
struct SemanticTransitionShape: Sendable, Equatable {
    /// Elements appeared or left, or an element's role, identity, text, value or state changed.
    let structural: Bool
    /// The largest move of an element's origin or size, in screen points, over the elements
    /// present in both reads (paired by stable identity). Zero when nothing moved.
    let maximumDisplacement: Double
    /// Elements whose frame changed.
    let movedCount: Int

    static func between(_ old: PerceptionSnapshot, _ new: PerceptionSnapshot) -> SemanticTransitionShape {
        var structural = old.elements.count != new.elements.count
            || old.applicationID != new.applicationID
            || old.geometry != new.geometry
        var oldByID: [String: PerceptionElement] = [:]
        for element in old.elements { oldByID[element.stableID] = element }
        var maximum = 0.0
        var moved = 0
        for element in new.elements {
            guard let previous = oldByID[element.stableID] else {
                structural = true
                continue
            }
            if !sameContent(previous, element) { structural = true }
            let a = previous.frameInScreenPoints
            let b = element.frameInScreenPoints
            let move = max(
                abs(a.x - b.x),
                abs(a.y - b.y),
                abs(a.width - b.width),
                abs(a.height - b.height)
            )
            if move > 0 {
                moved += 1
                maximum = max(maximum, move)
            }
        }
        return SemanticTransitionShape(structural: structural, maximumDisplacement: maximum, movedCount: moved)
    }

    private static func sameContent(_ a: PerceptionElement, _ b: PerceptionElement) -> Bool {
        a.depth == b.depth && a.role == b.role && a.platformRole == b.platformRole
            && a.accessibilityIdentifier == b.accessibilityIdentifier && a.label == b.label
            && a.title == b.title && a.value == b.value && a.placeholder == b.placeholder
            && a.enabled == b.enabled && a.focused == b.focused && a.selected == b.selected
            && a.checked == b.checked
    }
}
