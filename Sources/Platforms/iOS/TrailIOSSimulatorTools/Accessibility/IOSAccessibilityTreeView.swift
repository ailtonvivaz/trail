import Foundation
import TrailRuntime

/// Which accessibility tree a read asks the guest for.
///
/// The guest answers the same traversal differently by the client a request says it comes from
/// (`AXPTranslatorRequest.clientType`). Measured (iPhone 17 Pro, iOS 27.2) on a production app
/// (React Native), the input sample (SwiftUI), Settings (UIKit) and Maps: the assistive tree
/// (client type 0) left whole branches out, and probing a 44-pt grid for them cost 80-90 % of a
/// read and recovered nothing the snapshot kept; Maps' map buttons were missing even with the
/// probes. The automation tree (client type 2, XCTest's; AXe v2.0.4, MIT, sends it) vends every
/// element by plain traversal: on those four screens it held every element the probed
/// assistive read did, and more.
public enum IOSAccessibilityTreeView: Sendable, Hashable {
    /// What VoiceOver is given. The accessibility inspector and audit read this one: their
    /// subject is what an assistive technology announces. Children the guest vends only by
    /// index are recovered by hit-testing a grid.
    case assistive
    /// What XCTest is given. The Perception reads this one (snapshot, targeting, waits): the
    /// agent acts on the app as a person does, and needs every element a person can touch.
    case automation

    /// The client type the read's requests are sent as; `nil` keeps the translator's own.
    var clientType: Int? {
        switch self {
        case .assistive: nil
        case .automation: 2
        }
    }

    /// Whether children missing from the tree are looked for by hit-testing a grid.
    var recoversChildrenByProbing: Bool { self == .assistive }

    /// Whether the automation view probes one container for children it does not vend. A web
    /// view's content lives in WebKit's WebContent process, and the automation traversal stops
    /// at an empty container (Safari's `WebView` group, iOS 27.2: no
    /// children, the page only by hit-test). Only a container with no children at all, at
    /// least a tenth of the screen: a probe grid on every group is what made the assistive
    /// read slow.
    func probesEmptyContainer(role: String?, childCount: Int, frame: ScreenRect, viewport: ScreenRect) -> Bool {
        guard self == .automation, childCount == 0,
              ["AXGroup", "AXScrollArea", "AXWebArea"].contains(role ?? "")
        else { return false }
        let visibleWidth = min(frame.x + frame.width, viewport.x + viewport.width) - max(frame.x, viewport.x)
        let visibleHeight = min(frame.y + frame.height, viewport.y + viewport.height) - max(frame.y, viewport.y)
        guard visibleWidth > 0, visibleHeight > 0 else { return false }
        return visibleWidth * visibleHeight >= viewport.width * viewport.height / 10
    }

    /// Roles that are one element to a person, whatever they are drawn with: a control, and
    /// text or an image read as one thing. The automation tree also vends their parts (a
    /// button's label text and icon, a cell's chevron, a React Native `Text` inside another);
    /// the assistive tree, like VoiceOver, vends the element alone. Under one of these, only
    /// controls are part of the screen (a link inside text, a close button inside a card
    /// button); the parts are walked through but not kept. One thing to target per element,
    /// and a hit-test on any part answers it.
    ///
    /// Text inputs are controls: the controls a field holds (Settings' search field holds the
    /// Dictate button) are kept, the text it draws is not.
    static let controlRoles: Set<String> = [
        "AXButton", "AXLink", "AXRadioButton", "AXCheckBox", "AXSwitch", "AXToggle",
        "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXSlider", "AXIncrementor",
        "AXTextField", "AXSecureTextField", "AXSearchField", "AXTextArea", "AXComboBox",
    ]
    /// An image is not one: it may hold what it shows (the Maps map holds its place labels).
    static let wholeRoles: Set<String> = controlRoles.union(["AXStaticText", "AXHeading"])

