import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorOverrideStoreTests {
    @Test("A device that never booted has an empty store, not an error")
    func readsAMissingStoreAsEmpty() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")

        #expect(try store.read() == [:])
        #expect(!store.exists)
    }

    @Test("Disabling merges into the store and keeps what the runtime wrote")
    func mergesWithoutLosingRuntimeEntries() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")
        try root.seed(udid: "SIM-A", entries: ["com.apple.companionappd": false])

        let mutation = try store.disable(["com.apple.apsd", "com.apple.triald"])

        #expect(try store.read() == [
            "com.apple.companionappd": false,
            "com.apple.apsd": true,
            "com.apple.triald": true,
        ])
        #expect(mutation.disabledLabels == ["com.apple.apsd", "com.apple.triald"])
        #expect(mutation.previousValues == [:])
    }

    @Test("Disabling a label the runtime had enabled remembers the value it overwrote")
    func remembersOverwrittenValues() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")
        try root.seed(udid: "SIM-A", entries: ["com.apple.apsd": false])

        let mutation = try store.disable(["com.apple.apsd"])

        #expect(mutation.previousValues == ["com.apple.apsd": false])
    }

    @Test("A label already disabled is left alone, so undoing never enables what Trail found off")
    func skipsLabelsAlreadyDisabled() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")
        try root.seed(udid: "SIM-A", entries: ["com.apple.apsd": true])

        let mutation = try store.disable(["com.apple.apsd", "com.apple.triald"])

        #expect(mutation.disabledLabels == ["com.apple.triald"])
        #expect(try store.read()["com.apple.apsd"] == true)
    }

    @Test("Undoing removes what Trail added and restores what it overwrote")
    func revertsExactlyItsOwnChanges() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")
        try root.seed(udid: "SIM-A", entries: [
            "com.apple.companionappd": false,
            "com.apple.apsd": false,
        ])
        let mutation = try store.disable(["com.apple.apsd", "com.apple.triald"])

        #expect(try store.revert(mutation))

        #expect(try store.read() == [
            "com.apple.companionappd": false,
            "com.apple.apsd": false,
        ])
    }

    @Test("Undoing twice is a no-op, so a journal replay cannot corrupt the store")
    func revertIsIdempotent() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")
        let mutation = try store.disable(["com.apple.apsd"])

        #expect(try store.revert(mutation))
        #expect(try store.revert(mutation) == false)
        #expect(try store.read() == [:])
    }

    @Test("Disabling nothing writes nothing")
    func disablingNothingWritesNothing() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")

        let mutation = try store.disable([])

        #expect(mutation.isEmpty)
        #expect(!store.exists)
    }

    @Test("The store the Simulator reads is a plain plist of booleans, 0644 in a 0700 directory")
    func writesAReadableStoreWithTheExpectedPermissions() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")

        try store.disable(["com.apple.apsd"])

        let data = try Data(contentsOf: store.fileURL)
        var format = PropertyListSerialization.PropertyListFormat.binary
        let plist = try PropertyListSerialization.propertyList(from: data, format: &format)
        #expect(format == .xml)
        #expect(plist as? [String: Bool] == ["com.apple.apsd": true])

        let fileMode = try FileManager.default
            .attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? NSNumber
        let directoryMode = try FileManager.default
            .attributesOfItem(atPath: store.directoryURL.path)[.posixPermissions] as? NSNumber
        #expect(fileMode?.int16Value == 0o644)
        #expect(directoryMode?.int16Value == 0o700)
    }

    @Test("The store lives in the device's own CoreSimulator directory")
    func usesTheDeviceStorePath() {
        let store = SimulatorOverrideStore(udid: "7D0E109F")

        #expect(
            store.fileURL.path
                == "/private/var/tmp/com.apple.CoreSimulator.SimDevice.7D0E109F/disabled.plist"
        )
    }

    @Test("A store that is not a dictionary of booleans fails as a Trail error")
    func rejectsAForeignStoreFormat() throws {
        let root = TemporaryStoreRoot()
        defer { root.remove() }
        let store = root.store(udid: "SIM-A")
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.apsd": "yes"],
            format: .xml,
            options: 0
        )
        try data.write(to: store.fileURL)

        #expect(throws: TrailError.self) {
            try store.read()
        }
    }
}

private struct TemporaryStoreRoot {
    let url: URL

    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-override-store-\(UUID().uuidString)", isDirectory: true)
    }

    func store(udid: String) -> SimulatorOverrideStore {
        SimulatorOverrideStore(udid: udid, rootDirectory: url)
    }

    func seed(udid: String, entries: [String: Bool]) throws {
        let store = store(udid: udid)
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
        try data.write(to: store.fileURL)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
