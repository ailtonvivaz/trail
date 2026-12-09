import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct RuntimeLaunchdInventoryTests {
    @Test("A job's label comes from the plist, not from the file name")
    func readsLabelFromPlist() throws {
        let root = try TemporaryRuntimeRoot()
        defer { root.remove() }
        try root.writeJob(
            directory: "LaunchDaemons",
            fileName: "com.apple.nanoprefsyncd.plist",
            label: "com.apple.nanoprefsyncd.2"
        )

        let inventory = try RuntimeLaunchdInventory.scan(
            runtimeRoot: root.url,
            runtimeBuild: "24B114"
        )

        #expect(inventory.labels == ["com.apple.nanoprefsyncd.2"])
        #expect(
            inventory.job(for: "com.apple.nanoprefsyncd.2")?.plistPath
                == root.jobDirectoryURL("LaunchDaemons")
                .appendingPathComponent("com.apple.nanoprefsyncd.plist").path
        )
    }

    @Test("Daemons, agents and angels are all inventoried")
    func scansEveryJobDirectory() throws {
        let root = try TemporaryRuntimeRoot()
        defer { root.remove() }
        try root.writeJob(directory: "LaunchDaemons", fileName: "com.apple.apsd.plist", label: "com.apple.apsd")
        try root.writeJob(directory: "LaunchAgents", fileName: "com.apple.akd.plist", label: "com.apple.akd")
        try root.writeJob(
            directory: "LaunchAngels",
            fileName: "com.apple.PosterBoard.plist",
            label: "com.apple.PosterBoard"
        )

        let inventory = try RuntimeLaunchdInventory.scan(runtimeRoot: root.url, runtimeBuild: "24B114")

        #expect(inventory.labels == ["com.apple.apsd", "com.apple.akd", "com.apple.PosterBoard"])
        // The path is the runtime's own, not a guest-shaped one that would resolve to the host's
        // LaunchAngels directory and bootstrap macOS's job into the Simulator.
        #expect(
            inventory.job(for: "com.apple.PosterBoard")?.plistPath
                == root.jobDirectoryURL("LaunchAngels")
                .appendingPathComponent("com.apple.PosterBoard.plist").path
        )
        #expect(inventory.job(for: "com.apple.PosterBoard")?.directory == "LaunchAngels")
    }

    @Test("Two files with one label resolve to the file named after the label")
    func prefersTheFileNamedAfterTheLabel() throws {
        let root = try TemporaryRuntimeRoot()
        defer { root.remove() }
        try root.writeJob(
            directory: "LaunchDaemons",
            fileName: "com.apple.systemstatusd-nonui.plist",
            label: "com.apple.systemstatusd"
        )
        try root.writeJob(
            directory: "LaunchDaemons",
            fileName: "com.apple.systemstatusd.plist",
            label: "com.apple.systemstatusd"
        )

        let inventory = try RuntimeLaunchdInventory.scan(runtimeRoot: root.url, runtimeBuild: "24B114")

        #expect(
            inventory.job(for: "com.apple.systemstatusd")?.fileName
                == "com.apple.systemstatusd.plist"
        )
    }

    @Test("An unreadable plist costs its own label, not the whole inventory")
    func skipsUnreadablePlists() throws {
        let root = try TemporaryRuntimeRoot()
        defer { root.remove() }
        try root.writeJob(directory: "LaunchDaemons", fileName: "com.apple.apsd.plist", label: "com.apple.apsd")
        try root.writeRaw(
            directory: "LaunchDaemons",
            fileName: "com.apple.broken.plist",
            contents: Data("not a plist".utf8)
        )

        let inventory = try RuntimeLaunchdInventory.scan(runtimeRoot: root.url, runtimeBuild: "24B114")

        #expect(inventory.labels == ["com.apple.apsd"])
    }

    @Test("Paths come back only for the labels this runtime has")
    func plistPathsSkipUnknownLabels() throws {
        let root = try TemporaryRuntimeRoot()
        defer { root.remove() }
        try root.writeJob(directory: "LaunchDaemons", fileName: "com.apple.apsd.plist", label: "com.apple.apsd")

        let inventory = try RuntimeLaunchdInventory.scan(runtimeRoot: root.url, runtimeBuild: "24B114")

        #expect(
            inventory.plistPaths(for: ["com.apple.apsd", "com.apple.nope"])
                == [root.jobDirectoryURL("LaunchDaemons")
                    .appendingPathComponent("com.apple.apsd.plist").path]
        )
        #expect(inventory.jobs(for: ["com.apple.nope"]) == [])
    }

    @Test("A directory that is not a runtime root fails instead of reporting an empty runtime")
    func rejectsANonRuntimeDirectory() throws {
        let root = try TemporaryRuntimeRoot(createJobDirectories: false)
        defer { root.remove() }

        #expect(throws: TrailError.self) {
            try RuntimeLaunchdInventory.scan(runtimeRoot: root.url, runtimeBuild: "24B114")
        }
    }

    @Test("The cache scans a runtime build once")
    func cachesByRuntimeBuild() throws {
        let root = try TemporaryRuntimeRoot()
        defer { root.remove() }
        try root.writeJob(directory: "LaunchDaemons", fileName: "com.apple.apsd.plist", label: "com.apple.apsd")
        let cache = RuntimeLaunchdInventoryCache()

        let first = try cache.inventory(runtimeBuild: "24B114", runtimeRoot: root.url)
        try root.writeJob(directory: "LaunchDaemons", fileName: "com.apple.akd.plist", label: "com.apple.akd")
        let second = try cache.inventory(runtimeBuild: "24B114", runtimeRoot: root.url)

        #expect(first == second)
        #expect(second.labels == ["com.apple.apsd"])
    }

    @Test("simctl runtimes parse into identifier, build and root")
    func parsesRuntimeList() throws {
        let json = """
        {"runtimes": [
          {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
           "buildversion": "24B114", "version": "27.2", "isAvailable": true,
           "runtimeRoot": "/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot"},
          {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5",
           "buildversion": "23F1", "version": "26.5", "isAvailable": false,
           "runtimeRoot": "/mnt/old/RuntimeRoot"},
          {"identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-0",
           "buildversion": "24B1", "version": "27.0", "isAvailable": true}
        ]}
        """

        let runtimes = try SimulatorRuntimeCatalogParser().parse(Data(json.utf8))

        #expect(runtimes.count == 1)
        #expect(runtimes[0].build == "24B114")
        #expect(runtimes[0].rootURL.path == "/mnt/iOS 27.2.simruntime/Contents/Resources/RuntimeRoot")
    }

    @Test("Output that is not a runtime list fails as a Trail error")
    func rejectsMalformedRuntimeList() {
        #expect(throws: TrailError.self) {
            try SimulatorRuntimeCatalogParser().parse(Data("nope".utf8))
        }
    }
}

private struct TemporaryRuntimeRoot {
    let url: URL

    init(createJobDirectories: Bool = true) throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("trail-runtime-root-\(UUID().uuidString)", isDirectory: true)
        if createJobDirectories {
            for directory in RuntimeLaunchdInventory.jobDirectories {
                try FileManager.default.createDirectory(
                    at: jobDirectoryURL(directory),
                    withIntermediateDirectories: true
                )
            }
        } else {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    func jobDirectoryURL(_ directory: String) -> URL {
        url
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent(directory, isDirectory: true)
    }

    func writeJob(directory: String, fileName: String, label: String) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["Label": label, "ProgramArguments": ["/usr/libexec/\(label)"]],
            format: .xml,
            options: 0
        )
        try writeRaw(directory: directory, fileName: fileName, contents: data)
    }

    func writeRaw(directory: String, fileName: String, contents: Data) throws {
        try contents.write(to: jobDirectoryURL(directory).appendingPathComponent(fileName))
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
