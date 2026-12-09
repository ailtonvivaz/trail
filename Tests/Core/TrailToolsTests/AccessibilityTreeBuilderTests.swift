import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

/// The canonical tree contract.
struct AccessibilityTreeBuilderTests {
    // MARK: - iOS

    @Test("iOS: nests by parentIndex, collapses empty wrappers in standard and keeps them in full")
    func iOSCollapseStandardKeepFull() throws {
        let payload = try iOSLoginPayload()

        let standard = document(payload, .iOSSimulator)
        #expect(standard.collapsedElements == 3)
        #expect(standard.elementCount == 4)
        let app = try #require(standard.elements.first)
        #expect(app.role == .application)
        #expect(app.label == "Example App")
        #expect(app.children.map(\.id) == ["e4", "e5", "e6"])

        let full = document(payload, .iOSSimulator, detail: .full)
        #expect(full.collapsedElements == nil)
        #expect(full.elementCount == 7)
        #expect(full.elements.first?.children.first?.id == "e1")
        #expect(full.elements.first?.children.first?.role == .group)
        #expect(full.geometry != nil)
        #expect(standard.geometry == nil)
    }

    @Test("iOS: reading order counts only reader stops, in source pre-order")
    func iOSReadingOrder() throws {
        let doc = document(try iOSLoginPayload(), .iOSSimulator)
        let elements = flatten(doc.elements)
        #expect(elements.first { $0.id == "e0" }?.readingOrder == nil)
        #expect(elements.first { $0.id == "e4" }?.readingOrder == 1)
        #expect(elements.first { $0.id == "e5" }?.readingOrder == 2)
        #expect(elements.first { $0.id == "e6" }?.readingOrder == 3)
    }

