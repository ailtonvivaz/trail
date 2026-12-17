import Testing
import TrailRuntime
import TrailIOSAccessibility
@testable import TrailIOSSimulator

/// Keyboard focus on the accessibility path (stays in the simulator: it reads the simulator tree).
@Suite("Accessibility focus")
struct IOSAccessibilityFocusTests {
    private static func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 402, height: 874),
            scale: 3
        )
    }

    private static func field(
        value: String? = nil,
        placeholder: String? = nil,
        label: String? = "Origem",
        role: String = "AXTextField",
        secure: Bool = false,
        frame: ScreenRect? = nil,
        focused: Bool? = nil
    ) throws -> IOSAccessibilityCandidate {
        IOSAccessibilityCandidate(
            role: role,
            label: label,
            value: value,
            frameInScreenPoints: try frame ?? ScreenRect(x: 20, y: 200, width: 360, height: 120),
            activationPointInScreenPoints: try ScreenPoint(x: 200, y: 260),
            enabled: true,
            placeholder: placeholder,
            secure: secure,
            focused: focused
        )
    }

    @Test("A container with an empty identifier is no container, as the snapshot reads it")
    func emptyContainerIdentifier() throws {
        // React Native gives some views an empty `accessibilityIdentifier`. The snapshot reads it as
        // no identifier, so the field's containers there are none.
        let frame = try ScreenRect(x: 10, y: 20, width: 100, height: 40)
        let editor = try IOSFieldEditor(
            target: ElementTarget(accessibilityIdentifier: "A"),
            grounding: GroundedElement(
                elementID: "field", signature: ElementSignature(
                    role: .textField, platformRole: "AXTextField", accessibilityIdentifier: "A", frameInScreenPoints: frame),
                activationPointInScreenPoints: nil, enabled: true, focused: nil, placeholder: nil, descendants: []))
        let tree = IOSAccessibilityTree(
            geometry: try Self.geometry(),
            nodes: [
                IOSAccessibilityTreeNode(index: 0, parentIndex: nil, candidate: IOSAccessibilityCandidate(
                    role: "AXGroup", identifier: ""), processID: 1),
                IOSAccessibilityTreeNode(index: 1, parentIndex: 0, candidate: IOSAccessibilityCandidate(
                    role: "AXTextField", identifier: "A", enabled: true, focused: true), traitsRaw: 1 << 21, processID: 1),
            ],
            rootProcessID: 1, truncationReason: nil, rootBundleIdentifier: "com.example.app")
        let receiver = try IOSAccessibilityFocus.focusReceiver(in: tree, editor: editor, applicationID: "com.example.app").get()
        #expect(receiver.candidate.identifier == "A")
    }

    @Test("Only a single editor in the selected process may receive a simulator fill")
    func receiver() throws {
        let frame = try ScreenRect(x: 10, y: 20, width: 100, height: 40)
        let editor = try IOSFieldEditor(
            target: ElementTarget(accessibilityIdentifier: "A"),
            grounding: GroundedElement(
                elementID: "field", signature: ElementSignature(
                    role: .textField, platformRole: "AXTextField", accessibilityIdentifier: "A", frameInScreenPoints: frame),
                activationPointInScreenPoints: nil, enabled: true, focused: nil, placeholder: nil, descendants: []))
        func receiver(_ ids: [String], pid: Int32 = 1, truncated: Bool = false) throws -> String? {
            let nodes = ids.enumerated().map { index, id in
                IOSAccessibilityTreeNode(index: index, parentIndex: nil, candidate: IOSAccessibilityCandidate(
                    role: "AXTextField", identifier: id, enabled: true, focused: true), traitsRaw: 1 << 21, processID: pid)
            }
            let tree = IOSAccessibilityTree(geometry: try Self.geometry(), nodes: nodes, rootProcessID: 1,
                                           truncationReason: truncated ? "limit" : nil, rootBundleIdentifier: "com.example.app")
            return IOSAccessibilityFocus.receiver(in: tree, editor: editor, applicationID: "com.example.app")?.candidate.identifier
        }
        #expect(try receiver(["A"]) == "A")
        #expect(try receiver(["B"]) == nil)
        #expect(try receiver(["A", "B"]) == nil)
        #expect(try receiver(["A", "A"]) == nil)
        #expect(try receiver(["A"], pid: 2) == nil)
        #expect(try receiver(["A"], truncated: true) == nil)
    }

    @Test("A focus that is not proven names the check that failed")
    func receiverMiss() throws {
        let frame = try ScreenRect(x: 10, y: 20, width: 100, height: 40)
        let editor = try IOSFieldEditor(
            target: ElementTarget(accessibilityIdentifier: "A"),
            grounding: GroundedElement(
                elementID: "field", signature: ElementSignature(
                    role: .textField, platformRole: "AXTextField", accessibilityIdentifier: "A", frameInScreenPoints: frame),
                activationPointInScreenPoints: nil, enabled: true, focused: nil, placeholder: nil, descendants: []))
        func miss(
            _ fields: [(id: String?, editing: Bool)], pid: Int32 = 1, truncated: Bool = false,
            bundle: String = "com.example.app"
        ) throws -> IOSFocusMiss? {
            let nodes = fields.enumerated().map { index, field in
                IOSAccessibilityTreeNode(index: index, parentIndex: nil, candidate: IOSAccessibilityCandidate(
                    role: "AXTextField", identifier: field.id, enabled: true, focused: field.editing),
                    traitsRaw: field.editing ? 1 << 21 : 0, processID: pid)
            }
            let tree = IOSAccessibilityTree(geometry: try Self.geometry(), nodes: nodes, rootProcessID: 1,
                                           truncationReason: truncated ? "limit" : nil, rootBundleIdentifier: bundle)
            switch IOSAccessibilityFocus.focusReceiver(in: tree, editor: editor, applicationID: "com.example.app") {
            case .success: return nil
            case let .failure(miss): return miss
            }
        }
        #expect(try miss([("A", true)]) == nil)
        #expect(try miss([("A", true)], bundle: "com.example.other") == .otherApplication)
        #expect(try miss([("A", true)], truncated: true) == .treeTruncated)
        #expect(try miss([("A", false)]) == .noFocusHolder)
        // A wrapper and its inner field both reporting focus.
        #expect(try miss([("A", true), (nil, true)]) == .severalFocusHolders)
        #expect(try miss([("A", true), ("A", false)]) == .identifierNotUnique)
        #expect(try miss([("A", false), ("B", true)]) == .focusOnAnotherElement)
        #expect(try miss([("A", true)], pid: 2) == .otherProcess)
    }

    @Test("A field that already has focus is not tapped again; anything else is")
    func tapOnlyWithoutFocus() throws {
        // Measured: tapping a focused field opened the edit menu and `type "ab"`
        // wrote "b".
        #expect(!IOSAccessibilityFocus.needsTap(try Self.field(focused: true), keyboardShown: true))
        #expect(IOSAccessibilityFocus.needsTap(try Self.field(focused: false), keyboardShown: true))
        #expect(IOSAccessibilityFocus.needsTap(try Self.field(focused: nil), keyboardShown: true))
        #expect(IOSAccessibilityFocus.needsTap(try Self.field(role: "AXButton", focused: true), keyboardShown: true))
        // A production app chat (WKWebView): the text area reports AXFocused with no keyboard on
        // screen; keys typed without a tap went to the app (React Native's dev menu opened).
        #expect(IOSAccessibilityFocus.needsTap(try Self.field(role: "AXTextArea", focused: true), keyboardShown: false))
    }

    @Test("Focus is proven by a text field reporting it with the keyboard on screen, not by any focused element")
    func textFocusHolder() throws {
        let geometry = try Self.geometry()
        func tree(_ candidates: [IOSAccessibilityCandidate], keyTrait: Bool = true) -> IOSAccessibilityTree {
            // The host source gives keys as AXButton carrying the keyboardKey trait.
            var nodes = candidates.enumerated().map { index, candidate in
                IOSAccessibilityTreeNode(index: index, parentIndex: nil, candidate: candidate)
            }
            if keyTrait {
                nodes.append(IOSAccessibilityTreeNode(
                    index: nodes.count,
                    parentIndex: nil,
                    candidate: IOSAccessibilityCandidate(role: "AXButton", label: "q"),
                    traitsRaw: IOSAccessibilityRoles.keyboardKeyTraitBit
                ))
            }
            return IOSAccessibilityTree(geometry: geometry, nodes: nodes, rootProcessID: nil, truncationReason: nil)
        }
        let button = IOSAccessibilityCandidate(role: "AXButton", label: "Save", focused: true)
        #expect(IOSAccessibilityFocus.textFocusHolder(in: tree([button, try Self.field(focused: false)])) == nil)
        let focused = try Self.field(focused: true)
        #expect(IOSAccessibilityFocus.textFocusHolder(in: tree([button, focused])) == focused)
        // AXFocused without the keyboard is not focus keys reach (web text area).
        #expect(IOSAccessibilityFocus.textFocusHolder(in: tree([button, focused], keyTrait: false)) == nil)
        // With VoiceOver (or a hardware keyboard) no keyboard is on screen; the field's own
        // isEditing trait (bit 21) is the first responder being edited (seen in a Form).
        let editing = IOSAccessibilityTree(
            geometry: geometry,
            nodes: [IOSAccessibilityTreeNode(index: 0, parentIndex: nil, candidate: focused, traitsRaw: 1 << 21)],
            rootProcessID: nil,
            truncationReason: nil
        )
        #expect(IOSAccessibilityFocus.textFocusHolder(in: editing) == focused)
    }
}
