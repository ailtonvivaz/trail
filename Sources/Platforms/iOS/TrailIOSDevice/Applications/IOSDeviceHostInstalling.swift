import Foundation
import TrailRuntime

/// Installs an app on a physical iPhone or iPad from the Mac, through the host's own tooling (CoreDevice, by way of
/// Xcode's `devicectl`), instead of through the device services Trail opens itself.
///
/// The seam exists because the command runner lives in a module this one does not depend on: the daemon, which
/// composes both, injects the implementation.
public protocol IOSDeviceHostInstalling: Sendable {
    /// Installs the `.app` folder or `.ipa` file at `artifactURL` on the device `deviceUDID`.
    ///
    /// - Returns: `.unavailable` when the host tooling is not there; nothing ran and nothing reached the device.
    /// - Throws: `IOSDeviceHostInstallInterruption` when the command had started and was stopped by its time limit
    ///   or by cancellation (the device may have received the app). Any other error means the command did not start
    ///   or could not be told apart, and is told to the person as an unexpected failure.
    func install(at artifactURL: URL, deviceUDID: String) async throws -> IOSDeviceHostInstallResult
}

public enum IOSDeviceHostInstallResult: Sendable, Hashable {
    case installed
    /// The host tooling is not installed (no Xcode). Nothing ran.
    case unavailable
    /// The command ran and reported a failure.
    case failed(IOSDeviceHostInstallFailure)
}

/// What a failed host install left behind, raw: `IOSDeviceHostInstallFailureMapper` reads it.
public struct IOSDeviceHostInstallFailure: Sendable, Hashable {
    /// How the command ended, as text for the log (`exited 1`).
    public let termination: String
    /// The command's `--json-output` file, when it wrote one.
    public let outputJSON: Data?
    public let standardError: String

    public init(termination: String, outputJSON: Data?, standardError: String) {
        self.termination = termination
        self.outputJSON = outputJSON
        self.standardError = standardError
    }
}

/// A host install that started and did not end by itself: the outcome on the device is unknown.
public enum IOSDeviceHostInstallInterruption: Error, Sendable, Hashable {
    case timedOut
    case cancelled
}
