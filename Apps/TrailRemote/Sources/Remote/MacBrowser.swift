import Foundation
import Network
import OSLog

/// The Macs announcing Trail's remote access on this network (`_trail._tcp`, the daemon's
/// `RemoteBonjourAdvertiser`). Paired or not: a paired Mac seen here is on the network even when
/// its connection fails, which tells "the Mac is away" from "Trail on the Mac does not answer".
/// The TXT record's `id` is the daemon ID, the same as `RemoteHost.id`.
@MainActor
final class MacBrowser {
    private var browser: NWBrowser?
    private var generation: UUID?
    private let onChange: @MainActor ([RemoteMac]) -> Void
    private let onDenied: @MainActor (Bool) -> Void
    private nonisolated static let log = Logger(subsystem: "app.vivaz.trail.remote", category: "bonjour")

    /// `onDenied(true)` when iOS refuses the browse because Local Network is off for the app (the
    /// only way to learn it: there is no API to read that permission); `false` once browsing works.
    init(onChange: @escaping @MainActor ([RemoteMac]) -> Void, onDenied: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
        self.onDenied = onDenied
    }

    func start() {
        guard browser == nil else { return }
        let generation = UUID()
        self.generation = generation
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_trail._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let macs = Self.macs(in: results)
            Task { @MainActor in
                guard let self, self.generation == generation else { return }
                self.onChange(macs)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case let .failed(error), let .waiting(error):
                Self.log.debug("Bonjour browsing paused: \(String(describing: error), privacy: .public)")
                let denied = Self.isPolicyDenied(error)
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.onChange([])
                    self.onDenied(denied)
                }
            case .ready:
                Task { @MainActor in
                    guard let self, self.generation == generation, let browser = self.browser else { return }
                    self.onDenied(false)
                    self.onChange(Self.macs(in: browser.browseResults))
                }
            default:
                break
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    /// Browses again from scratch: after the person comes back from Settings, the old browser stays
    /// refused even when Local Network was turned on.
    func restart() {
        stop()
        start()
    }

    /// `kDNSServiceErr_PolicyDenied`: Local Network is off for this app.
    private nonisolated static func isPolicyDenied(_ error: NWError) -> Bool {
        if case let .dns(code) = error { return code == -65570 }
        return false
    }

    func stop() {
        generation = nil
        browser?.cancel()
        browser = nil
        onChange([])
    }

    private nonisolated static func macs(in results: Set<NWBrowser.Result>) -> [RemoteMac] {
        results.compactMap { result -> RemoteMac? in
            guard case let .service(name, _, _, _) = result.endpoint else { return nil }
            var id = name
            var fingerprint: String?
            var nearbyAvailable = false
            if case let .bonjour(record) = result.metadata {
                if let daemonID = record["id"], !daemonID.isEmpty {
                    id = daemonID
                    fingerprint = record["fp"]
                }
                // A daemon without `np` predates nearby pairing.
                nearbyAvailable = record["np"] == "1"
            }
            return RemoteMac(
                id: id, name: name, fingerprintPrefix: fingerprint,
                endpoint: result.endpoint, nearbyAvailable: nearbyAvailable
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
