import Testing
import TrailRuntime

@testable import TrailIOSAccessibility

/// The host-side half of `fill` on the accessibility path.
@Suite("Accessibility fill")
struct IOSAccessibilityFillTests {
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

    @Test("A targeted edit requires the same enabled identifier and role, even at the same point")
    func editor() throws {
        let frame = try ScreenRect(x: 0, y: 0, width: 100, height: 40)
        let grounding = GroundedElement(
            elementID: "field",
            signature: ElementSignature(role: .textField, platformRole: "AXTextField",
                                        accessibilityIdentifier: "A", frameInScreenPoints: frame),
            activationPointInScreenPoints: nil, enabled: true, focused: true, placeholder: nil, descendants: [])
        let editor = try IOSFieldEditor(target: ElementTarget(accessibilityIdentifier: "A"), grounding: grounding)
        for id in ["A", "B"] {
            let candidate = IOSAccessibilityCandidate(
                role: "AXTextField", identifier: id, frameInScreenPoints: frame, enabled: true, focused: true)
            #expect(editor.matches(candidate, traits: nil) == (id == "A"))
            #expect(!editor.matches(candidate, traits: 1 << 24))
        }
        #expect(throws: IOSFieldEditor.unidentified) {
            try IOSFieldEditor(target: ElementTarget(accessibilityIdentifier: "B"), grounding: grounding)
        }
    }

    @Test("Only text entry elements can be filled")
    func textEntry() throws {
        #expect(IOSAccessibilityFill.isTextEntry(try Self.field()))
        #expect(IOSAccessibilityFill.isTextEntry(try Self.field(role: "AXTextArea")))
        #expect(IOSAccessibilityFill.isTextEntry(try Self.field(role: "AXSecureTextField", secure: true)))
        #expect(!IOSAccessibilityFill.isTextEntry(try Self.field(role: "AXButton")))
    }

    @Test("A free-text query finds a text field by what it shows, not only by its label (PR #8)")
    func textFieldByContent() throws {
        let byContent = try ElementTarget(label: "Florianopolis - FLN")
        #expect(IOSAccessibilityCandidateMatching.matches(byContent, try Self.field(value: "Florianopolis - FLN")))
        let byPlaceholder = try ElementTarget(label: "Cidade")
        #expect(IOSAccessibilityCandidateMatching.matches(byPlaceholder, try Self.field(placeholder: "Cidade")))
        // A secure field's content is never read, and a button's value is not visible text.
        #expect(!IOSAccessibilityCandidateMatching.matches(
            byContent,
            try Self.field(value: "Florianopolis - FLN", role: "AXSecureTextField", secure: true)
        ))
        #expect(!IOSAccessibilityCandidateMatching.matches(
            byContent,
            try Self.field(value: "Florianopolis - FLN", role: "AXButton")
        ))
    }
}
