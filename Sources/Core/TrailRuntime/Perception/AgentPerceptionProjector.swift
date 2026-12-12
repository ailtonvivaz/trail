import Foundation

/// The one rule for text the agent reads cut short, and for matching a query against it.
///
/// Only the agent projection cuts text: the canonical snapshot, grounding and every match keep
/// the whole string. A query may repeat either the whole text or exactly the cut form the agent
/// was shown (the first 79 characters and `…`), so copying a long label from a snapshot works.
public enum AgentTextClip {
    /// Longest text the agent projection shows, in characters (grapheme clusters), as the lean
    /// render does.
    public static let maximumCharacters = 80
    public static let ellipsis: Character = "…"

    /// `text` cut to `limit` characters, the last one being `…`; `clipped` says whether it was cut.
    public static func clip(
        _ text: String,
        limit: Int = maximumCharacters
    ) -> (text: String, clipped: Bool) {
        precondition(limit > 1)
        guard text.count > limit else { return (text, false) }
        return (String(text.prefix(limit - 1)) + String(ellipsis), true)
    }

    /// Whether `query` names `candidate`: the same text, or the cut form of it the agent saw.
    /// Compared in canonical composition so an accent typed decomposed still matches.
    public static func matches(_ candidate: String?, query: String) -> Bool {
        guard let candidate else { return false }
        let whole = candidate.precomposedStringWithCanonicalMapping
        let wanted = query.precomposedStringWithCanonicalMapping
        if whole == wanted { return true }
        guard wanted.last == ellipsis else { return false }
        let shown = clip(whole)
        return shown.clipped && shown.text == wanted
    }
}

/// A deterministic, agent-facing projection of the canonical perception snapshot.
///
/// The canonical snapshot remains the source of truth for grounding. This projector removes
/// low-signal scaffolding, keeps only what is on screen (the rest becomes `offscreen` hints with no
/// element), cuts long text with a mark, and bounds element/byte volume. `truncated` means a budget
/// cut useful content — never that scaffolding (or the system keyboard, see `keyboardVisible`) was
/// filtered on purpose.
public struct AgentPerceptionProjector: Sendable {
    public struct Budget: Sendable, Hashable {
        public static let `default` = Budget(
            maximumElements: 128,
            maximumEncodedBytes: 24 * 1_024,
            maximumTextCharacters: AgentTextClip.maximumCharacters
        )

        public let maximumElements: Int
        public let maximumEncodedBytes: Int
        public let maximumTextCharacters: Int

        public init(
            maximumElements: Int,
            maximumEncodedBytes: Int,
            maximumTextCharacters: Int
        ) {
            precondition(maximumElements > 0)
            precondition(maximumEncodedBytes > 0)
            precondition(maximumTextCharacters > 1)
            self.maximumElements = maximumElements
            self.maximumEncodedBytes = maximumEncodedBytes
            self.maximumTextCharacters = maximumTextCharacters
        }
    }

    /// Truncation reasons this projection adds after the source's own (`source:<reason>`).
    public enum TruncationCause: String, Sendable, CaseIterable {
        /// More useful on-screen elements than `maximumElements`.
        case elementBudget = "element_budget"
        /// The encoded snapshot would exceed `maximumEncodedBytes`.
        case byteBudget = "byte_budget"
    }

    /// Slack, in points, around the viewport for a centre that only rounding puts outside it. A
    /// wider tolerance (1%, about 9 pt on a phone) would count a row whose centre lay past the bottom edge, under
    /// the tab bar, as on screen; the tap there lands outside the screen (seen with
    /// `multi-touch.entry` at y 850–902 on an 874 pt screen, centre y = 1.002).
    static let onScreenSlackPoints = 0.5
    /// Labels listed per off-screen side, so the hint stays frugal.
    public static let maximumOffscreenLabels = 5

    private let budget: Budget
    private let layers: Set<PerceptionLayer>

    public init(budget: Budget = .default, layers: Set<PerceptionLayer> = []) {
        self.budget = budget
        self.layers = layers
    }

