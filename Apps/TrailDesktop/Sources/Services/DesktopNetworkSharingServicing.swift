import Foundation
import TrailClient

/// This Mac's network for physical devices (topic `networkSharing`): the same state and changes as
/// `trail network-sharing`.
protocol DesktopNetworkSharingServicing: Sendable {
    func observeNetworkSharing() async -> AsyncThrowingStream<DesktopObserved<TrailNetworkSharingStatus>, any Error>
    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus
    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation
    func endNetworkSharingInvitations() async throws
}

extension TrailDesktopService: DesktopNetworkSharingServicing {
    func observeNetworkSharing() async -> AsyncThrowingStream<DesktopObserved<TrailNetworkSharingStatus>, any Error> {
        Self.desktopObservation(client.observe(.networkSharing), topic: "networkSharing") { $0 }
    }

    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus {
        try await client.changeNetworkSharing(change)
    }

    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation {
        try await client.startNetworkSharingInvitation()
    }

    func endNetworkSharingInvitations() async throws {
        try await client.endNetworkSharingInvitations()
    }
}
