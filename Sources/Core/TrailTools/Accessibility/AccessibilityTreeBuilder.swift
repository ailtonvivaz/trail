import Foundation
import TrailRuntime

/// Builds the canonical accessibility tree from a provider's flat pre-order capture.
///
/// The only place that decides role, traits, reading order, collapse and the application filter,
/// so the daemon API, the CLI, MCP and the Desktop read the same tree.
/// Definitions per platform live in the Trail docs.
public enum AccessibilityTreeBuilder {
    public static func document(
        from payload: AccessibilityTreePayload,
        namespace: DeviceNamespace,
        options: AccessibilityTreeOptions
    ) -> AccessibilityTreeDocument {
        let platform = Platform(namespace)
        let nodes = payload.nodes
        let viewport = payload.geometry.viewportInScreenPoints
        let includeAll = options.detail == .full

        var childrenByParent: [Int: [Int]] = [:]
        var roots: [Int] = []
        let positionByIndex = Dictionary(
            nodes.enumerated().map { ($0.element.index, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        for node in nodes {
            if let parent = node.parentIndex, positionByIndex[parent] != nil {
                childrenByParent[parent, default: []].append(node.index)
            } else {
                roots.append(node.index)
            }
        }

        func owner(_ node: AccessibilityNode) -> String? {
            node.applicationID ?? payload.applicationID
        }
        func isExcluded(_ node: AccessibilityNode) -> Bool {
            guard let filter = options.applicationID else { return false }
            return owner(node) != filter
        }

        let roles = nodes.map { role(of: $0, platform: platform) }
        let traits = nodes.map { traitNames(of: $0, includeAll: includeAll) }

        // The lean default shows what is on screen (the rule shared with the agent projection: the
        // element's center inside the viewport, half a point of slack). A branch whose elements are all off
        // screen leaves; a container off screen stays while something under it is on screen. iOS
        // vends scrolled-away list content (Android does not), so this keeps both platforms alike.
        // The `offscreen` layer keeps them and says which side each lies past.
        let keepsOffscreen = options.layers.contains(.offscreen)
        var offscreenBranch: Set<Int> = []
        if !keepsOffscreen {
            for node in nodes.reversed() {
                guard let frame = node.frameInScreenPoints,
                      case .offscreen = AgentPerceptionProjector.placement(of: frame, in: viewport),
                      (childrenByParent[node.index] ?? []).allSatisfy(offscreenBranch.contains)
                else { continue }
                offscreenBranch.insert(node.index)
            }
        }
        let offscreenCount = nodes.filter { offscreenBranch.contains($0.index) && !isExcluded($0) }.count

        // A control drawn under another control at the point that would activate it (a button under
        // the tab bar or a navigation bar, a field under the keyboard) stays, and says what covers it: a tap there lands
        // on the cover. Same rule as the tap's `covered` refusal (`CoverageRule`). Only controls:
        // text under its own card's touch surface is not "covered". The keyboard surface covers as
        // one piece: a field under it names the keyboard, never the key or suggestion that happens
        // to sit on its point.
        let controls = nodes.indices.map { position in
            interactiveRoles.contains(roles[position]) && !traits[position].contains("disabled")
        }
        let keyboard = CoverageRule.keyboardMembers(nodes.enumerated().map { position, node in
            CoverageRule.KeyboardCandidate(
                parent: node.parentIndex.flatMap { positionByIndex[$0] },
                isKeyboard: roles[position] == .keyboard,
                isKey: roles[position] == .key,
                isWindow: roles[position] == .window,
                isKnownControl: AgentPerceptionProjector.isKnownKeyboardControl(identifier: node.identifier),
                frame: node.frameInScreenPoints,
                isUnnamed: [node.label, node.value, node.identifier]
                    .allSatisfy { ($0 ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
            )
        }, keyboardFrame: payload.keyboardFrame)
        let coverageItems = CoverageRule.joiningKeyboard(
            CoverageRule.markingBars(CoverageRule.joiningTabBars(
                nodes.enumerated().map { position, node in
                    CoverageRule.Item(
                        frame: node.frameInScreenPoints,
                        activationPoint: node.activationPointInScreenPoints,
                        depth: node.depth,
                        acts: controls[position]
                    )
                },
                tabParent: nodes.indices.map { roles[$0] == .tab ? nodes[$0].parentIndex : nil },
                parent: nodes.map(\.parentIndex)
            ), viewport: viewport),
            members: keyboard
        )
        var coverIndex: [Int: Int] = [:]
        let coverageStructure = CoverageRule.Structure(coverageItems)
        for (position, node) in nodes.enumerated() where controls[position] {
            if let cover = CoverageRule.coveringIndex(of: position, in: coverageItems, structure: coverageStructure) {
                coverIndex[node.index] = cover
            }
        }

        // The keyboard and the system's chrome over the app leave with their subtrees unless their
        // layer is asked for; they still cover what lies under them (`coveredBy` may name one).
        var keyboardHidden: Set<Int> = []
        if !options.layers.contains(.keyboard) {
            for (position, node) in nodes.enumerated() where keyboard[position] {
                keyboardHidden.insert(node.index)
            }
        }
        // Only chrome with nothing to act on: a system surface with an enabled control over the
        // app (Android's screen-capture consent, a heads-up notification) is something the user
        // must answer, so it stays.
        var systemHidden: Set<Int> = []
        if !options.layers.contains(.system) {
            var chromeRoot: [Int: Int] = [:]
            var rootsWithControls: Set<Int> = []
            for (position, node) in nodes.enumerated() {
                let parentRoot = node.parentIndex.flatMap { chromeRoot[$0] }
                let nodeOwner = owner(node)
                let isChrome = nodeOwner != payload.applicationID
                    && nodeOwner.map(Self.systemChromeOwners.contains) == true
                guard let root = parentRoot ?? (isChrome ? node.index : nil) else { continue }
                chromeRoot[node.index] = root
                if controls[position] { rootsWithControls.insert(root) }
            }
            for (index, root) in chromeRoot where !rootsWithControls.contains(root) {
                systemHidden.insert(index)
            }
        }
        let keyboardCount = nodes.filter {
            keyboardHidden.contains($0.index) && !offscreenBranch.contains($0.index) && !isExcluded($0)
        }.count
        let systemCount = nodes.filter {
            systemHidden.contains($0.index) && !keyboardHidden.contains($0.index)
                && !offscreenBranch.contains($0.index) && !isExcluded($0)
        }.count
        let hidden = offscreenBranch.union(keyboardHidden).union(systemHidden)
        // A cover the document leaves out is named by its layer, not by an id the reader cannot find.
        var coveredBy: [Int: String] = [:]
        // A bar the lean tree collapses (an unnamed group around a title bar's controls) is named
        // by the first of its own elements the document keeps.
        func shownPosition(_ position: Int) -> Int {
            guard !includeAll, coverageItems[position].bar else { return position }
            func shown(_ candidate: Int) -> Bool {
                !isExcluded(nodes[candidate]) && !isEmptyWrapper(
                    nodes[candidate],
                    role: roles[candidate],
                    isStop: isReadingStop(nodes[candidate], role: roles[candidate], platform: platform),
                    platform: platform
                )
            }
            if shown(position) { return position }
            var next = position + 1
            while next < nodes.count, nodes[next].depth > nodes[position].depth {
                if shown(next) { return next }
                next += 1
            }
            return position
        }
        for (index, coverPosition) in coverIndex {
            let position = shownPosition(coverPosition)
            let cover = nodes[position].index
            coveredBy[index] = if keyboard[position] && keyboardHidden.contains(cover) {
                "keyboard"
            } else if !keyboard[position] && systemHidden.contains(cover) {
                "system"
            } else if offscreenBranch.contains(cover) {
                "offscreen"
            } else {
                "e\(cover)"
            }
        }

        // Reading order is the screen reader's linear order over what the document returns: source
        // pre-order, stops only, after the filters. Collapse never removes a stop.
        var readingOrder: [Int: Int] = [:]
        var nextStop = 1
        for (position, node) in nodes.enumerated()
        where !isExcluded(node) && !hidden.contains(node.index)
            && isReadingStop(node, role: roles[position], platform: platform)
        {
            readingOrder[node.index] = nextStop
            nextStop += 1
        }

        var collapsed = 0
        var excluded = 0
        var emitted = 0

        func emit(_ index: Int) -> [AccessibilityTreeElement] {
            guard let position = positionByIndex[index], !hidden.contains(index) else { return [] }
            let node = nodes[position]
            let children = (childrenByParent[index] ?? []).flatMap(emit)
            if isExcluded(node) {
                excluded += 1
                return children
            }
            let role = roles[position]
            if !includeAll,
               isEmptyWrapper(node, role: role, isStop: readingOrder[index] != nil, platform: platform)
            {
                collapsed += 1
                return children
            }
            emitted += 1
            let nodeOwner = owner(node)
            return [
                AccessibilityTreeElement(
                    id: "e\(node.index)",
                    role: role,
                    label: nonEmpty(node.label),
                    value: nonEmpty(node.value),
                    hint: nonEmpty(node.help),
                    placeholder: nonEmpty(node.placeholder),
                    roleDescription: includeAll
                        ? nonEmpty(node.roleDescription)
                        : informativeRoleDescription(node.roleDescription, role: role, traits: traits[position]),
                    identifier: nonEmpty(node.identifier),
                    frame: node.frameInScreenPoints.flatMap { normalized($0, in: viewport) },
                    traits: traits[position],
                    readingOrder: readingOrder[index],
                    applicationID: nodeOwner == payload.applicationID ? nil : nodeOwner,
                    nativeRole: includeAll ? nativeRole(of: node, platform: platform) : nil,
                    coveredBy: coveredBy[node.index],
                    offscreen: keepsOffscreen ? offscreenSide(of: node, in: viewport) : nil,
                    children: children
                )
            ]
        }

        let elements = roots.flatMap(emit)
        return AccessibilityTreeDocument(
            platform: platform.rawValue,
            applicationID: payload.applicationID,
            detail: options.detail,
            screen: AccessibilityScreenSize(width: viewport.width, height: viewport.height),
            observedTraits: observedTraits(of: nodes, includeAll: includeAll),
            elementCount: emitted,
            collapsedElements: collapsed > 0 ? collapsed : nil,
            offscreenElements: offscreenCount > 0 ? offscreenCount : nil,
            keyboardElements: keyboardCount > 0 ? keyboardCount : nil,
            systemElements: systemCount > 0 ? systemCount : nil,
            layers: options.layers.isEmpty ? nil : AccessibilityTreeLayer.allCases.filter(options.layers.contains),
            filter: options.applicationID.map {
                AccessibilityTreeFilterSummary(applicationID: $0, excludedElements: excluded)
            },
            truncation: payload.truncationReason,
            geometry: includeAll ? payload.geometry : nil,
            elements: elements
        )
    }

    /// The processes that draw the system's chrome over an app: the status bar.
    static let systemChromeOwners: Set<String> = ["com.apple.springboard", "com.android.systemui"]

    /// `left`, `right`, `above` or `below`, when the element's center lies past the viewport.
    static func offscreenSide(of node: AccessibilityNode, in viewport: ScreenRect) -> String? {
        guard let frame = node.frameInScreenPoints,
              case let .offscreen(side) = AgentPerceptionProjector.placement(of: frame, in: viewport)
        else { return nil }
        return side.rawValue
    }

    // MARK: - Platform

    enum Platform: String {
        case iOS = "ios"
        case android

        init(_ namespace: DeviceNamespace) {
            switch namespace.platform {
            case .iOS: self = .iOS
            case .android: self = .android
            }
        }
    }

    // MARK: - Traits

    /// True traits of one node: the shared booleans first, then the iOS mask, without repeats.
    static func traitNames(of node: AccessibilityNode, includeAll: Bool) -> [String] {
        var names: [String] = []
        func add(_ name: String) {
            if !names.contains(name) { names.append(name) }
        }
        if node.heading == true { add("heading") }
        if node.checkable == true { add("checkable") }
        if node.checked == true { add("checked") }
        if node.selected == true { add("selected") }
        if node.enabled == false { add("disabled") }
        if node.focused == true { add("focused") }
        if node.secure { add("secure") }
        if let mask = node.traitsRaw {
            IOSAccessibilityTraitTable.names(of: mask, includeAll: includeAll).forEach(add)
        }
        return names
    }

    /// A trait is observed when at least one node of the capture reports it, true or false. The
    /// iOS mask is complete wherever it arrives, so every named bit is observed with it.
    static func observedTraits(of nodes: [AccessibilityNode], includeAll: Bool) -> [String] {
        var observed: [String] = []
        func add(_ name: String) {
            if !observed.contains(name) { observed.append(name) }
        }
        if nodes.contains(where: { $0.heading != nil }) { add("heading") }
        if nodes.contains(where: { $0.checkable != nil }) {
            add("checkable")
            add("checked")
        }
        if nodes.contains(where: { $0.selected != nil }) { add("selected") }
        if nodes.contains(where: { $0.enabled != nil }) { add("disabled") }
        if nodes.contains(where: { $0.focused != nil }) { add("focused") }
        add("secure")
        if nodes.contains(where: { $0.traitsRaw != nil }) {
            IOSAccessibilityTraitTable.bits
                .filter { $0.isSignal || includeAll }
                .forEach { add($0.name) }
        }
        return observed
    }

    // MARK: - Role

    static func role(of node: AccessibilityNode, platform: Platform) -> AccessibilityElementRole {
        switch platform {
        case .iOS: iOSRole(of: node)
        // The runner names the input method window's container by the window, not the view class.
        case .android: node.role == androidKeyboardRole ? .keyboard : androidRole(node.nativeRole ?? node.role)
        }
    }

    private static func iOSRole(of node: AccessibilityNode) -> AccessibilityElementRole {
        let role = node.role ?? ""
        let subrole = node.subrole ?? ""
        if ["AXSwitch", "AXToggle"].contains(subrole) || ["AXSwitch", "AXToggle"].contains(role) {
            return .switch
        }
        let declared: AccessibilityElementRole =
            switch role {
            case "AXApplication": .application
            case "AXWindow": .window
            case "AXButton": subrole == "AXTabButton" ? .tab : .button
            case "AXPopUpButton", "AXMenuButton", "AXPicker", "AXPickerWheel": .picker
            case "AXLink": .link
            case "AXStaticText", "AXHeading": .text
            case "AXSearchField": .searchField
            case "AXTextField", "AXSecureTextField", "AXTextArea", "AXComboBox":
                subrole == "AXSearchField" ? .searchField : .textField
            case "AXImage": .image
            case "AXCheckBox": .checkbox
            case "AXRadioButton": subrole == "AXTabButton" ? .tab : .radioButton
            case "AXSlider", "AXIncrementor", "AXAdjustable": .slider
            case "AXProgressIndicator", "AXBusyIndicator": .progressIndicator
            case "AXTable", "AXList", "AXOutline", "AXGrid", "AXCollection": .list
            case "AXCell", "AXRow": .cell
            case "AXTabGroup", "AXTabBar": .tabBar
            case "AXScrollArea": .scrollView
            case "AXWebArea": .webView
            case "AXKeyboard": .keyboard
            case "AXKey": .key
            case "", "AXGroup", "AXLayoutArea", "AXSplitGroup", "AXUnknown": .group
            default: .other
            }
        guard let mask = node.traitsRaw else { return declared }
        let names = IOSAccessibilityTraitTable.names(of: mask, includeAll: false)
        // Keyboard keys come as AXButton with the keyboardKey trait (iOS 26.2, measured).
        if names.contains("keyboardKey"), [.button, .group, .other].contains(declared) { return .key }
        guard declared == .group || declared == .other else { return declared }
        // A UIKit element without an AX role of its own says what it is through its traits.
        if names.contains("button") { return .button }
        if names.contains("link") { return .link }
        if names.contains("searchField") { return .searchField }
        if names.contains("adjustable") { return .slider }
        if names.contains("image") { return .image }
        if names.contains("tabBar") { return .tabBar }
        if names.contains("staticText") || names.contains("heading") { return .text }
        return declared
    }

    /// Role the Android runner gives the container of the `TYPE_INPUT_METHOD` window. No view class
    /// derives it (the colon), so an app's own `Keyboard` view stays content.
    static let androidKeyboardRole = "trail:Keyboard"

    /// Android role from the class name, or from the Runner's short role when no class came.
    static func androidRole(_ name: String?) -> AccessibilityElementRole {
        guard let name, !name.isEmpty else { return .other }
        let short = (name.split(separator: ".").last.map(String.init) ?? name).lowercased()
        if short.contains("radiobutton") { return .radioButton }
        if short.contains("checkbox") { return .checkbox }
        if short.contains("switch") || short.contains("togglebutton") { return .switch }
        if short.contains("button") { return .button }
        if short.contains("edittext") || short.contains("textinput") || short.contains("textfield") {
            return .textField
        }
        if short.contains("textview") || short == "text" || short == "statictext" { return .text }
        if short.contains("image") { return .image }
        if short.contains("seekbar") || short.contains("slider") || short.contains("ratingbar") {
            return .slider
        }
        if short.contains("progressbar") { return .progressIndicator }
        if short.contains("spinner") || short.contains("picker") { return .picker }
        if short.contains("webview") { return .webView }
        if short.contains("tablayout") || short.contains("tabwidget") { return .tabBar }
        if short.contains("recyclerview") || short.contains("listview") || short.contains("gridview") {
            return .list
        }
        if short.contains("scrollview") || short.contains("viewpager") { return .scrollView }
        if short.contains("layout") || short.contains("viewgroup") || short == "view" {
            return .group
        }
        return .other
    }

    static func nativeRole(of node: AccessibilityNode, platform: Platform) -> String? {
        switch platform {
        case .iOS:
            let parts = [node.role, node.subrole].compactMap(nonEmpty)
            return parts.isEmpty ? nil : parts.joined(separator: "/")
        case .android:
            return nonEmpty(node.nativeRole) ?? nonEmpty(node.role)
        }
    }

    // MARK: - Reading order and collapse

    private static let interactiveRoles: Set<AccessibilityElementRole> = [
        .button, .link, .textField, .searchField, .switch, .checkbox, .radioButton, .slider,
        .picker, .tab, .key,
    ]

    /// Whether the screen reader stops at this node.
    ///
    /// Android: the Runner already projects TalkBack's focus tree (vendored focus rules), so every
    /// node is a stop. iOS: AXPTranslator vends containers too; VoiceOver stops at an element with
    /// something to say or an interactive role, never at the application, window or keyboard.
    static func isReadingStop(
        _ node: AccessibilityNode,
        role: AccessibilityElementRole,
        platform: Platform
    ) -> Bool {
        switch platform {
        case .android:
            return true
        case .iOS:
            if [.application, .window, .keyboard].contains(role) { return false }
            return nonEmpty(node.label) != nil
                || nonEmpty(node.value) != nil
                || interactiveRoles.contains(role)
        }
    }

    /// A group with nothing a consumer can read: no text, identifier or signal trait, and not a
    /// reading stop. `standard` removes it and moves its children up.
    static func isEmptyWrapper(
        _ node: AccessibilityNode,
        role: AccessibilityElementRole,
        isStop: Bool,
        platform: Platform
    ) -> Bool {
        guard role == .group || role == .other, !isStop else { return false }
        // The role description names the kind ("Grupo" in a localized UIKit list), not content.
        let texts = [node.label, node.value, node.help, node.placeholder, node.identifier]
        guard texts.allSatisfy({ nonEmpty($0) == nil }) else { return false }
        return traitNames(of: node, includeAll: false).isEmpty
    }

    // MARK: - Values

    static func normalized(_ frame: ScreenRect, in viewport: ScreenRect) -> AccessibilityNormalizedFrame? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        return AccessibilityNormalizedFrame(
            x: rounded((frame.x - viewport.x) / viewport.width),
            y: rounded((frame.y - viewport.y) / viewport.height),
            width: rounded(frame.width / viewport.width),
            height: rounded(frame.height / viewport.height)
        )
    }

    /// Four decimals: 0.0001 of a 400 pt screen is 0.04 pt, far below a touch target.
    static func rounded(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }

    /// The role description only when it says more than the role and traits already do. iOS gives one
    /// for every element ("button", "tab", "heading"); repeating it costs tokens on each node. A custom
    /// description (`accessibilityRoleDescription`, Android `roleDescription`) differs and stays.
    static func informativeRoleDescription(
        _ value: String?,
        role: AccessibilityElementRole,
        traits: [String]
    ) -> String? {
        guard let value = nonEmpty(value) else { return nil }
        let key = value.lowercased().filter { !$0.isWhitespace }
        let defaults = Set(([role.rawValue] + traits).map { $0.lowercased() })
        return defaults.contains(key) || platformDefaultRoleDescriptions.contains(key) ? nil : value
    }

    /// Default descriptions the platform gives under a name other than the canonical role
    /// (measured on iOS 26.2: a search field says "search text field").
    private static let platformDefaultRoleDescriptions: Set<String> = [
        "searchtextfield", "securetextfield", "textfield", "statictext", "group", "scrollarea",
        "radiobutton", "checkbox", "popupbutton", "progressindicator", "webarea",
    ]

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