    public func project(_ source: PerceptionSnapshot) -> PerceptionSnapshot {
        let viewport = source.geometry.viewportInScreenPoints
        var onScreen: [PerceptionElement] = []
        var offscreen = OffscreenCollector(
            maximumLabels: Self.maximumOffscreenLabels,
            maximumTextCharacters: budget.maximumTextCharacters
        )
        // The system keyboard is ambient state, not content: its keys would spend the element
        // budget on letters. They leave `elements` and the
        // off-screen hints, and `keyboardVisible` says the keyboard is up.
        // The `keyboard` layer keeps its keys as elements; `offscreen` keeps what lies past the
        // viewport as elements that say their side, instead of the summary line.
        let keyboard = Self.systemKeyboardElementIDs(in: source.elements)
        let keyboardVisible = Self.keyboardVisible(in: source, keyboard: keyboard)
        let keepsKeyboard = layers.contains(.keyboard)
        var sides: [String: PerceptionOffscreenSide] = [:]
        for element in source.elements
        where isUseful(element) && (keepsKeyboard || !keyboard.contains(element.elementID)) {
            switch Self.placement(of: element.frameInScreenPoints, in: viewport) {
            case .onScreen:
                onScreen.append(element)
            case let .offscreen(side):
                if layers.contains(.offscreen) {
                    sides[element.elementID] = side
                    onScreen.append(element)
                } else {
                    offscreen.add(element, side: side)
                }
            case .unplaceable:
                continue
            }
        }
        // What blocks each control's tap, by the tap's own rule, read on the whole source, for the
        // candidates only (a cover scan per control would grow with the whole tree).
        let covers = ElementQueryResolver.covers(in: source, of: Set(onScreen.map(\.elementID)))
        func shaped(_ element: PerceptionElement, index: Int) -> PerceptionElement {
            compact(
                element,
                index: index,
                offscreen: sides[element.elementID],
                coveredBy: keyboard.contains(element.elementID) ? nil : covers[element.elementID]
            )
        }
        let hints = offscreen.hints

        // One entry per distinct useful element, in document order.
        var seen = Set<String>()
        let distinct = onScreen.filter { seen.insert(deduplicationKey($0)).inserted }
        // When everything fits nothing moves. When it does not, controls go in first and the rest
        // fills what is left, so a long run of repeated cells (a grid's 600 cells ahead of its
        // Continue button, measured on a production Android app) cannot push the screen's actions out. The
        // order is structural (the platform role), never the elements' text; the output keeps
        // document order either way.
        let priority = distinct.indices.filter { Self.isPriority(distinct[$0]) }
            + distinct.indices.filter { !Self.isPriority(distinct[$0]) }
        var chosen: [Int] = []
        chosen.reserveCapacity(min(distinct.count, budget.maximumElements))
        var causes: [TruncationCause] = []
        // Bytes are counted in the agent wire form (`wireSize(of:)`): the envelope of a
        // truncated snapshot, plus each chosen element and its separator.
        let envelope = encodedSize(snapshot(
            from: source,
            elements: [],
            offscreen: hints,
            keyboardVisible: keyboardVisible,
            omittedElementCount: distinct.count,
            causes: [.byteBudget]
        ))
        var spent = envelope
        for position in priority {
            guard chosen.count < budget.maximumElements else {
                causes.append(.elementBudget)
                break
            }
            let cost = Self.wireSize(of: shaped(distinct[position], index: position)) + 1
            guard spent + cost <= budget.maximumEncodedBytes else {
                causes.append(.byteBudget)
                break
            }
            spent += cost
            let insertion = chosen.firstIndex { $0 > position } ?? chosen.endIndex
            chosen.insert(position, at: insertion)
        }
        let projected = chosen.enumerated().map { index, position in shaped(distinct[position], index: index) }
        // Every distinct useful element the budget left out.
        let omitted = causes.isEmpty ? 0 : distinct.count - chosen.count

        return snapshot(
            from: source,
            elements: projected,
            offscreen: hints,
            keyboardVisible: keyboardVisible,
            omittedElementCount: omitted,
            causes: causes
        )
    }

