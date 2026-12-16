import Foundation
import Observation
import TrailClient
import TrailLogging

/// Settings › Network and its menu bar item. The state comes from the daemon's `networkSharing` topic, so a
/// change from the CLI or the MCP, or a device that starts using this Mac, arrives by itself.
@MainActor
@Observable
final class NetworkSharingController {
    private(set) var status: TrailNetworkSharingStatus?
    /// What the switch shows while the daemon turns sharing on or off.
    private(set) var pendingEnabled: Bool?
    private(set) var invitation: TrailNetworkSharingInvitation?
    /// When the QR code on screen is replaced.
    private(set) var renewsAt: Date?
    private(set) var isInvalidDomain = false
    var presentedError: PresentationError?

    /// A new QR code this often; the one before works for half a minute more.
    static let invitationInterval: TimeInterval = 60

    private let service: any DesktopNetworkSharingServicing
    private var follow: Task<Void, Never>?
    private static let log = TrailLogger(.desktop, "network-sharing")

    init(service: any DesktopNetworkSharingServicing) {
        self.service = service
    }

    var isEnabled: Bool { pendingEnabled ?? status?.enabled ?? false }
    /// Turning on needs a domain.
    var canChange: Bool { pendingEnabled == nil && status.map { $0.enabled || !$0.domains.isEmpty } ?? false }

    /// Follows the topic for the app's life. The client reconnects by itself; a follow that ended is reopened
    /// by the next call.
    func startFollowing() {
        guard follow == nil else { return }
        follow = Task { [weak self, service] in
            do {
                for try await observed in await service.observeNetworkSharing() {
                    guard case let .value(status) = observed else { continue }
                    guard let self else { return }
                    self.status = status
                }
            } catch is CancellationError {
                Self.log.debug("Network sharing follow cancelled")
            } catch {
                Self.log.debug("Network sharing follow ended cause=\(error: error)")
            }
            self?.follow = nil
        }
    }

    /// False when it did not happen; `presentedError` says why.
    @discardableResult
    func setEnabled(_ enabled: Bool) async -> Bool {
        guard canChange else { return false }
        pendingEnabled = enabled
        defer { pendingEnabled = nil }
        return await change(.enabled(enabled))
    }

    /// True when the domain was added, so the field can be emptied.
    func addDomain(_ text: String) async -> Bool {
        isInvalidDomain = false
        do {
            status = try await service.changeNetworkSharing(.addDomain(text))
            return true
        } catch let error as TrailClientError where error.details.contains(where: { $0.value == "invalid_domain" }) {
            isInvalidDomain = true
        } catch {
            presentedError = PresentationError.map(error)
        }
        return false
    }

    func clearInvalidDomain() { isInvalidDomain = false }

    func removeDomain(_ domain: String) async { await change(.removeDomain(domain)) }

    func removeDevice(_ device: TrailNetworkSharingDevice) async { await change(.removeDevice(id: device.id)) }

    /// Keeps a QR code that works on screen until cancelled.
    func renewInvitations() async {
        while !Task.isCancelled {
            do {
                invitation = try await service.startNetworkSharingInvitation()
                renewsAt = Date().addingTimeInterval(Self.invitationInterval)
                try await Task.sleep(for: .seconds(Self.invitationInterval))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                invitation = nil
                presentedError = PresentationError.map(error)
                return
            }
        }
    }

    /// The sheet closed: no QR code it showed works any more.
    func endInvitations() {
        invitation = nil
        renewsAt = nil
        Task { [service] in
            do {
                try await service.endNetworkSharingInvitations()
            } catch {
                // They expire by themselves.
                Self.log.debug("Network sharing invitations could not be ended cause=\(error: error)")
            }
        }
    }

    @discardableResult
    private func change(_ change: TrailNetworkSharingChange) async -> Bool {
        do {
            status = try await service.changeNetworkSharing(change)
            return true
        } catch {
            presentedError = PresentationError.map(error)
            return false
        }
    }
}
