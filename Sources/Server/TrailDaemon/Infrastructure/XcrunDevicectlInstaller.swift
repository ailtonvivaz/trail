import Foundation
import TrailRuntime

#if canImport(TrailIOSSimulator) && canImport(TrailIOSDevice)
import TrailIOSDevice
import TrailIOSSimulator

/// Installs an app on a physical iPhone or iPad with `xcrun devicectl device install app` (CoreDevice), for `.app`
/// folders and `.ipa` files. Without Xcode it reports `.unavailable` and runs nothing.
///
/// Time: the install limit is 300 s, the same as the device services' own. `devicectl` is told that limit with
/// `--timeout`, and the process gets a little more, so the tool's own bound ends a stuck install with its own message
/// before the hard bound abandons it. Locating the tool is bounded by `locateTimeoutSeconds`; only an answer of "not there" is `.unavailable`, a lookup
/// that times out is a retryable error and installs nothing.
struct XcrunDevicectlInstaller: IOSDeviceHostInstalling {
    static let installLimitSeconds = 300
    static let hardBoundGraceSeconds = 15
    static let locateTimeoutSeconds: Double = 8

    private let devicectl: XcrunDevicectl
    private let logger = TrailLogger(.daemon, "devicectl-install")

    init(executor: any SimulatorCommandExecuting = SubprocessCommandExecutor()) {
        devicectl = XcrunDevicectl(executor: executor)
    }

    /// The `devicectl` arguments, no shell: the device by UDID, `-q` for a quiet console, the limit, the artifact last.
    static func arguments(artifactURL: URL, deviceUDID: String) -> [String] {
        [
            "device", "install", "app", "--device", deviceUDID, "-q",
            "--timeout", String(installLimitSeconds), artifactURL.path,
        ]
    }

    func install(at artifactURL: URL, deviceUDID: String) async throws -> IOSDeviceHostInstallResult {
        do {
            guard try await devicectl.isAvailable(timeoutSeconds: Self.locateTimeoutSeconds) else {
                return .unavailable
            }
        } catch let error as TrailError where error.code == .cancelled {
            // Nothing has started yet: a plain cancellation, not an uncertain outcome.
            throw CancellationError()
        } catch let error as TrailError where error.code == .timeout {
            // A lookup that did not answer says nothing about Xcode, and nothing reached the device: no install is
            // attempted, on either route.
            logger.debug("locating devicectl timed out; the install was not attempted")
            throw TrailError(
                code: .timeout,
                message: "The host's install tool did not answer in time, so nothing was installed. The Mac may be "
                    + "busy; retry.",
                retryable: true,
                details: [.init(key: "operation", value: "locate_devicectl")]
            ).generationIntact()
        }

        do {
            let run = try await devicectl.run(
                Self.arguments(artifactURL: artifactURL, deviceUDID: deviceUDID),
                timeoutSeconds: Double(Self.installLimitSeconds + Self.hardBoundGraceSeconds)
            )
            if run.termination.succeeded { return .installed }
            return .failed(IOSDeviceHostInstallFailure(
                termination: String(describing: run.termination),
                outputJSON: run.json,
                standardError: run.standardError
            ))
        } catch is CancellationError {
            throw IOSDeviceHostInstallInterruption.cancelled
        } catch let error as TrailError where error.code == .cancelled {
            throw IOSDeviceHostInstallInterruption.cancelled
        } catch let error as TrailError where error.code == .timeout {
            throw IOSDeviceHostInstallInterruption.timedOut
        }
    }
}
#endif