    private func snapshot(
        from source: PerceptionSnapshot,
        elements: [PerceptionElement],
        offscreen: [PerceptionOffscreenHint],
        keyboardVisible: Bool?,
        omittedElementCount: Int,
        causes: [TruncationCause]
    ) -> PerceptionSnapshot {
        var reasons: [String] = []
        if source.truncated {
            reasons.append("source:\(source.truncationReason ?? "unspecified")")
        }
        reasons.append(contentsOf: causes.map(\.rawValue))
        let truncated = !reasons.isEmpty
        return PerceptionSnapshot(
            snapshotID: source.snapshotID,
            projection: .agent,
            deviceID: source.deviceID,
            applicationID: source.applicationID,
            geometry: source.geometry,
            quality: truncated ? .truncated : .complete,
            truncated: truncated,
            truncationReason: truncated ? reasons.joined(separator: ";") : nil,
            omittedElementCount: omittedElementCount,
            keyboardVisible: keyboardVisible,
            readiness: source.readiness,
            elements: elements,
            offscreen: offscreen.isEmpty ? nil : offscreen,
            presence: source.presence,
            screenReader: source.screenReader,
            sessionID: source.sessionID,
            generation: source.generation,
            mutationSequence: source.mutationSequence,
            capturedAtMonotonicNanoseconds: source.capturedAtMonotonicNanoseconds,
            semanticFingerprint: source.semanticFingerprint
        )
    }

    /// The chosen elements, in document order, renumbered from zero.
    /// Spent first when the budget cannot hold everything: what the agent acts on, and the system
    /// surface that says whose controls follow.
    static func isPriority(_ element: PerceptionElement) -> Bool {
        interactiveRoles.contains(element.role) || (element.role == .window && element.systemOwner != nil)
    }

    private func compact(
        _ source: PerceptionElement,
        index: Int,
        offscreen: PerceptionOffscreenSide? = nil,
        coveredBy: String? = nil
    ) -> PerceptionElement {
        var clippedFields: [PerceptionClippedField] = []
        func shown(_ value: String?, _ field: PerceptionClippedField) -> String? {
            guard let value else { return nil }
            let result = AgentTextClip.clip(value, limit: budget.maximumTextCharacters)
            if result.clipped { clippedFields.append(field) }
            return result.text
        }
        let platformRole = shown(source.platformRole, .platformRole) ?? source.platformRole
        let label = shown(source.label, .label)
        let title = shown(source.title, .title)
        let value = shown(source.value, .value)
        let placeholder = shown(source.placeholder, .placeholder)
        return PerceptionElement(
            elementID: "node-\(index)",
            stableID: source.stableID,
            parentElementID: nil,
            index: index,
            depth: 0,
            role: source.role,
            platformRole: platformRole,
            // An identifier is a key: cut, it names nothing, so it always goes whole.
            accessibilityIdentifier: source.accessibilityIdentifier,
            label: label,
            title: title,
            value: value,
            placeholder: placeholder,
            frameInScreenPoints: Self.rounded(source.frameInScreenPoints),
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            // The agent projection spends a byte budget per element: only a positive flag tells
            // the agent something, so an observed `false` is dropped like an absent one.
            heading: source.heading == true ? true : nil,
            checkable: source.checkable == true ? true : nil,
            checked: source.checked,
            systemOwner: source.systemOwner,
            // Same budget rule: a scroll container says so, and only then whether it can move.
            scrollable: source.scrollable == true ? true : nil,
            canScrollForward: source.scrollable == true ? source.canScrollForward : nil,
            canScrollBackward: source.scrollable == true ? source.canScrollBackward : nil,
            clippedFields: clippedFields.isEmpty ? nil : clippedFields,
            offscreen: offscreen,
            coveredBy: coveredBy
        )
    }

    /// Every element of the system keyboard, by identity (`CoverageRule.keyboardMembers`, the
    /// same set the tap's `covered` refusal joins into one surface): the platform's `keyboard`
    /// role and its subtree, any stray `key`, and in the keyboard's window the row iOS draws beside
    /// it (globe, dictation): a known control identifier or anything from the keyboard's top down.
    /// Whether the system keyboard is up. Up = some part of it sits on screen: a dismissed
    /// keyboard a platform keeps in the tree, parked below the viewport, is not up. With no
    /// keyboard in the tree (Android draws it in its own window) the source's word stands.
    public static func keyboardVisible(in snapshot: PerceptionSnapshot) -> Bool? {
        keyboardVisible(in: snapshot, keyboard: systemKeyboardElementIDs(in: snapshot.elements))
    }

    private static func keyboardVisible(in snapshot: PerceptionSnapshot, keyboard: Set<String>) -> Bool? {
        guard !keyboard.isEmpty else { return snapshot.keyboardVisible }
        let viewport = snapshot.geometry.viewportInScreenPoints
        return snapshot.elements.contains { element in
            guard keyboard.contains(element.elementID),
                  case .onScreen = placement(of: element.frameInScreenPoints, in: viewport)
            else { return false }
            return true
        }
    }

