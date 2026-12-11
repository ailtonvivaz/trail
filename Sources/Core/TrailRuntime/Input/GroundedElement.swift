import Foundation

/// How an element reads to someone comparing two observations of the screen: what a hit-test
/// returned against what the snapshot held.
public struct ElementSignature: Sendable, Hashable {
    public let role: PerceptionRole
    /// The platform's own role name (`AXButton`), for an identity check across trees.
    public let platformRole: String
    public let accessibilityIdentifier: String?
    public let label: String?
    public let value: String?
    public let frameInScreenPoints: ScreenRect

    public init(
        role: PerceptionRole,
        platformRole: String,
        accessibilityIdentifier: String? = nil,
        label: String? = nil,
        value: String? = nil,
        frameInScreenPoints: ScreenRect
    ) {
        self.role = role
        self.platformRole = platformRole
        self.accessibilityIdentifier = accessibilityIdentifier
        self.label = label
        self.value = value
        self.frameInScreenPoints = frameInScreenPoints
    }

    init(_ element: PerceptionElement) {
        self.init(
            role: element.role,
            platformRole: element.platformRole,
            accessibilityIdentifier: element.accessibilityIdentifier,
            label: element.label,
            value: element.value,
            frameInScreenPoints: element.frameInScreenPoints
        )
    }
}

/// Accessibility help declared by a control, with the process that supplied it.
public struct ElementAccessibilityHint: Sendable, Hashable {
    public let text: String
    public let processID: Int64

    public init(text: String, processID: Int64) {
        self.text = text
        self.processID = processID
    }
}

/// Where a platform should act on the element the Runtime resolved, read from the same snapshot
/// the caller sees. A platform that grounds in the Runtime acts on this and never resolves the
/// query again, so the element a snapshot shows and the element a tap reaches are the same one.
public struct GroundedElement: Sendable, Hashable {
    public let elementID: String
    public let signature: ElementSignature
    /// Where the platform itself would activate the element; absent when it exposes none.
    public let activationPointInScreenPoints: ScreenPoint?
    public let enabled: Bool
    public let focused: Bool?
    public let placeholder: String?
    /// The element's own subtree, in preorder. A hit-test that lands on a child (the text inside
    /// a button) still lands on the element.
    public let descendants: [ElementSignature]
    /// The element's own ancestors (excluding root application/window containers). A hit-test that
    /// resolves to an accessible wrapper enclosing this element still lands on the element, never
    /// covering it from above.
    public let ancestors: [ElementSignature]
    /// Text the platform attached to the control as accessibility help.
    let accessibilityHint: ElementAccessibilityHint?
    /// Whether the snapshot the element was grounded in shows the system keyboard: `true` when
    /// it has a keyboard or a key, `false` when it is complete and has neither, `nil` when a
    /// limit cut the snapshot and the keyboard may be in the part left out. Typing asks this
    /// instead of reading the screen a second time.
    public let keyboardShown: Bool?

    public init(
        elementID: String,
        signature: ElementSignature,
        activationPointInScreenPoints: ScreenPoint?,
        enabled: Bool,
        focused: Bool?,
        placeholder: String?,
        descendants: [ElementSignature],
        ancestors: [ElementSignature] = [],
        keyboardShown: Bool? = nil,
        accessibilityHint: ElementAccessibilityHint? = nil
    ) {
        self.elementID = elementID
        self.signature = signature
        self.activationPointInScreenPoints = activationPointInScreenPoints
        self.enabled = enabled
        self.focused = focused
        self.placeholder = placeholder
        self.descendants = descendants
        self.ancestors = ancestors
        self.keyboardShown = keyboardShown
        self.accessibilityHint = accessibilityHint
    }

