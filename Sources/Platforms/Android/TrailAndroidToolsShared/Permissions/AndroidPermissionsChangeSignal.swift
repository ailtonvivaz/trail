import Foundation
import TrailLogging
import TrailRuntime
import TrailTools

package extension AndroidToolsBacking {
    /// One read is one `adb shell dumpsys package`. The Runner's permission listener signals
    /// every grant and revoke (a `pm grant` from a shell included), so this is only a net.
    var permissionsSafetyInterval: Duration { .seconds(30) }

    /// Android has no host file to watch: a person changes a permission in the app's own dialog
    /// (a system surface over the app) or in Settings, and both move the foreground. The signal is
    /// the Session's application context changing what is in front, borrowed from the Session's
    /// own observer (no second observer, no device round trip per signal). The caller keeps the
    /// lease behind `context` while it consumes the stream; the stream ends with the Session.
    func permissionChanges(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AsyncStream<Void> {
        try PermissionContract.validate(bundleID: bundleID)
        try validate(context)
        let snapshots = try await context.access.observeApplicationContext()
        let deviceID = context.deviceID
        // Every grant and revoke, from the Runner's PackageManager listener; optional (a Runner
        // that cannot listen leaves the foreground signal and the safety interval).
        let granted: AsyncStream<Void>?
        do {
            granted = try await context.access.observeRuntimePermissionChanges()
        } catch {
            AndroidEnvironmentToolsLog.native.debug(
                "Runtime permission listener unavailable; foreground signal and safety interval only.",
                ["deviceId": .id(deviceID.rawValue), "error.type": .type(of: error)],
            )
            granted = nil
        }
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let listener = Task {
            guard let granted else { return }
            for await _ in granted { continuation.yield() }
        }
        let relay = Task {
            var previous: AndroidForeground?
            for await snapshot in snapshots {
                let foreground = AndroidForeground(
                    surface: snapshot.surface,
                    visibleApplicationIDs: snapshot.visibleApplicationIDs,
                )
                if let previous, previous != foreground {
                    continuation.yield()
                }
                previous = foreground
            }
            if !Task.isCancelled {
                AndroidEnvironmentToolsLog.native.debug(
                    "Application context stream ended; permission change signal stops.",
                    [
                        "deviceId": .id(deviceID.rawValue),
                        "bundleId": .hash(bundleID),
                    ],
                )
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            relay.cancel()
            listener.cancel()
        }
        return changes
    }
}

/// What is in front of the device, as far as a permission change goes.
private struct AndroidForeground: Hashable {
    let surface: ApplicationSurface
    let visibleApplicationIDs: [String]
}
