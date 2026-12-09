import Foundation
import Observation
#if canImport(AppKit)
import AppKit
public typealias MirrorPlatformColor = NSColor
#elseif canImport(UIKit)
import UIKit
public typealias MirrorPlatformColor = UIColor
#endif

/// How the mirror tells one client from another (another Desktop, the CLI, an MCP server): a shape
/// by arrival order and a color from the session's palette. Client only, never on the wire.
public struct DriverAppearance: Equatable {
    /// `PresenceShape(kind:)`.
    public let shape: Int
    public let color: MirrorPlatformColor

    public init(shape: Int, color: MirrorPlatformColor) {
        self.shape = shape
        self.color = color
    }
}

/// Every client this device's mirror has seen, keyed by instance id (a client's session), with the
/// appearance it got when it first showed up. Stable for the app's life: the same agent keeps its
/// color and shape across touches, presence comings and goings and stream reconnects.
@MainActor
@Observable
public final class DriverAppearanceRegistry {
    @ObservationIgnored private let palette: [MirrorPlatformColor]
    private var slots: [String: Int] = [:]

    /// `palette` is the order colors are handed out in; the app's is shuffled once per launch.
    public init(palette: [MirrorPlatformColor] = DriverAppearanceRegistry.sessionPalette) {
        #if canImport(AppKit)
        self.palette = palette.isEmpty ? [.controlAccentColor] : palette
        #else
        self.palette = palette.isEmpty ? [.tintColor] : palette
        #endif
    }

    /// Gives `instanceID` its appearance if it has none yet (the next shape and color in order).
    public func register(_ instanceID: String) {
        guard slots[instanceID] == nil else { return }
        slots[instanceID] = slots.count
    }

    /// The appearance of a client already registered.
    public func appearance(for instanceID: String) -> DriverAppearance? {
        slots[instanceID].map { DriverAppearance(shape: $0, color: palette[$0 % palette.count]) }
    }

    /// The system colors a client can get, without the one nearest the system accent color (the
    /// device's own mirror keeps the accent), shuffled once per launch: random per session, and
    /// no two clients share a color until the palette runs out.
    #if canImport(AppKit)
    public static let sessionPalette: [MirrorPlatformColor] = palette(avoiding: .controlAccentColor).shuffled()
    #else
    public static let sessionPalette: [MirrorPlatformColor] = palette(avoiding: .systemBlue).shuffled()
    #endif

    public static func palette(avoiding accent: MirrorPlatformColor) -> [MirrorPlatformColor] {
        let all: [MirrorPlatformColor] = [
            // No red and no pink: a red circle reads as recording and a red square as stop.
            .systemPurple, .systemOrange, .systemGreen, .systemTeal, .systemYellow,
            .systemIndigo, .systemMint, .systemCyan, .systemBrown,
        ]
        func rgb(_ color: MirrorPlatformColor) -> (Double, Double, Double)? {
            #if canImport(AppKit)
            guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
            return (Double(srgb.redComponent), Double(srgb.greenComponent), Double(srgb.blueComponent))
            #else
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
            return (Double(r), Double(g), Double(b))
            #endif
        }
        func distance(_ a: MirrorPlatformColor, _ b: MirrorPlatformColor) -> Double {
            guard let ca = rgb(a), let cb = rgb(b) else { return .infinity }
            return pow(ca.0 - cb.0, 2) + pow(ca.1 - cb.1, 2) + pow(ca.2 - cb.2, 2)
        }
        guard let nearest = all.min(by: { distance($0, accent) < distance($1, accent) }) else { return all }
        return all.filter { $0 != nearest }
    }
}
