import SwiftUI
import TrailIcons

#if canImport(AppKit)
    import AppKit
#endif

/// Draws a symbol by name. `trail.<name>` is Trail's own drawing, the same in every client (`Design/Icons`), or the mark
/// of an agent (`trail.agent.*`, in this module's catalog). Any other name is a system symbol, kept for common ideas such
/// as back, search or trash.
public enum DeviceSymbol {
    public static func image(_ name: String, variableValue: Double? = nil) -> Image {
        guard name.hasPrefix("trail.") else { return Image(systemName: name, variableValue: variableValue) }
        // Without a label VoiceOver reads the file name. An empty one, not `decorative`: that would drop the
        // `accessibilityLabel` a view gives the image.
        return Image(name, variableValue: variableValue, bundle: bundle(of: name), label: Text(verbatim: ""))
    }

    #if canImport(AppKit)
    /// The same symbol for AppKit: menu items, segments and tabs.
    @MainActor public static func menuImage(_ name: String, accessibilityDescription: String? = nil) -> NSImage? {
        guard name.hasPrefix("trail.") else {
            return NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)
        }
        // The bundle shares one image per name: the description goes on a copy.
        let image = bundle(of: name).image(forResource: name)?.copy() as? NSImage
        image?.accessibilityDescription = accessibilityDescription
        return image
    }
    #endif

    private static func bundle(of name: String) -> Bundle {
        TrailIcons.names.contains(name) ? TrailIcons.bundle : .module
    }
}
