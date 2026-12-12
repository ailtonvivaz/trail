import Testing
@testable import TrailRuntime

/// The one element resolver : what a query names in the snapshot is what
/// input acts on.
@Suite("Element query resolver")
struct ElementQueryResolverTests {
    private struct Node {
        var role: PerceptionRole = .button
        var parent: Int? = 0
        var identifier: String?
        var label: String?
        var value: String?
        var frame: (Double, Double, Double, Double) = (0, 100, 400, 40)
        var enabled = true
        var accessibilityHint: ElementAccessibilityHint?
    }

    private static func snapshot(
        _ nodes: [Node],
        systemOwner: String? = nil
    ) throws -> PerceptionSnapshot {
        let applicationID = "app.trail.fixture"
        var platform = [
            PlatformPerceptionNode(
                index: 0,
                parentIndex: nil,
                // A system surface over the app is reported as its `window` (Android's dialog,
                // iOS's SpringBoard tree).
                role: systemOwner == nil ? .application : .window,
                platformRole: "AXApplication",
                frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800),
                enabled: true,
                systemOwner: systemOwner
            ),
        ]
        for (offset, node) in nodes.enumerated() {
            let frame = try ScreenRect(x: node.frame.0, y: node.frame.1, width: node.frame.2, height: node.frame.3)
            platform.append(PlatformPerceptionNode(
                index: offset + 1,
                parentIndex: node.parent,
                role: node.role,
                platformRole: node.role == .button ? "AXButton" : "AXStaticText",
                accessibilityIdentifier: node.identifier,
                label: node.label,
                value: node.value,
                frameInScreenPoints: frame,
                enabled: node.enabled,
                activationPointInScreenPoints: try ScreenPoint(
                    x: frame.x + frame.width / 2,
                    y: frame.y + frame.height / 2
                ),
                accessibilityHint: node.accessibilityHint
            ))
        }
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: applicationID,
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800),
                    scale: 3
                ),
                nodes: platform
            ),
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: "snapshot",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }

    private static func reason(_ error: TrailError) -> String? {
        error.details.first { $0.key == "reason" }?.value
    }

    @Test("Grounding says whether its snapshot shows the keyboard, so typing does not read again")
    func groundingCarriesKeyboardState() throws {
        let field = Node(role: .textField, identifier: "field")
        let withoutKeyboard = try Self.snapshot([field])
        let withKeyboard = try Self.snapshot([field, Node(role: .key, label: "q", frame: (0, 600, 40, 40))])

        #expect(ElementQueryResolver.keyboardShown(in: withoutKeyboard) == false)
        #expect(ElementQueryResolver.keyboardShown(in: withKeyboard) == true)
        let grounded = try ElementQueryResolver.resolve(
            ElementQuery(accessibilityIdentifier: "field"),
            in: withKeyboard
        )
        #expect(grounded.grounding.keyboardShown == true)
    }

    @Test("index is the n-th match in document order")
    func indexInDocumentOrder() throws {
        let snapshot = try Self.snapshot([
            Node(role: .text, identifier: "permissions.list", label: "System permissions", frame: (0, 50, 400, 40)),
            Node(identifier: "permissions.list", label: "Camera", frame: (0, 100, 400, 40)),
            Node(identifier: "permissions.list", label: "Photos", frame: (0, 140, 400, 40)),
        ])
        let second = try ElementQueryResolver.resolve(
            ElementQuery(accessibilityIdentifier: "permissions.list", index: 2),
            in: snapshot
        )
        #expect(second.element.label == "Photos")
        #expect(second.grounding.activationPointInScreenPoints != nil)
    }

    @Test("A repeated identifier is narrowed by label, value or role")
    func identifierCombinesWithLabelAndValue() throws {
        let snapshot = try Self.snapshot([
            Node(identifier: "permissions.list", label: "Camera, not_determined", frame: (0, 100, 400, 40)),
            Node(identifier: "permissions.list", label: "Photos, not_determined", frame: (0, 140, 400, 40)),
        ])
        let byLabel = try ElementQueryResolver.resolve(
            ElementQuery(label: "Photos, not_determined", accessibilityIdentifier: "permissions.list"),
            in: snapshot
        )
        #expect(byLabel.element.label == "Photos, not_determined")
        let byValue = try ElementQueryResolver.resolve(
            ElementQuery(value: "Camera, not_determined", accessibilityIdentifier: "permissions.list"),
            in: snapshot
        )
        #expect(byValue.element.label == "Camera, not_determined")
    }

    @Test("label matches the accessibility label only, never the value")
    func labelIsLabelOnly() throws {
        let snapshot = try Self.snapshot([
            Node(role: .textField, label: "Name", value: "Close", frame: (0, 100, 400, 40)),
            Node(label: "Close", frame: (0, 200, 400, 40)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(label: "Close"), in: snapshot)
        #expect(resolved.element.role == .button)
    }

    @Test("A tie prefers the element on screen, then the one that acts")
    func tieBreaking() throws {
        let snapshot = try Self.snapshot([
            Node(label: "Continue", frame: (0, 900, 400, 40)),
            Node(role: .text, label: "Continue", frame: (0, 100, 400, 40)),
            Node(label: "Continue", frame: (0, 300, 400, 40)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(value: "Continue"), in: snapshot)
        #expect(resolved.element.frameInScreenPoints.y == 300)

        let tie = try Self.snapshot([
            Node(label: "Delete", frame: (0, 100, 400, 40)),
            Node(label: "Delete", frame: (0, 300, 400, 40)),
        ])
        #expect {
            try ElementQueryResolver.resolve(ElementQuery(value: "Delete"), in: tie)
        } throws: { error in
            (error as? TrailError)?.code == .targetAmbiguous
        }

        // Duplicate controls hidden inside a collapsed zero-height accordion do not make the
        // single visible control ambiguous.
        let accordions = try Self.snapshot([
            Node(role: .other, parent: 0, identifier: "accordion.expanded", frame: (0, 100, 400, 120)),
            Node(role: .button, parent: 1, identifier: "btn_select_fare", label: "Selecionar", frame: (20, 140, 360, 48)),
            Node(role: .other, parent: 0, identifier: "accordion.collapsed", frame: (0, 240, 400, 0)),
            Node(role: .button, parent: 3, identifier: "btn_select_fare", label: "Selecionar", frame: (20, 240, 360, 48)),
        ])
        let fare = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "btn_select_fare"), in: accordions)
        #expect(fare.element.elementID == "node-2")

        // When one duplicate is covered by another control and only one is clear, select the clear one.
        let coveredDuplicate = try Self.snapshot([
            Node(role: .button, parent: 0, identifier: "btn_select_fare", label: "Selecionar", frame: (20, 100, 360, 48)),
            Node(role: .button, parent: 0, identifier: "overlay", label: "Banner", frame: (0, 90, 400, 70)),
            Node(role: .button, parent: 0, identifier: "btn_select_fare", label: "Selecionar", frame: (20, 300, 360, 48)),
        ])
        let clearFare = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "btn_select_fare"), in: coveredDuplicate)
        #expect(clearFare.element.elementID == "node-3")
    }

    private static func cause(_ error: TrailError) -> String? {
        error.details.first { $0.key == "cause" }?.value
    }

    @Test("target_not_hittable names why: disabled, off screen, zero size")
    func notHittableCauses() throws {
        func refusal(_ node: Node) throws -> TrailError {
            let snapshot = try Self.snapshot([node])
            do {
                _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "t"), in: snapshot)
            } catch let error as TrailError {
                return error
            }
            Issue.record("the element was resolved")
            return TrailError(code: .targetNotActionable, message: "resolved")
        }
        let disabled = try refusal(Node(identifier: "t", label: "T", enabled: false))
        #expect(Self.reason(disabled) == TapRefusalReason.notHittable)
        #expect(Self.cause(disabled) == "disabled")
        let far = try refusal(Node(identifier: "t", label: "T", frame: (0, 1200, 400, 40)))
        #expect(Self.reason(far) == "target_not_hittable")
        #expect(Self.cause(far) == "offscreen")
        let flat = try refusal(Node(identifier: "t", label: "T", frame: (10, 100, 0, 0)))
        #expect(Self.reason(flat) == "target_not_hittable")
        #expect(Self.cause(flat) == "zero_size")
    }

    @Test("A seal that takes no touch, drawn later, does not cover the entry")
    func inertSealDoesNotCover() throws {
        let snapshot = try Self.snapshot([
            Node(identifier: "entry", label: "Multi-touch", frame: (0, 150, 400, 44)),
            Node(role: .text, identifier: "app-shell.runtime", label: "Runtime", frame: (300, 60, 90, 30)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(value: "Multi-touch"), in: snapshot)
        #expect(resolved.element.accessibilityIdentifier == "entry")
        // Even a seal that acts but lies elsewhere leaves the entry free.
        let button = try Self.snapshot([
            Node(identifier: "entry", label: "Multi-touch", frame: (0, 150, 400, 44)),
            Node(identifier: "seal", label: "Runtime", frame: (300, 60, 90, 30)),
        ])
        #expect(try ElementQueryResolver.resolve(ElementQuery(value: "Multi-touch"), in: button).element.label == "Multi-touch")
    }

    @Test("A disabled element is refused as target_not_hittable (cause disabled), never tapped")
    func disabledIsRefused() throws {
        let snapshot = try Self.snapshot([
            Node(identifier: "biometrics.authenticate", label: "Authenticate", enabled: false),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "biometrics.authenticate"), in: snapshot)
            Issue.record("A disabled element must be refused.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
            #expect(Self.reason(error) == "target_not_hittable")
        }
    }

    @Test("An element whose centre is off screen is refused with where it is")
    func offscreenIsRefused() throws {
        let snapshot = try Self.snapshot([Node(identifier: "far", label: "Far", frame: (0, 1200, 400, 40))])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "far"), in: snapshot)
            Issue.record("An off-screen element must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_not_hittable")
            #expect(error.details.contains { $0.key == "y" })
        }
    }

    @Test("A later element that acts and holds the activation point covers the target")
    func coveredByLaterElement() throws {
        let snapshot = try Self.snapshot([
            Node(identifier: "cell", label: "Cell", frame: (250, 290, 110, 64)),
            Node(identifier: "overlay", label: "Topmost overlay", frame: (254, 288, 132, 72)),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "cell"), in: snapshot)
            Issue.record("A covered element must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_covered")
            #expect(error.details.contains { $0.key == "cause" && $0.value == "Topmost overlay" })
        }
        // The element's own content is not a cover.
        let own = try Self.snapshot([
            Node(identifier: "row", label: "Row", frame: (0, 100, 400, 40)),
            Node(role: .button, parent: 1, identifier: "row.inner", label: "Inner", frame: (0, 100, 400, 40)),
        ])
        _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "row"), in: own)

        // A hit-test that lands on the element's own accessible parent wrapper is not covered;
        // an unrelated sibling occupying the same point still covers it.
        let inner = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "row.inner"), in: own)
        let parentHit = ElementSignature(own.elements[1])
        #expect(TapHitTest.judge(
            inner.grounding,
            occupant: parentHit,
            name: "Row",
            at: try ScreenPoint(x: 200, y: 120)
        ) == .clear)
        let siblingHit = ElementSignature(
            role: .button,
            platformRole: "AXButton",
            accessibilityIdentifier: "other.overlay",
            label: "Overlay",
            frameInScreenPoints: try ScreenRect(x: 0, y: 100, width: 400, height: 40)
        )
        #expect(TapHitTest.judge(
            inner.grounding,
            occupant: siblingHit,
            name: "Overlay",
            at: try ScreenPoint(x: 200, y: 120)
        ) == .covered(cause: "Overlay"))
    }

    @Test("An adjustable ancestor and SVG descendants never cover the seat; tap, wait and scroll agree")
    func ancestorsAndDescendantsDoNotCover() throws {
        // A large grid in a production app (React Native, Android): the row is a SeekBar, the cell a child ViewGroup, its
        // drawing an SVG subtree laid over the seat. Siblings share the slider.
        let snapshot = try Self.snapshot([
            Node(role: .other, parent: 0, identifier: "content", frame: (0, 0, 400, 800)),
            Node(role: .slider, parent: 1, identifier: "seat-row-6", frame: (16, 430, 379, 48)),
            Node(role: .button, parent: 2, identifier: "seat-6A", frame: (29, 438, 32, 32)),
            Node(role: .other, parent: 3, frame: (29, 438, 32, 32)),
            Node(role: .other, parent: 4, frame: (29, 438, 32, 32)),
            Node(role: .other, parent: 5, frame: (31, 440, 28, 28)),
            Node(role: .other, parent: 5, frame: (33, 442, 24, 24)),
            Node(role: .button, parent: 2, identifier: "seat-6B", frame: (70, 438, 32, 32)),
        ])
        let query = try ElementQuery(accessibilityIdentifier: "seat-6A")
        let resolved = try ElementQueryResolver.resolve(query, in: snapshot)
        #expect(resolved.element.accessibilityIdentifier == "seat-6A")
        // The element wait and scroll-into-view read the very same rule.
        let sighting = ElementSighting.perception(query, in: snapshot)
        #expect(sighting.treeCoveredBy == nil)
    }

    // Trimmed Trail Sample Expo tree and hit probes from Fixtures on the physical iPhone.
    private static let networkHint = "fetch GET/POST/PUT/DELETE, errors, redirects, slow, images and failures."
    private static let network = Node(
        identifier: "network.entry", label: "Network", frame: (16, 686.9999974568685, 370, 72),
        accessibilityHint: ElementAccessibilityHint(text: networkHint, processID: 4242)
    )
    private static let networkSubtitle = Node(
        role: .text, label: networkHint, frame: (76, 717.6666644414266, 265.6666564941406, 29.66666603088379)
    )

    @Test("Folded Network subtitle matches only its own button and process", arguments: [false, true])
    func foldedNetworkSubtitle(independentText: Bool) throws {
        let crash = Node(identifier: "crash.entry", label: "Crash", frame: (16, 614.9999974568685, 370, 72))
        let snapshot = try Self.snapshot([crash, Self.network] + (independentText ? [Self.networkSubtitle] : []))
        let query = try ElementQuery(accessibilityIdentifier: "network.entry")
        let grounding = try ElementQueryResolver.resolve(query, in: snapshot).grounding
        let subtitle = Self.networkSubtitle
        let hit = ElementSignature(
            role: .text, platformRole: "automation:48/role:17", label: subtitle.label,
            frameInScreenPoints: try ScreenRect(
                x: subtitle.frame.0, y: subtitle.frame.1, width: subtitle.frame.2, height: subtitle.frame.3
            )
        )
        #expect(grounding.isHit(by: hit, accessibilityProcessID: 4242) == !independentText)
        #expect(!grounding.isHit(by: hit, accessibilityProcessID: 123))
    }

    @Test("Reported parts belong to the button; a separate surface can cover the same box")
    func buttonContentHit() throws {
        var subtitle = Self.networkSubtitle
        subtitle.parent = 1
        // Reattach the observed hit nodes as descendants to exercise the subtree path.
        let snapshot = try Self.snapshot([
            Self.network,
            Node(role: .text, parent: 1, label: "Network", frame: (76, 698.6666644414266, 265.6666564941406, 16)),
            subtitle,
            Node(role: .text, parent: 1, label: "\u{F350}",
                frame: (37.33333349227905, 712.9999974568685, 19.33333396911621, 19.66666603088379)),
            Node(role: .other, parent: 1, frame: (32, 708, 18, 18)),
        ])
        let query = try ElementQuery(accessibilityIdentifier: "network.entry")
        let grounding = try ElementQueryResolver.resolve(query, in: snapshot).grounding
        for child in snapshot.elements.dropFirst(2) {
            #expect(grounding.isHit(by: ElementSignature(child)))
        }
        let frame = grounding.signature.frameInScreenPoints
        #expect(!grounding.isHit(by: ElementSignature(
            role: .window, platformRole: "AXWindow", frameInScreenPoints: frame
        )))
        #expect(!grounding.isHit(by: ElementSignature(
            role: .button, platformRole: "AXButton", accessibilityIdentifier: "sheet.close",
            label: "Close", frameInScreenPoints: frame
        )))
        #expect(!grounding.isHit(by: ElementSignature(
            role: .key, platformRole: "AXKey", label: "space", frameInScreenPoints: frame
        )))
    }

    @Test("A button in the gap between tabs is covered by the tab bar; tabs stay tappable")
    func coveredByTabBarGap() throws {
        let snapshot = try Self.snapshot([
            // Content first in pre-order, so every tab after it could cover it.
            Node(identifier: "btn_origin", label: "Origem", frame: (16, 300, 368, 56)),
            Node(identifier: "btn_search", label: "Buscar", frame: (24, 700, 352, 64)),
            Node(role: .other, frame: (0, 0, 400, 800)),
            // Segmented tabs at the top, same parent (flat RN tree): their own bar, not one box
            // reaching down to the tab bar.
            Node(role: .tab, parent: 3, label: "Ida e volta", frame: (16, 80, 120, 36)),
            Node(role: .tab, parent: 3, label: "Um trecho", frame: (264, 80, 120, 36)),
            Node(role: .tab, parent: 3, label: "Início", frame: (30, 700, 44, 52)),
            Node(role: .tab, parent: 3, label: "Buscar", frame: (90, 700, 90, 52)),
            Node(role: .tab, parent: 3, label: "Log-in", frame: (220, 700, 70, 52)),
        ])
        _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "btn_origin"), in: snapshot)
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "btn_search"), in: snapshot)
            Issue.record("A button under the tab bar must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_covered")
            #expect(error.details.contains { $0.key == "cause" && $0.value == "tab bar" })
        }
        let tab = try ElementQueryResolver.resolve(ElementQuery(value: "Início"), in: snapshot)
        #expect(tab.element.role == .tab)
    }

    @Test("A bar item reported as button beside the tabs is part of the bar, not covered by it (production app signed in, iOS)")
    func barItemReportedAsButtonJoinsTheBar() throws {
        // Measured (production app signed in, orders tab): flat tree, every item a child of
        // the application (frames moved up 100 pt to fit the fixture root); "Início" and "Log-in" report AXButton,
        // the rest AXRadioButton.
        let snapshot = try Self.snapshot([
            Node(role: .button, parent: 0, identifier: "btn_add_trip", frame: (330, 690, 48, 60)),
            Node(role: .button, parent: 0, identifier: "main-tabs.item.home", frame: (32, 684, 44, 52)),
            Node(role: .tab, parent: 0, identifier: "main-tabs.item.search", frame: (80.3, 684, 44, 52)),
            Node(role: .button, parent: 0, identifier: "main-tabs.item.orders", frame: (132.7, 684, 44, 52)),
            Node(role: .tab, parent: 0, identifier: "main-tabs.item.my-trips", frame: (185, 684, 136.7, 52)),
            Node(role: .tab, parent: 0, identifier: "main-tabs.item.rewards", frame: (326, 684, 44, 52)),
        ])
        for id in ["main-tabs.item.home", "main-tabs.item.orders", "main-tabs.item.search"] {
            let resolved = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: id), in: snapshot)
            #expect(resolved.element.accessibilityIdentifier == id)
        }
        // Content under the bar (taller than its row, crossing a tab) stays covered by it.
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "btn_add_trip"), in: snapshot)
            Issue.record("A button under the tab bar must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_covered")
            #expect(error.details.contains { $0.key == "cause" && $0.value == "tab bar" })
        }
    }

    @Test("An icon-font glyph (private use) at the end of a label does not stop the visible text from matching")
    func privateUseGlyphIsIgnoredTolerantly() throws {
        // A production app: the installments selector's label ends with the chevron U+F1A9,
        // which a terminal prints as a blank.
        let snapshot = try Self.snapshot([
            Node(role: .button, label: "Pay in installments, \u{F1A9}", frame: (16, 300, 368, 56)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(value: "Pay in installments,"), in: snapshot)
        #expect(resolved.element.label == "Pay in installments, \u{F1A9}")
    }

    @Test("A field under the keyboard names the keyboard, not the key or suggestion on its point")
    func coveredByKeyboard() throws {
        let snapshot = try Self.snapshot([
            Node(role: .textField, identifier: "inpt_number", frame: (16, 600, 368, 44)),
            Node(role: .keyboard, frame: (0, 520, 400, 280)),
            // A QuickType suggestion inside the keyboard sits right on the field's point.
            Node(role: .button, parent: 2, label: "t", frame: (0, 600, 200, 44)),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "inpt_number"), in: snapshot)
            Issue.record("A field under the keyboard must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_covered")
            #expect(error.details.contains { $0.key == "cause" && $0.value == "keyboard" })
            #expect(error.message.hasPrefix("The keyboard is drawn over"))
        }
    }

    @Test("A group inside the keyboard reporting a frame past the screen does not cover the app")
    func stretchedKeyboardGroup() throws {
        // iOS 27.2 automation read: the suggestion bar holds a group from above the screen to
        // past its bottom; the field above the keyboard must stay tappable.
        let snapshot = try Self.snapshot([
            Node(role: .textField, identifier: "input-field", frame: (16, 160, 368, 44)),
            Node(role: .keyboard, frame: (0, 546, 402, 328)),
            Node(role: .other, parent: 2, frame: (0, -54, 402, 1244)),
            Node(role: .other, parent: 3, frame: (0, 546, 402, 44)),
            Node(role: .key, parent: 2, label: "q", frame: (4, 600, 36, 46)),
        ])
        let field = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "input-field"), in: snapshot)
        #expect(field.element.accessibilityIdentifier == "input-field")
    }

    @Test("Loose keys from the host source (no keyboard container) cover as the keyboard")
    func coveredByLooseKeys() throws {
        // Host AX source (iOS 27.2): keys come as `key` children of the application, no container.
        let snapshot = try Self.snapshot([
            Node(role: .textField, identifier: "inpt_number", frame: (16, 610, 368, 44)),
            Node(role: .key, label: "q", frame: (4, 560, 36, 46)),
            // A gap between keys lies on the field's point: the keyboard still covers it.
            Node(role: .key, label: "t", frame: (164, 660, 36, 46)),
            Node(role: .key, label: "space", frame: (100, 740, 200, 46)),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "inpt_number"), in: snapshot)
            Issue.record("A field under the loose keys must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_covered")
            #expect(error.details.contains { $0.key == "cause" && $0.value == "keyboard" })
            #expect(error.message.hasPrefix("The keyboard is drawn over"))
        }
        // A key is never covered by its sibling keys: tapping one goes through.
        let key = try ElementQueryResolver.resolve(ElementQuery(value: "t"), in: snapshot)
        #expect(key.element.role == .key)
    }

    @Test("With the keyboard up, a missing element says the keyboard may hide it (iOS drops what it covers)")
    func notFoundUnderKeyboard() throws {
        // A production app, iOS 26.2: with the keyboard up, `inpt_email` and the footer button are not in
        // the host tree at all; only the keys are.
        let withKeyboard = try Self.snapshot([
            Node(role: .textField, identifier: "inpt_fullname", frame: (24, 320, 352, 61)),
            Node(role: .key, label: "q", frame: (4, 590, 39, 54)),
            Node(role: .key, label: "w", frame: (44, 590, 39, 54)),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "inpt_email"), in: withKeyboard)
            Issue.record("A missing element must be refused.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
            #expect(error.message.contains("The keyboard is up"))
            #expect(error.details.contains(.init(key: "keyboardVisible", value: "true")))
        }

        // Without the keyboard the plain not-found message stands.
        let plain = try Self.snapshot([
            Node(role: .textField, identifier: "inpt_fullname", frame: (24, 320, 352, 61)),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "inpt_email"), in: plain)
            Issue.record("A missing element must be refused.")
        } catch let error as TrailError {
            #expect(!error.message.contains("keyboard"))
            #expect(!error.details.contains { $0.key == "keyboardVisible" })
        }
    }

    @Test("A card's own clickable surface over its text takes the tap; an outside cover still refuses")
    func containerHitArea() throws {
        // Compose draws a clickable card as a button over the card's text (sample, Android 36).
        let card = try Self.snapshot([
            Node(role: .other, identifier: "form-focus.entry", frame: (20, 384, 371, 72)),
            Node(role: .text, parent: 1, label: "Form and focus", frame: (36, 398, 119, 24)),
            Node(role: .button, parent: 1, frame: (20, 384, 371, 72)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(value: "Form and focus"), in: card)
        #expect(resolved.element.elementID == "node-3")
        #expect(resolved.element.role == .button)

        // The same text under a tab bar laid over the screen from another subtree is refused.
        let tabBar = try Self.snapshot([
            Node(role: .other, identifier: "cell", frame: (0, 700, 400, 60)),
            Node(role: .text, parent: 1, label: "Last row", frame: (16, 716, 200, 24)),
            Node(role: .button, label: "Home tab", frame: (0, 690, 400, 110)),
        ])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(value: "Last row"), in: tabBar)
            Issue.record("A text under a tab bar must be refused.")
        } catch let error as TrailError {
            #expect(Self.reason(error) == "target_covered")
        }

        // A target that acts on its own is never retargeted.
        let button = try Self.snapshot([
            Node(role: .other, identifier: "row", frame: (0, 100, 400, 60)),
            Node(role: .button, parent: 1, label: "Inner", frame: (16, 110, 100, 40)),
            Node(role: .button, parent: 1, label: "Surface", frame: (0, 100, 400, 60)),
        ])
        #expect(throws: TrailError.self) {
            try ElementQueryResolver.resolve(ElementQuery(value: "Inner"), in: button)
        }
    }

    @Test("An identified wrapper with no name of its own is tapped through the named control drawn over it")
    func namelessWrapperForwardsToNamedControl() throws {
        // A React Native select: `form.date` has the identifier, "Date" is the control a person touches.
        let select = try Self.snapshot([
            Node(role: .other, frame: (20, 300, 360, 64)),
            Node(role: .button, parent: 1, identifier: "form.date", frame: (20, 300, 360, 64)),
            Node(role: .button, parent: 1, identifier: "input-select.content", label: "Date", frame: (20, 300, 360, 64)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "form.date"), in: select)
        #expect(resolved.element.accessibilityIdentifier == "input-select.content")

        // A named control under another one is still never retargeted.
        let named = try Self.snapshot([
            Node(role: .other, frame: (20, 300, 360, 64)),
            Node(role: .button, parent: 1, identifier: "form.date", label: "Date", frame: (20, 300, 360, 64)),
            Node(role: .button, parent: 1, identifier: "other", label: "Other", frame: (20, 300, 360, 64)),
        ])
        #expect(throws: TrailError.self) {
            try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "form.date"), in: named)
        }
    }

    @Test("A control drawn as plain containers resolves to the outermost match, not an ambiguity")
    func plainNestedDuplicatesResolveToTheOutermost() throws {
        // A React Native segmented control: the container and the text inside it share the name and
        // neither declares an action.
        let tabs = try Self.snapshot([
            Node(role: .other, frame: (0, 0, 400, 800)),
            Node(role: .other, parent: 1, identifier: "segmented-control.button", label: "Flight number", frame: (200, 100, 180, 40)),
            Node(role: .text, parent: 2, label: "Flight number", frame: (230, 110, 120, 20)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(label: "Flight number"), in: tabs)
        #expect(resolved.element.accessibilityIdentifier == "segmented-control.button")
    }

    @Test("One heading drawn twice as siblings resolves to the first; different things stay ambiguous")
    func identicalSiblingsCollapseButRealAmbiguityRemains() throws {
        let twice = try Self.snapshot([
            Node(role: .other, frame: (0, 0, 400, 800)),
            Node(role: .other, parent: 0, label: "Boarding passes", frame: (20, 100, 300, 40)),
            Node(role: .other, parent: 0, label: "Boarding passes", frame: (20, 101, 300, 40)),
        ])
        let resolved = try ElementQueryResolver.resolve(ElementQuery(label: "Boarding passes"), in: twice)
        #expect(resolved.element.elementID == twice.elements[2].elementID)

        // The same name in two places on the screen is a real ambiguity.
        let apart = try Self.snapshot([
            Node(role: .other, frame: (0, 0, 400, 800)),
            Node(role: .button, parent: 0, identifier: "first", label: "Open", frame: (20, 100, 300, 40)),
            Node(role: .button, parent: 0, identifier: "second", label: "Open", frame: (20, 400, 300, 40)),
        ])
        #expect(throws: TrailError.self) {
            try ElementQueryResolver.resolve(ElementQuery(label: "Open"), in: apart)
        }
    }

    @Test("A reference to an element's identity picks it among identical ones, and a missing one is stale")
    func stableIDNamesOneElement() throws {
        // Two buttons with the same identifier and no label: neither an id nor a text tells them apart.
        let snapshot = try Self.snapshot([
            Node(role: .other, frame: (0, 0, 400, 800)),
            Node(role: .button, parent: 0, identifier: "same", frame: (20, 100, 300, 40)),
            Node(role: .button, parent: 0, identifier: "same", frame: (20, 400, 300, 40)),
        ])
        #expect(throws: TrailError.self) {
            try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "same"), in: snapshot)
        }
        let second = snapshot.elements[2]
        let resolved = try ElementQueryResolver.resolve(
            ElementQuery(stableID: second.stableID, elementReference: "e2"),
            in: snapshot
        )
        #expect(resolved.element.elementID == second.elementID)

        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(stableID: "no-such-element"), in: snapshot)
            Issue.record("A reference to an element that is not on the screen must be refused")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
            #expect(error.details.contains { $0.key == "reason" && $0.value == "stale_ref" })
        }
    }

    @Test("A shared hit area preserves the field the query named", arguments: [false, true])
    func sharedHitArea(covered: Bool) throws {
        let fields = [
            Node(role: .other, frame: (20, 300, 360, 144)),
            Node(role: .other, parent: 1, identifier: "form.origin", frame: (20, 300, 360, 64)),
            Node(role: .button, parent: 1, identifier: "form.hit-area", frame: (20, 300, 360, 144)),
        ]
        let overlay = Node(identifier: "banner", label: "Banner", frame: (20, 300, 360, 64))
        let snapshot = try Self.snapshot(fields + (covered ? [overlay] : []))
        let query = try ElementQuery(accessibilityIdentifier: "form.origin")
        let sighting = ElementSighting.perception(query, in: snapshot)
        if covered {
            #expect(sighting.treeCoveredBy == "Banner")
            #expect(throws: TrailError.self) {
                try ElementQueryResolver.resolve(query, in: snapshot)
            }
        } else {
            let resolved = try ElementQueryResolver.resolve(query, in: snapshot)
            #expect(resolved.element.accessibilityIdentifier == "form.hit-area")
            #expect(TapHitTest.touchPoint(of: resolved.grounding) == (try ScreenPoint(x: 200, y: 332)))
            #expect(resolved.grounding.isHit(by: ElementSignature(snapshot.elements[2])))
            #expect(sighting.grounding == resolved.grounding)
        }
    }

    @Test("A system dialog's controls are ordinary targets, by text or identifier")
    func systemDialogControlsResolve() throws {
        // iOS: SpringBoard's notification request, buttons with no identifier.
        let springBoard = try Self.snapshot(
            [
                Node(role: .text, label: "Allow notifications?", frame: (70, 360, 260, 40)),
                Node(label: "Don’t Allow", frame: (57, 494, 140, 48)),
                Node(label: "Allow", frame: (205, 494, 140, 48)),
            ],
            systemOwner: "com.apple.springboard"
        )
        #expect(springBoard.elements[0].systemOwner == "com.apple.springboard")
        let allow = try ElementQueryResolver.resolve(ElementQuery(value: "Allow"), in: springBoard)
        #expect(allow.element.elementID == "node-3")
        // Android: the permission controller names its buttons with resource ids.
        let permission = try Self.snapshot(
            [
                Node(role: .text, label: "Allow Sample to send you notifications?", frame: (40, 300, 320, 60)),
                Node(identifier: "com.android.permissioncontroller:id/permission_allow_button", label: "Allow", frame: (40, 400, 320, 48)),
                Node(identifier: "com.android.permissioncontroller:id/permission_deny_button", label: "Don’t allow", frame: (40, 460, 320, 48)),
            ],
            systemOwner: "com.android.permissioncontroller"
        )
        let deny = try ElementQueryResolver.resolve(
            ElementQuery(accessibilityIdentifier: "com.android.permissioncontroller:id/permission_deny_button"),
            in: permission
        )
        #expect(deny.element.elementID == "node-3")
    }

    @Test("A target behind a system dialog is system_overlay_present naming its owner, not not-found")
    func targetBehindSystemDialog() throws {
        let snapshot = try Self.snapshot(
            [Node(label: "Allow", frame: (205, 494, 140, 48))],
            systemOwner: "com.apple.springboard"
        )
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "permissions.refresh"), in: snapshot)
            Issue.record("A query behind a system dialog must say the dialog covers the app.")
        } catch let error as TrailError {
            #expect(error.code == .systemOverlayPresent)
            #expect(error.details.contains { $0.key == "systemOwner" && $0.value == "com.apple.springboard" })
        }
        // Without a system surface the same query is plainly not found.
        let plain = try Self.snapshot([Node(label: "Allow", frame: (205, 494, 140, 48))])
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "permissions.refresh"), in: plain)
            Issue.record("A missing element must fail.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
        }
    }
}
