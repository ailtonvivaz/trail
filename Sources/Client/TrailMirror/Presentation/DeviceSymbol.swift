import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif
#if canImport(UIKit)
    import UIKit
#endif

/// A device's SF Symbol, drawn from the system where it exists and from Trail's own copy where the
/// system predates it. The iPhone Duo's symbols arrive with SF Symbols 2026.2 (iOS and macOS 27.2);
/// iOS 26, 27.0 and 27.1 lack them, so `Resources/Symbols.xcassets` carries the same shapes as
/// `trail.<name>` (see `scripts/generate-duo-symbols.swift`). The copy is used only when the system
/// has no symbol of that name, so a newer system draws its own.
public enum DeviceSymbol {
    /// The names that have a copy in this module's asset catalog.
    private static let bundled: Set<String> = [
        "iphone.duo",
        "iphone.duo.seated",
        "iphone.duo.standing.landscape",
        "iphone.duo.open.partial.landscape",
        "iphone.duo.open.landscape",
    ]

    /// Whether the running system has the symbol.
    @MainActor public static func systemHas(_ name: String) -> Bool {
        #if canImport(UIKit)
            UIImage(systemName: name) != nil
        #else
            NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #endif
    }

    /// Debug launch argument `-TrailForceSymbolCopy YES`: Trail's copy even where the system has the
    /// symbol, to compare both on a current system.
    private static var forcesCopy: Bool {
        #if DEBUG
            UserDefaults.standard.bool(forKey: "TrailForceSymbolCopy")
        #else
            false
        #endif
    }

    /// The symbol: the system's, else Trail's copy, else the system name (which draws nothing).
    @MainActor public static func image(_ systemName: String) -> Image {
        // Trail's own drawings (the Pixel Fold's `trail.fold.*`, agent marks `trail.agent.*`) are never a system name.
        if systemName.hasPrefix("trail.") { return Image(systemName, bundle: .module) }
        if bundled.contains(systemName), !systemHas(systemName) || forcesCopy {
            return Image("trail.\(systemName)", bundle: .module)
        }
        return Image(systemName: systemName)
    }

    #if canImport(AppKit)
    /// AppKit image for native `NSMenuItem` icons, resolving custom `trail.*` symbols from `TrailMirror`'s bundle.
    @MainActor public static func menuImage(_ systemName: String) -> NSImage? {
        if systemName.hasPrefix("trail.") {
            return Bundle.module.image(forResource: systemName)
                ?? NSImage(systemSymbolName: systemName, accessibilityDescription: nil)
        }
        if bundled.contains(systemName), !systemHas(systemName) || forcesCopy {
            return Bundle.module.image(forResource: "trail.\(systemName)")
                ?? NSImage(systemSymbolName: systemName, accessibilityDescription: nil)
        }
        return NSImage(systemSymbolName: systemName, accessibilityDescription: nil)
    }
    #endif
}