    static func systemKeyboardElementIDs(in elements: [PerceptionElement]) -> Set<String> {
        let members = keyboardMembers(in: elements)
        return Set(elements.indices.filter { members[$0] }.map { elements[$0].elementID })
    }

    /// `systemKeyboardElementIDs` by position in `elements`.
    static func keyboardMembers(in elements: [PerceptionElement]) -> [Bool] {
        let positions = Dictionary(
            elements.enumerated().map { ($0.element.elementID, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        return CoverageRule.keyboardMembers(elements.map { element in
            CoverageRule.KeyboardCandidate(
                parent: element.parentElementID.flatMap { positions[$0] },
                isKeyboard: element.role == .keyboard,
                isKey: element.role == .key,
                isWindow: element.role == .window,
                isKnownControl: isKnownKeyboardControl(identifier: element.accessibilityIdentifier),
                frame: element.frameInScreenPoints
            )
        })
    }

    private static let keyboardControlIdentifiers: Set<String> = [
        "shift", "return", "delete", "dictation", "emoji", "space", "more", "globe",
    ]

    /// A control key iOS draws beside the keyboard, by its system accessibility identifier only.
    /// Public so the canonical tree reads the same keyboard identity (`AccessibilityTreeBuilder`).
    /// The globe carries no identifier, only a label in the device's language ("Next keyboard",
    /// "Próximo teclado"): it joins the keyboard by geometry instead (`CoverageRule.keyboardMembers`).
    public static func isKnownKeyboardControl(identifier: String?) -> Bool {
        guard let identifier = identifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return keyboardControlIdentifiers.contains(identifier)
    }

    private func isUseful(_ element: PerceptionElement) -> Bool {
        if Self.interactiveRoles.contains(element.role) { return true }
        // A scrollable container tells the agent that the screen or pane can scroll, even without an ID or label.
        if element.scrollable == true { return true }
        // A system surface drawn over the app (a permission dialog, SpringBoard's alert) stays, so
        // the agent sees whose elements follow; its controls are ordinary elements to act on.
        if element.role == .window, element.systemOwner != nil { return true }
        guard element.role != .application, element.role != .window else { return false }
        return Self.bestText(of: element) != nil
    }

    public enum Placement: Sendable, Equatable {
        case onScreen
        case offscreen(PerceptionOffscreenSide)
        /// A degenerate frame (zero width or height) has no center to place.
        case unplaceable
    }

    /// On screen = the element's center inside the viewport (half a point of slack for
    /// rounding): where the tap lands. The one rule for "is it on screen?": the agent projection,
    /// the canonical accessibility tree's `standard` detail and the tap's resolver all use it, so
    /// an element listed on screen is one the tap would touch on the screen.
    public static func placement(of frame: ScreenRect, in viewport: ScreenRect) -> Placement {
        guard frame.width > 0, frame.height > 0, viewport.width > 0, viewport.height > 0 else {
            return .unplaceable
        }
        return placement(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2, in: viewport)
    }

    /// Where a touch point falls against the viewport, with the same slack.
    public static func placement(of point: ScreenPoint, in viewport: ScreenRect) -> Placement {
        placement(x: point.x, y: point.y, in: viewport)
    }

    private static func placement(x: Double, y: Double, in viewport: ScreenRect) -> Placement {
        guard viewport.width > 0, viewport.height > 0 else { return .unplaceable }
        let slack = Self.onScreenSlackPoints
        if y > viewport.y + viewport.height + slack { return .offscreen(.below) }
        if y < viewport.y - slack { return .offscreen(.above) }
        if x > viewport.x + viewport.width + slack { return .offscreen(.right) }
        if x < viewport.x - slack { return .offscreen(.left) }
        return .onScreen
    }

    /// The first non-blank text of the element; `includingIdentifier` lets a bare identifier
    /// count (an element worth listing), while hints only show what a person reads.
    static func bestText(of element: PerceptionElement, includingIdentifier: Bool = true) -> String? {
        [
            element.label,
            element.title,
            element.value,
            element.placeholder,
            includingIdentifier ? element.accessibilityIdentifier : nil,
        ].lazy.compactMap { value -> String? in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty
            else { return nil }
            return trimmed
        }.first
    }

    private func deduplicationKey(_ element: PerceptionElement) -> String {
        [
            element.role.rawValue,
            element.accessibilityIdentifier ?? "",
            element.label ?? element.title ?? "",
            element.value ?? "",
            String(Int(element.frameInScreenPoints.x.rounded())),
            String(Int(element.frameInScreenPoints.y.rounded())),
            String(Int(element.frameInScreenPoints.width.rounded())),
            String(Int(element.frameInScreenPoints.height.rounded())),
        ].joined(separator: "|")
    }

    /// Frames in tenths of a point: far finer than any touch target, and a third of the bytes of
    /// a full `Double` (`100.57142857142857`). Only the agent projection rounds; grounding reads
    /// the canonical snapshot.
    static func rounded(_ frame: ScreenRect) -> ScreenRect {
        func tenth(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        return (try? ScreenRect(
            x: tenth(frame.x),
            y: tenth(frame.y),
            width: tenth(frame.width),
            height: tenth(frame.height)
        )) ?? frame
    }

    /// Hex digits of the canonical identity an agent projection carries: a
    /// display handle, unique on any one screen, never a selector.
    public static let agentStableIDHexDigits = 16

    /// `stable-<64 hex>` → `stable-<16 hex>`, the canonical identity's prefix.
    public static func agentStableID(_ stableID: String) -> String {
        let prefix = "stable-"
        guard stableID.hasPrefix(prefix) else { return stableID }
        return prefix + String(stableID.dropFirst(prefix.count).prefix(agentStableIDHexDigits))
    }

    /// One element as the agent projection travels: short identity, and no
    /// `index`/`depth` (a flat, renumbered list: `elementId` already says the position).
    private static func wireSize(of element: PerceptionElement) -> Int {
        guard let full = try? JSONEncoder().encode(element).count else { return .max / 4 }
        // Each dropped member takes its `"key":value` and one separator with it.
        let index = "\"index\":\(element.index),".utf8.count
        let depth = "\"depth\":\(element.depth),".utf8.count
        let identity = element.stableID.utf8.count - agentStableID(element.stableID).utf8.count
        return full - index - depth - identity
    }

    private func encodedSize(_ snapshot: PerceptionSnapshot) -> Int {
        do {
            return try JSONEncoder().encode(snapshot).count
        } catch {
            // Every field is a plain value; an encoding failure would be a programming error.
            // Reporting the budget as exceeded keeps the projection bounded either way.
            return .max
        }
    }

    private static let interactiveRoles: Set<PerceptionRole> = [
        .button, .textField, .secureTextField, .textArea, .switch, .slider, .link,
        .tab, .searchField, .picker, .key, .menuItem,
    ]
}

/// Groups useful off-screen content by side, keeping distinct texts in document order.
private struct OffscreenCollector {
    let maximumLabels: Int
    let maximumTextCharacters: Int
    private var labels: [PerceptionOffscreenSide: [String]] = [:]
    private var unlabeled: [PerceptionOffscreenSide: Int] = [:]

    init(maximumLabels: Int, maximumTextCharacters: Int) {
        self.maximumLabels = maximumLabels
        self.maximumTextCharacters = maximumTextCharacters
    }

    mutating func add(_ element: PerceptionElement, side: PerceptionOffscreenSide) {
        guard let text = AgentPerceptionProjector.bestText(of: element, includingIdentifier: false),
              text.unicodeScalars.contains(where: {
                  $0.properties.generalCategory != .privateUse && !CharacterSet.whitespacesAndNewlines.contains($0)
              })
        else {
            // An element with no readable text still counts: something is there to scroll to.
            unlabeled[side, default: 0] += 1
            return
        }
        let shown = AgentTextClip.clip(text, limit: maximumTextCharacters).text
        if labels[side, default: []].contains(shown) == false {
            labels[side, default: []].append(shown)
        }
    }

    var hints: [PerceptionOffscreenHint] {
        PerceptionOffscreenSide.allCases.compactMap { side in
            let texts = labels[side] ?? []
            let count = texts.count + (unlabeled[side] ?? 0)
            guard count > 0 else { return nil }
            return PerceptionOffscreenHint(
                side: side,
                count: count,
                labels: Array(texts.prefix(maximumLabels))
            )
        }
    }
}

