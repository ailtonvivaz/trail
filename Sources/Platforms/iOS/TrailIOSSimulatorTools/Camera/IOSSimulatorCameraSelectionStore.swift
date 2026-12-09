import Foundation
import TrailIOSSimulator
import TrailRuntime
import TrailTools

/// The Camera source a person chose for one iOS Simulator device, kept on disk so it outlives the
/// daemon: the choice is the person's intent, and the host producer it drives is regenerable from
/// it. Only the intent is stored; whether the app is attached is always re-derived from the hook
/// handshake and the live process (never persisted).
///
/// Sits next to the device's other hook state (`hooks/ios/<udid>/`), the same place `camera.json`
/// and the handshake live, and follows the Android selection store: one versioned envelope per
/// device, atomic writes, an unreadable or foreign-version record is reported, not guessed at.
struct IOSSimulatorCameraSelectionStore: Sendable {
    private struct Envelope: Codable {
        let version: Int
        let deviceID: String
        let selection: CameraSourceSelection
    }

    private static let version = 1
    private let configuration: IOSSimulatorConfiguration

    init(configuration: IOSSimulatorConfiguration) {
        self.configuration = configuration
    }

    /// Nil when nothing was saved. Throws when a record exists but cannot be used.
    func load(for deviceID: DeviceID) throws -> CameraSourceSelection? {
        let target = url(for: deviceID)
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: target))
        } catch {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iOS Camera selection record could not be read.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard envelope.version == Self.version, envelope.deviceID == deviceID.rawValue else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The iOS Camera selection record is from another Trail version.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return envelope.selection
    }

    func save(_ selection: CameraSourceSelection, for deviceID: DeviceID) throws {
        let target = url(for: deviceID)
        do {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(
                Envelope(version: Self.version, deviceID: deviceID.rawValue, selection: selection)
            ).write(to: target, options: .atomic)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Camera selection could not be saved.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
    }

    func remove(for deviceID: DeviceID) throws {
        let target = url(for: deviceID)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        do {
            try FileManager.default.removeItem(at: target)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Camera selection could not be removed.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
    }

    private func url(for deviceID: DeviceID) -> URL {
        IOSSimulatorHooksPaths(
            configuration: configuration,
            nativeIdentifier: deviceID.nativeIdentifier
        ).directory.appendingPathComponent("camera-selection.json")
    }
}
