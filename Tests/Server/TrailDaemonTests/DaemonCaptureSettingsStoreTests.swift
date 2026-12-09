import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

struct DaemonCaptureSettingsStoreTests {
    @Test("A Trail never told anything records no sound and asks about nothing")
    func defaults() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = makeStore(directory)

        let state = await store.state()
        #expect(state.settings == CaptureSettings(recordsDeviceSound: false, soundReminderSuppressed: false))
        #expect(state.systemAudioPermission == .notDetermined)
    }

    @Test("A change touches only its fields and is on disk before the answer comes back")
    func persistsAcrossInstances() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = makeStore(directory)

        let afterReminder = try await store.change(recordsDeviceSound: nil, soundReminderSuppressed: true)
        #expect(afterReminder.settings == CaptureSettings(recordsDeviceSound: false, soundReminderSuppressed: true))
        let afterSound = try await store.change(recordsDeviceSound: true, soundReminderSuppressed: nil)
        #expect(afterSound.settings == CaptureSettings(recordsDeviceSound: true, soundReminderSuppressed: true))

        let reopened = makeStore(directory)
        #expect(await reopened.settings() == afterSound.settings)
    }

    @Test("An empty change is refused")
    func emptyChange() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = makeStore(directory)

        await #expect(throws: TrailError.self) {
            try await store.change(recordsDeviceSound: nil, soundReminderSuppressed: nil)
        }
    }

    @Test("A change wakes the observers; one that changes nothing does not")
    func signalsChanges() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = makeStore(directory)
        var changes = store.changes().makeAsyncIterator()

        try await store.change(recordsDeviceSound: false, soundReminderSuppressed: nil)  // already false
        try await store.change(recordsDeviceSound: nil, soundReminderSuppressed: true)
        let woke: Void? = await changes.next()
        #expect(woke != nil)
    }

    @Test("A file Trail cannot read falls back to the defaults")
    func unreadableFile() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        try Data("not json".utf8).write(to: directory.url.appendingPathComponent("capture-settings.json"))
        let store = makeStore(directory)

        #expect(await store.settings() == .default)
    }

    @Test("Turning the sound on is the gesture: it probes once and reports the outcome")
    func turningOnAsksPermission() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let probes = ProbeCounter()
        let intent = SystemAudioRecordingIntent(probe: { probes.next(.granted) })
        let store = DaemonCaptureSettingsStore(dataDirectory: directory.url, systemAudio: intent)

        #expect(!intent.isAllowed)
        let on = try await store.change(recordsDeviceSound: true, soundReminderSuppressed: nil)
        #expect(on.systemAudioPermission == .granted)
        #expect(intent.isAllowed)
        #expect(probes.count == 1)

        // Other changes and a repeated "on" never probe again.
        try await store.change(recordsDeviceSound: true, soundReminderSuppressed: true)
        #expect(probes.count == 1)

        try await store.change(recordsDeviceSound: false, soundReminderSuppressed: nil)
        #expect(!intent.isAllowed)
    }

    @Test("A refused permission keeps the setting on and says denied")
    func deniedKeepsSetting() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let intent = SystemAudioRecordingIntent(probe: { .denied })
        let store = DaemonCaptureSettingsStore(dataDirectory: directory.url, systemAudio: intent)

        let state = try await store.change(recordsDeviceSound: true, soundReminderSuppressed: nil)
        #expect(state.settings.recordsDeviceSound)
        #expect(state.systemAudioPermission == .denied)
    }

    @Test("Starting with the setting on re-opens the gate without probing")
    func restoreDoesNotProbe() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        try JSONEncoder().encode(CaptureSettings(recordsDeviceSound: true, soundReminderSuppressed: false))
            .write(to: directory.url.appendingPathComponent("capture-settings.json"))
        let probes = ProbeCounter()
        let intent = SystemAudioRecordingIntent(probe: { probes.next(.granted) })
        let store = DaemonCaptureSettingsStore(dataDirectory: directory.url, systemAudio: intent)

        #expect(await store.settings().recordsDeviceSound)
        #expect(intent.isAllowed)
        #expect(probes.count == 0)
        #expect((await store.state()).systemAudioPermission == .notDetermined)
    }

    @Test("The sound of a recording is the override, else the setting")
    func effectiveSound() async throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = makeStore(directory)

        #expect(await store.effectiveSound(override: nil) == false)
        #expect(await store.effectiveSound(override: true) == true)
        try await store.change(recordsDeviceSound: true, soundReminderSuppressed: nil)
        #expect(await store.effectiveSound(override: nil) == true)
        #expect(await store.effectiveSound(override: false) == false)
    }

    @Test("A permission outcome reported by a recording wakes the observers")
    func permissionWakesObservers() async {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let intent = SystemAudioRecordingIntent(probe: { .granted })
        let store = DaemonCaptureSettingsStore(dataDirectory: directory.url, systemAudio: intent)
        var changes = store.changes().makeAsyncIterator()

        intent.report(.denied)
        let woke: Void? = await changes.next()
        #expect(woke != nil)
        #expect((await store.state()).systemAudioPermission == .denied)
    }

    @Test("Tap-creating code is refused until the gesture")
    func gateRefusesBeforeGesture() async throws {
        let intent = SystemAudioRecordingIntent(probe: { .granted })
        #expect(throws: TrailError.self) { try intent.assertAllowed() }
        await intent.grant()
        try intent.assertAllowed()
    }

    private func makeStore(
        _ directory: TemporaryDirectory,
        probe: @escaping @Sendable () -> SystemAudioPermission = { .granted }
    ) -> DaemonCaptureSettingsStore {
        DaemonCaptureSettingsStore(
            dataDirectory: directory.url,
            systemAudio: SystemAudioRecordingIntent(probe: probe)
        )
    }
}

private final class ProbeCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func next(_ outcome: SystemAudioPermission) -> SystemAudioPermission {
        value.withLock { $0 += 1 }
        return outcome
    }
}

private struct TemporaryDirectory {
    let url: URL

    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-capture-settings-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
