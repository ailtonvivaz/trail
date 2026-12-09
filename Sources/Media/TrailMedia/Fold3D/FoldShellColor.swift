#if canImport(AppKit)
import AppKit
#endif
import Foundation
import RealityKit

/// The device's finish. Apple's model carries it as the USD variant set `color` (`Dark`, `Light`;
/// `Light` by default), and Device Hub picks it from the Mac's appearance (`ShellColorScheme`):
/// a dark Mac shows a dark device.
public enum FoldShellColor: String, Sendable {
    case dark = "Dark"
    case light = "Light"

    /// The finish for a dark or light interface (SwiftUI's `colorScheme`, UIKit's trait
    /// collection): the device matches the screen it is shown on.
    public init(dark: Bool) {
        self = dark ? .dark : .light
    }

    #if canImport(AppKit)
    public init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
    #endif

    #if os(macOS)
    /// The Mac's appearance as the system sets it now, readable without an app (the daemon).
    /// Read from the global preferences each time: a long-lived daemon sees a switch made after
    /// it started. (`UserDefaults(suiteName: NSGlobalDomain)` is refused by Foundation and read
    /// as Light, whatever the Mac.)
    public static var system: FoldShellColor {
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let style = CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String
        return style == "Dark" ? .dark : .light
    }
    #endif

    /// The finish of a drawing made without a view to ask (captures, exports): the Mac's
    /// appearance now; light on iPhone and iPad, whose live mirror takes its own view's.
    public static var drawingDefault: FoldShellColor {
        #if os(macOS)
        system
        #else
        .light
        #endif
    }

    /// A one-prim layer over the model that selects this variant. The model is read in place; only
    /// this reference is written, in the app's caches.
    public func layer(over model: URL) throws -> URL {
        let directory = try FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "app.vivaz.trail.desktop", isDirectory: true)
        .appendingPathComponent("Fold3D", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let layer = directory.appendingPathComponent("\(model.deletingPathExtension().lastPathComponent)-\(rawValue).usda")
        let text = """
        #usda 1.0
        (
            defaultPrim = "root"
        )

        def "root" (
            prepend references = @\(model.path)@
            variants = {
                string color = "\(rawValue)"
            }
        )
        {
        }

        """
        if (try? String(contentsOf: layer, encoding: .utf8)) != text {
            try text.write(to: layer, atomically: true, encoding: .utf8)
        }
        return layer
    }

    public static func name(of material: any RealityKit.Material) -> String? {
        (material as? PhysicallyBasedMaterial)?.name ?? (material as? ShaderGraphMaterial)?.name
    }
}
