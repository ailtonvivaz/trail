import Foundation

/// What the command link looks like on disk, as the `commandLink` observation topic carries it and
/// `trail cli status` reports it (same field names and `state` values).
///
/// Only facts about the link live here. `directoryOnPath`, `pathHint` and `firstOnPath` depend on
/// the `PATH` of whoever asks (a terminal is not the Desktop is not the daemon), so each client
/// reads them from its own `TrailCommandLink`, never from a shared payload.
///
/// `state` is `points_here` when the link points to the installation of whoever evaluated it. The
/// daemon evaluates it against its own installation: a daemon and the clients that talk to it are
/// the same build (a client of another build replaces the daemon), so "here" means the same
/// `trail` command for all of them.
public struct TrailCommandLinkStatus: Codable, Hashable, Sendable {
    /// Where the link points, as the wire spells it.
    public enum State: String, Codable, CaseIterable, Sendable {
        case absent
        case pointsHere = "points_here"
        case pointsToAnotherTrail = "points_to_another_trail"
        case notTrails = "not_trails"
    }

    public let location: String?
    public let state: State
    public let target: String?
    public let targetExists: Bool?
    public let targetVersion: String?
    public let channel: TrailInstallationChannel
    /// Why the link is left alone, when something that is not Trail's sits where it would go.
    public let message: String?

    public init(
        location: String?,
        state: State,
        target: String?,
        targetExists: Bool?,
        targetVersion: String?,
        channel: TrailInstallationChannel,
        message: String?
    ) {
        self.location = location
        self.state = state
        self.target = target
        self.targetExists = targetExists
        self.targetVersion = targetVersion
        self.channel = channel
        self.message = message
    }

    public init(link: TrailCommandLink, message: String? = nil) {
        let state = link.state()
        location = link.location?.path
        switch state {
        case .absent: self.state = .absent
        case .pointsHere: self.state = .pointsHere
        case .pointsToAnotherTrail: self.state = .pointsToAnotherTrail
        case .notTrails: self.state = .notTrails
        }
        switch state {
        case .pointsHere:
            target = link.executable?.path
            targetExists = true
        case .pointsToAnotherTrail(let other, let exists):
            target = other
            targetExists = exists
        case .absent, .notTrails:
            target = nil
            targetExists = nil
        }
        targetVersion = switch state {
        case .pointsHere: link.executable.flatMap { TrailCommandLink.version(ofTarget: $0) }
        case .pointsToAnotherTrail(let other, true): TrailCommandLink.version(ofTarget: URL(fileURLWithPath: other))
        default: nil
        }
        channel = TrailInstallationChannel.detect(executable: link.executable)
        self.message = message ?? { if case .notTrails(let what) = state { return "Not Trail's: \(what)." } else { return nil } }()
    }
}
