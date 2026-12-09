import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSDevice

private let udid = "00008140-001A2B3C4D5E801C"
private let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)
private let samplePath = "/private/var/containers/Bundle/Application/AAAA/Sample.app"
private let settingsPath = "/Applications/Preferences.app"

private func app(_ id: String, path: String, hidden: Bool = false) -> IOSDeviceInstalledApp {
    IOSDeviceInstalledApp(bundleIdentifier: id, name: id, path: path, isHidden: hidden)
}

private func process(
    _ pid: UInt32, _ executable: String, application: Bool = true, foreground: Bool?
) -> IOSDeviceForegroundProcess {
    IOSDeviceForegroundProcess(
        pid: pid, name: "p\(pid)", realAppName: executable, isApplication: application, foregroundRunning: foreground
    )
}

private func provider(_ fake: FakeIOSDeviceServices) -> IOSDeviceApplicationContextProvider {
    IOSDeviceApplicationContextProvider(services: fake, deviceID: deviceID, udid: udid)
}

@Suite("Physical iPhone foreground application")
struct IOSDeviceApplicationContextProviderTests {
    private let apps = [
        app("com.trail.sample", path: samplePath),
        app("com.apple.Preferences", path: settingsPath),
        app("com.apple.springboard", path: "/System/Library/CoreServices/SpringBoard.app", hidden: true),
    ]

    @Test("The user's app wins over the system UI services that also report foregroundRunning")
    func userAppPicked() async throws {
        let fake = FakeIOSDeviceServices(.init(
            apps: apps,
            foregroundProcesses: [
                process(1, "/System/Library/PrivateFrameworks/InputUI.app/InputUI", foreground: true),
                process(2, samplePath + "/Sample", foreground: true),
                process(3, settingsPath + "/Preferences", foreground: false),
            ]
        ))
        let observation = try await provider(fake).reconcile()
        #expect(observation.surface == .application("com.trail.sample"))
        #expect(observation.visibleApplicationIDs == ["com.trail.sample"])
        #expect(observation.homeApplicationID == "com.apple.springboard")
    }

    @Test("Nothing foreground that is a Home Screen app means Home")
    func homeWhenNothingMatches() async throws {
        let fake = FakeIOSDeviceServices(.init(
            apps: apps,
            foregroundProcesses: [
                process(1, "/System/Library/PrivateFrameworks/InputUI.app/InputUI", foreground: true),
                process(2, "/System/Library/CoreServices/SpringBoard.app/SpringBoard", foreground: true),
                process(3, samplePath + "/Sample", foreground: nil),
                process(4, "/usr/libexec/daemon", application: false, foreground: true),
            ]
        ))
        let observation = try await provider(fake).reconcile()
        #expect(observation.surface == .home)
        #expect(observation.visibleApplicationIDs.isEmpty)
        #expect(observation.evidence == .home)
    }

    @Test("Every app with a live process runs; an app without one (killed from the App Switcher) does not")
    func runState() async throws {
        let fake = FakeIOSDeviceServices(.init(
            apps: apps,
            foregroundProcesses: [
                process(2, "/System/Library/CoreServices/SpringBoard.app/SpringBoard", foreground: true),
                process(3, settingsPath + "/Preferences", foreground: false),
            ]
        ))
        let observation = try await provider(fake).reconcile()
        let runState = try #require(observation.runState)
        #expect(runState.isRunning("com.apple.Preferences") == true)
        #expect(runState.isRunning("com.trail.sample") == false)
    }

    @Test("The installed list is read once for a known app and not again for a system service")
    func installedListIsCached() async throws {
        let fake = FakeIOSDeviceServices(.init(
            apps: apps,
            foregroundProcesses: [
                process(1, "/System/Library/PrivateFrameworks/InputUI.app/InputUI", foreground: true),
                process(2, samplePath + "/Sample", foreground: true),
            ]
        ))
        let provider = provider(fake)
        _ = try await provider.reconcile()
        _ = try await provider.reconcile()
        _ = try await provider.reconcile()
        let installedReads = fake.calls.filter { $0 == .installedApps(includeHidden: false) }.count
        #expect(installedReads == 1)
    }

    @Test("A device read failure is a Trail error")
    func failure() async throws {
        let fake = FakeIOSDeviceServices(.init(failure: .unsupported("no ddi")))
        await #expect(throws: TrailError.self) { try await provider(fake).reconcile() }
    }

    @Test("The stream yields the first reading, then only changes")
    func streamYieldsChanges() async throws {
        let fake = FakeIOSDeviceServices(.init(
            apps: apps, foregroundProcesses: [process(2, samplePath + "/Sample", foreground: true)]
        ))
        let provider = IOSDeviceApplicationContextProvider(
            services: fake, deviceID: deviceID, udid: udid, pollInterval: .milliseconds(5)
        )
        var iterator = await provider.observe().makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first?.surface == .application("com.trail.sample"))
        fake.update { $0.foregroundProcesses = [process(2, samplePath + "/Sample", foreground: false)] }
        let second = try await iterator.next()
        #expect(second?.surface == .home)
        #expect(second.map { $0.sequence > (first?.sequence ?? 0) } == true)
    }
}
