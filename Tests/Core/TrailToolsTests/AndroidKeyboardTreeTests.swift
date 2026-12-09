import Foundation
import Testing
import TrailRuntime
@testable import TrailTools

/// Android's keyboard is its own window (`TYPE_INPUT_METHOD`); the runner names its container
/// `Keyboard`, so the lean tree drops it by identity and a field under it says what covers it.
struct AndroidKeyboardTreeTests {
    @Test("Android: the input method window leaves the lean tree and comes back on request")
    func inputMethodWindowIsTheKeyboard() throws {
        let payload = try AccessibilityTreePayload(
            geometry: ScreenGeometry(viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 412, height: 915), scale: 2.625),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "TextField", label: "Search settings",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 40, width: 412, height: 56),
                                  enabled: true, focused: true, applicationID: "com.android.settings",
                                  nativeRole: "android.widget.EditText"),
                AccessibilityNode(index: 1, depth: 0, role: AccessibilityTreeBuilder.androidKeyboardRole,
                                  frameInScreenPoints: ScreenRect(x: 0, y: 600, width: 412, height: 315),
                                  enabled: true, applicationID: "com.google.android.inputmethod.latin",
                                  nativeRole: "android.widget.FrameLayout"),
                AccessibilityNode(index: 2, parentIndex: 1, depth: 1, role: "View", label: "q",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 700, width: 41, height: 56),
                                  enabled: true, applicationID: "com.google.android.inputmethod.latin",
                                  nativeRole: "android.view.View"),
                AccessibilityNode(index: 3, parentIndex: 1, depth: 1, role: "View", label: "Use voice typing",
                                  frameInScreenPoints: ScreenRect(x: 360, y: 610, width: 48, height: 48),
                                  enabled: true, applicationID: "com.google.android.inputmethod.latin",
                                  nativeRole: "android.view.View"),
            ],
            applicationID: "com.android.settings"
        )

        let lean = AccessibilityTreeBuilder.document(
            from: payload, namespace: .androidEmulator, options: try AccessibilityTreeOptions(detail: .standard, layers: []))
        #expect(flatten(lean.elements).compactMap(\.label) == ["Search settings"])
        #expect(lean.keyboardElements == 3)

        let full = AccessibilityTreeBuilder.document(
            from: payload, namespace: .androidEmulator, options: try AccessibilityTreeOptions(detail: .full, layers: [.keyboard]))
        #expect(flatten(full.elements).compactMap(\.label) == ["Search settings", "q", "Use voice typing"])
        #expect(flatten(full.elements).first { $0.label == nil }?.role == .keyboard)
    }

    @Test("Android: an app view whose class is named Keyboard stays content")
    func appKeyboardViewIsContent() throws {
        let payload = try AccessibilityTreePayload(
            geometry: ScreenGeometry(viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 412, height: 915), scale: 2.625),
            nodes: [
                AccessibilityNode(index: 0, depth: 0, role: "Keyboard",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 600, width: 412, height: 315),
                                  enabled: true, applicationID: "com.bank",
                                  nativeRole: "com.bank.pin.Keyboard"),
                AccessibilityNode(index: 1, parentIndex: 0, depth: 1, role: "Button", label: "1",
                                  frameInScreenPoints: ScreenRect(x: 0, y: 700, width: 137, height: 56),
                                  enabled: true, applicationID: "com.bank",
                                  nativeRole: "android.widget.Button"),
            ],
            applicationID: "com.bank"
        )
        let lean = AccessibilityTreeBuilder.document(
            from: payload, namespace: .androidEmulator, options: try AccessibilityTreeOptions(detail: .standard, layers: []))
        #expect(flatten(lean.elements).compactMap(\.label) == ["1"])
        #expect(lean.keyboardElements == nil)
    }

    private func flatten(_ elements: [AccessibilityTreeElement]) -> [AccessibilityTreeElement] {
        elements.flatMap { [$0] + flatten($0.children) }
    }
}
