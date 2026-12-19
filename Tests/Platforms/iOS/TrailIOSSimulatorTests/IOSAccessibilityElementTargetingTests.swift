import Testing
import TrailIOSAccessibility
@testable import TrailRuntime

@testable import TrailIOSSimulator

/// The iOS side of single-source targeting and perception, each rule measured on a device first.
@Suite("Accessibility element targeting and perception")
struct IOSAccessibilityElementTargetingTests {
    @Test("An empty hit cannot confirm a button behind a launch overlay")
    func missingButtonHit() throws {
        let frame = try ScreenRect(x: 16, y: 260, width: 360, height: 44)
        let button = Self.grounding(role: .button, platformRole: "AXButton", frame: frame, activation: nil)
        let drawing = Self.grounding(role: .image, platformRole: "AXImage", frame: frame, activation: nil)
        #expect(IOSSimulatorSessionConnection.missingHitCoverage(for: button) == .unconfirmed)
        #expect(IOSSimulatorSessionConnection.missingHitCoverage(for: drawing) == .clear)
    }

    private static func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 402, height: 874),
            scale: 3
        )
    }

    private static func grounding(
        role: PerceptionRole = .switch,
        platformRole: String = "AXCheckBox",
        label: String? = "Texto em Negrito",
        identifier: String? = nil,
        frame: ScreenRect,
        activation: ScreenPoint?,
        descendants: [ElementSignature] = []
    ) -> GroundedElement {
        GroundedElement(
            elementID: "node-1",
            signature: ElementSignature(
                role: role,
                platformRole: platformRole,
                accessibilityIdentifier: identifier,
                label: label,
                frameInScreenPoints: frame
            ),
            activationPointInScreenPoints: activation,
            enabled: true,
            focused: nil,
            placeholder: nil,
            descendants: descendants
        )
    }

    @Test("The point is the element's own activation point, not the centre of its frame")
    func tapsTheActivationPointNotTheCentre() throws {
        // A Settings switch row: the frame is the whole row, the switch is on the right. The centre
        // (x = 0.5) lands on the label and toggled 0 of 4 switches; the activation point 4 of 4.
        let row = Self.grounding(
            frame: try ScreenRect(x: 36, y: 146, width: 330, height: 28),
            activation: try ScreenPoint(x: 336.5, y: 160.3)
        )
        let point = try #require(
            IOSAccessibilityElementTargeting.normalizedActivationPoint(of: row, in: try Self.geometry())
        )
        #expect(abs(point.x - 336.5 / 402) < 0.0001)
    }

    @Test("An element scrolled away reports (0, 0); its frame proves it is not on screen")
    func offscreenElementHasNoPoint() throws {
        let row = Self.grounding(
            frame: try ScreenRect(x: 36, y: 1084, width: 330, height: 28),
            activation: try ScreenPoint(x: 0, y: 0)
        )
        #expect(IOSAccessibilityElementTargeting.normalizedActivationPoint(of: row, in: try Self.geometry()) == nil)
        let below = Self.grounding(
            frame: try ScreenRect(x: 16, y: 850, width: 370, height: 52),
            activation: try ScreenPoint(x: 201, y: 876)
        )
        #expect(IOSAccessibilityElementTargeting.normalizedActivationPoint(of: below, in: try Self.geometry()) == nil)
        let position = try #require(
            IOSAccessibilityElementTargeting.normalizedActivationPosition(of: below, in: try Self.geometry())
        )
        #expect(position.y > 1)
    }

    @Test("A field on screen that reports (0, 0) while editing is acted on inside its own frame")
    func editingFieldWithoutActivationPoint() throws {
        // Measured on a UIKit and a React Native text field: while it is being edited the host
        // reports its activation point as (0, 0), and a second fill hit-tested the screen corner.
        let field = Self.grounding(
            frame: try ScreenRect(x: 16, y: 94, width: 370, height: 34),
            activation: try ScreenPoint(x: 0, y: 0)
        )
        let point = try #require(
            IOSAccessibilityElementTargeting.normalizedActivationPoint(of: field, in: try Self.geometry())
        )
        #expect(abs(point.x - 201.0 / 402) < 0.0001)
        #expect(abs(point.y - 111.0 / 874) < 0.0001)
        // An element whose frame holds the corner keeps the (0, 0) it reports.
        let corner = Self.grounding(
            frame: try ScreenRect(x: 0, y: 0, width: 44, height: 44),
            activation: try ScreenPoint(x: 0, y: 0)
        )
        let cornerPoint = try #require(
            IOSAccessibilityElementTargeting.normalizedActivationPoint(of: corner, in: try Self.geometry())
        )
        #expect(cornerPoint.x == 0 && cornerPoint.y == 0)
    }

    @Test("A hit on the tab bar is not the button under it; a hit on its own text is")
    func hitMatching() throws {
        let button = Self.grounding(
            role: .button,
            platformRole: "AXButton",
            label: "Accessibility",
            identifier: "accessibility.entry",
            frame: try ScreenRect(x: 16, y: 798, width: 370, height: 52),
            activation: try ScreenPoint(x: 201, y: 824),
            descendants: [
                ElementSignature(
                    role: .text,
                    platformRole: "AXStaticText",
                    label: "Accessibility detail",
                    frameInScreenPoints: try ScreenRect(x: 30, y: 810, width: 120, height: 20)
                ),
            ]
        )
        let tab = ElementSignature(
            role: .tab,
            platformRole: "AXRadioButton",
            label: "Fixtures",
            frameInScreenPoints: try ScreenRect(x: 100, y: 800, width: 90, height: 50)
        )
        #expect(!button.isHit(by: tab))
        #expect(button.isHit(by: button.signature))
        #expect(button.isHit(by: button.descendants[0]))
        let sameBox = ElementSignature(
            role: .other,
            platformRole: "AXGroup",
            frameInScreenPoints: try ScreenRect(x: 16, y: 798, width: 370, height: 52)
        )
        #expect(button.isHit(by: sameBox))
        // The cell's own title, left out of the tree with the element's other parts.
        let title = ElementSignature(
            role: .text,
            platformRole: "AXStaticText",
            label: "Accessibility",
            frameInScreenPoints: try ScreenRect(x: 60, y: 812, width: 50, height: 22)
        )
        #expect(button.isHit(by: title))
        // A toast's label drawn inside the cell is not the cell's text: it covers the cell.
        let toastLabel = ElementSignature(
            role: .text,
            platformRole: "AXStaticText",
            label: "Saved",
            frameInScreenPoints: try ScreenRect(x: 60, y: 812, width: 280, height: 22)
        )
        #expect(!button.isHit(by: toastLabel))
        // The icon of an icon-only control is named by its symbol, not by the control's label.
        let icon = ElementSignature(
            role: .image,
            platformRole: "AXImage",
            label: "chevron.right",
            frameInScreenPoints: try ScreenRect(x: 360, y: 816, width: 12, height: 16)
        )
        #expect(button.isHit(by: icon))
        // A text reaching outside the element (a toast over the bottom of the screen) is not its part.
        let banner = ElementSignature(
            role: .text,
            platformRole: "AXStaticText",
            label: "Saved",
            frameInScreenPoints: try ScreenRect(x: 0, y: 600, width: 402, height: 274)
        )
        #expect(!button.isHit(by: banner))
    }

    @Test("A sibling control covering the entire button still takes the hit")
    func coveringSiblingWithSameFrame() throws {
        let frame = try ScreenRect(x: 16, y: 690, width: 370, height: 64)
        let button = Self.grounding(
            role: .button,
            platformRole: "AXButton",
            label: "Network",
            identifier: "network.entry",
            frame: frame,
            activation: nil
        )
        let overlay = ElementSignature(
            role: .button,
            platformRole: "AXButton",
            accessibilityIdentifier: "overlay.dismiss",
            label: "Dismiss",
            frameInScreenPoints: frame
        )
        #expect(!button.isHit(by: overlay))
    }

    @Test("One role mapping for perception and for a target's role filter")
    func roleMapping() {
        #expect(IOSAccessibilityRoles.canonical(role: "AXRadioButton", subrole: nil) == .tab)
        #expect(IOSAccessibilityRoles.canonical(role: "AXCheckBox", subrole: nil) == .switch)
        #expect(IOSAccessibilityRoles.canonical(role: "AXTextField", subrole: "AXSecureTextField") == .secureTextField)
        #expect(IOSAccessibilityRoles.canonical(role: "AXButton", subrole: nil, traitsRaw: 0x2_0000_0030) == .key)
        #expect(IOSAccessibilityRoles.canonical(role: "AXGenericElement", subrole: nil) == .other)
    }

    private static func node(
        _ index: Int,
        parent: Int?,
        role: String,
        label: String? = nil,
        identifier: String? = nil,
        value: String? = nil,
        focused: Bool? = nil,
        traits: UInt64? = nil,
        pid: Int32? = 10,
        owner: String? = nil,
        frame: ScreenRect? = nil
    ) throws -> IOSAccessibilityTreeNode {
        IOSAccessibilityTreeNode(
            index: index,
            parentIndex: parent,
            candidate: IOSAccessibilityCandidate(
                role: role,
                label: label,
                identifier: identifier,
                value: value,
                frameInScreenPoints: try frame ?? ScreenRect(x: 0, y: Double(index) * 40, width: 400, height: 40),
                activationPointInScreenPoints: try ScreenPoint(x: 200, y: Double(index) * 40 + 20),
                enabled: true,
                focused: focused
            ),
            traitsRaw: traits,
            processID: pid,
            applicationID: owner
        )
    }

    @Test("A secure trait alone withholds the simulator field value and marks it secure")
    func secureTrait() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", owner: "com.example.app"),
                try Self.node(1, parent: 0, role: "AXTextField", identifier: "field", value: "hidden", traits: 1 << 24),
            ],
            rootProcessID: 10, truncationReason: nil, rootBundleIdentifier: "com.example.app")
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "com.example.app")
        #expect(observation.nodes[1].role == .secureTextField)
        #expect(observation.nodes[1].value == nil)
    }

    @Test("Perception drops another application's nodes, marks keys, reports focus only on text fields")
    func perceptionMapping() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Sample", owner: "app.sample"),
                try Self.node(1, parent: 0, role: "AXTextField", identifier: "name", value: "Ana", focused: true),
                try Self.node(2, parent: 0, role: "AXButton", label: "Save", focused: false),
                try Self.node(3, parent: 0, role: "AXGroup", label: "Status bar", pid: 99, owner: "com.apple.springboard"),
                try Self.node(4, parent: 3, role: "AXStaticText", label: "14:30", pid: 99, owner: "com.apple.springboard"),
                try Self.node(5, parent: 0, role: "AXButton", label: "Q", traits: 0x2_0000_0030),
            ],
            rootProcessID: 10,
            truncationReason: nil,
            rootBundleIdentifier: "app.sample"
        )
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        #expect(observation.nodes.map(\.label) == ["Sample", nil, "Save", "Q"])
        #expect(observation.nodes.map(\.index) == [0, 1, 2, 3])
        #expect(observation.nodes[1].focused == true)
        #expect(observation.nodes[2].focused == nil)
        #expect(observation.nodes[3].role == .key)
        #expect(observation.keyboardVisible == true)
        #expect(observation.truncated == false)
        #expect(observation.nodes.allSatisfy { $0.systemOwner == nil })
        #expect(observation.nodes[2].activationPointInScreenPoints != nil)
    }

    @Test("The keyboard is the keys' container rising from the screen's bottom, suggestion bar included")
    func keyboardContainer() throws {
        let geometry = try Self.geometry()
        let viewport = geometry.viewportInScreenPoints
        let bottom = viewport.y + viewport.height
        let screen = viewport
        let host = try ScreenRect(x: 0, y: bottom - 328, width: viewport.width, height: 328)
        let bar = try ScreenRect(x: 0, y: bottom - 328, width: viewport.width, height: 44)
        let layout = try ScreenRect(x: 0, y: bottom - 284, width: viewport.width, height: 226)
        let key = { (x: Double) in try ScreenRect(x: x, y: bottom - 280, width: 40, height: 50) }
        let tree = IOSAccessibilityTree(
            geometry: geometry,
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Sample", owner: "app.sample", frame: screen),
                try Self.node(1, parent: 0, role: "AXTextField", identifier: "name", focused: true, frame: try ScreenRect(x: 0, y: 100, width: 100, height: 40)),
                try Self.node(2, parent: 0, role: "AXGroup", identifier: "inputView", frame: try ScreenRect(
                    x: 0, y: host.y - 0.3, width: viewport.width, height: host.height + 0.3
                )),
                try Self.node(3, parent: 0, role: "AXGroup", frame: screen),
                try Self.node(4, parent: 3, role: "AXGroup", frame: host),
                try Self.node(5, parent: 4, role: "AXGroup", label: "Typing Predictions", frame: bar),
                try Self.node(6, parent: 5, role: "AXButton", frame: bar),
                try Self.node(7, parent: 4, role: "AXGroup", frame: layout),
                try Self.node(8, parent: 7, role: "AXButton", label: "q", traits: 0x2_0000_0030, frame: key(0)),
                try Self.node(9, parent: 7, role: "AXButton", label: "w", traits: 0x2_0000_0030, frame: key(40)),
            ],
            rootProcessID: 10,
            truncationReason: nil,
            rootBundleIdentifier: "app.sample"
        )
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        // The empty `inputView` the app keeps where the keyboard is drawn is the keyboard's place.
        #expect(observation.nodes.map(\.role) == [.application, .textField, .keyboard, .other, .keyboard, .other, .button, .other, .key, .key])
        // The tree view asks the same identity for the keyboard's frame.
        #expect(IOSAccessibilityPerceptionMapper.keyboardFrame(in: tree) == host)

        // An app's own keypad in the middle of the screen is not the system keyboard.
        let pad = try ScreenRect(x: 0, y: 300, width: viewport.width, height: 200)
        let pinTree = IOSAccessibilityTree(
            geometry: geometry,
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Sample", owner: "app.sample", frame: screen),
                try Self.node(1, parent: 0, role: "AXGroup", frame: pad),
                try Self.node(2, parent: 1, role: "AXButton", label: "1", traits: 0x2_0000_0030, frame: try ScreenRect(x: 0, y: 300, width: 40, height: 50)),
                try Self.node(3, parent: 1, role: "AXButton", label: "2", traits: 0x2_0000_0030, frame: try ScreenRect(x: 40, y: 300, width: 40, height: 50)),
            ],
            rootProcessID: 10,
            truncationReason: nil,
            rootBundleIdentifier: "app.sample"
        )
        let pin = try IOSAccessibilityPerceptionMapper.observation(pinTree, applicationID: "app.sample")
        #expect(!pin.nodes.contains { $0.role == .keyboard })
        #expect(IOSAccessibilityPerceptionMapper.keyboardFrame(in: pinTree) == nil)

        // A read that names the keyboard gives its frame directly.
        let namedTree = IOSAccessibilityTree(
            geometry: geometry,
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Sample", owner: "app.sample", frame: screen),
                try Self.node(1, parent: 0, role: "AXKeyboard", frame: host),
                try Self.node(2, parent: 1, role: "AXButton", label: "q", traits: 0x2_0000_0030, frame: key(0)),
            ],
            rootProcessID: 10,
            truncationReason: nil,
            rootBundleIdentifier: "app.sample"
        )
        #expect(IOSAccessibilityPerceptionMapper.keyboardFrame(in: namedTree) == host)
    }

    @Test("SpringBoard in front of the app is a system window; its texts and buttons are ordinary elements")
    func systemAlertFromSpringBoard() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: " ", pid: 7),
                try Self.node(1, parent: 0, role: "AXStaticText", label: "“Sample” Deseja Enviar Notificações", pid: 7),
                try Self.node(2, parent: 0, role: "AXStaticText", label: "As notificações podem incluir alertas.", pid: 7),
                try Self.node(3, parent: 0, role: "AXButton", label: "Não Permitir", pid: 7),
                try Self.node(4, parent: 0, role: "AXButton", label: "Permitir", pid: 7),
            ],
            rootProcessID: 7,
            truncationReason: nil,
            rootBundleIdentifier: "com.apple.springboard"
        )
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        #expect(observation.nodes.count == 5)
        #expect(observation.nodes[0].role == .window)
        #expect(observation.nodes[0].systemOwner == "com.apple.springboard")
        #expect(observation.nodes[0].frameInScreenPoints.width > 0)
        #expect(observation.nodes.dropFirst().allSatisfy { $0.parentIndex == 0 && $0.systemOwner == nil })
        #expect(observation.nodes.filter { $0.role == .button }.map(\.label) == ["Não Permitir", "Permitir"])

        // The snapshot carries them, and the one resolver targets them by text like the app's own.
        let snapshot = try PerceptionSnapshotBuilder.build(
            observation: observation,
            request: PerceptionRequest(applicationID: "app.sample"),
            snapshotID: "snapshot",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
        let allow = try ElementQueryResolver.resolve(ElementQuery(value: "Permitir"), in: snapshot)
        #expect(allow.element.elementID == "node-4")
        let agent = AgentPerceptionProjector().project(snapshot)
        #expect(agent.elements.first?.systemOwner == "com.apple.springboard")
        #expect(agent.elements.contains { $0.label == "Permitir" && $0.role == .button })
    }

    @Test("A permission alert whose buttons carry system identifiers is still an alert (iOS 27.2)")
    func permissionAlertWithIdentifiedButtons() throws {
        // Camera permission, iOS 27.2: the buttons carry TCC identifiers that are not
        // their labels; the read used to be refused as if it were the Home screen.
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: " ", pid: 7),
                try Self.node(1, parent: 0, role: "AXStaticText", label: "Permitir que o app Example App acesse a câmera?", pid: 7),
                try Self.node(2, parent: 0, role: "AXButton", label: "Não Permitir", identifier: "kTCCServiceCamera-deny-button", pid: 7),
                try Self.node(3, parent: 0, role: "AXButton", label: "Permitir", identifier: "kTCCServiceCamera-allow-button", pid: 7),
            ],
            rootProcessID: 7,
            truncationReason: nil,
            rootBundleIdentifier: "com.apple.springboard"
        )
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        #expect(observation.nodes[0].systemOwner == "com.apple.springboard")
        #expect(observation.nodes.contains {
            $0.role == .button && $0.accessibilityIdentifier == "kTCCServiceCamera-allow-button"
        })
    }

    @Test("SpringBoard in front with no button is not an alert: the app is not in front")
    func springBoardWithoutButtonsIsNotForeground() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [try Self.node(0, parent: nil, role: "AXApplication", label: " ", pid: 7)],
            rootProcessID: 7,
            truncationReason: nil,
            rootBundleIdentifier: "com.apple.springboard"
        )
        #expect {
            try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        } throws: { error in
            (error as? TrailError)?.code == .applicationNotForeground
        }
    }

    @Test("The Home screen is not an alert: its icons carry identifiers and it says nothing")
    func homeScreenIsNotAnAlert() throws {
        // iOS 26.2 Home: icons are buttons whose identifier is their name.
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: " ", pid: 7),
                try Self.node(1, parent: 0, role: "AXButton", label: "Mapas", identifier: "Mapas", pid: 7),
                try Self.node(2, parent: 0, role: "AXButton", label: "Ajustes", identifier: "Ajustes", pid: 7),
                try Self.node(3, parent: 0, role: "AXSlider", label: "Buscar", identifier: "spotlight-pill", pid: 7),
            ],
            rootProcessID: 7,
            truncationReason: nil,
            rootBundleIdentifier: "com.apple.springboard"
        )
        #expect {
            try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        } throws: { error in
            (error as? TrailError)?.code == .applicationNotForeground
        }
        // Reading SpringBoard itself is reading the Home screen, never an alert.
        let home = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "com.apple.springboard")
        #expect(home.nodes.allSatisfy { $0.systemOwner == nil })
        #expect(home.nodes.count == 4)
    }

    @Test("The tree of the app that just left the front is refused, not read as the requested app's")
    func anotherApplicationsTree() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Previous"),
                try Self.node(1, parent: 0, role: "AXButton", label: "Pay"),
            ],
            rootProcessID: 10,
            truncationReason: nil
        ).attributed(resolving: { _ in "com.example.previous" }, isViewService: { _ in false })
        #expect {
            try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "com.example.requested")
        } throws: { error in
            guard let error = error as? TrailError else { return false }
            return error.code == .applicationNotForeground && error.retryable
        }
        let previous = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "com.example.previous")
        #expect(previous.nodes.map(\.label) == ["Previous", "Pay"])
    }

    @Test("A system view service in front is read as the app it draws in")
    func viewServiceTree() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Service"),
                try Self.node(1, parent: 0, role: "AXButton", label: "Done"),
            ],
            rootProcessID: 10,
            truncationReason: nil
        ).attributed(resolving: { _ in "com.example.viewservice" }, isViewService: { _ in true })
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "com.example.requested")
        #expect(observation.nodes.map(\.label) == ["Service", "Done"])
    }

    @Test("Only an app bundle tagged hidden is a view service", arguments: [
        (["hidden"], true), (["watch-companion"], false), ([], false),
    ])
    func viewServiceTag(tags: [String], expected: Bool) {
        #expect(IOSSimulatorProcessIdentity.isViewService(infoDictionary: ["SBAppTags": tags]) == expected)
    }

    @Test("A scroll area says it scrolls, never whether it can move further (J3)")
    func scrollAreaIsScrollable() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Sample"),
                try Self.node(1, parent: 0, role: "AXScrollArea", label: "Flights"),
                try Self.node(2, parent: 1, role: "AXButton", label: "Row"),
            ],
            rootProcessID: 10,
            truncationReason: nil
        )
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        #expect(observation.nodes[1].role == .scrollView)
        #expect(observation.nodes[1].scrollable == true)
        #expect(observation.nodes[1].canScrollForward == nil)
        #expect(observation.nodes[1].canScrollBackward == nil)
        #expect(observation.nodes[2].scrollable == nil)
    }

    @Test("A cut tree says why")
    func truncationIsReported() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [try Self.node(0, parent: nil, role: "AXApplication", label: "Sample")],
            rootProcessID: 10,
            truncationReason: "probe_limit"
        )
        let observation = try IOSAccessibilityPerceptionMapper.observation(tree, applicationID: "app.sample")
        #expect(observation.truncated)
        #expect(observation.truncationReason == "probe_limit")
    }

    /// A production app's payment screen (iOS 27.2): a WKWebView's elements live in WebKit's WebContent
    /// process, which runs no app. The accessibility tree showed them; Perception dropped them
    /// by process id, so `tap "Copy payment code"` found nothing.
    @Test("Web content of the app's own web view is the app's, though another process vends it")
    func webContentIsTheApplications() throws {
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                try Self.node(0, parent: nil, role: "AXApplication", label: "Example App", pid: 10),
                try Self.node(1, parent: 0, role: "AXHeading", label: "Payment", pid: 10),
                try Self.node(2, parent: 0, role: "AXWebArea", pid: 10),
                try Self.node(3, parent: 2, role: "AXButton", label: "Copy payment code", pid: 42),
                try Self.node(4, parent: 2, role: "AXStaticText", label: "Total amount", pid: 42),
                try Self.node(5, parent: 0, role: "AXGroup", label: "Status bar", pid: 7),
                try Self.node(6, parent: 5, role: "AXStaticText", label: "9:41", pid: 7),
            ],
            rootProcessID: 10,
            truncationReason: nil
        ).attributed { processID in
            [10: "com.example.SampleApp", 7: "com.apple.springboard"][processID]
        }
        #expect(tree.rootBundleIdentifier == "com.example.SampleApp")
        #expect(tree.nodes.map(\.applicationID) == [
            "com.example.SampleApp", "com.example.SampleApp", "com.example.SampleApp",
            nil, nil, "com.apple.springboard", "com.apple.springboard",
        ])
        let observation = try IOSAccessibilityPerceptionMapper.observation(
            tree,
            applicationID: "com.example.SampleApp"
        )
        #expect(observation.nodes.map(\.label) == ["Example App", "Payment", nil, "Copy payment code", "Total amount"])
        #expect(observation.nodes.map(\.parentIndex) == [nil, 0, 0, 2, 2])
        #expect(observation.nodes[3].role == .button)
    }

    @Test("Only an app's main binary names an application; a service under an .app folder does not")
    func applicationBundlePath() {
        #expect(IOSSimulatorProcessIdentity.applicationBundlePath(
            ofExecutable: "/Users/x/Library/Developer/CoreSimulator/Devices/D/data/Containers/Bundle/Application/A/ExampleApp.app/ExampleApp"
        ) == "/Users/x/Library/Developer/CoreSimulator/Devices/D/data/Containers/Bundle/Application/A/ExampleApp.app")
        #expect(IOSSimulatorProcessIdentity.applicationBundlePath(
            ofExecutable: "/R/RuntimeRoot/System/Library/CoreServices/SpringBoard.app/SpringBoard"
        ) == "/R/RuntimeRoot/System/Library/CoreServices/SpringBoard.app")
        #expect(IOSSimulatorProcessIdentity.applicationBundlePath(
            ofExecutable: "/R/RuntimeRoot/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/com.apple.WebKit.WebContent"
        ) == nil)
        #expect(IOSSimulatorProcessIdentity.applicationBundlePath(
            ofExecutable: "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/RuntimeRoot/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/com.apple.WebKit.WebContent"
        ) == nil)
    }
}
