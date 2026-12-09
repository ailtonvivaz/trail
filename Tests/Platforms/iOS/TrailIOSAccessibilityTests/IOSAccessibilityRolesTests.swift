import Testing
import TrailRuntime

@testable import TrailIOSAccessibility

@Suite("Accessibility role traits and activation")
struct IOSAccessibilityRolesTests {
    @Test("Trait overrides apply in order: key, secure, link, activity")
    func traitOverrides() {
        let key = IOSAccessibilityRoles.keyboardKeyTraitBit
        let link = IOSAccessibilityRoles.linkTraitBit
        let updates = IOSAccessibilityRoles.updatesFrequentlyTraitBit
        #expect(IOSAccessibilityRoles.applyingTraits(to: .button, traitsRaw: key | link) == .key)
        #expect(IOSAccessibilityRoles.applyingTraits(to: .textField, isSecureTextField: true, traitsRaw: nil) == .secureTextField)
        #expect(IOSAccessibilityRoles.applyingTraits(to: .button, traitsRaw: link) == .link)
        #expect(IOSAccessibilityRoles.applyingTraits(to: .text, traitsRaw: link) == .text)
        #expect(IOSAccessibilityRoles.applyingTraits(to: .other, isGenericElement: true, traitsRaw: updates) == .progressIndicator)
        #expect(IOSAccessibilityRoles.applyingTraits(to: .other, traitsRaw: updates) == .other)
        #expect(IOSAccessibilityRoles.applyingTraits(to: .image, traitsRaw: nil) == .image)
    }

    @Test("The string-role mapping still goes through the same function")
    func stringRoles() {
        #expect(IOSAccessibilityRoles.canonical(role: "AXButton", subrole: nil, traitsRaw: 1 << 1) == .link)
        #expect(IOSAccessibilityRoles.canonical(role: "AXGenericElement", subrole: nil, traitsRaw: 1 << 9) == .progressIndicator)
        #expect(IOSAccessibilityRoles.canonical(role: "AXTextField", subrole: "AXSecureTextField") == .secureTextField)
        #expect(IOSAccessibilityRoles.canonical(role: "AXFoo", subrole: nil) == .other)
    }

    @Test("Activation point: inside the viewport maps, a frame off screen refuses")
    func activation() throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800),
            scale: 3
        )
        let onScreen = IOSAccessibilityActivation.normalizedPoint(
            activation: try ScreenPoint(x: 200, y: 400),
            frame: try ScreenRect(x: 0, y: 380, width: 400, height: 40),
            in: geometry
        )
        #expect(onScreen?.x == 0.5)
        #expect(onScreen?.y == 0.5)
        let offscreen = IOSAccessibilityActivation.normalizedPoint(
            activation: try ScreenPoint(x: 0, y: 0),
            frame: try ScreenRect(x: 0, y: 1000, width: 400, height: 40),
            in: geometry
        )
        #expect(offscreen == nil)
        #expect(IOSAccessibilityActivation.normalizedPosition(activation: nil, in: geometry) == nil)
        #expect(IOSAccessibilityActivation.normalizedPosition(activation: try ScreenPoint(x: 400, y: 1600), in: geometry)?.y == 2)
    }
}
