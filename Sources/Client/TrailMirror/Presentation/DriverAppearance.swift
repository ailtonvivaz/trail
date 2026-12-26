import Foundation
import Observation
import TrailClient
#if canImport(AppKit)
import AppKit
public typealias MirrorPlatformColor = NSColor
#elseif canImport(UIKit)
import UIKit
public typealias MirrorPlatformColor = UIColor
#endif

/// How the mirror represents an external client: its symbol (known agent logo, `terminal` for CLI,
/// or `sparkles` fallback), fixed semantic brand color, and arrival shape. Client only, never on the wire.
public struct DriverAppearance: Equatable {
    /// `PresenceShape(kind:)`.
    public let shape: Int
    public let color: MirrorPlatformColor
    /// Custom `trail.agent.*` symbol name in `TrailMirror`'s catalog or a system SF Symbol name.
    public let symbolName: String

    public init(shape: Int, color: MirrorPlatformColor, symbolName: String = "trail.agent") {
        self.shape = shape
        self.color = color
        self.symbolName = symbolName
    }

    /// Fixed brand logo and semantic system color for known coding agents, with `terminal` (CLI) /
    /// `sparkles` (unknown) and `.systemPurple` as the generic agent fallback.
    public static func brand(for author: TrailClientAuthor) -> (symbolName: String, color: MirrorPlatformColor) {
        let lowerName = author.name?.lowercased() ?? ""
        let lowerID = author.instanceID.lowercased()
        if lowerName.contains("claude") || lowerID.contains("-claude-") {
            return ("trail.agent.claude", .systemOrange)
        }
        if lowerName.contains("codex") || lowerName.contains("openai") || lowerID.contains("-codex-") {
            return ("trail.agent.codex", .systemIndigo)
        }
        if lowerName.contains("cursor") || lowerName.contains("grok") || lowerID.contains("-cursor-") {
            return ("trail.agent.cursor", .systemTeal)
        }
        switch author.kind {
        case .cli:
            return ("trail.command-line", .systemPurple)
        case .desktop, .remote:
            return ("trail.window", .systemCyan)
        case .mcp, .test, .unknown, .daemon:
            return ("trail.agent", .systemPurple)
        }
    }
}

/// Every client this device's mirror has seen, keyed by instance id (a client's session), with the
/// appearance it got when it first showed up. Stable for the app's life: the same agent keeps its
/// color, symbol and shape across touches, presence comings and goings and stream reconnects.
@MainActor
@Observable
public final class DriverAppearanceRegistry {
    @ObservationIgnored private let palette: [MirrorPlatformColor]
    private var slots: [String: Int] = [:]
    private var brands: [String: (symbolName: String, color: MirrorPlatformColor)] = [:]

    /// `palette` is the order colors are handed out in when no author identity is provided.
    public init(palette: [MirrorPlatformColor] = DriverAppearanceRegistry.sessionPalette) {
        #if canImport(AppKit)
        self.palette = palette.isEmpty ? [.controlAccentColor] : palette
        #else
        self.palette = palette.isEmpty ? [.tintColor] : palette
        #endif
    }

    /// Gives `instanceID` a palette appearance if it has none yet.
    public func register(_ instanceID: String) {
        guard slots[instanceID] == nil else { return }
        slots[instanceID] = slots.count
    }

    /// Registers `author` with its fixed semantic brand color and logo (updating if a display name
    /// arrives after the initial unnamed registration).
    public func register(_ author: TrailClientAuthor) {
        if slots[author.instanceID] == nil {
            slots[author.instanceID] = slots.count
        }
        brands[author.instanceID] = DriverAppearance.brand(for: author)
    }

    /// The appearance of a client already registered.
    public func appearance(for instanceID: String) -> DriverAppearance? {
        guard let slot = slots[instanceID] else { return nil }
        if let brand = brands[instanceID] {
            return DriverAppearance(shape: slot, color: brand.color, symbolName: brand.symbolName)
        }
        return DriverAppearance(shape: slot, color: palette[slot % palette.count])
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
