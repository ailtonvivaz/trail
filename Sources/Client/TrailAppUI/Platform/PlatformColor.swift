import SwiftUI
import TrailMirror

#if canImport(AppKit)
    import AppKit
#endif
#if canImport(UIKit)
    import UIKit
#endif

extension Color {
    /// A color the mirror keeps as the platform's own (a client's appearance, the presence ring).
    public init(platform color: MirrorPlatformColor) {
        #if os(macOS)
            self.init(nsColor: color)
        #else
            self.init(uiColor: color)
        #endif
    }
}

extension MirrorPlatformColor {
    /// The accent the canvas draws this app's own touch in, and a remote touch without an author:
    /// the Mac's control accent, the system tint on iPhone and iPad.
    public static var canvasAccent: MirrorPlatformColor {
        #if os(macOS)
            .controlAccentColor
        #else
            .tintColor
        #endif
    }
}

extension View {
    /// The grab pointer over a draggable control (the hinge grip). Only the Mac has a pointer
    /// style to set; elsewhere the view is unchanged.
    public func canvasGrabPointer(active: Bool) -> some View {
        #if os(macOS)
            pointerStyle(active ? .grabActive : .grabIdle)
        #else
            self
        #endif
    }
}
