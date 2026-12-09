import Foundation
import TrailClient

/// What the main window's detail says when no device exists (onboarding D9). Setup progress lives in the
/// sidebar footer; this is only the plain statement in the canvas.
enum MainWindowEmptyState: Equatable {
    /// A platform setup job is running: the first device opens here as soon as it is ready.
    case preparing
    /// Nothing is running: say how to get a device.
    case noDevices

    init(hasLiveSetupJob: Bool) {
        self = hasLiveSetupJob ? .preparing : .noDevices
    }

    /// The readiness gate's "configure a platform" guidance gives way to the empty state when the
    /// sidebar footer already shows what to do (D9). A newer Trail or an unready runtime keeps the gate.
    static func gateYields(
        requiresConfiguration: Bool,
        isBlockedByNewerTrail: Bool,
        hasSetupFooterRow: Bool
    ) -> Bool {
        requiresConfiguration && !isBlockedByNewerTrail && hasSetupFooterRow
    }
}

extension PlatformSetupController {
    /// Platforms whose setup shows as a row in the sidebar footer: the daemon says they need action, or
    /// they have a job or a failure. Ready platforms list their devices instead.
    func footerRowPlatforms(among candidates: [DevicePlatform]) -> [DevicePlatform] {
        candidates.filter { platform in
            guard let entry = entry(for: platform), Self.needsSetupRow(entry) else { return false }
            return PlatformSetupRowContent.make(entry: entry, progress: progress(for: platform)) != nil
        }
    }

    static func needsSetupRow(_ entry: TrailPlatformSetupEntry) -> Bool {
        if let job = entry.job, job.outcome == nil { return true }
        // Ready lists its devices; a first check is not worth a row that flashes at launch.
        return entry.status != .ready && entry.status != .checking
    }
}
