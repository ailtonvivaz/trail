import Foundation

/// Identifies the application whose fresh perception tree must be used for semantic input.
public enum ApplicationTarget: Sendable, Hashable {
    case foreground
    case identifier(String)

    public init(identifier: String) throws {
        let normalized = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized == identifier,
              !identifier.isEmpty,
              identifier.lengthOfBytes(using: .utf8) <= InputLimits.maximumApplicationIDBytes,
              identifier.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.whitespacesAndNewlines.contains(scalar)
                      && !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Application target requires a valid application identifier."
            )
        }
        self = .identifier(identifier)
    }
}

/// Public, deterministic description of an element. Platform identities never cross this seam.
///
/// Every field narrows the same set (logical AND), in document order:
/// `accessibilityIdentifier` (exact), `label` (exact accessibility label), `value` (free text: an exact
/// identifier first, else label, title, value or placeholder), `role`. `index` then picks the n-th match
/// in document order. A repeated identifier is told apart by adding `label`, `value` or `role`, so none of them is an alternative to the identifier.
public struct ElementQuery: Sendable, Hashable {
    public let value: String?
    /// Matches the element's accessibility label only, never its value or identifier.
    public let label: String?
    public let accessibilityIdentifier: String?
    public let role: PerceptionRole?
    public let index: Int?

    public init(
        value: String? = nil,
        label: String? = nil,
        accessibilityIdentifier: String? = nil,
        role: PerceptionRole? = nil,
        index: Int? = nil
    ) throws {
        guard value != nil || label != nil || accessibilityIdentifier != nil || role != nil else {
            throw TrailError(
                code: .invalidArgument,
                message: "An element query requires a value, label, accessibility identifier, or role."
            )
        }
        if let value {
            try Self.validate(value, field: "value")
        }
        if let label {
            try Self.validate(label, field: "label")
        }
        if let accessibilityIdentifier {
            try Self.validate(accessibilityIdentifier, field: "accessibilityIdentifier")
        }
        if let index, index < 0 {
            throw TrailError(
                code: .invalidArgument,
                message: "Element query index must be zero or greater."
            )
        }
        self.value = value
        self.label = label
        self.accessibilityIdentifier = accessibilityIdentifier
        self.role = role
        self.index = index
    }

    /// The query as the caller wrote it, for messages: `value "Sa"`, `id "btn_x" role button`.
    public var summary: String {
        var parts: [String] = []
        if let value { parts.append("value \"\(value)\"") }
        if let label { parts.append("label \"\(label)\"") }
        if let accessibilityIdentifier { parts.append("id \"\(accessibilityIdentifier)\"") }
        if let role { parts.append("role \(role.rawValue)") }
        if let index { parts.append("index \(index)") }
        return parts.joined(separator: " ")
    }

    private static func validate(_ value: String, field: String) throws {
        guard !value.isEmpty,
              value.lengthOfBytes(using: .utf8) <= InputLimits.maximumSelectorBytes,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Element query is empty, oversized, or contains control characters.",
                details: [.init(key: "field", value: field)]
            )
        }
    }
}

/// Snapshot-bound identity used only while grounding one action inside the Runtime.
struct ElementReference: Sendable, Hashable {
    let snapshotID: String
    let generation: UInt64
    let elementID: String
    let stableID: String
}

struct ResolvedElementQuery: Sendable, Hashable {
    let reference: ElementReference
    let element: PerceptionElement
    let nativeTarget: ElementTarget
    /// What the platform needs to act on this exact element without resolving it again.
    let grounding: GroundedElement
    /// The element's exact text, or the tolerant fallback.
    let matchedBy: ElementMatchKind
}

