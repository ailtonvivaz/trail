import Foundation
import Testing
@testable import TrailIOSSimulator

/// Read-only CoreDevice calls against a booted simulator. Opt-in:
/// `TRAIL_LIVE_COREDEVICE_UDID=<udid> swift test --filter CoreDeviceLive`. Nothing here writes
/// hinge, orientation or input; a foldable's state belongs to whoever drives it.
private let liveCoreDeviceUDID = ProcessInfo.processInfo.environment["TRAIL_LIVE_COREDEVICE_UDID"]

@Suite("CoreDevice live (read-only)", .enabled(if: liveCoreDeviceUDID != nil))
struct CoreDeviceLiveTests {
    static let udid = liveCoreDeviceUDID
    static let watchSeconds = ProcessInfo.processInfo.environment["TRAIL_LIVE_COREDEVICE_WATCH_SECONDS"]
        .flatMap(Double.init) ?? 2

    @Test("displayinfo decodes every display and maps the integrated ones to screen IDs")
    func displayInfo() async throws {
        let client = try IOSCoreDeviceClient.live(udid: try #require(Self.udid))
        defer { client.close() }

        _ = try await client.displayReport()
        let clock = ContinuousClock()
        var report: IOSCoreDeviceDisplayReport?
        let warm = try await clock.measure { report = try await client.displayReport() }
        let displays = try #require(report).displays
        for display in displays {
            print(
                "display \(display.name) screen=\(display.screenID.map(String.init) ?? "-") active=\(display.isActive.map(String.init) ?? "-") backlight=\(display.backlight?.rawValue ?? "-") rotation=\(display.rotation.rawValue) integrated=\(display.isIntegrated)"
            )
        }
        print("warm displayinfo \(warm) layout=\(try #require(report).layout)")
        #expect(!displays.isEmpty)
        #expect(try #require(report).integrated.allSatisfy { $0.screenID != nil })
    }

    @Test("displayinfoupdates pushes the current report first")
    func displayUpdates() async throws {
        let client = try IOSCoreDeviceClient.live(udid: try #require(Self.udid))
        defer { client.close() }

        let reports = try await collect(client.displayReports(), seconds: Self.watchSeconds)
        for (time, report) in reports {
            let active = report.integrated.filter { $0.isActive == true }.map(\.name)
            print(String(format: "+%.3fs", time), "active=\(active)", "layout=\(report.layout)")
        }
        #expect(!reports.isEmpty)
    }

    @Test("monitormotion advertises a hinge on a foldable and streams its angle")
    func hinge() async throws {
        let client = try IOSCoreDeviceClient.live(udid: try #require(Self.udid))
        defer { client.close() }

        let capabilities = try await client.motionCapabilities()
        print("motion capabilities \(capabilities)")
        guard capabilities.hingeAngle else { return }
        let samples = try await collect(client.hingeAngles(), seconds: Self.watchSeconds)
        for (time, sample) in samples {
            print(String(format: "+%.3fs", time), "angle=\(sample.degrees)", "uptime=\(sample.uptime)")
        }
        #expect(!samples.isEmpty)
    }

    @Test("The settle machine fed by live streams reaches a stable lit panel")
    func settleLive() async throws {
        let client = try IOSCoreDeviceClient.live(udid: try #require(Self.udid))
        defer { client.close() }
        guard try await client.motionCapabilities().hingeAngle else { return }

        let start = ProcessInfo.processInfo.systemUptime
        async let angles = collect(client.hingeAngles(), seconds: Self.watchSeconds)
        async let reports = collect(client.displayReports(), seconds: Self.watchSeconds)
        var events: [(TimeInterval, Either)] = []
        events += try await angles.map { ($0.0, .angle($0.1.degrees)) }
        events += try await reports.map { ($0.0, .report($0.1)) }
        var machine = IOSLitPanelSettle()
        for (time, event) in events.sorted(by: { $0.0 < $1.0 }) {
            switch event {
            case let .angle(degrees): machine.observe(angleDegrees: degrees, at: time)
            case let .report(report): machine.observe(report: report, at: time)
            }
            print(String(format: "+%.3fs", time), event.summary, "→", machine.state(at: time))
        }
        let final = machine.state(at: ProcessInfo.processInfo.systemUptime - start)
        print("final \(final)")
        if case .settled = final {} else { Issue.record("not settled: \(final)") }
    }

    private enum Either {
        case angle(Double)
        case report(IOSCoreDeviceDisplayReport)

        var summary: String {
            switch self {
            case let .angle(degrees): "angle \(degrees)"
            case let .report(report):
                "active \(report.integrated.filter { $0.isActive == true }.map(\.name)) backlight \(report.integrated.map { "\($0.name):\($0.backlight?.rawValue ?? "-")" })"
            }
        }
    }

    /// Elements received within `seconds`, timed from the call.
    private func collect<Element: Sendable>(
        _ stream: AsyncThrowingStream<Element, any Error>,
        seconds: Double
    ) async throws -> [(TimeInterval, Element)] {
        let start = ProcessInfo.processInfo.systemUptime
        return try await withThrowingTaskGroup(of: [(TimeInterval, Element)].self) { group in
            group.addTask {
                var received: [(TimeInterval, Element)] = []
                do {
                    for try await element in stream {
                        received.append((ProcessInfo.processInfo.systemUptime - start, element))
                        try Task.checkCancellation()
                    }
                } catch is CancellationError {}
                return received
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                return []
            }
            var all: [(TimeInterval, Element)] = []
            for try await batch in group {
                all += batch
                group.cancelAll()
            }
            return all
        }
    }
}
