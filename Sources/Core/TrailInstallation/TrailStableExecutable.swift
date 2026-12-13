import Foundation
import TrailLogging

/// The `trail` an agent should start, and a warning when that path will not survive an update.
///
/// One place decides it, for the CLI (`trail integrations`) and for the Desktop alike.
public struct TrailStableExecutable: Equatable, Sendable {
    public let path: String
    public let warning: String?

    public init(path: String, warning: String? = nil) {
        self.path = path
        self.warning = warning
    }

    private static let logger = TrailLogger(.install, "stable-executable")

    /// The stable path of this Trail, in this order: the managed command link when it points here;
    /// the path as invoked when it is a link that resolves here (Homebrew's `bin/trail`, the same in
    /// every version); Homebrew's own `bin/trail` when it links here; the physical path. Inside a Homebrew
    /// Cellar the physical path changes with each version, so when Homebrew's link is not there the answer
    /// carries a warning that names it.
    public static func resolve(
        link: TrailCommandLink,
        invoked: URL?,
        current: URL?
    ) -> TrailStableExecutable {
        if link.state() == .pointsHere, let location = link.location {
            return TrailStableExecutable(path: location.path)
        }
        let physical = (current ?? invoked ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        if let invoked, isSymbolicLink(invoked), invoked.resolvingSymlinksInPath().path == physical.path {
            return TrailStableExecutable(path: invoked.standardizedFileURL.path)
        }
        if let stable = TrailInstallationChannel.homebrewStablePath(executable: physical) {
            // Homebrew relinks this path on every upgrade; the Cellar path under it is removed.
            let resolvesHere = URL(fileURLWithPath: stable).resolvingSymlinksInPath().path == physical.path
            if resolvesHere { return TrailStableExecutable(path: stable) }
            let warning = "\(physical.path) changes with every Homebrew version, so the agent would lose Trail "
                + "after an upgrade. Use \(stable), which Homebrew keeps, and connect again."
            return TrailStableExecutable(path: physical.path, warning: warning)
        }
        return TrailStableExecutable(path: physical.path, warning: nil)
    }

    /// The stable path of the running Trail, read again on every call (the link can appear or
    /// change at any time).
    public static func current(
        link: TrailCommandLink = TrailCommandLink(),
        invoked: URL? = TrailExecutable.invoked,
        current: URL? = TrailExecutable.current
    ) -> TrailStableExecutable {
        resolve(link: link, invoked: invoked, current: current)
    }

    /// Installs the command link (`~/.local/bin/trail`, or `TRAIL_COMMAND_LINK_DIR`) when it is
    /// missing, then answers the stable path. Never throws: a link that cannot be installed (a
    /// development build without the override, a translocated app, Homebrew, something else already
    /// there) is logged and the answer falls back to the next path in `resolve`'s order.
    @discardableResult
    public static func ensureCommandLink(
        link: TrailCommandLink = TrailCommandLink(),
        invoked: URL? = TrailExecutable.invoked,
        current: URL? = TrailExecutable.current
    ) -> TrailStableExecutable {
        if link.location != nil, link.state() == .absent,
            // Homebrew links the command itself, into a path that changes with each version.
            TrailInstallationChannel.detect(executable: link.executable) != .homebrew
        {
            do {
                try link.install()
            } catch {
                logger.debug("Command link could not be installed", [
                    "reason": .private(String(describing: error)),
                ])
            }
        }
        return resolve(link: link, invoked: invoked, current: current)
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        do {
            _ = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            return true
        } catch {
            // Not a link (or not there): the physical path answers instead.
            logger.debug("Invoked path is not a link", ["path": .private(url.path), "reason": .private("\(error)")])
            return false
        }
    }
}
