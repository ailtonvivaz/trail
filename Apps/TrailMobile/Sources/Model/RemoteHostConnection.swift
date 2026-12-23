import Foundation
import Observation
import TrailClient
import TrailLogging

/// One paired Mac's connection as this app's devices use it: the client of that Mac's daemon and
/// its mirrors' link. The link belongs to the connection, not to the app: two Macs never share it (canvas-plan §5.8).
///
/// A Mac paired again under a new identity gets a new connection (the catalog replaces its
/// client), and the workspaces of its devices are rebuilt over it (`RemoteStore`).
@MainActor
@Observable
final class RemoteHostConnection {
    let id: String
    /// The Mac as the catalog described it when this connection was made; nil with sample data.
    @ObservationIgnored let host: TrailHost?
    /// The client of the Mac's daemon; nil with sample data (no Mac).
    @ObservationIgnored let client: TrailClient?
    /// Where the mirrors' link to this Mac stands. Live it is the stream's own state; the sample
    /// scenarios set it to show the link's notices.
    var link: MirrorLink = .live
    /// The Mac's "turn on Wi-Fi when plugged" setting as its daemon last said it (nil until it does,
    /// and with sample data); followed by `followPhysicalPreferences()`.
    private(set) var turnsOnWirelessWhenPlugged: Bool?

    @ObservationIgnored private var preferencesTask: Task<Void, Never>?
    private static let log = TrailLogger(.app, "host-connection")

    init(id: String, host: TrailHost?, client: TrailClient?) {
        self.id = id
        self.host = host
        self.client = client
    }

    /// The same Mac behind the same client: the catalog hands a new client only together with a
    /// new description of the Mac (`HostedCatalogEntry.client`).
    func isCurrent(for entry: HostedCatalogEntry) -> Bool {
        host == entry.host && (client == nil) == (entry.client == nil)
    }

    /// Follows the daemon's physical-device settings (push): the current value, then every change.
    /// Idempotent; a stream that ended (the Mac went away) is subscribed again by the next call.
    func followPhysicalPreferences() {
        guard preferencesTask == nil, let client else { return }
        preferencesTask = Task { [weak self] in
            do {
                for try await preferences in client.observePhysicalDevicePreferences() {
                    guard let self, !Task.isCancelled else { return }
                    turnsOnWirelessWhenPlugged = preferences.turnOnWirelessWhenPlugged
                }
            } catch is CancellationError {
                Self.log.debug("Physical device preferences observation cancelled")
            } catch {
                Self.log.debug("Physical device preferences observation ended code=\(error: error)")
            }
            // Ended for good: a later call subscribes again.
            self?.preferencesTask = nil
        }
    }

    /// The connection is replaced or dropped: what it follows stops.
    func stop() {
        preferencesTask?.cancel()
        preferencesTask = nil
    }
}
