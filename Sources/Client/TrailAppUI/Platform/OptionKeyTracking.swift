import SwiftUI

extension View {
    /// Calls `action` whenever the Option key goes down or up while the view is in a key window.
    ///
    /// Only the Mac reports modifier changes to SwiftUI (`onModifierKeysChanged` is unavailable on
    /// iOS), so on iPhone and iPad Option is never held: the canvas there offers the same
    /// alternatives by touch (a long press on Rotate, the hinge grip on the edge).
    public func onOptionKeyChanged(_ action: @escaping (Bool) -> Void) -> some View {
        #if os(macOS)
            onModifierKeysChanged(mask: .option) { _, keys in
                action(keys.contains(.option))
            }
        #else
            self
        #endif
    }
}