/// The one element resolver: what a query names in a snapshot is what input acts on.
///
/// Order of the rules, each one from a measured failure:
/// 1. Matches in document order (the snapshot's preorder), so `index` means the n-th match the
///    caller reads in the snapshot, never the n-th after a ranking it cannot see (#17).
/// 2. Without `index`, several matches are narrowed to the ones on screen, then to the ones that
///    act (a label usually names a control and its own text). Only a tie that survives both is
///    `target_ambiguous`.
/// 3. The chosen element must be actionable here and now, and the refusal says why
///    (`reason=target_not_hittable`, `cause=disabled|zero_size|no_activation_point|offscreen`), so a caller never gets `performed` for a
///    tap that could not land (#2) nor an unexplained refusal (#6).
///
/// Only when the exact search finds nothing, text is compared trimmed, NFC and without case
/// (`ElementTextMatching`). A tolerant match is acted on only when the same narrowing leaves one
/// element; an index can confirm it (`0`) but never choose among loose matches.
enum ElementQueryResolver {
    /// Roles that do something when tapped. Unknown roles (`other`) are not proof of inertness,
    /// but they never win a tie against a role that is known to act.
    static let actionableRoles: Set<PerceptionRole> = [
        .button, .textField, .secureTextField, .textArea, .searchField, .switch, .slider, .link,
        .tab, .picker, .menuItem, .key, .listItem,
    ]

    /// What one query selects in one snapshot, before any actionability check. Shared by input
    /// grounding and by the element wait, so both pick the same element.
    enum Selection: Sendable, Hashable {
        /// `candidateCount` is non-zero when an index asked for more matches than there are.
        case notFound(candidateCount: Int)
        /// More than one element survives the narrowing. `matchedBy` says which search left them.
        case ambiguous(candidateCount: Int, matchedBy: ElementMatchKind)
        case found(PerceptionElement, candidateCount: Int, matchedBy: ElementMatchKind)
    }

    static func select(_ query: ElementQuery, in snapshot: PerceptionSnapshot) -> Selection {
        let (candidates, matchedBy) = candidates(for: query, in: snapshot)
        guard !candidates.isEmpty else { return .notFound(candidateCount: 0) }
        if let index = query.index, matchedBy == .exact {
            guard candidates.indices.contains(index) else {
                return .notFound(candidateCount: candidates.count)
            }
            return .found(candidates[index], candidateCount: candidates.count, matchedBy: .exact)
        }
        if let index = query.index, index != 0 {
            return .notFound(candidateCount: candidates.count)
        }
        if candidates.count == 1 {
            return .found(candidates[0], candidateCount: 1, matchedBy: matchedBy)
        }
        let onScreen = candidates.filter { isOnScreen($0, geometry: snapshot.geometry) }
        let pool = onScreen.isEmpty ? candidates : onScreen
        if pool.count == 1 {
            return .found(pool[0], candidateCount: candidates.count, matchedBy: matchedBy)
        }
        let acting = pool.filter(acts)
        guard acting.count == 1 else {
            return .ambiguous(
                candidateCount: acting.isEmpty ? pool.count : acting.count,
                matchedBy: matchedBy
            )
        }
        return .found(acting[0], candidateCount: candidates.count, matchedBy: matchedBy)
    }

    /// Who draws the system surface over the app, when the snapshot has one: the `systemOwner` of
    /// its last (frontmost) window. The one rule behind `system_overlay_present` on a tap and the
    /// `systemOverlay` state of an element wait. Structural: the window says it, never its text.
    static func systemOverlayOwner(in snapshot: PerceptionSnapshot) -> String? {
        snapshot.elements.last(where: { $0.role == .window && $0.systemOwner != nil })?.systemOwner
    }

