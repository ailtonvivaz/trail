import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SlimJournalTests {
    @Test("An empty journal is the answer for a Trail that never slimmed anything")
    func startsEmpty() {
        let directory = TemporaryDirectory()
        defer { directory.remove() }

        #expect(SlimJournal(directory: directory.url).entries() == [])
    }

    @Test("What Trail is about to write survives a restart")
    func recordsAcrossInstances() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let entry = SlimJournalEntry(
            udid: "SIM-A",
            runtimeBuild: "24B114",
            mutation: SimulatorOverrideMutation(
                disabledLabels: ["com.apple.apsd"],
                previousValues: ["com.apple.apsd": false]
            ),
            recordedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        try SlimJournal(directory: directory.url).record(entry)

        let reopened = SlimJournal(directory: directory.url).entries()

        #expect(reopened == [entry])
        #expect(reopened.first?.mutation.previousValues == ["com.apple.apsd": false])
    }

    @Test("A second slim boot of the same device replaces the first entry")
    func oneEntryPerDevice() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let journal = SlimJournal(directory: directory.url)
        try journal.record(
            SlimJournalEntry(
                udid: "SIM-A",
                runtimeBuild: "24B114",
                mutation: SimulatorOverrideMutation(disabledLabels: ["com.apple.apsd"], previousValues: [:])
            )
        )
        try journal.record(
            SlimJournalEntry(
                udid: "SIM-A",
                runtimeBuild: "24B114",
                mutation: SimulatorOverrideMutation(disabledLabels: ["com.apple.triald"], previousValues: [:])
            )
        )

        #expect(journal.entries().count == 1)
        #expect(journal.entry(udid: "SIM-A")?.mutation.disabledLabels == ["com.apple.triald"])
    }

    @Test("Devices are journaled apart, so undoing one leaves the other")
    func keepsDevicesApart() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let journal = SlimJournal(directory: directory.url)
        for udid in ["SIM-A", "SIM-B"] {
            try journal.record(
                SlimJournalEntry(
                    udid: udid,
                    runtimeBuild: "24B114",
                    mutation: SimulatorOverrideMutation(disabledLabels: ["com.apple.apsd"], previousValues: [:])
                )
            )
        }

        try journal.clear(udid: "SIM-A")

        #expect(journal.entries().map(\.udid) == ["SIM-B"])
    }

    @Test("Clearing a device that has nothing recorded changes nothing")
    func clearingAnAbsentDeviceIsANoOp() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let journal = SlimJournal(directory: directory.url)

        try journal.clear(udid: "SIM-A")

        #expect(!FileManager.default.fileExists(atPath: journal.url.path))
    }

    @Test("A journal Trail cannot read never blocks a boot")
    func unreadableJournalReadsAsEmpty() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let journal = SlimJournal(directory: directory.url)
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: journal.url)

        #expect(journal.entries() == [])
    }

    @Test("A recorded mutation is exactly what puts the store back")
    func aRecordedMutationRevertsTheStore() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = SimulatorOverrideStore(udid: "SIM-A", rootDirectory: directory.url)
        let journal = SlimJournal(directory: directory.url)

        let planned = try store.plan(disabling: ["com.apple.apsd", "com.apple.triald"])
        try journal.record(
            SlimJournalEntry(udid: "SIM-A", runtimeBuild: "24B114", mutation: planned)
        )
        try store.apply(planned)

        // The daemon dies here; a later one finds the entry and undoes it.
        let recovered = try #require(SlimJournal(directory: directory.url).entry(udid: "SIM-A"))
        #expect(try store.revert(recovered.mutation))
        #expect(try store.read() == [:])
    }

    @Test("A journal entry written before a store write that never happened undoes cleanly")
    func survivesACrashBeforeTheStoreWrite() throws {
        let directory = TemporaryDirectory()
        defer { directory.remove() }
        let store = SimulatorOverrideStore(udid: "SIM-A", rootDirectory: directory.url)
        let journal = SlimJournal(directory: directory.url)

        let planned = try store.plan(disabling: ["com.apple.apsd"])
        try journal.record(
            SlimJournalEntry(udid: "SIM-A", runtimeBuild: "24B114", mutation: planned)
        )

        let recovered = try #require(journal.entry(udid: "SIM-A"))
        #expect(try store.revert(recovered.mutation) == false)
        #expect(try store.read() == [:])
    }
}

private struct TemporaryDirectory {
    let url: URL

    init() {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-slim-journal-\(UUID().uuidString)", isDirectory: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
