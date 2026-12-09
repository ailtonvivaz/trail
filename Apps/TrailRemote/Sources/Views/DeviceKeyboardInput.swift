import SwiftUI
import TrailMirror

/// A hardware keyboard on the iPad types into the device, as it does on Trail Desktop: the mirror
/// takes keyboard focus, and `ScreenKeyboardInputMapper` (shared with the Desktop) turns each key
/// into text or a device key. Command and Control chords stay with the system. Only the client
/// that controls the device sends; the others leave the keys alone. No software keyboard yet.
private struct DeviceKeyboardInput: ViewModifier {
    let workspace: RemoteDeviceWorkspace
    let acceptsInput: Bool
    /// Changes each time a finger lands on the mirror: the keyboard focus follows the touch.
    let focusRequest: Int
    /// Esc runs this instead of going to the device (Full Screen's way out).
    let onEscape: (() -> Void)?
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(acceptsInput)
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: [.down, .repeat], action: handle)
            // The touch surface takes the fingers itself; a SwiftUI gesture here could cancel them.
            .onChange(of: focusRequest) { focused = acceptsInput }
            .task(id: acceptsInput) { focused = acceptsInput }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .escape, press.modifiers.isEmpty, acceptsInput, focused, let onEscape {
            onEscape()
            return .handled
        }
        guard acceptsInput, focused,
              let input = ScreenKeyboardInputMapper.input(
                  key: press.key,
                  characters: press.characters,
                  modifiers: press.modifiers
              )
        else { return .ignored }
        // Handled even when the device cannot take it now: a key that fell through to the system
        // would move focus or beep instead.
        workspace.keyboardInput(input)
        return .handled
    }
}

extension View {
    /// Forwards a hardware keyboard to the workspace's device while `acceptsInput`.
    func deviceKeyboardInput(
        for workspace: RemoteDeviceWorkspace,
        acceptsInput: Bool,
        focusRequest: Int = 0,
        onEscape: (() -> Void)? = nil
    ) -> some View {
        modifier(DeviceKeyboardInput(
            workspace: workspace,
            acceptsInput: acceptsInput,
            focusRequest: focusRequest,
            onEscape: onEscape
        ))
    }
}
