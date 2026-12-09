import Foundation
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Physical device preferences in the daemon", .timeLimit(.minutes(1)))
struct PhysicalDevicePreferencesTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-physical-preferences-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("No file means the defaults: Wi-Fi on plug is off")
    func missingFileIsOff() async throws {
        let store = FilePhysicalDevicePreferencesStore(dataDirectory: try Self.folder())
        #expect(await store.load() == PhysicalDevicePreferences(turnOnWirelessWhenPlugged: false))
    }

    @Test("Saved preferences read back, in a file with the documented key")
    func roundtrip() async throws {
        let directory = try Self.folder()
        let store = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        try await store.save(PhysicalDevicePreferences(turnOnWirelessWhenPlugged: true))
        #expect(await FilePhysicalDevicePreferencesStore(dataDirectory: directory).load().turnOnWirelessWhenPlugged)
        let url = await store.url
        #expect(url.lastPathComponent == "preferences.json")
        #expect(url.deletingLastPathComponent().lastPathComponent == "devices")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"turnOnWirelessWhenPlugged\" : true"))
    }

    @Test("A corrupted file reads as off instead of failing, and the next save repairs it")
    func corruptedFileIsOff() async throws {
        let directory = try Self.folder()
        let store = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        let url = await store.url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: url)
        #expect(await store.load().turnOnWirelessWhenPlugged == false)
        try await store.save(PhysicalDevicePreferences(turnOnWirelessWhenPlugged: true))
        #expect(await store.load().turnOnWirelessWhenPlugged)
    }

    @Test("A save leaves no temporary file next to the document")
    func atomicWrite() async throws {
        let directory = try Self.folder()
        let store = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        try await store.save(PhysicalDevicePreferences(turnOnWirelessWhenPlugged: true))
        try await store.save(PhysicalDevicePreferences(turnOnWirelessWhenPlugged: false))
        let siblings = try FileManager.default.contentsOfDirectory(
            atPath: await store.url.deletingLastPathComponent().path
        )
        #expect(siblings == ["preferences.json"])
    }

    @Test("The controller loads the file into the policy, and a change is saved, applied and pushed")
    func controllerPushesToPolicy() async throws {
        let directory = try Self.folder()
        let seed = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        try await seed.save(PhysicalDevicePreferences(turnOnWirelessWhenPlugged: true))

        let policy = WirelessOnPlugPolicy()
        let controller = PhysicalDevicePreferencesController(
            store: FilePhysicalDevicePreferencesStore(dataDirectory: directory),
            wirelessOnPlug: policy
        )
        await controller.load()
        #expect(policy.isEnabled)

        var changes = await controller.changes().makeAsyncIterator()
        #expect(await changes.next()?.turnOnWirelessWhenPlugged == true, "snapshot first")
        try await controller.set(turnOnWirelessWhenPlugged: false)
        #expect(await changes.next()?.turnOnWirelessWhenPlugged == false)
        #expect(policy.isEnabled == false)
        #expect(await seed.load().turnOnWirelessWhenPlugged == false)
    }

    @Test("A file written before the Local Network intent existed still reads, with the intent off")
    func oldFileHasNoIntent() async throws {
        let directory = try Self.folder()
        let store = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        let url = await store.url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"turnOnWirelessWhenPlugged\":true}".utf8).write(to: url)
        let loaded = await store.load()
        #expect(loaded.turnOnWirelessWhenPlugged)
        #expect(loaded.localNetworkIntent == false)
    }

    @Test("Turning Wi-Fi on for plugged devices is the user's gesture: it grants Local Network and is remembered")
    func wifiOnPlugGrantsAndPersistsIntent() async throws {
        let directory = try Self.folder()
        let intent = LocalNetworkIntent()
        let controller = PhysicalDevicePreferencesController(
            store: FilePhysicalDevicePreferencesStore(dataDirectory: directory),
            wirelessOnPlug: WirelessOnPlugPolicy(),
            localNetwork: intent
        )
        await controller.load()
        #expect(intent.isGranted == false, "loading preferences never asks for Local Network")

        try await controller.set(turnOnWirelessWhenPlugged: true)
        #expect(intent.isGranted)
        let reader = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        var saved = false
        for _ in 0 ..< 100 where !saved {
            saved = await reader.load().localNetworkIntent
            if !saved { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(saved)

        // The next daemon starts with the intent restored from the file.
        let restored = LocalNetworkIntent()
        let next = PhysicalDevicePreferencesController(
            store: FilePhysicalDevicePreferencesStore(dataDirectory: directory),
            wirelessOnPlug: WirelessOnPlugPolicy(),
            localNetwork: restored
        )
        await next.load()
        #expect(restored.isGranted)
    }

    @Test("A gesture elsewhere in the daemon (use over Wi-Fi, pair, connect) is saved by the controller")
    func gestureGrantIsPersisted() async throws {
        let directory = try Self.folder()
        let intent = LocalNetworkIntent()
        let controller = PhysicalDevicePreferencesController(
            store: FilePhysicalDevicePreferencesStore(dataDirectory: directory),
            wirelessOnPlug: WirelessOnPlugPolicy(),
            localNetwork: intent
        )
        await controller.load()
        intent.grant()
        let reader = FilePhysicalDevicePreferencesStore(dataDirectory: directory)
        var saved = false
        for _ in 0 ..< 100 where !saved {
            saved = await reader.load().localNetworkIntent
            if !saved { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(saved)
    }

    @Test("The intent tells subscribers only when it is first granted, and a waiter wakes on the gesture")
    func intentSemantics() async {
        let intent = LocalNetworkIntent()
        var changes = intent.changes().makeAsyncIterator()
        let waiter = Task { await intent.waitUntilGranted() != nil }
        intent.restore(false)
        #expect(intent.isGranted == false)
        intent.grant()
        intent.grant()
        #expect(await changes.next() == true)
        #expect(await waiter.value)
        #expect(await LocalNetworkIntent(isGranted: true).waitUntilGranted() != nil, "granted: returns at once")
    }

    @Test("The policy tells subscribers only when the value changes")
    func policyChanges() async {
        let policy = WirelessOnPlugPolicy()
        var changes = policy.changes().makeAsyncIterator()
        policy.set(false)
        policy.set(true)
        #expect(await changes.next() == true)
        #expect(policy.isEnabled)
    }
}
