import Foundation
import TrailRuntime

/// Simulated location on a physical Android device through the shell: the shell's own
/// mock-location app op plus test providers. No Runner. Physical only: the Emulator keeps its
/// console (`emu geo fix`).
package enum AndroidMockLocation {
    package static let providers = ["gps", "network", "fused"]
    package static let appOpPackage = "com.android.shell"
    package static let appOp = "android:mock_location"
    package static let appOpMarker = "@@trail-appop"

    package static let readAppOpScript = "appops get \(appOpPackage) \(appOp)"

    /// `MOCK_LOCATION: allow; time=+1m2s ago` -> `allow`; `No operations.` -> `default`.
    package static func parseAppOpMode(_ output: String) -> String? {
        if let range = output.range(of: "MOCK_LOCATION:") {
            let mode = output[range.upperBound...]
                .drop(while: { $0 == " " || $0 == "\t" })
                .prefix(while: { $0 != ";" && !$0.isWhitespace })
            return mode.isEmpty ? nil : String(mode)
        }
        if output.contains("No operations.") { return "default" }
        return nil
    }

    package static func enableScript(latitude: Double, longitude: Double) -> String {
        var lines = ["appops set \(appOpPackage) \(appOp) allow"]
        for provider in providers {
            lines.append("cmd location providers add-test-provider \(provider); echo @@trail-rc-add-\(provider)=$?")
            lines.append("cmd location providers set-test-provider-enabled \(provider) true")
            lines.append(setLocationLine(provider, latitude: latitude, longitude: longitude))
        }
        lines.append("echo \(appOpMarker)")
        lines.append(readAppOpScript)
        return lines.joined(separator: "\n")
    }

    package static func feedScript(latitude: Double, longitude: Double) -> String {
        providers
            .map { setLocationLine($0, latitude: latitude, longitude: longitude) }
            .joined(separator: "\n")
    }

    package static func restoreScript(_ restore: AndroidMockLocationRestore) -> String {
        var lines = restore.providers.map { "cmd location providers remove-test-provider \($0)" }
        lines.append("appops set \(appOpPackage) \(appOp) \(restore.appOpMode)")
        lines.append("echo \(appOpMarker)")
        lines.append(readAppOpScript)
        return lines.joined(separator: "\n")
    }

    package static func parseEnable(_ output: String) -> AndroidMockLocationEnableResult {
        let appOpParts = output.components(separatedBy: appOpMarker)
        let appOpMode = appOpParts.count > 1 ? parseAppOpMode(appOpParts[1]) : nil
        return AndroidMockLocationEnableResult(
            addedProviders: successfulProviders(for: "add", in: appOpParts[0]),
            fedProviders: fedProviders(in: appOpParts[0]),
            appOpMode: appOpMode
        )
    }

    fileprivate static func fedProviders(in output: String) -> [String] {
        successfulProviders(for: "set", in: output)
    }

    private static func successfulProviders(for operation: String, in output: String) -> [String] {
        let lines = Set(output.split(whereSeparator: \.isNewline))
        return providers.filter { lines.contains(Substring("@@trail-rc-\(operation)-\($0)=0")) }
    }

    /// Dot decimal always, whatever the Mac's locale.
    package static func coordinate(_ value: Double) -> String {
        String(format: "%.7f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    /// Horizontal accuracy, in meters, of the simulated fix. Without it Android reports 100 m, and the
    /// Google Play Services fused provider (what Google Maps uses) then prefers any real fix that is
    /// more accurate (a Wi‑Fi/cell fix is ~25 m): the dot flickers between the two places.
    /// 1 m beats every real source, so the simulated place wins.
    package static let accuracyMeters = 1

    private static func setLocationLine(_ provider: String, latitude: Double, longitude: Double) -> String {
        "cmd location providers set-test-provider-location \(provider) "
            + "--location \(coordinate(latitude)),\(coordinate(longitude)) --accuracy \(accuracyMeters); "
            + "echo @@trail-rc-set-\(provider)=$?"
    }
}

package struct AndroidMockLocationEnableResult: Sendable, Equatable {
    /// rc 0 on `add-test-provider`.
    package let addedProviders: [String]
    /// rc 0 on `set-test-provider-location`.
    package let fedProviders: [String]
    /// Read at the end of the script.
    package let appOpMode: String?
}

/// What the device had before Trail simulated its location. Codable: the restore ledger keeps it.
package struct AndroidMockLocationRestore: Codable, Sendable, Hashable {
    /// "allow" | "ignore" | "deny" | "default" | "foreground" ..., as read.
    package let appOpMode: String
    /// The providers Trail added.
    package let providers: [String]

    package init(appOpMode: String, providers: [String]) {
        self.appOpMode = appOpMode
        self.providers = providers
    }
}

/// Re-feeds the test providers so the simulated position stays fresh. Coordinates are device
/// location data: never logged.
package actor AndroidMockLocationFeeder {
    /// 1 s: the conservative interval, until it is measured how long Maps keeps a position unfed.
    package static let standardIntervalNanoseconds: UInt64 = 1_000_000_000
    package static let maxConsecutiveFailures = 3

    private static let logger = TrailLogger(.android, "device.location")

    private enum FeedFailure: Error {
        case gpsProviderRejected
    }

    private let shell: @Sendable (String) async throws -> String
    private let intervalNanoseconds: UInt64
    private let clock: any RuntimeClock
    private var latitude = 0.0
    private var longitude = 0.0
    private var task: Task<Void, Never>?

    package init(
        shell: @escaping @Sendable (String) async throws -> String,
        intervalNanoseconds: UInt64 = AndroidMockLocationFeeder.standardIntervalNanoseconds,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.shell = shell
        self.intervalNanoseconds = intervalNanoseconds
        self.clock = clock
    }

    package var isRunning: Bool { task != nil }

    /// Idempotent: when already running, only the coordinates change.
    package func start(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
        guard task == nil else { return }
        task = Task { [weak self] in
            await self?.run()
        }
    }

    package func update(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Cancels and waits for the loop to end.
    package func stop() async {
        guard let running = task else { return }
        task = nil
        running.cancel()
        await running.value
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            do {
                try await clock.sleep(untilMonotonicNanoseconds: clock.now() &+ intervalNanoseconds)
            } catch {
                return
            }
            if Task.isCancelled { return }
            let script = AndroidMockLocation.feedScript(latitude: latitude, longitude: longitude)
            do {
                let output = try await shell(script)
                // adb can exit successfully because the script ends with echo. Check the
                // command receipts to detect when Android stopped accepting the mock fix.
                guard AndroidMockLocation.fedProviders(in: output).contains("gps") else {
                    throw FeedFailure.gpsProviderRejected
                }
                failures = 0
            } catch {
                if Task.isCancelled { return }
                failures += 1
                Self.logger.debug(
                    "mock location feed failed",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
                if failures >= Self.maxConsecutiveFailures {
                    Self.logger.debug("mock location feed stopped after repeated failures", [:])
                    task = nil
                    return
                }
            }
        }
    }
}