    static func resolve(
        _ query: ElementQuery,
        in snapshot: PerceptionSnapshot
    ) throws -> ResolvedElementQuery {
        let selected: PerceptionElement
        let matchedBy: ElementMatchKind
        switch select(query, in: snapshot) {
        case let .notFound(candidateCount):
            // A system surface over the app (its window carries `systemOwner`) hides the app: a
            // target that is not among the surface's own elements cannot be reached until the
            // agent acts on the surface, which it reads and targets like any other element.
            if candidateCount == 0, let owner = systemOverlayOwner(in: snapshot) {
                throw TrailError(
                    code: .systemOverlayPresent,
                    message: "A system surface from \(owner) covers the app, so the element cannot be reached. "
                        + "Its elements are in the snapshot: act on one of them first.",
                    details: [
                        .init(key: "snapshotId", value: snapshot.snapshotID),
                        .init(key: "systemOwner", value: owner),
                    ]
                )
            }
            throw notFound(query: query, snapshot: snapshot, candidateCount: candidateCount)
        case let .ambiguous(candidateCount, .tolerant):
            throw ElementTextMatching.ambiguousTolerantMatch(
                candidateCount: candidateCount,
                details: [.init(key: "snapshotId", value: snapshot.snapshotID)]
            )
        case let .ambiguous(candidateCount, .exact):
            throw TrailError(
                code: .targetAmbiguous,
                message: """
                The element query matched more than one element that can act. Add an \
                index, a label, a role, or an accessibility identifier.
                """,
                details: [
                    .init(key: "snapshotId", value: snapshot.snapshotID),
                    .init(key: "candidateCount", value: String(candidateCount)),
                    .init(key: "matchedBy", value: ElementMatchKind.exact.rawValue),
                ]
            )
        case let .found(element, _, kind):
            selected = element
            matchedBy = kind
        }
        try requireActionable(selected, in: snapshot)
        let target = try uncoveredTarget(selected, in: snapshot)
        if target != selected { try requireActionable(target, in: snapshot) }
        return ResolvedElementQuery(
            reference: ElementReference(
                snapshotID: snapshot.snapshotID,
                generation: snapshot.generation,
                elementID: target.elementID,
                stableID: target.stableID
            ),
            element: target,
            nativeTarget: try nativeTarget(for: target, in: snapshot),
            grounding: grounding(for: target, in: snapshot),
            matchedBy: matchedBy
        )
    }

    /// What the tap's covering rule says about `element` (the element wait reads the same rule): the element a
    /// tap reaches (itself, or its container's hit area), or the description of what covers it.
    static func treeCoverage(
        of element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) -> (target: PerceptionElement, coveredBy: String?) {
        do {
            return (try uncoveredTarget(element, in: snapshot), nil)
        } catch let error as TrailError {
            return (element, error.details.first { $0.key == "cause" }?.value ?? error.code.rawValue)
        } catch {
            return (element, String(describing: type(of: error)))
        }
    }

    /// Candidates in document order, and which search found them. Each present field narrows the
    /// set. The tolerant search runs only when the exact one found nothing and the query
    /// names text (`label` or `value`); identifiers always compare exactly.
    static func candidates(
        for query: ElementQuery,
        in snapshot: PerceptionSnapshot
    ) -> ([PerceptionElement], ElementMatchKind) {
        // Exact text matches whole, or as the cut form the agent projection showed
        // (`AgentTextClip`): a long label copied from a snapshot must still find its element.
        let exactMatches = candidates(
            for: query,
            in: snapshot,
            label: ElementTextMatching.exact,
            text: { AgentTextClip.matches($0, query: $1) }
        )
        guard exactMatches.isEmpty, query.label != nil || query.value != nil else {
            return (exactMatches, .exact)
        }
        return (
            candidates(
                for: query,
                in: snapshot,
                label: ElementTextMatching.tolerant,
                text: ElementTextMatching.tolerant
            ),
            .tolerant
        )
    }

