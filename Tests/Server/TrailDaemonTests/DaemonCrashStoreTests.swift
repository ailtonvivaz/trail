import Foundation
import Testing
import TrailRuntime
import TrailTools

@testable import TrailDaemon

@Suite("Crash collection", .timeLimit(.minutes(1)))
struct DaemonCrashStoreTests {
    static let iPhone = try! DeviceID(namespace: .iOSSimulator, nativeIdentifier: "D5412577-3A1C-4C1A-9BD7-FCFBE3BA26FB")
    static let pixel = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_8_API_36")
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-crash-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func crash(
        at offset: TimeInterval,
        device: DeviceID = iPhone,
        app: String? = "com.trail.sample.nativeios",
        role: CrashProcessRole = .application,
        systemReportID: String? = nil
    ) -> CrashReport {
        let date = t0.addingTimeInterval(offset)
        return CrashReport(
            id: DaemonCrashStore.makeID(at: date),
            deviceID: device,
            applicationID: app,
            processName: app ?? "SpringBoard",
            pid: 42,
            processRole: role,
            discovery: .live,
            kind: .swiftFatal,
            completeness: systemReportID == nil ? .provisional : .complete,
            pendingReason: .awaitingSystemReport,
            occurredAt: date,
            message: "CrashFixtureView.swift:76: Fatal error: TRAIL-CRASH-V1:swift-fatal",
            systemReportID: systemReportID,
            sources: [CrashSource(kind: .processExit, reference: "pid 42", capturedAt: date)]
        )
    }

