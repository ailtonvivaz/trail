import Testing
import TrailRuntime

@testable import TrailIOSAccessibility

/// The host-side half of `fill` on the accessibility path.
@Suite("Accessibility fill")
struct IOSAccessibilityFillTests {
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

    @Test("The caret goes near the bottom-right corner inside the frame first, the activation point last")
    func caretPoints() throws {
        let geometry = try Self.geometry()
        let activation = try NormalizedPoint(x: 200 / 402, y: 260 / 874)
        let points = IOSAccessibilityFill.caretPoints(
            for: try Self.field(),
            activationPoint: activation,
            geometry: geometry
        )
        let first = try #require(points.first)
        // Multi-line: the bottom edge, not the centre where UIKit leaves the caret on line one.
        #expect(abs(first.x * 402 - 372) < 0.001)
        #expect(abs(first.y * 874 - 314) < 0.001)
        #expect(points.allSatisfy { abs($0.y - first.y) < 0.001 || $0 == activation })
        #expect(points.last == activation)
    }

    @Test("Deletes cover the content plus a margin; an empty field gets only the margin, once")
    func deleteCount() throws {
        #expect(IOSAccessibilityFill.deleteCount(for: try Self.field(value: "Florianopolis - FLN"), firstPass: true)
            == 19 + IOSAccessibilityFill.deleteMargin)
        // An empty field still gets the margin on the first pass: the edit menu a tap on a
        // focused field opens swallows one key.
        #expect(IOSAccessibilityFill.deleteCount(for: try Self.field(value: nil), firstPass: true)
            == IOSAccessibilityFill.deleteMargin)
        #expect(IOSAccessibilityFill.deleteCount(for: try Self.field(value: nil), firstPass: false) == 0)
        #expect(IOSAccessibilityFill.deleteCount(for: try Self.field(value: "👨‍👩‍👧"), firstPass: true)
            == "👨‍👩‍👧".utf16.count + IOSAccessibilityFill.deleteMargin)
        #expect(IOSAccessibilityFill.deleteCount(for: try Self.field(secure: true), firstPass: true)
            == IOSAccessibilityFill.secureDeleteCount)
    }

    @Test("A value equal to the placeholder is deleted on the first pass and read as empty after it")
    func placeholderLookalike() throws {
        // A field holding "Trail Sample" and an empty field whose placeholder is "Trail Sample"
        // read the same; skipping the first delete left the text and passed a clear.
        let ambiguous = try Self.field(value: "Trail Sample", placeholder: "Trail Sample")
        #expect(IOSAccessibilityFill.deleteCount(for: ambiguous, firstPass: true)
            == 12 + IOSAccessibilityFill.deleteMargin)
        #expect(IOSAccessibilityFill.deleteCount(for: ambiguous, firstPass: false) == 0)
    }

    @Test("The field is found again by its frame when the target named its old text")
    func relocate() throws {
        let geometry = try Self.geometry()
        let moved = try Self.field(value: "GRU", label: nil)
        let surface = IOSAccessibilitySurface(geometry: geometry, candidates: [
            IOSAccessibilityCandidate(role: "AXStaticText", label: "Origem"),
            moved,
        ])
        let target = try ElementTarget(text: "Florianopolis - FLN")
        #expect(IOSAccessibilityFill.locate(target, near: moved.frameInScreenPoints, in: surface) == moved)
        #expect(IOSAccessibilityFill.locate(target, near: nil, in: surface) == nil)
        #expect(IOSAccessibilityFill.locate(
            target,
            near: try ScreenRect(x: 0, y: 700, width: 50, height: 50),
            in: surface
        ) == nil)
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
