import Foundation
import TrailClient
import TrailInstallation
import TrailLogging

/// The `trail` command link in the user's terminal folder, for Settings › Agents › Terminal.
/// The daemon's `commandLink` topic reports changes by the CLI, MCP, another Desktop or by hand.
/// The link and `PATH` are evaluated on the Mac where the actions run.
protocol DesktopCommandLinkServicing: Sendable {
    /// The link's state: a snapshot on subscribing and every change after it.
    func observeCommandLink() async -> AsyncThrowingStream<DesktopObserved<CommandLinkState>, any Error>
    /// Suggest adding the folder only if doing so would not hide another command.
    func commandLinkPathHint() -> String?
    /// Links this Trail as the command; `replacing` takes the place of another Trail's link.
    func installCommandLink(replacingAnotherTrail replacing: Bool) async throws
    func removeCommandLink() async throws
}

extension TrailDesktopService: DesktopCommandLinkServicing {
    func observeCommandLink() async -> AsyncThrowingStream<DesktopObserved<CommandLinkState>, any Error> {
        Self.localCommandLinkUpdates(client.observe(.commandLink), link: TrailCommandLink())
    }

    nonisolated static func localCommandLinkUpdates(
        _ upstream: AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error>,
        link: TrailCommandLink
    ) -> AsyncThrowingStream<DesktopObserved<CommandLinkState>, any Error> {
        // A shared daemon may belong to a different installation. Treat its snapshot and each
        // change as invalidations, so only local paths and this app's notion of "here" reach Settings.
        desktopObservation(upstream, topic: "commandLink") { _ in CommandLinkState(link: link) }
    }

    nonisolated func commandLinkPathHint() -> String? {
        TrailCommandLinkReport(link: TrailCommandLink()).pathHint
    }

    nonisolated func installCommandLink(replacingAnotherTrail replacing: Bool) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try TrailCommandLink().install(replacingAnotherTrail: replacing)
        }.value
    }

    nonisolated func removeCommandLink() async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try TrailCommandLink().remove()
        }.value
    }
}

/// The daemon's registry (`runtime/registry-v1.json`): it changes when a daemon starts or stops.
/// A Trail that waits for a newer one to leave follows it (a file event, never a timer).
protocol DesktopDaemonRegistryWatching: Sendable {
    func daemonRegistryChanges() -> AsyncStream<Void>
}

extension TrailDesktopService: DesktopDaemonRegistryWatching {
    nonisolated func daemonRegistryChanges() -> AsyncStream<Void> {
        let dataHome = TrailDataHome.resolve(daemonExecutable: TrailDaemonExecutable.resolve(configured: nil))
        // The file, not its folder: a starting client writes its lock beside it, and that must not
        // wake a client that is waiting.
        let registry = TrailPaths(dataHome: dataHome).runtime.appendingPathComponent("registry-v1.json", isDirectory: false)
        return AsyncStream { continuation in
            let watcher = AgentConfigDirectoryWatcher(urls: [registry]) {
                continuation.yield(())
            }
            watcher.start()
            // The watcher only attaches to a file that exists: a registry already gone (the newer
            // Trail quit before the watch was armed) is a change, or the gate would wait forever.
            if !FileManager.default.fileExists(atPath: registry.path) {
                continuation.yield(())
            }
            continuation.onTermination = { _ in watcher.stop() }
        }
    }
}
