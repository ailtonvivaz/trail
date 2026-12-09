import Foundation
import Synchronization
import Testing
@testable import TrailIOSSimulator
import TrailRuntime

@Suite("iOS Simulator status bar time")
struct IOSSimulatorRegionalStatusBarClockTests {
    private static let evening = Date(timeIntervalSince1970: 1_798_148_460) // 2026-12-24 21:41 UTC

    @Test("The device's wall-clock time, placed in the Mac's zone as ISO (D7; CoreSimulator draws ISO in the Mac's zone)")
    func placesTheDeviceTimeInTheMacZone() {
        let utc = TimeZone.gmt
        let saoPaulo = TimeZone(identifier: "America/Sao_Paulo")!
        #expect(IOSSimulatorStatusBarClock.text(for: Self.evening, timeZone: "UTC", hostTimeZone: utc) == "2026-12-24T21:41:00.000Z")
        #expect(IOSSimulatorStatusBarClock.text(for: Self.evening, timeZone: "Asia/Tokyo", hostTimeZone: utc) == "2026-12-25T06:41:00.000Z")
        // Tokyo 06:41 on a Mac in São Paulo: 06:41-03:00, drawn "06:41".
        #expect(IOSSimulatorStatusBarClock.text(for: Self.evening, timeZone: "Asia/Tokyo", hostTimeZone: saoPaulo) == "2026-12-25T09:41:00.000Z")
        // Minute 00, which the text form refuses.
        let onTheHour = Date(timeIntervalSince1970: 1_798_146_000) // 2026-12-24 21:00 UTC
        #expect(IOSSimulatorStatusBarClock.text(for: onTheHour, timeZone: "UTC", hostTimeZone: utc) == "2026-12-24T21:00:00.000Z")
    }

    @Test("The shown time moves with the Mac's clock from when it was set")
    func shownTimeMoves() {
        let setAt = Date(timeIntervalSince1970: 1_000)
        let record = IOSSimulatorStatusBarTimeRecord(
            customTime: Self.evening, setAt: setAt, timeZone: "UTC"
        )
        #expect(record.shownTime(at: setAt.addingTimeInterval(90)) == Self.evening.addingTimeInterval(90))
    }

    @Test("The next tick lands on the shown time's next minute")
    func nextMinute() {
        #expect(IOSSimulatorStatusBarClock.secondsToNextMinute(after: Self.evening) == 60)
        #expect(IOSSimulatorStatusBarClock.secondsToNextMinute(after: Self.evening.addingTimeInterval(45)) == 15)
    }

    @Test("A tick draws the time the bar is at now")
    func tickRedraws() async throws {
        let directory = IOSSimulatorRegionalToolProviderTests.temporaryDirectory()
        defer { IOSSimulatorRegionalToolProviderTests.remove(directory) }
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-STATUS-BAR-TICK")
        let macNow = Mutex(Date(timeIntervalSince1970: 1_000))
        let bar = RecordingStatusBar()
        let clock = IOSSimulatorStatusBarClock(
            dataDirectory: directory,
            overriding: bar,
            now: { macNow.withLock { $0 } },
            hostTimeZone: .gmt
        )
        try await clock.set(Self.evening, timeZone: "UTC", deviceID: deviceID, generation: 1)
        macNow.withLock { $0 = $0.addingTimeInterval(120) }
        try await clock.tick(deviceID: deviceID)
        #expect(bar.events == [.override("2026-12-24T21:41:00.000Z"), .override("2026-12-24T21:43:00.000Z")])
        await clock.suspend(deviceID: deviceID, generation: 1)
    }

    @Test("A Session opening draws the recorded time; only its own close stops the minute loop")
    func resumeAndSuspendByGeneration() async throws {
        let directory = IOSSimulatorRegionalToolProviderTests.temporaryDirectory()
        defer { IOSSimulatorRegionalToolProviderTests.remove(directory) }
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-STATUS-BAR-GEN")
        let bar = RecordingStatusBar()
        let clock = IOSSimulatorStatusBarClock(dataDirectory: directory, overriding: bar, hostTimeZone: .gmt)

        await clock.resume(deviceID: deviceID, generation: 1)
        #expect(bar.events.isEmpty)
        #expect(!(await clock.isTicking(deviceID: deviceID)))

        try await clock.set(Self.evening, timeZone: "UTC", deviceID: deviceID, generation: 1)
        // A new process (daemon restart) reads the record from disk.
        let restarted = IOSSimulatorStatusBarClock(dataDirectory: directory, overriding: bar, hostTimeZone: .gmt)
        await restarted.resume(deviceID: deviceID, generation: 2)
        #expect(bar.events.count == 2)
        #expect(await restarted.isTicking(deviceID: deviceID))

        await restarted.suspend(deviceID: deviceID, generation: 1)
        #expect(await restarted.isTicking(deviceID: deviceID))
        await restarted.suspend(deviceID: deviceID, generation: 2)
        #expect(!(await restarted.isTicking(deviceID: deviceID)))
        await clock.suspend(deviceID: deviceID, generation: 1)
    }

    @Test("A device that does not take the time keeps the record and does not tick")
    func resumeFailureIsLogged() async throws {
        let directory = IOSSimulatorRegionalToolProviderTests.temporaryDirectory()
        defer { IOSSimulatorRegionalToolProviderTests.remove(directory) }
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "IOS-STATUS-BAR-FAIL")
        let bar = RecordingStatusBar()
        let clock = IOSSimulatorStatusBarClock(dataDirectory: directory, overriding: bar, hostTimeZone: .gmt)
        try await clock.set(Self.evening, timeZone: "UTC", deviceID: deviceID, generation: 1)
        await clock.suspend(deviceID: deviceID, generation: 1)

        bar.fail(true)
        await clock.resume(deviceID: deviceID, generation: 2)
        #expect(!(await clock.isTicking(deviceID: deviceID)))
        #expect(await clock.shownTime(deviceID: deviceID) != nil)
    }
}
