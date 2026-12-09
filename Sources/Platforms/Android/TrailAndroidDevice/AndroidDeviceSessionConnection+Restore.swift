import Foundation
import TrailAndroidShared
import TrailRuntime

/// Restore on a physical Android phone: the Runtime calls `restore(_:)` for each ledger entry at the end
/// of the Session, at the next acquisition after a lost connection, and when the daemon stops. The
/// entry says what changed: the simulated location, the clipboard text, or one accessibility setting.
/// Not admitted: it must run while the Session closes.
extension AndroidDeviceSessionConnection: DeviceRestoring {
    func restore(_ entry: DeviceRestoreEntry) async throws {
        if entry.key == .locationSimulation {
            try await restoreMockLocation(entry)
        } else if entry.key == .clipboardText {
            try await restoreClipboard(entry)
        } else if entry.key.androidAccessibilitySetting != nil {
            try await restoreAccessibilitySetting(entry)
        } else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android device cannot restore that change.",
                details: [.init(key: "restoreKey", value: entry.key.rawValue)]
            )
        }
    }

    private func restoreClipboard(_ entry: DeviceRestoreEntry) async throws {
        let original = try JSONDecoder().decode(AndroidClipboardRestore.self, from: entry.original)
        guard let clipboard = try runner(for: "clipboard") as? any AndroidRunnerClipboardToolsConnection else {
            throw runnerToolCapabilityUnavailable("clipboard")
        }
        let written = try await clipboard.writeClipboard(original.text)
        guard written == original.text.utf8.count else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The Android Runner confirmed a different clipboard byte count while restoring.",
                retryable: true
            )
        }
    }

    /// Runs the saved operations as one shell line and waits for its marker: the shell runner reports
    /// the output, not the exit status, so the marker is printed only when every operation succeeded.
    private func restoreAccessibilitySetting(_ entry: DeviceRestoreEntry) async throws {
        let original = try JSONDecoder().decode(AndroidAccessibilityRestore.self, from: entry.original)
        guard !original.operations.isEmpty else { return }
        let marker = "trail-accessibility-restored"
        let output = try await shellRunner.run(
            adbSerial: serial,
            command: "\(original.command) && echo \(marker)",
            timeoutNanoseconds: operationTimeoutNanoseconds
        )
        guard output.contains(marker) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android did not restore the accessibility setting.",
                retryable: true,
                details: [.init(key: "setting", value: original.setting)]
            )
        }
    }
}
