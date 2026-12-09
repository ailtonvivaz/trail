import Foundation
import Synchronization
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidEmulator

@Suite("Android SDK device profile names")
struct AndroidDeviceProfileCatalogTests {
    static let nexusXML = #"""
    <?xml version="1.0"?>
    <d:devices xmlns:d="http://schemas.android.com/sdk/devices/7">
        <d:device>
            <d:name>Pixel 8</d:name>
            <d:id>pixel_8</d:id>
            <d:manufacturer>Google</d:manufacturer>
            <d:hardware>
                <d:screen><d:name>ignored</d:name></d:screen>
            </d:hardware>
        </d:device>
        <d:device>
            <d:name>
                Pixel 9 Pro Fold
            </d:name>
            <d:id>pixel_9_pro_fold</d:id>
        </d:device>
        <d:device>
            <d:name>No id</d:name>
        </d:device>
    </d:devices>
    """#

    @Test("Each device's name by its id; nested names and devices without an id are skipped")
    func parsesCatalog() {
        let names = AndroidDeviceProfileCatalog.parse(Data(Self.nexusXML.utf8))
        #expect(names == ["pixel_8": "Pixel 8", "pixel_9_pro_fold": "Pixel 9 Pro Fold"])
        #expect(AndroidDeviceProfileCatalog.parse(Data("not xml".utf8)).isEmpty)
    }

    @Test("Only the catalog's own XML entries are read from the jar listing")
    func catalogEntries() {
        let listing = """
        META-INF/MANIFEST.MF
        com/android/sdklib/devices/nexus.xml
        com/android/sdklib/devices/Device.class
        com/android/sdklib/devices/devices.xml
        com/android/sdklib/devices/sub/other.xml
        """
        #expect(AndroidDeviceProfileCatalog.catalogEntries(inListing: listing) == [
            "com/android/sdklib/devices/devices.xml",
            "com/android/sdklib/devices/nexus.xml",
        ])
    }

    @Test("The archive is cmdline-tools/latest, else the newest versioned cmdline-tools")
    func findsArchive() throws {
        let sdk = FileManager.default.temporaryDirectory
            .appendingPathComponent("sdk-catalog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sdk) }
        #expect(AndroidDeviceProfileCatalog.catalogArchive(sdkRoot: sdk) == nil)

        func makeJar(_ version: String) throws -> URL {
            let lib = sdk.appendingPathComponent("cmdline-tools/\(version)/lib/sdklib", isDirectory: true)
            try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
            let jar = lib.appendingPathComponent("tools.sdklib.jar")
            try Data().write(to: jar)
            return jar
        }
        _ = try makeJar("9.0")
        let newest = try makeJar("19.0")
        #expect(AndroidDeviceProfileCatalog.catalogArchive(sdkRoot: sdk)?.path == newest.path)
        let latest = try makeJar("latest")
        #expect(AndroidDeviceProfileCatalog.catalogArchive(sdkRoot: sdk)?.path == latest.path)
    }

    @Test("Names come from the jar once, with the user's own profiles on top")
    func readsJarOnceAndUserProfiles() async throws {
        let sdk = FileManager.default.temporaryDirectory
            .appendingPathComponent("sdk-catalog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sdk) }
        let lib = sdk.appendingPathComponent("cmdline-tools/latest/lib/sdklib", isDirectory: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        try Data().write(to: lib.appendingPathComponent("tools.sdklib.jar"))
        let user = sdk.appendingPathComponent("devices.xml")
        try Data(#"""
        <d:devices xmlns:d="http://schemas.android.com/sdk/devices/7">
          <d:device><d:name>My Pixel</d:name><d:id>pixel_8</d:id></d:device>
          <d:device><d:name>Custom Tablet</d:name><d:id>custom_tablet</d:id></d:device>
        </d:devices>
        """#.utf8).write(to: user)

        let executor = CatalogUnzipExecutor(xml: Self.nexusXML)
        let catalog = AndroidDeviceProfileCatalog()
        let missingUser = sdk.appendingPathComponent("absent.xml")
        let sdkOnly = await catalog.names(sdkRoot: sdk, userProfiles: missingUser, executor: executor)
        #expect(sdkOnly == ["pixel_8": "Pixel 8", "pixel_9_pro_fold": "Pixel 9 Pro Fold"])

        let withUser = await catalog.names(sdkRoot: sdk, userProfiles: user, executor: executor)
        #expect(withUser["pixel_8"] == "My Pixel")
        #expect(withUser["custom_tablet"] == "Custom Tablet")
        #expect(withUser["pixel_9_pro_fold"] == "Pixel 9 Pro Fold")
        // One listing and one entry: the second call is served from the cache.
        #expect(executor.calls == 2)
    }

    @Test("An unreadable jar leaves the models unnamed")
    func unreadableJar() async throws {
        let sdk = FileManager.default.temporaryDirectory
            .appendingPathComponent("sdk-catalog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sdk) }
        let lib = sdk.appendingPathComponent("cmdline-tools/latest/lib/sdklib", isDirectory: true)
        try FileManager.default.createDirectory(at: lib, withIntermediateDirectories: true)
        try Data().write(to: lib.appendingPathComponent("tools.sdklib.jar"))
        let names = await AndroidDeviceProfileCatalog().names(
            sdkRoot: sdk,
            userProfiles: sdk.appendingPathComponent("absent.xml"),
            executor: CatalogUnzipExecutor(xml: nil)
        )
        #expect(names.isEmpty)
    }
}

/// `unzip -Z1` lists one catalog entry; `unzip -p` prints `xml`. Without `xml`, unzip fails.
private final class CatalogUnzipExecutor: AndroidCommandExecuting {
    private let xml: String?
    private let count = Mutex(0)

    init(xml: String?) {
        self.xml = xml
    }

    var calls: Int { count.withLock { $0 } }

    func run(_ command: AndroidCommand, timeoutNanoseconds: UInt64) async throws -> AndroidCommandResult {
        count.withLock { $0 += 1 }
        guard command.executable == "/usr/bin/unzip", let xml else {
            return AndroidCommandResult(termination: .exited(9), standardOutput: "", standardError: "cannot find zipfile")
        }
        let output = command.arguments.first == "-Z1"
            ? "META-INF/MANIFEST.MF\ncom/android/sdklib/devices/nexus.xml\n"
            : xml
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}
