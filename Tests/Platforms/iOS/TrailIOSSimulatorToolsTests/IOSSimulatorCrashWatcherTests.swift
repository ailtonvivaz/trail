import Foundation
import Testing
@testable import TrailIOSSimulatorTools

@Suite("iOS crash watcher naming")
struct IOSSimulatorCrashWatcherTests {
    @Test("A process is named by its own bundle's Info.plist, so a reinstalled app keeps its id")
    func bundleIdentifierFromInfoPlist() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-crash-watcher-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root
            .appendingPathComponent("data/Containers/Bundle/Application/1A2B/Sample.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.trail.sample.nativeios"],
            format: .binary,
            options: 0
        )
        try plist.write(to: bundle.appendingPathComponent("Info.plist"))

        let executable = bundle.appendingPathComponent("Sample").path
        #expect(IOSSimulatorCrashWatcher.bundleIdentifier(executablePath: executable) == "com.trail.sample.nativeios")
        #expect(IOSSimulatorCrashWatcher.bundleIdentifier(executablePath: root.appendingPathComponent("Other.app/Other").path) == nil)
        #expect(IOSSimulatorCrashWatcher.bundleIdentifier(executablePath: "/usr/libexec/no-bundle") == nil)
    }
}
