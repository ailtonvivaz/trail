import Foundation
import TrailAPITypes

// Toolsets: which groups of tools are enabled in this installation, one document in the daemon
// read and changed the same way by the Desktop, the CLI and the MCP; changes arrive on the
// `toolsets` topic.

/// A group of tools that can be switched on or off.
public enum TrailToolset: String, Codable, CaseIterable, Sendable {
    /// The loop (snapshot, gestures, waits, screenshot), devices and apps. Fixed: always enabled.
    case basic
    /// Device management, wireless, fold/rotation, permissions, biometrics, region, accessibility settings, app erase/export.
    case device
    /// Accessibility tree, app data, deep links, clipboard.
    case inspector
    /// Screen reader.
    case screenReader = "screen-reader"
    /// Location and camera.
    case locationCamera = "location-camera"
    /// Proxy, traffic, flows, conditions, network sharing, React Native.
    case network
    /// Logs, crashes, performance, state-change waits.
    case logs
    /// Video/capture library, scenarios.
    case capture
    /// Daemon, doctor, diagnostics, quit settings, stream, remote access, command link, simulator services.
    case advanced
}

/// The enabled toolsets; always contains `.basic`.
public struct TrailToolsetSettings: Codable, Equatable, Sendable {
    public var enabled: Set<TrailToolset>

    /// `.basic` is added whatever is passed.
    public init(enabled: Set<TrailToolset>) {
        self.enabled = enabled.union([.basic])
    }

    /// The daemon's defaults, also what a client assumes before its first reading: only `basic`.
    public static let `default` = TrailToolsetSettings(enabled: [.basic])
}

extension TrailClient {
    public func toolsets() async throws -> TrailToolsetSettings {
        try await withEnsuredHostWire {
            try await $0.toolsets()
        }
    }

    /// Replaces the enabled toolsets (`basic` is always kept) and returns the settings after it.
    @discardableResult
    public func setToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings {
        try await withEnsuredHostWire {
            try await $0.setToolsets(enabled)
        }
    }
}

extension TrailObservationTopic where Value == TrailToolsetSettings {
    /// The enabled toolsets: the snapshot on subscribe and every change, from any surface.
    public static var toolsets: TrailObservationTopic<TrailToolsetSettings> {
        TrailObservationTopic(name: "toolsets", wire: Components.Schemas.ToolsetsResponse.self) {
            ToolsetsWireMapper.settings($0)
        }
    }
}

enum ToolsetsWireMapper {
    /// An id this client does not know (a newer daemon) is skipped.
    static func settings(_ source: Components.Schemas.ToolsetsResponse) -> TrailToolsetSettings {
        TrailToolsetSettings(enabled: Set(source.enabled.compactMap(TrailToolset.init(rawValue:))))
    }

    static func ids(_ enabled: Set<TrailToolset>) -> [String] {
        TrailToolset.allCases.filter { enabled.contains($0) || $0 == .basic }.map(\.rawValue)
    }
}
