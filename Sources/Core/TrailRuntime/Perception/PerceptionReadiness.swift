import Foundation

/// Whether a screen has finished arriving, for an agent waiting on it (J9, B1). Read from the
/// snapshot's own nodes, with no extra read. A `settled` wait closes only on `ready`; `change`
/// ignores it and the agent reads it in the terminal snapshot.
public enum PerceptionReadiness: String, Codable, Sendable, Hashable, CaseIterable {
    /// Nothing below holds.
    case ready
    /// A spinner: a progress indicator with no value. Never read from text (a word list covers
    /// one language); an animated loader without a spinner node is the visual signal's job.
    case loading
    /// No node carries content: only structure.
    case blank
    /// Two screens on top of each other: one sliding out past the left edge over another branch
    /// (iOS push, measured: the leaving screen at `x=-105` for 350–430 ms).
    case transitioning
}

/// One rule for every platform and surface. It never reads names or images of a particular
/// app, and it never holds a screen that can still be scrolled or left: only the three states
/// above wait, and a wait always has its ceiling.
public enum PerceptionReadinessClassifier {
    /// Precedence: `transitioning` > `loading` > `blank` > `ready` (a lone spinner is loading,
    /// though it carries no text).
    public static func readiness(
        of elements: [PerceptionElement],
        geometry: ScreenGeometry
    ) -> PerceptionReadiness {
        let viewport = geometry.viewportInScreenPoints
        if isTransitioning(elements, viewport: viewport) { return .transitioning }
        if elements.contains(where: { isLoading($0, viewport: viewport) }) { return .loading }
        if !elements.contains(where: carriesContent) { return .blank }
        return .ready
    }

    /// Roles that only lay out other nodes: they count as content only with text of their own.
    static let structuralRoles: Set<PerceptionRole> = [
        .application, .window, .other, .scrollView, .list,
    ]

    static func carriesContent(_ element: PerceptionElement) -> Bool {
        if structuralRoles.contains(element.role) {
            return hasText(element.label) || hasText(element.value)
        }
        return hasText(element.accessibilityIdentifier) || hasText(element.label)
            || hasText(element.value) || hasText(element.placeholder)
    }

    static func isLoading(_ element: PerceptionElement, viewport: ScreenRect) -> Bool {
        guard element.role == .progressIndicator,
              isOnScreen(element.frameInScreenPoints, viewport: viewport)
        else { return false }
        // A bar with a value ("50%") is progress the screen shows, not a screen loading. An iOS
        // spinner says "1" (animating) or "0": a busy flag, not progress (iOS 26.2). Labels and
        // other values are never read: they are words in the app's language.
        return !showsProgress(element.value)
    }

    static func showsProgress(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
        else { return false }
        return value != "0" && value != "1"
    }

    /// A node whose left edge is past the screen's left edge while part of it shows, laid over
    /// a node of another branch (neither holds the other). Both carry content, so a background
    /// layer or a carousel peeking at the edge is not a second screen.
    static func isTransitioning(_ elements: [PerceptionElement], viewport: ScreenRect) -> Bool {
        let parents = parentIndices(elements)
        let leaving = elements.indices.filter { index in
            let frame = elements[index].frameInScreenPoints
            return frame.width > 0 && frame.height > 0
                && frame.x < viewport.x - 1 && frame.x + frame.width > viewport.x + 1
                && carriesContent(elements[index])
                && !structuralRoles.contains(elements[index].role)
        }
        guard !leaving.isEmpty else { return false }
        for index in leaving {
            let frame = elements[index].frameInScreenPoints
            for other in elements.indices where other != index {
                let candidate = elements[other]
                guard candidate.frameInScreenPoints.x >= viewport.x - 1,
                      carriesContent(candidate),
                      !structuralRoles.contains(candidate.role),
                      overlaps(frame, candidate.frameInScreenPoints),
                      !isAncestor(index, of: other, parents: parents),
                      !isAncestor(other, of: index, parents: parents)
                else { continue }
                return true
            }
        }
        return false
    }

    private static func overlaps(_ lhs: ScreenRect, _ rhs: ScreenRect) -> Bool {
        let width = min(lhs.x + lhs.width, rhs.x + rhs.width) - max(lhs.x, rhs.x)
        let height = min(lhs.y + lhs.height, rhs.y + rhs.height) - max(lhs.y, rhs.y)
        return width > 1 && height > 1
    }

    private static func isOnScreen(_ frame: ScreenRect, viewport: ScreenRect) -> Bool {
        guard frame.width > 0, frame.height > 0 else { return false }
        let centerX = frame.x + frame.width / 2
        let centerY = frame.y + frame.height / 2
        return centerX >= viewport.x && centerX <= viewport.x + viewport.width
            && centerY >= viewport.y && centerY <= viewport.y + viewport.height
    }

    /// Preorder with depths: each node's parent is the nearest earlier node one level up.
    private static func parentIndices(_ elements: [PerceptionElement]) -> [Int?] {
        var stack: [Int] = []
        var parents: [Int?] = []
        parents.reserveCapacity(elements.count)
        for (index, element) in elements.enumerated() {
            while let last = stack.last, elements[last].depth >= element.depth { stack.removeLast() }
            parents.append(stack.last)
            stack.append(index)
        }
        return parents
    }

    private static func isAncestor(_ ancestor: Int, of index: Int, parents: [Int?]) -> Bool {
        var current = parents[index]
        while let parent = current {
            if parent == ancestor { return true }
            current = parents[parent]
        }
        return false
    }

    private static func hasText(_ text: String?) -> Bool {
        guard let text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