    private static func candidates(
        for query: ElementQuery,
        in snapshot: PerceptionSnapshot,
        label labelMatches: (String?, String) -> Bool,
        text textMatches: (String?, String) -> Bool
    ) -> [PerceptionElement] {
        var pool = snapshot.elements
        if let role = query.role {
            pool = pool.filter { $0.role == role }
        }
        if let identifier = query.accessibilityIdentifier {
            pool = pool.filter { exact($0.accessibilityIdentifier, identifier) }
        }
        if let label = query.label {
            pool = pool.filter { labelMatches($0.label, label) }
        }
        if let value = query.value {
            // Free text names an identifier first, as before; with an explicit identifier it can
            // only narrow by what the element shows.
            if query.accessibilityIdentifier == nil {
                let identifiers = pool.filter { exact($0.accessibilityIdentifier, value) }
                if !identifiers.isEmpty { return identifiers }
            }
            pool = pool.filter { element in
                [element.label, element.title, element.value, element.placeholder]
                    .contains { textMatches($0, value) }
            }
        }
        return pool
    }

    /// The projection's rule (`AgentPerceptionProjector.placement`), on the point the tap
    /// touches: the activation point when the element gives one, else its centre. A tolerance
    /// past the edge would let a tap aim off the screen.
    static func isOnScreen(_ element: PerceptionElement, geometry: ScreenGeometry) -> Bool {
        let viewport = geometry.viewportInScreenPoints
        guard case .onScreen = AgentPerceptionProjector.placement(of: element.frameInScreenPoints, in: viewport)
        else { return false }
        guard let activation = element.activationPointInScreenPoints else { return true }
        return AgentPerceptionProjector.placement(of: activation, in: viewport) == .onScreen
    }

    static func acts(_ element: PerceptionElement) -> Bool {
        element.enabled && actionableRoles.contains(element.role)
    }

    private static func normalizedCenter(
        of element: PerceptionElement,
        geometry: ScreenGeometry
    ) -> (x: Double, y: Double)? {
        let frame = element.frameInScreenPoints
        let viewport = geometry.viewportInScreenPoints
        guard !frame.isEmpty, viewport.width > 0, viewport.height > 0 else { return nil }
        return (
            (frame.x + frame.width / 2 - viewport.x) / viewport.width,
            (frame.y + frame.height / 2 - viewport.y) / viewport.height
        )
    }