    @Test("A crash written reads back the same")
    func roundTrip() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        let crash = Self.crash(at: 0)
        try store.write(crash)
        let read = try #require(try store.report(crash.id))
        #expect(read == crash)
    }

    @Test("Expiry deletes crashes that happened before the cutoff without growing the forgotten list")
    func expiry() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        let old = Self.crash(at: 0, systemReportID: "OLD-IPS")
        let recent = Self.crash(at: DaemonCrashStore.retention)
        for crash in [old, recent] { try store.write(crash) }

        let expired = try store.expire(before: Self.t0.addingTimeInterval(DaemonCrashStore.retention - 1))
        #expect(expired.map(\.id) == [old.id])
        #expect(store.reports().map(\.id) == [recent.id])
        #expect(store.forgottenSystemReportIDs(deviceID: Self.iPhone).isEmpty)
    }

    @Test("Listing: newest first, filtered by device, app, time; system processes only when asked")
    func listing() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        let old = Self.crash(at: 0)
        let new = Self.crash(at: 10)
        let android = Self.crash(at: 20, device: Self.pixel, app: "com.trail.sample.nativeandroid")
        let springBoard = Self.crash(at: 30, app: nil, role: .system)
        for crash in [old, new, android, springBoard] { try store.write(crash) }

        #expect(store.reports().map(\.id) == [android.id, new.id, old.id])
        #expect(store.reports(matching: .init(includeSystem: true)).first?.id == springBoard.id)
        #expect(store.reports(matching: .init(deviceID: Self.iPhone)).map(\.id) == [new.id, old.id])
        #expect(store.reports(matching: .init(applicationID: "com.trail.sample.nativeandroid")).map(\.id) == [android.id])
        #expect(store.reports(matching: .init(since: Self.t0.addingTimeInterval(5))).map(\.id) == [android.id, new.id])
        #expect(store.reports(matching: .init(limit: 1)).map(\.id) == [android.id])
    }

    @Test("Known system reports per device feed the dedup, including second reports a crash absorbed")
    func knownSystemReports() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        var crash = Self.crash(at: 0, device: Self.pixel, systemReportID: "data_app_native_crash@1:4890")
        crash.sources.append(CrashSource(kind: .tombstone, capturedAt: Self.t0, systemReportID: "SYSTEM_TOMBSTONE@2:4890"))
        try store.write(crash)
        try store.write(Self.crash(at: 1, systemReportID: "5B5352F5"))
        #expect(store.knownSystemReportIDs(deviceID: Self.pixel) == ["data_app_native_crash@1:4890", "SYSTEM_TOMBSTONE@2:4890"])
        #expect(store.knownSystemReportIDs(deviceID: Self.iPhone) == ["5B5352F5"])
    }

    @Test("Raw sources are copied inside the crash's folder, once")
    func keepsSources() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root.appendingPathComponent("crashes", isDirectory: true))
        let crash = Self.crash(at: 0)
        try store.write(crash)
        let original = root.appendingPathComponent("Trail Native Sample iOS-2026-11-07-134538.ips")
        try Data("header\n{}".utf8).write(to: original)
        let kept = try store.keep(.file(original), crashID: crash.id)
        #expect(kept == "sources/Trail Native Sample iOS-2026-11-07-134538.ips")
        #expect(FileManager.default.fileExists(atPath: store.folder(crash.id).appendingPathComponent(kept).path))
        #expect(try store.keep(.file(original), crashID: crash.id) == kept)
        let text = try store.keep(.contents(name: "dropbox-data_app_crash-1.txt", data: Data("x".utf8)), crashID: crash.id)
        #expect(text == "sources/dropbox-data_app_crash-1.txt")
        #expect(DaemonCrashStore.safeName("../../etc/passwd") == "-..-etc-passwd")
    }

    @Test("A folder that does not decode is skipped; a forged id is refused")
    func robustness() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        let good = Self.crash(at: 0)
        try store.write(good)
        let broken = root.appendingPathComponent(DaemonCrashStore.makeID(at: Self.t0.addingTimeInterval(1)), isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: broken.appendingPathComponent(DaemonCrashStore.reportFilename))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("not-an-id"), withIntermediateDirectories: true)
        #expect(store.reports().map(\.id) == [good.id])
        #expect(try store.report("../x") == nil)
        #expect(throws: TrailError.self) { try store.delete(["../x"]) }
    }

    @Test("Delete by id and clear by filter; a unique prefix resolves")
    func deleteAndResolve() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        let a = Self.crash(at: 0)
        let b = Self.crash(at: 100_000)
        let c = Self.crash(at: 0, device: Self.pixel, app: "com.trail.sample.nativeandroid")
        for crash in [a, b, c] { try store.write(crash) }

        #expect(try store.resolve(b.id.lowercased()) == b.id)
        #expect(throws: TrailError.self) { try store.resolve("ZZZZ") }

        try store.delete([a.id])
        #expect(try store.report(a.id) == nil)
        let cleared = try store.delete(matching: .init(deviceID: Self.pixel))
        #expect(cleared.map(\.id) == [c.id])
        #expect(store.reports().map(\.id) == [b.id])
        #expect(throws: TrailError.self) { try store.resolve("") }
    }

    @Test("A deleted crash's system reports stay known, so the system's history never brings it back")
    func deletedReportsStayKnown() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DaemonCrashStore(directory: root)
        let crash = Self.crash(at: 0, systemReportID: "INCIDENT-1")
        try store.write(crash)
        try store.delete([crash.id])
        #expect(store.reports().isEmpty)
        #expect(store.knownSystemReportIDs(deviceID: Self.iPhone) == ["INCIDENT-1"])
        #expect(store.knownSystemReportIDs(deviceID: Self.pixel).isEmpty)
        // Survives a restart: a new store over the same folder reads the list back.
        #expect(DaemonCrashStore(directory: root).knownSystemReportIDs(deviceID: Self.iPhone) == ["INCIDENT-1"])
        try store.forget(systemReportIDs: ["LATE-2"], deviceID: Self.iPhone)
        #expect(store.knownSystemReportIDs(deviceID: Self.iPhone) == ["INCIDENT-1", "LATE-2"])
    }

    @Test("Export copies crash.json and the kept sources into a new folder named after the crash")
    func export() throws {
        let root = try Self.temporaryDirectory()
        let out = try Self.temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: out)
        }
        let store = DaemonCrashStore(directory: root)
        let crash = Self.crash(at: 0)
        try store.write(crash)
        _ = try store.keep(.contents(name: "system-report.ips", data: Data("raw".utf8)), crashID: crash.id)

        let first = try store.export(crash.id, to: out.path)
        #expect(first.folder.lastPathComponent == crash.id)
        #expect(first.files == ["crash.json", "sources/system-report.ips"])
        let second = try store.export(crash.id, to: out.path)
        #expect(second.folder.lastPathComponent == "\(crash.id)-2")
        #expect(throws: TrailError.self) { try store.export(crash.id, to: "relative/path") }
        #expect(throws: TrailError.self) { try store.export(crash.id, to: out.appendingPathComponent("missing").path) }
    }
}