    /// Whether what a hit-test found at the activation point is this element (or its content).
    ///
    /// Compares the target and its known subtree before considering folded accessibility content.
    public func isHit(by occupant: ElementSignature, accessibilityProcessID: Int64? = nil) -> Bool {
        if signature == occupant || Self.sameIdentity(signature, occupant) { return true }
        if descendants.contains(where: {
            $0.frameInScreenPoints == occupant.frameInScreenPoints
                && ($0 == occupant || Self.sameIdentity($0, occupant))
        }) { return true }
        if ancestors.contains(where: {
            $0.frameInScreenPoints == occupant.frameInScreenPoints
                && ($0 == occupant || Self.sameIdentity($0, occupant))
        }) { return true }
        if Self.isContentPart(occupant, of: signature) { return true }
        if let hint = accessibilityHint, hint.processID > 0, hint.processID == accessibilityProcessID,
           Self.nonEmpty(occupant.accessibilityIdentifier) == nil,
           Self.isHintText(occupant, of: signature, text: hint.text)
        {
            return true
        }
        // A nameless accessibility wrapper can describe the same box. An identified sibling,
        // a sheet or a different control can occupy that exact box too.
        guard occupant.role == .other,
              Self.nonEmpty(occupant.label) == nil,
              Self.nonEmpty(occupant.accessibilityIdentifier) == nil,
              Self.nonEmpty(occupant.value) == nil
        else { return false }
        return Self.intersectionOverUnion(signature.frameInScreenPoints, occupant.frameInScreenPoints) >= 0.5
    }

    /// React Native can expose the subtitle as a separate static-text hit while the button's
    /// navigation entry carries it only as accessibility help. Require an exact, contained hit.
    static func isHintText(_ occupant: ElementSignature, of element: ElementSignature, text: String) -> Bool {
        guard element.role == .button, occupant.role == .text, let hint = nonEmpty(text) else { return false }
        return (nonEmpty(occupant.label) ?? nonEmpty(occupant.value)) == hint
            && contains(element.frameInScreenPoints, occupant.frameInScreenPoints)
    }

    /// A text or image lying inside the element is its own content (a cell's title, a button's
    /// icon), even when the tree read leaves the element's parts out: it takes no touch, so the
    /// tap reaches the element. A text counts only when the element's label says it (a whole
    /// element's label is its parts' text): a toast's label over a cell is not the cell's and
    /// covers it. Any image inside counts. Anything interactive, or
    /// reaching outside the element, still covers it.
    static func isContentPart(_ occupant: ElementSignature, of element: ElementSignature) -> Bool {
        guard contains(element.frameInScreenPoints, occupant.frameInScreenPoints) else { return false }
        switch occupant.role {
        case .text:
            guard let text = nonEmpty(occupant.label) ?? nonEmpty(occupant.value) else { return false }
            return nonEmpty(element.label)?.localizedCaseInsensitiveContains(text) == true
        case .image:
            // An icon-only button's image is named by its symbol ("chevron.backward"), not by the
            // button's label, and sits on the activation point: any image inside counts.
            return true
        default:
            return false
        }
    }

    private static func contains(_ frame: ScreenRect, _ part: ScreenRect) -> Bool {
        !part.isEmpty && part.x >= frame.x && part.y >= frame.y
            && part.x + part.width <= frame.x + frame.width
            && part.y + part.height <= frame.y + frame.height
    }

    public static func sameIdentity(_ lhs: ElementSignature, _ rhs: ElementSignature) -> Bool {
        if let identifier = nonEmpty(lhs.accessibilityIdentifier),
           let other = nonEmpty(rhs.accessibilityIdentifier)
        {
            return identifier == other
        }
        if let label = nonEmpty(lhs.label), let other = nonEmpty(rhs.label) {
            return label == other && lhs.platformRole == rhs.platformRole
        }
        return false
    }

    static func intersectionOverUnion(_ lhs: ScreenRect, _ rhs: ScreenRect) -> Double {
        let left = max(lhs.x, rhs.x)
        let top = max(lhs.y, rhs.y)
        let right = min(lhs.x + lhs.width, rhs.x + rhs.width)
        let bottom = min(lhs.y + lhs.height, rhs.y + rhs.height)
        guard right > left, bottom > top else { return 0 }
        let intersection = (right - left) * (bottom - top)
        let union = lhs.width * lhs.height + rhs.width * rhs.height - intersection
        return union > 0 ? intersection / union : 0
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return text
    }
}

/// Who resolves an element-scoped action against the screen.
public enum ElementGrounding: Sendable, Hashable {
    /// The platform resolves the query on its own surface (Android's Runner does it on device).
    case platform
    /// The Runtime resolves it against the Perception snapshot and hands the platform a
    /// `GroundedElement`: Perception and input read the same tree (iOS, host accessibility tree).
    case runtime
}