    @Test("iOS: traits merge flags and named bits; unnamed and non-signal bits only in full")
    func iOSTraits() throws {
        let mask = (UInt64(1) << 0) | (UInt64(1) << 33) | (UInt64(1) << 63)
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "App"),
                AccessibilityNode(
                    index: 1,
                    parentIndex: 0,
                    depth: 1,
                    role: "AXButton",
                    label: "Go",
                    enabled: false,
                    selected: true,
                    traitsRaw: mask,
                    heading: false
                ),
            ]
        )
        let standard = flatten(document(payload, .iOSSimulator).elements)[1]
        #expect(standard.traits == ["selected", "disabled", "button"])
        let full = flatten(document(payload, .iOSSimulator, detail: .full).elements)[1]
        #expect(full.traits == ["selected", "disabled", "button", "scrollable", "bit63"])
        #expect(full.nativeRole == "AXButton")
        #expect(standard.nativeRole == nil)

        let observed = document(payload, .iOSSimulator).observedTraits
        #expect(observed.starts(with: ["heading", "selected", "disabled", "secure"]))
        // The iOS mask is complete where it arrives: bit 53 makes `checkable` observable too.
        #expect(observed.contains("button"))
        #expect(observed.contains("checkable"))
        #expect(!observed.contains("scrollable"))
    }

    @Test("iOS: a group with only a button trait is a button and a reader stop")
    func iOSRoleFromTraits() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "App"),
                AccessibilityNode(
                    index: 1,
                    parentIndex: 0,
                    depth: 1,
                    role: "AXGroup",
                    traitsRaw: 1
                ),
                AccessibilityNode(
                    index: 2,
                    parentIndex: 0,
                    depth: 1,
                    role: "AXCheckBox",
                    subrole: "AXSwitch",
                    label: "Wi-Fi",
                    value: "1",
                    checkable: true,
                    checked: true
                ),
            ]
        )
        let elements = flatten(document(payload, .iOSSimulator).elements)
        #expect(elements[1].role == .button)
        #expect(elements[1].readingOrder == 1)
        #expect(elements[2].role == .switch)
        #expect(elements[2].traits == ["checkable", "checked"])
    }

    @Test("iOS (production app): a tab bar item is a tab; a role description that repeats the role or a trait is left out of standard")
    func iOSTabAndRoleDescription() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  roleDescription: "application"),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXRadioButton",
                                  subrole: "AXTabButton", label: "Início", value: "1",
                                  roleDescription: "tab", selected: true),
                AccessibilityNode(index: 2, parentIndex: 0, depth: 1, role: "AXHeading",
                                  label: "Olá, viajante!", roleDescription: "heading", heading: true),
                AccessibilityNode(index: 3, parentIndex: 0, depth: 1, role: "AXButton",
                                  label: "Assento 12A", roleDescription: "seat"),
                AccessibilityNode(index: 4, parentIndex: 0, depth: 1, role: "AXSearchField",
                                  value: "Buscar", roleDescription: "search text field"),
                // Settings (pt-BR): a localized description alone does not keep an empty group.
                AccessibilityNode(index: 5, parentIndex: 0, depth: 1, role: "AXGroup",
                                  roleDescription: "Grupo"),
                AccessibilityNode(index: 6, parentIndex: 5, depth: 2, role: "AXButton", label: "Geral"),
                // Keyboard key: AXButton with keyboardKey (bit 5) and playsSound (bit 4).
                AccessibilityNode(index: 7, parentIndex: 0, depth: 1, role: "AXButton", label: "q",
                                  traitsRaw: (1 << 5) | (1 << 4)),
            ]
        )
        // Lean by default: the keyboard leaves and is counted; the keyboard layer brings it back.
        let lean = document(payload, .iOSSimulator)
        #expect(flatten(lean.elements).map(\.id) == ["e0", "e1", "e2", "e3", "e4", "e6"])
        #expect(lean.keyboardElements == 1)
        let standard = flatten(document(payload, .iOSSimulator, layers: [.keyboard]).elements)
        #expect(standard[1].role == .tab)
        #expect(standard.map(\.id) == ["e0", "e1", "e2", "e3", "e4", "e6", "e7"])
        #expect(standard.map(\.roleDescription) == [nil, nil, nil, "seat", nil, nil, nil])
        #expect(standard.last?.role == .key)
        let full = flatten(document(payload, .iOSSimulator, detail: .full, layers: [.keyboard]).elements)
        #expect(full.map(\.roleDescription) == [
            "application", "tab", "heading", "seat", "search text field", "Grupo", nil, nil,
        ])
    }

    @Test("standard keeps what is on screen; full keeps the scrolled-away list (production app results, iOS)")
    func offscreenBranchesLeaveStandard() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                // The list spans eight screens: its center is off screen, but its first row is not.
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXGroup", identifier: "list",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 100, width: 402, height: 7000)),
                AccessibilityNode(index: 2, parentIndex: 1, depth: 2, role: "AXButton", label: "Voo 1",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 200, width: 402, height: 80)),
                AccessibilityNode(index: 3, parentIndex: 1, depth: 2, role: "AXButton", label: "Voo 30",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 5000, width: 402, height: 80)),
                AccessibilityNode(index: 4, parentIndex: 3, depth: 3, role: "AXStaticText", label: "R$ 1.702",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 5010, width: 100, height: 20)),
                // Edge chrome whose center sits on the bottom edge counts; a center past it does not
                // (the tap would land off screen; see `BarCoverageTests.onScreenSlack`).
                AccessibilityNode(index: 5, parentIndex: 0, depth: 1, role: "AXButton", label: "Rodapé",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 864, width: 402, height: 10)),
            ]
        )
        let standard = document(payload, .iOSSimulator)
        #expect(flatten(standard.elements).map(\.id) == ["e0", "e1", "e2", "e5"])
        #expect(standard.offscreenElements == 2)
        #expect(flatten(standard.elements).compactMap(\.readingOrder) == [1, 2])
        // The offscreen layer keeps the scrolled-away rows and says where they lie.
        let full = document(payload, .iOSSimulator, detail: .full, layers: [.offscreen])
        #expect(flatten(full.elements).count == 6)
        #expect(full.offscreenElements == nil)
        #expect(flatten(full.elements).filter { $0.offscreen == "below" }.map(\.id) == ["e1", "e3", "e4"])
        #expect(flatten(full.elements).first { $0.id == "e2" }?.offscreen == nil)
        #expect(full.layers == [.offscreen])
        // detail=full alone no longer brings them: the layer does.
        #expect(document(payload, .iOSSimulator, detail: .full).offscreenElements == 2)
    }

    @Test("a control under another control says what covers it, in every detail (button under the tab bar)")
    func coveredControlNamesItsCover() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXButton", label: "Buscar",
                                  identifier: "btn_search",
                                  frameInScreenPoints: ScreenRect(x: 24, y: 783, width: 354, height: 64)),
                AccessibilityNode(index: 2, parentIndex: 0, depth: 1, role: "AXStaticText", label: "Total",
                                  frameInScreenPoints: ScreenRect(x: 24, y: 790, width: 100, height: 20)),
                // The tab bar comes later in pre-order: drawn on top.
                AccessibilityNode(index: 3, parentIndex: 0, depth: 1, role: "AXRadioButton",
                                  subrole: "AXTabButton", label: "Buscar",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 784, width: 402, height: 52)),
            ]
        )
        for detail in AccessibilityTreeDetail.allCases {
            let elements = flatten(document(payload, .iOSSimulator, detail: detail).elements)
            #expect(elements.first { $0.id == "e1" }?.coveredBy == "e3", "\(detail)")
            // Text is not a control: nothing to tap wrongly.
            #expect(elements.first { $0.id == "e2" }?.coveredBy == nil, "\(detail)")
            #expect(elements.first { $0.id == "e3" }?.coveredBy == nil, "\(detail)")
        }
    }

    @Test("a button in the gap between two tabs is covered by the tab bar (production app glass bar, iOS 26)")
    func buttonInTabGapIsCoveredByTheBar() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                // Measured on the search screen: center x 201 falls between "Buscar" and "Log-in".
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXButton", label: "Buscar",
                                  identifier: "btn_search",
                                  frameInScreenPoints: ScreenRect(x: 24, y: 783, width: 354, height: 64)),
                AccessibilityNode(index: 2, parentIndex: 0, depth: 1, role: "AXGroup",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                AccessibilityNode(index: 3, parentIndex: 2, depth: 2, role: "AXRadioButton",
                                  subrole: "AXTabButton", label: "Início",
                                  frameInScreenPoints: ScreenRect(x: 32, y: 784, width: 44, height: 52)),
                AccessibilityNode(index: 4, parentIndex: 2, depth: 2, role: "AXRadioButton",
                                  subrole: "AXTabButton", label: "Buscar",
                                  frameInScreenPoints: ScreenRect(x: 92, y: 784, width: 90, height: 52)),
                AccessibilityNode(index: 5, parentIndex: 2, depth: 2, role: "AXRadioButton",
                                  subrole: "AXTabButton", label: "Log-in",
                                  frameInScreenPoints: ScreenRect(x: 220, y: 784, width: 70, height: 52)),
            ]
        )
        let elements = flatten(document(payload, .iOSSimulator, detail: .full).elements)
        #expect(elements.first { $0.id == "e1" }?.coveredBy == "e3")
        // Tabs of one bar never cover each other.
        for tab in ["e3", "e4", "e5"] {
            #expect(elements.first { $0.id == tab }?.coveredBy == nil, "\(tab)")
        }
    }

    @Test("a bar item reported as AXButton beside AXRadioButton tabs is part of the bar (production app signed in, iOS)")
    func barItemReportedAsButtonIsNotCoveredByItsBar() throws {
        // Measured on a production app signed in: one flat parent; "Início" and "Log-in" are AXButton.
        func item(_ index: Int, _ role: String, _ x: Double, _ width: Double) throws -> AccessibilityNode {
            try AccessibilityNode(index: index, parentIndex: 0, depth: 1, role: role,
                                  subrole: role == "AXRadioButton" ? "AXTabButton" : nil, label: "tab \(index)",
                                  frameInScreenPoints: ScreenRect(x: x, y: 784, width: width, height: 52))
        }
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXButton", label: "Comprar passagem",
                                  identifier: "btn_add_trip",
                                  frameInScreenPoints: ScreenRect(x: 330, y: 790, width: 48, height: 60)),
                try item(2, "AXButton", 32, 44),
                try item(3, "AXRadioButton", 80.3, 44),
                try item(4, "AXButton", 132.7, 44),
                try item(5, "AXRadioButton", 185, 136.7),
                try item(6, "AXRadioButton", 326, 44),
            ]
        )
        let elements = flatten(document(payload, .iOSSimulator, detail: .full).elements)
        for member in ["e2", "e3", "e4", "e5", "e6"] {
            #expect(elements.first { $0.id == member }?.coveredBy == nil, "\(member)")
        }
        // Content under the bar stays covered by it.
        #expect(elements.first { $0.id == "e1" }?.coveredBy != nil)
    }

    @Test("a field under the keyboard is covered by the keyboard, not by the key on its point")
    func fieldUnderKeyboardNamesTheKeyboard() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXTextField",
                                  identifier: "inpt_number",
                                  frameInScreenPoints: ScreenRect(x: 16, y: 640, width: 370, height: 44)),
                AccessibilityNode(index: 2, parentIndex: 0, depth: 1, role: "AXKeyboard",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 560, width: 402, height: 314)),
                AccessibilityNode(index: 3, parentIndex: 2, depth: 2, role: "AXButton", label: "t",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 640, width: 201, height: 44),
                                  traitsRaw: (1 << 5) | (1 << 4)),
            ]
        )
        // Lean: the keyboard is left out, so the field names it instead of an id it cannot find.
        let lean = flatten(document(payload, .iOSSimulator).elements)
        #expect(lean.first { $0.id == "e1" }?.coveredBy == "keyboard")
        for detail in AccessibilityTreeDetail.allCases {
            let elements = flatten(document(payload, .iOSSimulator, detail: detail, layers: [.keyboard]).elements)
            #expect(elements.first { $0.id == "e1" }?.coveredBy == "e2", "\(detail)")
            // The keyboard and its keys are the cover, never covered by each other.
            #expect(elements.first { $0.id == "e3" }?.coveredBy == nil, "\(detail)")
        }
    }

    @Test("loose keys from the host source cover a field as one keyboard surface, same as the tap")
    func fieldUnderLooseKeys() throws {
        // Host AX (iOS 27.2): keys hang from the application, no AXKeyboard container.
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXTextField",
                                  identifier: "inpt_number",
                                  frameInScreenPoints: ScreenRect(x: 16, y: 640, width: 370, height: 44)),
                AccessibilityNode(index: 2, parentIndex: 0, depth: 1, role: "AXButton", label: "q",
                                  frameInScreenPoints: ScreenRect(x: 4, y: 580, width: 36, height: 46),
                                  traitsRaw: (1 << 5) | (1 << 4)),
                AccessibilityNode(index: 3, parentIndex: 0, depth: 1, role: "AXButton", label: "t",
                                  frameInScreenPoints: ScreenRect(x: 360, y: 700, width: 36, height: 46),
                                  traitsRaw: (1 << 5) | (1 << 4)),
            ]
        )
        for detail in AccessibilityTreeDetail.allCases {
            let elements = flatten(document(payload, .iOSSimulator, detail: detail, layers: [.keyboard]).elements)
            // The field's point falls in the gap between keys: the joined keyboard still covers it.
            #expect(elements.first { $0.id == "e1" }?.coveredBy == "e2", "\(detail)")
            #expect(elements.first { $0.id == "e2" }?.coveredBy == nil, "\(detail)")
            #expect(elements.first { $0.id == "e3" }?.coveredBy == nil, "\(detail)")
        }
    }

    @Test("the keyboard's unnamed parts beside the keys leave with it; a named bar above stays (iOS 27.2)")
    func unnamedKeyboardParts() throws {
        // Assistive read with the keyboard up: suggestion buttons and the area under the keys hang
        // from the application with no name; "Concluído" is the app's own bar above the keyboard,
        // "Linha" a named row of the app the keyboard hides, and the unnamed card ends above it.
        // The keyboard's frame comes from the automation view (546…874).
        let key = { (index: Int, x: Double, y: Double) throws -> AccessibilityNode in
            try AccessibilityNode(index: index, parentIndex: 0, depth: 1, role: "AXButton", label: "q",
                                  frameInScreenPoints: ScreenRect(x: x, y: y, width: 36, height: 46),
                              traitsRaw: (1 << 5) | (1 << 4))
        }
        let nodes = [
            try AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Sample",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
            try AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXButton", label: "Concluído",
                                  frameInScreenPoints: ScreenRect(x: 300, y: 500, width: 90, height: 44)),
            try AccessibilityNode(index: 2, parentIndex: 0, depth: 1, role: "AXButton",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 546, width: 134, height: 44)),
            try AccessibilityNode(index: 3, parentIndex: 0, depth: 1, role: "AXGenericElement",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 590, width: 402, height: 284.5)),
            try AccessibilityNode(index: 4, parentIndex: 0, depth: 1, role: "AXStaticText", label: "Linha",
                                  frameInScreenPoints: ScreenRect(x: 16, y: 700, width: 200, height: 20)),
            try AccessibilityNode(index: 5, parentIndex: 0, depth: 1, role: "AXGroup",
                                  frameInScreenPoints: ScreenRect(x: 24, y: 502, width: 354, height: 72)),
            try key(6, 4, 600),
            try key(7, 362, 600),
            try key(8, 100, 780),
        ]
        let keyboardFrame = try ScreenRect(x: 0, y: 546, width: 402, height: 328)
        let payload = try AccessibilityTreePayload(geometry: geometry(), nodes: nodes, keyboardFrame: keyboardFrame)
        let lean = document(payload, .iOSSimulator, detail: .full)
        #expect(flatten(lean.elements).map(\.id) == ["e0", "e1", "e4", "e5"])
        #expect(lean.keyboardElements == 5)

        // Without the keyboard's identity the unnamed parts are content: never guessed by position.
        let unidentified = document(try AccessibilityTreePayload(geometry: geometry(), nodes: nodes), .iOSSimulator, detail: .full)
        #expect(flatten(unidentified.elements).map(\.id) == ["e0", "e1", "e2", "e3", "e4", "e5"])
        #expect(unidentified.keyboardElements == 3)
    }

    @Test("system chrome leaves, a system surface with a control to answer stays (Android consent)")
    func systemSurfaceWithControlStays() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "FrameLayout", enabled: true,
                                  applicationID: "com.android.systemui"),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "StaticText", label: "12:30",
                                  enabled: true, applicationID: "com.android.systemui"),
                AccessibilityNode(index: 2, depth: 0, role: "FrameLayout", enabled: true,
                                  applicationID: "com.android.systemui"),
                AccessibilityNode(index: 3, parentIndex: 2, depth: 1, role: "Button", label: "Start now",
                                  enabled: true, applicationID: "com.android.systemui"),
                AccessibilityNode(index: 4, depth: 0, role: "FrameLayout", label: "Sample",
                                  enabled: true, applicationID: "com.trail.sample"),
            ],
            applicationID: "com.trail.sample"
        )
        let lean = document(payload, .androidEmulator)
        #expect(flatten(lean.elements).compactMap(\.label) == ["Start now", "Sample"])
        #expect(lean.systemElements == 2)
    }

    // MARK: - Android

    @Test("Android: class name gives the role, every node is a TalkBack stop, owner app only when it differs")
    func androidRolesStopsAndOwner() throws {
        // Lean by default: the status bar (SystemUI over the app) leaves and is counted.
        let lean = document(try androidPayload(), .androidEmulator, detail: .full)
        #expect(lean.systemElements == 2)
        #expect(!flatten(lean.elements).contains { $0.applicationID == "com.android.systemui" })
        let doc = document(try androidPayload(), .androidEmulator, detail: .full, layers: [.system])
        #expect(doc.platform == "android")
        #expect(doc.applicationID == "com.trail.sample")
        let elements = flatten(doc.elements)
        #expect(elements.map(\.role) == [.group, .text, .group, .button, .textField])
        #expect(elements.map(\.readingOrder) == [1, 2, 3, 4, 5])
        #expect(elements[0].applicationID == "com.android.systemui")
        #expect(elements[1].applicationID == "com.android.systemui")
        #expect(elements[2].applicationID == nil)
        #expect(elements[3].nativeRole == "android.widget.Button")
        #expect(elements[4].traits == ["focused", "secure"])
        #expect(elements[4].placeholder == "Senha")
    }

    @Test("Application filter removes other apps' elements, moves matching children up and counts")
    func applicationFilter() throws {
        let options = try AccessibilityTreeOptions(
            detail: .full,
            applicationID: "com.trail.sample",
            layers: [.system]
        )
        let doc = AccessibilityTreeBuilder.document(
            from: try androidPayload(),
            namespace: .androidEmulator,
            options: options
        )
        #expect(doc.filter == AccessibilityTreeFilterSummary(
            applicationID: "com.trail.sample",
            excludedElements: 2
        ))
        #expect(doc.elementCount == 3)
        #expect(doc.elements.map(\.id) == ["e2"])
        #expect(flatten(doc.elements).map(\.readingOrder) == [1, 2, 3])
    }

    @Test("Android without heading (API < 28) does not claim heading as observed")
    func androidObservedTraitsFollowData() throws {
        let doc = document(try androidPayload(), .androidEmulator)
        #expect(!doc.observedTraits.contains("heading"))
        #expect(doc.observedTraits.contains("checkable"))
        #expect(!doc.observedTraits.contains("button"))
    }

    // MARK: - Encoding and values

    @Test("Frames are viewport-relative with four decimals; off-screen extent is kept")
    func normalizedFrames() throws {
        let viewport = try ScreenRect(x: 0, y: 0, width: 402, height: 874)
        let frame = try ScreenRect(x: 16.6666, y: 900, width: 368.3333, height: 44.3333)
        let normalized = try #require(AccessibilityTreeBuilder.normalized(frame, in: viewport))
        #expect(normalized.x == 0.0415)
        #expect(normalized.y == 1.0297)
        #expect(normalized.width == 0.9163)
        #expect(normalized.height == 0.0507)
    }

    @Test("JSON leaves out nil, empty and default keys")
    func encodingOmitsDefaults() throws {
        let doc = document(try iOSLoginPayload(), .iOSSimulator)
        let json = try #require(String(data: JSONEncoder().encode(doc), encoding: .utf8))
        #expect(!json.contains("\"children\":[]"))
        #expect(!json.contains("\"traits\":[]"))
        #expect(!json.contains("nativeRole"))
        #expect(!json.contains("\"filter\""))
        #expect(!json.contains("\"truncation\""))
        #expect(json.contains("\"applicationId\":\"com.example.app\""))
        #expect(json.contains("\"collapsedElements\":3"))

        let decoded = try JSONDecoder().decode(AccessibilityTreeDocument.self, from: Data(json.utf8))
        #expect(decoded == doc)
    }

    @Test("Truncation reason crosses to the document")
    func truncationIsDeclared() throws {
        let payload = try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "App")],
            applicationID: "a.b",
            truncationReason: "node_limit"
        )
        #expect(document(payload, .iOSSimulator).truncation == "node_limit")
    }

    @Test("Application filter must be a bounded identifier")
    func filterValidation() {
        #expect(throws: TrailError.self) {
            _ = try AccessibilityTreeOptions(applicationID: "")
        }
        #expect(throws: TrailError.self) {
            _ = try AccessibilityTreeOptions(applicationID: String(repeating: "a", count: 256))
        }
    }

    // MARK: - Fixtures

    /// Application > group > group > group > [text field, button, static text]: the React Native
    /// wrapper chain the design measures.
    private func iOSLoginPayload() throws -> AccessibilityTreePayload {
        try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "AXApplication", label: "Example App",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874)),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "AXGroup"),
                AccessibilityNode(index: 2, parentIndex: 1, depth: 2, role: "AXGroup"),
                AccessibilityNode(index: 3, parentIndex: 2, depth: 3, role: "AXGroup"),
                AccessibilityNode(index: 4, parentIndex: 3, depth: 4, role: "AXTextField",
                                  label: "CPF", identifier: "login.cpf", help: "Digite o CPF",
                                  placeholder: "000.000.000-00"),
                AccessibilityNode(index: 5, parentIndex: 3, depth: 4, role: "AXButton", label: "Entrar",
                                  traitsRaw: 1),
                AccessibilityNode(index: 6, parentIndex: 3, depth: 4, role: "AXStaticText",
                                  label: "Versão 5.12"),
            ],
            applicationID: "com.example.app"
        )
    }

    /// Status bar window (System UI) and the app window, as the Runner projects TalkBack's tree.
    private func androidPayload() throws -> AccessibilityTreePayload {
        try AccessibilityTreePayload(
            geometry: geometry(),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "FrameLayout", enabled: true,
                                  checkable: false, applicationID: "com.android.systemui",
                                  nativeRole: "android.widget.FrameLayout"),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "StaticText", label: "12:30",
                                  enabled: true, checkable: false,
                                  applicationID: "com.android.systemui",
                                  nativeRole: "android.widget.TextView"),
                AccessibilityNode(index: 2, depth: 0, role: "FrameLayout", label: "Sample",
                                  enabled: true, checkable: false, applicationID: "com.trail.sample",
                                  nativeRole: "android.widget.FrameLayout"),
                AccessibilityNode(index: 3, parentIndex: 2, depth: 1, role: "Button", label: "Entrar",
                                  enabled: true, checkable: false, applicationID: "com.trail.sample",
                                  nativeRole: "android.widget.Button"),
                AccessibilityNode(index: 4, parentIndex: 2, depth: 1, role: "TextField",
                                  placeholder: "Senha", enabled: true, focused: true, secure: true,
                                  checkable: false, applicationID: "com.trail.sample",
                                  nativeRole: "android.widget.EditText"),
            ],
            applicationID: "com.trail.sample"
        )
    }

    private func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
            scale: 3
        )
    }

    private func document(
        _ payload: AccessibilityTreePayload,
        _ namespace: DeviceNamespace,
        detail: AccessibilityTreeDetail = .standard,
        layers: Set<AccessibilityTreeLayer> = []
    ) -> AccessibilityTreeDocument {
        AccessibilityTreeBuilder.document(
            from: payload,
            namespace: namespace,
            options: try! AccessibilityTreeOptions(detail: detail, layers: layers)
        )
    }

    private func flatten(_ elements: [AccessibilityTreeElement]) -> [AccessibilityTreeElement] {
        elements.flatMap { [$0] + flatten($0.children) }
    }
}