    private static func requireActionable(
        _ element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) throws {
        var details: [TrailErrorDetail] = [
            .init(key: "snapshotId", value: snapshot.snapshotID),
            .init(key: "elementId", value: element.elementID),
        ]
        guard element.enabled else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The element is disabled, so a tap would do nothing.",
                details: details + [
                    .init(key: "reason", value: TapRefusalReason.notHittable),
                    .init(key: "cause", value: "disabled"),
                ]
            )
        }
        guard let center = normalizedCenter(of: element, geometry: snapshot.geometry) else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The element has no frame on screen, so there is no point to activate it.",
                details: details + [
                    .init(key: "reason", value: TapRefusalReason.notHittable),
                    .init(key: "cause", value: element.frameInScreenPoints.isEmpty ? "zero_size" : "no_activation_point"),
                ]
            )
        }
        guard isOnScreen(element, geometry: snapshot.geometry) else {
            details += [
                .init(key: "reason", value: TapRefusalReason.notHittable),
                .init(key: "cause", value: "offscreen"),
                .init(key: "x", value: String(format: "%.3f", center.x)),
                .init(key: "y", value: String(format: "%.3f", center.y)),
            ]
            throw TrailError(
                code: .targetNotActionable,
                message: String(
                    format: "The element is off screen (centre at x=%.3f, y=%.3f); scroll it into view first.",
                    center.x,
                    center.y
                ),
                details: details
            )
        }
    }

    /// An element drawn later in the tree (preorder is back-to-front: a tab bar, an overlay, the
    /// keyboard come after the content) whose frame holds the target's activation point takes the
    /// touch. The platform hit-test does not always see it: on iOS the accessibility hit-test
    /// answers the cell under a SwiftUI overlay while the touch reaches the overlay (measured
    /// on the sample Hit-test fixture). Only elements that act count, so a transparent
    /// container listed late cannot block a tap.
    /// The element a tap on `element` reaches: `element` itself, or the hit area drawn over it
    /// inside its own container (a card whose text sits under the card's clickable surface, as
    /// Compose draws a `clickable` card on Android). Anything else drawn over it refuses.
    private static func uncoveredTarget(
        _ element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) throws -> PerceptionElement {
        do {
            try requireUncovered(element, in: snapshot)
            return element
        } catch let error as CoveredError {
            guard let cover = snapshot.elements.first(where: { $0.elementID == error.coveringElementID }),
                  !acts(element),
                  isHitArea(cover, of: element, in: snapshot)
            else { throw error.trailError }
            do {
                try requireUncovered(cover, in: snapshot)
            } catch let coverError as CoveredError {
                throw coverError.trailError
            }
            return cover
        }
    }

    /// `cover` holds all of `element` and lives in the subtree of `element`'s container: it is
    /// that container's surface to touch, not something laid over it from elsewhere (a tab bar,
    /// an overlay, a sheet).
    private static func isHitArea(
        _ cover: PerceptionElement,
        of element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) -> Bool {
        let elements = snapshot.elements
        guard let elementIndex = elements.firstIndex(of: element),
              let coverIndex = elements.firstIndex(of: cover),
              let parentIndex = elements[..<elementIndex].lastIndex(where: { $0.depth < element.depth })
        else { return false }
        let parentDepth = elements[parentIndex].depth
        guard coverIndex > parentIndex,
              !elements[(parentIndex + 1) ... coverIndex].contains(where: { $0.depth <= parentDepth })
        else { return false }
        let inner = element.frameInScreenPoints
        let outer = cover.frameInScreenPoints
        return inner.x >= outer.x && inner.y >= outer.y
            && inner.x + inner.width <= outer.x + outer.width
            && inner.y + inner.height <= outer.y + outer.height
    }

    private struct CoveredError: Error {
        let coveringElementID: String
        let trailError: TrailError
    }

    /// The coverage items of a snapshot: the system keyboard (every element of it, by identity:
    /// the container, its keys, loose keys from the host source, the globe row) and a bar of
    /// sibling tabs cover as one piece (same as the tree's `coveredBy`), so a refusal names the
    /// keyboard or the tab bar, never a key or suggestion. Bars of fixed chrome
    /// (`CoverageRule.markingBars`) cover with their whole frame.
    static func coverageItems(in snapshot: PerceptionSnapshot) -> [CoverageRule.Item] {
        let positions = Dictionary(
            snapshot.elements.enumerated().map { ($0.element.elementID, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        return CoverageRule.joiningKeyboard(
            CoverageRule.markingBars(CoverageRule.joiningTabBars(
                snapshot.elements.map {
                    CoverageRule.Item(
                        frame: $0.frameInScreenPoints,
                        activationPoint: $0.activationPointInScreenPoints,
                        depth: $0.depth,
                        acts: acts($0)
                    )
                },
                tabParent: snapshot.elements.map { element in
                    element.role == .tab ? element.parentElementID.flatMap { positions[$0] } : nil
                },
                parent: snapshot.elements.map { element in
                    element.parentElementID.flatMap { positions[$0] }
                }
            ), viewport: snapshot.geometry.viewportInScreenPoints),
            members: AgentPerceptionProjector.keyboardMembers(in: snapshot.elements)
        )
    }

    /// "keyboard" or "tab bar" when the cover is one of those surfaces, or the bar that holds a
    /// tab bar's tabs.
    private static func coverSurface(
        _ items: [CoverageRule.Item], at index: Int, structure: CoverageRule.Structure? = nil
    ) -> String? {
        switch items[index].surface {
        case CoverageRule.keyboardSurface?: return "keyboard"
        // Only tab bars number surfaces from zero; a member may report `button`.
        case _?: return "tab bar"
        case nil:
            guard items[index].bar,
                  CoverageRule.surface(inSubtreeOf: index, in: items, structure: structure) != nil
            else { return nil }
            return "tab bar"
        }
    }

    private static func coverName(
        _ items: [CoverageRule.Item], at index: Int, element: PerceptionElement,
        structure: CoverageRule.Structure? = nil
    ) -> String {
        coverSurface(items, at: index, structure: structure)
            ?? element.label ?? element.accessibilityIdentifier ?? element.role.rawValue
    }

    /// What is drawn over each control's activation point, by element id: "keyboard", "tab bar",
    /// or the cover's name. The tap's `covered` refusal reads the same rule; a covered control is
    /// not tappable until the cover moves.
    public static func covers(in snapshot: PerceptionSnapshot, of elementIDs: Set<String>) -> [String: String] {
        let items = coverageItems(in: snapshot)
        let structure = CoverageRule.Structure(items)
        var result: [String: String] = [:]
        for (position, element) in snapshot.elements.enumerated()
        where acts(element) && elementIDs.contains(element.elementID) {
            guard let cover = CoverageRule.coveringIndex(of: position, in: items, structure: structure) else { continue }
            result[element.elementID] = coverName(items, at: cover, element: snapshot.elements[cover], structure: structure)
        }
        return result
    }

    private static func requireUncovered(
        _ element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) throws {
        guard let start = snapshot.elements.firstIndex(of: element) else { return }
        let items = coverageItems(in: snapshot)
        if let coverIndex = CoverageRule.coveringIndex(of: start, in: items) {
            let later = snapshot.elements[coverIndex]
            let surface = coverSurface(items, at: coverIndex)
            let cover = coverName(items, at: coverIndex, element: later)
            let message = if let surface {
                """
                The \(surface) is drawn over the element at the point that would activate it, so \
                the tap would land on it instead. \(surface == "keyboard"
                    ? "Dismiss the keyboard or scroll the element above it"
                    : "Scroll the element above the tab bar"), then ask again.
                """
            } else {
                """
                "\(cover)" is drawn over the element at the point that would activate it, so the \
                tap would land on it instead. Scroll the element into the clear or dismiss what \
                covers it, then ask again.
                """
            }
            throw CoveredError(coveringElementID: later.elementID, trailError: TrailError(
                code: .targetNotActionable,
                message: message,
                details: [
                    .init(key: "snapshotId", value: snapshot.snapshotID),
                    .init(key: "elementId", value: element.elementID),
                    .init(key: "reason", value: TapRefusalReason.covered),
                    .init(key: "cause", value: cover),
                    .init(key: "coveringElementId", value: later.elementID),
                ]
            ))
        }
    }

    static func grounding(
        for element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) -> GroundedElement {
        let signature = ElementSignature(element)
        var descendants: [ElementSignature] = []
        var accessibilityHint = element.accessibilityHint
        let elements = snapshot.elements
        if let start = elements.firstIndex(of: element) {
            let after = elements[(start + 1)...]
            let end = after.firstIndex { $0.depth <= element.depth } ?? elements.endIndex
            descendants = after[..<end].map(ElementSignature.init)
            if let hint = accessibilityHint {
                // If the tree already reports the text independently at this location, it is
                // ambiguous with the hit. Do not attribute it to the button's folded content.
                let isCompetingText: (PerceptionElement) -> Bool = {
                    GroundedElement.isHintText(ElementSignature($0), of: signature, text: hint.text)
                }
                if elements[..<start].contains(where: isCompetingText)
                    || elements[end...].contains(where: isCompetingText)
                {
                    accessibilityHint = nil
                }
            }
        }
        return GroundedElement(
            elementID: element.elementID,
            signature: signature,
            activationPointInScreenPoints: element.activationPointInScreenPoints,
            enabled: element.enabled,
            focused: element.focused,
            placeholder: element.placeholder,
            descendants: descendants,
            keyboardShown: keyboardShown(in: snapshot),
            accessibilityHint: accessibilityHint
        )
    }

    /// See `GroundedElement.keyboardShown`.
    static func keyboardShown(in snapshot: PerceptionSnapshot) -> Bool? {
        if snapshot.elements.contains(where: { $0.role == .key || $0.role == .keyboard }) {
            return true
        }
        return snapshot.truncated || snapshot.omittedElementCount > 0 ? nil : false
    }

    private static func exact(_ candidate: String?, _ query: String) -> Bool {
        candidate?.precomposedStringWithCanonicalMapping
            == query.precomposedStringWithCanonicalMapping
    }

    private static func nativeTarget(
        for element: PerceptionElement,
        in snapshot: PerceptionSnapshot
    ) throws -> ElementTarget {
        if let identifier = element.accessibilityIdentifier {
            return try narrowedTarget(
                candidates: snapshot.elements.filter {
                    $0.accessibilityIdentifier == identifier && $0.role == element.role
                },
                selected: element
            ) { ordinal in
                try ElementTarget(
                    accessibilityIdentifier: identifier,
                    role: element.role,
                    ordinal: ordinal
                )
            }
        }
        if let label = element.label {
            return try narrowedTarget(
                candidates: snapshot.elements.filter {
                    $0.label == label && $0.role == element.role
                },
                selected: element
            ) { ordinal in
                try ElementTarget(label: label, role: element.role, ordinal: ordinal)
            }
        }
        if let title = element.title {
            return try narrowedTarget(
                candidates: snapshot.elements.filter {
                    $0.title == title && $0.role == element.role
                },
                selected: element
            ) { ordinal in
                try ElementTarget(title: title, role: element.role, ordinal: ordinal)
            }
        }
        if let value = element.value ?? element.placeholder {
            return try narrowedTarget(
                candidates: snapshot.elements.filter {
                    ($0.value == value || $0.placeholder == value) && $0.role == element.role
                },
                selected: element
            ) { ordinal in
                try ElementTarget(text: value, role: element.role, ordinal: ordinal)
            }
        }
        let peers = snapshot.elements.filter { $0.role == element.role }
        guard let ordinal = peers.firstIndex(of: element) else {
            throw TrailError(code: .internal, message: "The resolved element left its snapshot.")
        }
        return try ElementTarget(role: element.role, ordinal: ordinal)
    }

    private static func narrowedTarget(
        candidates: [PerceptionElement],
        selected: PerceptionElement,
        make: (Int?) throws -> ElementTarget
    ) throws -> ElementTarget {
        guard let offset = candidates.firstIndex(of: selected) else {
            throw TrailError(code: .internal, message: "The resolved element left its snapshot.")
        }
        return try make(candidates.count > 1 ? offset : nil)
    }

    /// The refusal names the query it looked for: a caller who swapped two arguments (`fill`
    /// takes the text before the element) sees which one was taken for the element.
    private static func notFound(query: ElementQuery, snapshot: PerceptionSnapshot, candidateCount: Int) -> TrailError {
        var message = candidateCount == 0
            ? "No element matches \(query.summary) in the fresh perception snapshot."
            : "\(query.summary) matched \(candidateCount) element(s), fewer than the requested index."
        var details: [TrailErrorDetail] = [
            .init(key: "snapshotId", value: snapshot.snapshotID),
            .init(key: "candidateCount", value: String(candidateCount)),
            .init(key: "query", value: query.summary),
        ]
        // iOS leaves out of the accessibility tree what the keyboard hides (measured:
        // the fields and buttons behind it are gone, not reported as covered), so with the
        // keyboard up a missing element may just be under it.
        if AgentPerceptionProjector.keyboardVisible(in: snapshot) == true {
            message += " The keyboard is up and what sits behind it can be missing from the snapshot: "
                + "dismiss the keyboard, or scroll the element above it, then ask again."
            details.append(.init(key: "keyboardVisible", value: "true"))
        }
        return TrailError(code: .targetNotFound, message: message, details: details)
    }
}
