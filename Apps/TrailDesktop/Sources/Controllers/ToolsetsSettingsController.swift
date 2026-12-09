import Foundation
import Observation
import TrailClient
import TrailLogging

/// Settings › Agents › Toolsets. `applied` is what the daemon has (from the `toolsets` topic, so a
/// change from the CLI, the MCP or another Desktop arrives by itself); `draft` is what the switches
/// show. Nothing reaches the agents until Apply, which sends the whole draft in one change, so a
/// round of toggles costs the agent one tool-list reload.
@MainActor
@Observable
final class ToolsetsSettingsController {
    enum Phase: Equatable {
        case idle
        case applying
        case applied
        case failed
    }

    private(set) var applied: Set<TrailToolset> = TrailToolsetSettings.default.enabled
    private(set) var draft: Set<TrailToolset> = TrailToolsetSettings.default.enabled
    private(set) var phase: Phase = .idle
    /// True once the first `toolsets` snapshot is adopted. Before that `applied`/`draft` are only the
    /// local default, and sending them would overwrite the daemon's real set.
    private(set) var hasLoaded = false

    private let service: (any DesktopToolsetsServicing)?
    private var follow: Task<Void, Never>?
    private var appliedReset: Task<Void, Never>?
    private let appliedDisplay: Duration
    private static let log = TrailLogger(.desktop, "toolsets")

    init(service: (any DesktopToolsetsServicing)? = nil, appliedDisplay: Duration = .seconds(2)) {
        self.service = service
        self.appliedDisplay = appliedDisplay
    }

    var hasPending: Bool { draft != applied }

    func isPending(_ toolset: TrailToolset) -> Bool {
        draft.contains(toolset) != applied.contains(toolset)
    }

    // MARK: - Reading

    /// Follows the daemon's `toolsets` topic for the app's life. The client reconnects by itself;
    /// a follow that ended is reopened by the next call.
    func startFollowing() {
        guard follow == nil, let service else { return }
        follow = Task { [weak self] in
            do {
                for try await observed in await service.observeToolsets() {
                    guard case let .value(settings) = observed else { continue }
                    guard let self else { return }
                    self.adopt(settings.enabled)
                }
            } catch is CancellationError {
                Self.log.debug("Toolsets follow cancelled")
            } catch {
                Self.log.debug("Toolsets follow ended cause=\(error: error)")
            }
            self?.follow = nil
        }
    }

    /// A reading of the daemon's set. Without an edit the draft follows it; with one the draft stays
    /// and the pending dots recompute against the new applied set.
    private func adopt(_ enabled: Set<TrailToolset>) {
        if !hasPending { draft = enabled }
        applied = enabled
        hasLoaded = true
    }

    // MARK: - Editing

    func set(_ toolset: TrailToolset, enabled: Bool) {
        // Basic is fixed; applying is a single change, so no edit while it is in flight.
        guard hasLoaded, toolset != .basic, phase != .applying else { return }
        if enabled { draft.insert(toolset) } else { draft.remove(toolset) }
    }

    func discard() {
        guard phase != .applying else { return }
        draft = applied
        phase = .idle
    }

    func apply() {
        guard hasLoaded, let service, phase != .applying, hasPending || phase == .failed else { return }
        appliedReset?.cancel()
        phase = .applying
        let sent = draft
        Task { [weak self] in
            do {
                let updated = try await service.changeToolsets(sent)
                guard let self else { return }
                // The topic may already have said it; this is the answer to our own change.
                applied = updated.enabled
                if draft == sent { draft = updated.enabled }
                phase = .applied
                scheduleAppliedReset()
            } catch is CancellationError {
                Self.log.debug("Toolsets change cancelled")
                self?.phase = .idle
            } catch {
                // The draft stays: Try Again resends it.
                Self.log.debug("Toolsets change failed cause=\(error: error)")
                self?.phase = .failed
            }
        }
    }

    private func scheduleAppliedReset() {
        appliedReset = Task { [weak self, appliedDisplay] in
            do {
                try await Task.sleep(for: appliedDisplay)
            } catch {
                // Only a newer apply cancels this wait; it owns the phase from there.
                return
            }
            guard let self, self.phase == .applied else { return }
            self.phase = .idle
        }
    }
}
