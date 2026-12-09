import Foundation
#if canImport(Network)
    import Network
#endif
import TrailRuntime

/// The `_adb-tls-connect._tcp` instances Wireless debugging phones announce, as the Trail daemon
/// itself sees them. The adb server has its own mDNS; when the two disagree, the adb server is the
/// one that lacks macOS Local Network access (see `AndroidWirelessPairing`).
public protocol AndroidWirelessServiceBrowsing: Sendable {
    /// The full set of announced instance names (`adb-<serial>-<suffix>`), yielded when the browse
    /// starts and after every change. The stream ends when the browse fails or is cancelled.
    func announcements() -> AsyncStream<Set<String>>
}

#if canImport(Network)
/// `NWBrowser` over `_adb-tls-connect._tcp`. The daemon inherits the app's Local Network
/// permission, so this sees the phone even when the adb server (another responsible process) does not.
public struct NetworkFrameworkADBServiceBrowser: AndroidWirelessServiceBrowsing {
    public static let serviceType = "_adb-tls-connect._tcp"
    private static let logger = TrailLogger(.android, "device.wireless.browse")

    public init() {}

    public func announcements() -> AsyncStream<Set<String>> {
        let (stream, continuation) = AsyncStream<Set<String>>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: .tcp)
        let box = BrowserBox(browser)
        browser.browseResultsChangedHandler = { results, _ in
            var names: Set<String> = []
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint { names.insert(name) }
            }
            continuation.yield(names)
        }
        browser.stateUpdateHandler = { state in
            switch state {
            case let .failed(error):
                Self.logger.debug("adb service browse failed", ["error": .private(String(describing: error))])
                continuation.finish()
            case let .waiting(error):
                // Typically the Local Network permission is not granted to the daemon either.
                Self.logger.debug("adb service browse waiting", ["error": .private(String(describing: error))])
            case .cancelled:
                continuation.finish()
            default:
                break
            }
        }
        continuation.onTermination = { @Sendable _ in box.cancel() }
        // An empty set first: "browsing, nothing announced". Before `start`: the results handler runs on the
        // browse queue and its real announcement must not be overwritten by this one (the stream keeps the newest).
        continuation.yield([])
        browser.start(queue: DispatchQueue(label: "trail.android.adb-service-browse"))
        return stream
    }

    private final class BrowserBox: @unchecked Sendable {
        private let browser: NWBrowser
        init(_ browser: NWBrowser) { self.browser = browser }
        func cancel() { browser.cancel() }
    }
}
#endif

/// The browser this host has: `NWBrowser` on Apple platforms, none elsewhere.
public func defaultADBServiceBrowser() -> any AndroidWirelessServiceBrowsing {
    #if canImport(Network)
        NetworkFrameworkADBServiceBrowser()
    #else
        AndroidNoWirelessServiceBrowser()
    #endif
}

/// No browse at all: announcements never arrive, so no Local Network evidence comes from a
/// mismatch. For tests and hosts that must not touch Bonjour.
public struct AndroidNoWirelessServiceBrowser: AndroidWirelessServiceBrowsing {
    public init() {}

    public func announcements() -> AsyncStream<Set<String>> {
        AsyncStream { $0.finish() }
    }
}
