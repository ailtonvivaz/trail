import Testing
import TrailTools
@testable import TrailIOSSimulatorTools

@Suite("iOS biometric prompt detection")
struct IOSSimulatorBiometricPromptTests {
    @Test("The iOS 27 Touch ID sheet is found by its glyph identifier")
    func touchIDSheet() throws {
        // Measured on the iPhone Duo (iOS 27.2, pt-BR): no element is labelled "Touch ID".
        let nodes = [
            try AccessibilityNode(index: 0, depth: 0, role: "AXStaticText", label: "Authenticate in Trail Native Sample"),
            try AccessibilityNode(index: 1, depth: 0, role: "AXImage", label: "Touch Id", identifier: "touchid"),
        ]
        let prompt = try #require(IOSSimulatorToolsProvider.biometricPrompt(in: nodes))
        #expect(prompt.modality == .fingerprint)
        #expect(prompt.anchor.identifier == "touchid")
    }

    @Test("The brand inside localized text is not a signal: text is the device's language")
    func brandInLocalizedTextIsIgnored() throws {
        let nodes = [
            try AccessibilityNode(
                index: 0,
                depth: 0,
                role: "AXStaticText",
                label: "Use o Touch ID para continuar com Trail Native Sample iOS."
            ),
        ]
        #expect(IOSSimulatorToolsProvider.biometricPrompt(in: nodes) == nil)
        let face = [try AccessibilityNode(index: 0, depth: 0, role: "AXImage", label: "Face ID")]
        #expect(IOSSimulatorToolsProvider.biometricPrompt(in: face) == nil)
        let glyph = [try AccessibilityNode(index: 0, depth: 0, role: "AXImage", label: "Face ID", identifier: "faceid")]
        #expect(IOSSimulatorToolsProvider.biometricPrompt(in: glyph)?.modality == .face)
    }

    @Test("A LocalAuthentication element alone is a prompt of unknown modality")
    func localAuthenticationOnly() throws {
        let nodes = [
            try AccessibilityNode(
                index: 0,
                depth: 0,
                role: "AXButton",
                label: "Cancel",
                identifier: "com.apple.localauthentication.ax.authentication.button.cancel"
            ),
        ]
        #expect(IOSSimulatorToolsProvider.biometricPrompt(in: nodes)?.modality == .unknown)
        let unrelated = [try AccessibilityNode(index: 0, depth: 0, role: "AXButton", label: "Cancel")]
        #expect(IOSSimulatorToolsProvider.biometricPrompt(in: unrelated) == nil)
    }
}
