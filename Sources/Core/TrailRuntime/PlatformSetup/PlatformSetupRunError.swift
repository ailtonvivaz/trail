import Foundation

/// How a provider reports that a setup step ended unsuccessfully. Cancellation is not one of
/// these: a cancelled `run` throws `CancellationError`, and the service decides the outcome.
///
/// `detail` is a short tail of the tool's own output for the debug log only (it can name paths
/// and accounts); clients only ever see the class.
public enum PlatformSetupRunError: Error, Sendable, Hashable {
    case failed(PlatformSetupFailureClass, detail: String)

    public var failureClass: PlatformSetupFailureClass {
        switch self {
        case let .failed(failureClass, _): failureClass
        }
    }

    public var detail: String {
        switch self {
        case let .failed(_, detail): detail
        }
    }
}
