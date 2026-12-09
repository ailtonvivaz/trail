import Foundation
import TrailLogging
import TrailRuntime

/// The errors of the mirror's media path, with a stable `reason`. Only a lost connection is
/// `deviceNotReady` (the Runtime retires the Session for it); a busy, refused or failed mirror is a
/// retryable `capabilityUnavailable` that leaves the Session alive (seen: a busy media server
/// retired the Session and the Desktop reconnected every 3 s).
enum IOSDeviceMirrorError {
    /// The mirror cannot start now but the device and its Session are fine: retry later.
    static func refused(_ deviceID: DeviceID, message: String, reason: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: message,
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: reason),
            ]
        ).generationIntact()
    }

    static func notReady(_ deviceID: DeviceID, message: String, reason: String) -> TrailError {
        TrailError(
            code: .deviceNotReady,
            message: message,
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: reason),
            ]
        )
    }

    /// A capability the device does not give (`capabilityUnavailable`), with a stable `reason`.
    static func unavailable(_ deviceID: DeviceID, message: String, reason: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: message,
            retryable: false,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: reason),
            ]
        )
    }

    /// Another client (Device Hub, Xcode, another mirror app or Trail) started its own stream after ours
    /// and the device moved the video there: this mirror pauses and does not reopen on its own, or the two
    /// would take the screen from each other in a loop. Opening it again takes the screen back.
    static func taken(_ deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "Another app is showing this device's screen. Open the mirror again to take it back.",
            retryable: false,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "reason", value: PhysicalDeviceDiagnostic.mediaSessionTaken.rawValue),
            ]
        )
    }

    /// The connection to the device was lost: the tunnel closed or the display service is gone.
    static func disconnected(_ deviceID: DeviceID, message: String) -> TrailError {
        notReady(deviceID, message: message, reason: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
    }

    static func status(_ failure: IOSDeviceMediaFailure, deviceID: DeviceID) -> TrailError {
        IOSDeviceFailureContainment.mediaError(failure, call: .status, deviceID: deviceID)
    }

    static func open(_ failure: IOSDeviceMediaFailure, deviceID: DeviceID) -> TrailError {
        IOSDeviceFailureContainment.mediaError(failure, call: .open, deviceID: deviceID)
    }
}

/// Admission, in Swift and testable with fakes: before the mirror opens its stream, read the media server's
/// status (read only). Streams of OUR client sessions left by an earlier daemon (the orphan marker) are
/// stopped by name. Any other stream (another client's, or one whose owner is unknown) is never stopped:
/// the mirror opens its own anyway and the device moves the video to the newest session, as Device Hub,
/// Xcode and DeviceControl do (refusing left the mirror reconnecting forever). The
/// other client sees its stream go silent; when one takes the screen back, the hub pauses
/// (`IOSDeviceMirrorError.taken`).
struct IOSDeviceMirrorAdmission: Sendable {
    private static let logger = TrailLogger(.ios, "device-mirror-admission")

    let generation: any IOSDeviceGeneration
    let marker: IOSDeviceMediaMarker
    let deviceID: DeviceID

    /// Returns how many streams of other clients the device runs (they are left alone).
    @discardableResult
    func admit() async throws -> Int {
        let status: IOSDeviceMediaStatus
        do {
            status = try await generation.mediaStatus()
        } catch let failure as IOSDeviceMediaFailure {
            Self.logger.debug(
                "device media status could not be read",
                ["device": .id(deviceID.rawValue), "failure": .private(failure)]
            )
            throw IOSDeviceMirrorError.status(failure, deviceID: deviceID)
        } catch {
            Self.logger.debug(
                "device media status failed unexpectedly",
                ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
            )
            throw IOSDeviceMirrorError.status(.other("internal"), deviceID: deviceID)
        }

        let ours = marker.ids()
        var orphans: [UUID] = []
        var listed = Set<String>()
        var foreign = 0
        for stream in status.streams {
            guard let id = stream.clientSessionID else {
                foreign += 1
                continue
            }
            listed.insert(id)
            if ours.contains(id), let uuid = UUID(uuidString: id) {
                if !orphans.contains(uuid) { orphans.append(uuid) }
            } else {
                foreign += 1
            }
        }
        // A marked session the device no longer lists is gone: strike it. Only when the answer listed
        // its streams; otherwise nothing is known.
        if status.listed {
            for id in ours.subtracting(listed) {
                if let uuid = UUID(uuidString: id) { marker.remove(uuid) }
            }
        }

        for orphan in orphans {
            do {
                try await generation.stopMediaSession(clientSessionID: orphan)
                marker.remove(orphan)
            } catch let failure as IOSDeviceMediaFailure {
                Self.logger.debug(
                    "an orphaned media session of ours was not stopped",
                    ["device": .id(deviceID.rawValue), "failure": .private(failure)]
                )
                // Kept: other clients' streams run beside it, and stopping it alone was refused. It
                // dies by its device-side timeout; the new stream takes the screen meanwhile.
                if case .kept = failure { continue }
                throw IOSDeviceMirrorError.refused(
                    deviceID,
                    message: "An earlier mirror of this device is still running and could not be stopped. "
                        + "Retry in a moment.",
                    reason: "media_stop_failed"
                )
            } catch {
                Self.logger.debug(
                    "stopping an orphaned media session failed unexpectedly",
                    ["device": .id(deviceID.rawValue), "error.type": .type(of: error), "error": .error(error)]
                )
                throw IOSDeviceMirrorError.status(.other("internal"), deviceID: deviceID)
            }
        }

        if foreign > 0 || (!status.listed && status.running) {
            Self.logger.debug(
                "another client's media stream runs on the device; the mirror takes the screen",
                ["device": .id(deviceID.rawValue), "foreign": .public(foreign), "listed": .public(status.listed)]
            )
        }
        return foreign
    }
}
