import SwiftUI

extension View {
    /// The pointing-hand cursor of a link on the Mac; nothing on iOS, which has no cursor to change.
    @ViewBuilder
    func linkPointer() -> some View {
        #if os(macOS)
        pointerStyle(.link)
        #else
        self
        #endif
    }
}
