import Foundation
import TrailAPITypes

// Quit settings: what quitting does, one document in the daemon read and changed
// the same way by the Desktop, the CLI and the MCP; changes arrive on the `quitSettings` topic.

/// What happens to the devices Trail started when Trail quits completely.
public enum TrailQuitDevicesPolicy: String, Codable, CaseIterable, Sendable {
    case ask
    case shutDown
    case keepRunning
}

/// What quitting does.
public struct TrailQuitSettings: Codable, Equatable, Sendable {
    /// True: Quit in Trail Desktop (⌘Q) closes only the Desktop; Trail stays in the menu bar and
    /// the CLI and the MCP keep working. False: it quits Trail completely.
    public var keepInMenuBar: Bool
    public var devicesOnQuit: TrailQuitDevicesPolicy

    public init(keepInMenuBar: Bool, devicesOnQuit: TrailQuitDevicesPolicy) {
        self.keepInMenuBar = keepInMenuBar
        self.devicesOnQuit = devicesOnQuit
    }

    /// The daemon's defaults, also what a client assumes before its first reading.
    public static let `default` = TrailQuitSettings(keepInMenuBar: true, devicesOnQuit: .ask)
}

extension TrailClient {
    public func quitSettings() async throws -> TrailQuitSettings {
        try await withEnsuredHostWire {
            try await $0.quitSettings()
        }
    }

    /// Changes the fields given (nil leaves a field as it is) and returns the settings after it.
    @discardableResult
    public func changeQuitSettings(
        keepInMenuBar: Bool? = nil,
        devicesOnQuit: TrailQuitDevicesPolicy? = nil
    ) async throws -> TrailQuitSettings {
        try await withEnsuredHostWire {
            try await $0.changeQuitSettings(keepInMenuBar: keepInMenuBar, devicesOnQuit: devicesOnQuit)
        }
    }
}

extension TrailObservationTopic where Value == TrailQuitSettings {
    /// What quitting does: the snapshot on subscribe and every change, from any surface.
    public static var quitSettings: TrailObservationTopic<TrailQuitSettings> {
        TrailObservationTopic(name: "quitSettings", wire: Components.Schemas.QuitSettingsResponse.self) {
            QuitSettingsWireMapper.settings($0)
        }
    }
}

enum QuitSettingsWireMapper {
    static func settings(_ source: Components.Schemas.QuitSettingsResponse) -> TrailQuitSettings {
        TrailQuitSettings(keepInMenuBar: source.keepInMenuBar, devicesOnQuit: policy(source.devicesOnQuit))
    }

    static func policy(_ source: Components.Schemas.QuitDevicesPolicy) -> TrailQuitDevicesPolicy {
        switch source {
        case .ask: .ask
        case .shutDown: .shutDown
        case .keepRunning: .keepRunning
        }
    }

    static func policy(_ source: TrailQuitDevicesPolicy) -> Components.Schemas.QuitDevicesPolicy {
        switch source {
        case .ask: .ask
        case .shutDown: .shutDown
        case .keepRunning: .keepRunning
        }
    }
}
