import Foundation

/// What a client says about the command link: the link's facts (`TrailCommandLinkStatus`, the
/// `commandLink` topic) plus the `PATH` facts of this process. The same fields as
/// `trail cli status --json` `data`, apart from the CLI's inventory of installations.
public struct TrailCommandLinkReport: Codable, Hashable, Sendable {
    public let location: String?
    public let state: TrailCommandLinkStatus.State
    public let target: String?
    public let targetExists: Bool?
    public let targetVersion: String?
    public let directoryOnPath: Bool
    public let pathHint: String?
    public let firstOnPath: String?
    public let channel: TrailInstallationChannel
    public let message: String?

    public init(link: TrailCommandLink, message: String? = nil) {
        let status = TrailCommandLinkStatus(link: link, message: message)
        location = status.location
        state = status.state
        target = status.target
        targetExists = status.targetExists
        targetVersion = status.targetVersion
        channel = status.channel
        self.message = status.message
        directoryOnPath = link.directoryIsOnPath
        pathHint = !directoryOnPath && !link.commandAlreadyProvided && status.channel != .homebrew
            && (status.state == .absent || status.state == .pointsHere) ? link.pathHint : nil
        firstOnPath = link.firstOnPath?.path
    }
}

/// A change of the command link a user (or an agent for them) asks for.
public enum TrailCommandLinkAction: String, Sendable, CaseIterable {
    /// Links this installation; refuses a live link to another Trail.
    case install
    /// Links this installation even over a live link to another Trail.
    case replace
    /// Removes a link that points here or is broken.
    case remove
}

extension TrailCommandLink {
    /// Runs `action` and reports the link afterwards. A Homebrew installation is refused: brew
    /// links `trail` itself.
    public func perform(_ action: TrailCommandLinkAction) throws -> TrailCommandLinkReport {
        switch action {
        case .install, .replace:
            if TrailInstallationChannel.detect(executable: executable) == .homebrew {
                throw Error.managedByHomebrew
            }
            try install(replacingAnotherTrail: action == .replace)
            return TrailCommandLinkReport(link: self, message: "Linked.")
        case .remove:
            try remove()
            return TrailCommandLinkReport(link: self, message: "Removed.")
        }
    }
}