    /// Whether an element of `role` is kept, `insideWhole` saying it hangs (at any depth) under
    /// an element that is one thing (`wholeRoles`) labelled `wholeLabel`. A control that repeats
    /// the whole's label is the same control drawn twice (a Maps tile button holding its own
    /// button) and would make the label ambiguous: it is a part, unless it
    /// alone carries an identifier (a React Native `testID` on the inner `Pressable`).
    /// Assistive reads keep everything.
    func keeps(
        role: String?,
        label: String? = nil,
        identifier: String? = nil,
        insideWhole: Bool,
        wholeLabel: String? = nil,
        wholeIdentified: Bool = false
    ) -> Bool {
        switch self {
        case .assistive:
            return true
        case .automation:
            guard insideWhole else { return true }
            guard Self.controlRoles.contains(role ?? "") else { return false }
            guard let label, !label.isEmpty, label == wholeLabel else { return true }
            let identified = !(identifier ?? "").isEmpty
            return identified && !wholeIdentified
        }
    }

    /// Whether the elements under one of `role` are inside a whole element.
    func makesWhole(role: String?) -> Bool {
        switch self {
        case .assistive: false
        case .automation: Self.wholeRoles.contains(role ?? "")
        }
    }

    /// Whether an element with `role` and `label` is a whole element whose non-control children
    /// are redundant parts. An unnamed button wrapper carries no label of its own to represent its
    /// children, so its text and heading descendants stay visible. The same holds for an unnamed
    /// static text or heading: a React Native screen can vend its whole content under one
    /// full-screen `AXStaticText` with no label, which would otherwise hide every text on it.
    func makesWhole(role: String?, label: String?) -> Bool {
        guard makesWhole(role: role) else { return false }
        if role == "AXButton" || role == "AXStaticText" || role == "AXHeading" {
            return !(label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        return true
    }

    /// Whether an element is a scroll indicator, left out of the automation view. A scrolling
    /// container vends its indicators as sliders ("Horizontal scroll bar, 1 page"); they even
    /// carry the adjustable trait, and the container itself may read as a plain group (Settings,
    /// the Maps sheet), so only their place tells them from a real slider: thin, most of the
    /// parent long (inset at both ends), against its trailing (or, right to left, leading) or
    /// bottom edge, and, under a
    /// plain group, the parent many times thicker than the bar (a slider in its own row is
    /// not). Measured: Maps 29 pt wide, 56-89 % of the parent's height, 3 pt from
    /// its edge; Settings 30 pt, 80 %; a production app 30 pt high, 86 % of the width, 3 pt from the bottom;
    /// the sample's carousel 30 pt in a 72 pt scroll area, and with the keyboard up the same
    /// area reads 372 pt high while the bar stays at the bottom of its 72 pt of cards. Nobody acts on them, and
    /// the assistive tree leaves them out. Known limit: an unnamed real slider flush with the bottom of
    /// a much thicker plain group (a scrubber with no identifier) reads as an indicator.
    func isScrollIndicator(
        role: String?,
        identifier: String? = nil,
        frame: ScreenRect?,
        parentRole: String?,
        parentFrame: ScreenRect?,
        contentFrame: ScreenRect? = nil
    ) -> Bool {
        guard self == .automation, role == "AXSlider", let frame, let parentFrame else { return false }
        // The app named it (a player's scrubber with a testID): the system's indicators carry no
        // identifier, so it is a real slider wherever it sits.
        guard (identifier ?? "").isEmpty else { return false }
        let edge = 8.0
        let thickness = 44.0
        // A declared scroll area may be a thin carousel (the sample's: 72 pt high) and inset its
        // bar under a header (Maps' sheet: 56 % of its height); a plain group must be many times
        // thicker than the bar and the bar most of its length.
        let inScrollArea = parentRole == "AXScrollArea"
        let length = inScrollArea ? 0.5 : 0.6
        let parentThickness = inScrollArea ? 1.0 : 4.0
        // The edge is the parent's or, when it reports a frame past its content, the content's.
        let edges = [parentFrame] + (contentFrame.map { [$0] } ?? [])
        let vertical = frame.width <= thickness
            && parentFrame.width >= frame.width * parentThickness
            && frame.height >= parentFrame.height * length
            && edges.contains { box in
                abs((frame.x + frame.width) - (box.x + box.width)) <= edge || abs(frame.x - box.x) <= edge
            }
        let horizontal = frame.height <= thickness
            && parentFrame.height >= frame.height * parentThickness
            && frame.width >= parentFrame.width * length
            && edges.contains { box in abs((frame.y + frame.height) - (box.y + box.height)) <= edge }
        return vertical || horizontal
    }
}
