import Crypto
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator

/// Serves the zips by file name with Range support, over a fake network.
private final class ProviderFakeTransport: AndroidPackageHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let files: [String: Data]
    private let dropAfterBytes: Int?
    private var recordedRanges: [String?] = []

    init(files: [String: Data], dropAfterBytes: Int? = nil) {
        self.files = files
        self.dropAfterBytes = dropAfterBytes
    }

    var ranges: [String?] { lock.withLock { recordedRanges } }

    func open(_ request: URLRequest) async throws -> AndroidPackageHTTPResponse {
        lock.withLock { recordedRanges.append(request.value(forHTTPHeaderField: "Range")) }
        guard let url = request.url, let data = files[url.lastPathComponent] else {
            return AndroidPackageHTTPResponse(statusCode: 404, body: AsyncThrowingStream { $0.finish() })
        }
        var start = 0
        var status = 200
        if let range = request.value(forHTTPHeaderField: "Range"),
            let value = Int(range.dropFirst("bytes=".count).dropLast())
        {
            start = value
            status = 206
        }
        let payload = data.subdata(in: start..<data.count)
        let drop = dropAfterBytes
        let body = AsyncThrowingStream<Data, any Error> { continuation in
            var position = 0
            while position < payload.count {
                if let drop, position >= drop {
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                    return
                }
                let end = min(position + 1_000, payload.count)
                continuation.yield(payload.subdata(in: position..<end))
                position = end
            }
            continuation.finish()
        }
        return AndroidPackageHTTPResponse(statusCode: status, body: body)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [PlatformSetupProgress] = []
    func record(_ progress: PlatformSetupProgress) { lock.withLock { values.append(progress) } }
    var all: [PlatformSetupProgress] { lock.withLock { values } }
}

// The fixtures describe an Apple Silicon Mac (arm64-v8a images, darwin archives), and the image ABI
// comes from the running host (`AndroidSetupDetector.imageABI`), not from an injected one: these run
// where they describe. Making the ABI and the component parser follow the injected host is pending.
@Suite(
    "Android platform setup provider",
    .enabled(if: AndroidRepositoryHost.current == .appleSilicon, "fixtures describe an Apple Silicon Mac")
)
struct AndroidPlatformSetupProviderTests {
    private struct Package {
        let path: String
        let zipName: String
        let data: Data
        let license: String
        let dependencies: String

        var sha1: String { Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    }

    private static func package(
        _ path: String, zip: String, size: Int, license: String, seed: UInt8, dependencies: String = ""
    ) -> Package {
        Package(
            path: path, zipName: zip,
            data: Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ Int(seed)) }),
            license: license, dependencies: dependencies)
    }

    private static let tools = package(
        "platform-tools", zip: "platform-tools_r37.zip", size: 30_000, license: "android-sdk-license", seed: 1)
    private static let emulator = package(
        "emulator", zip: "emulator-darwin_aarch64.zip", size: 80_000, license: "android-sdk-license", seed: 2)
    private static let image = package(
        "system-images;android-36;google_apis;arm64-v8a", zip: "arm64-v8a-36.zip", size: 120_000,
        license: "android-sdk-arm-dbt-license", seed: 3,
        dependencies: "<dependencies><dependency path=\"emulator\"><min-revision><major>35</major><minor>4</minor><micro>9</micro></min-revision></dependency></dependencies>")

    private static func xml(_ packages: [Package], licenses: [String: String]) -> Data {
        let licenseXML = licenses.map { "<license id=\"\($0.key)\" type=\"text\">\($0.value)</license>" }.joined()
        let packageXML = packages.map { package in
            """
            <remotePackage path="\(package.path)">
              <revision><major>37</major><minor>0</minor><micro>1</micro></revision>
              <uses-license ref="\(package.license)"/>
              \(package.dependencies)
              <channelRef ref="channel-0"/>
              <archives><archive>
                <complete><size>\(package.data.count)</size><checksum type="sha1">\(package.sha1)</checksum><url>\(package.zipName)</url></complete>
                <host-os>macosx</host-os><host-arch>aarch64</host-arch>
              </archive></archives>
            </remotePackage>
            """
        }.joined()
        return Data("<?xml version='1.0'?><root>\(licenseXML)<channel id=\"channel-0\">stable</channel>\(packageXML)</root>".utf8)
    }

    private struct Rig {
        let fixture = SetupSDKFixture()
        let transport: ProviderFakeTransport
        let executor = SetupFakeExecutor()
        let provider: AndroidPlatformSetupProvider
        let packages: [Package]

        init(
            corruptingSHA1Of corrupted: String? = nil, dropAfterBytes: Int? = nil,
            freeDiskBytes: Int64 = 100 * SetupSDKFixture.gigabyte
        ) {
            let packages = [AndroidPlatformSetupProviderTests.tools, AndroidPlatformSetupProviderTests.emulator, AndroidPlatformSetupProviderTests.image]
            self.packages = packages
            // The manifest announces the real bytes; corruption happens on the wire.
            let served: [Package] = packages.map { package in
                guard package.path == corrupted else { return package }
                return Package(
                    path: package.path, zipName: package.zipName,
                    data: Data(package.data.map { $0 ^ 0xFF }), license: package.license,
                    dependencies: package.dependencies)
            }
            transport = ProviderFakeTransport(
                files: Dictionary(uniqueKeysWithValues: served.map { ($0.zipName, $0.data) }),
                dropAfterBytes: dropAfterBytes)
            let repository = AndroidPlatformSetupProviderTests.xml(
                Array(packages.prefix(2)), licenses: ["android-sdk-license": "SDK terms"])
            let images = AndroidPlatformSetupProviderTests.xml(
                [packages[2]], licenses: ["android-sdk-arm-dbt-license": "ARM terms"])
            let cache = AndroidRepositoryManifestCache(
                directory: fixture.root.appendingPathComponent("cache"),
                fetch: { url, _ in
                    (url.lastPathComponent == "repository2-3.xml" ? repository : images, nil)
                })
            let wire = transport
            let executor = executor
            executor.onExtract = { archive, directory in
                let name = URL(fileURLWithPath: archive).lastPathComponent
                let top = name.contains("platform-tools") ? "platform-tools"
                    : name.contains("emulator") ? "emulator" : "arm64-v8a"
                let folder = URL(fileURLWithPath: directory).appendingPathComponent(top, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try "Pkg.Revision=37.0.1\n".write(
                    to: folder.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
            }
            let sdk = fixture.sdk
            provider = AndroidPlatformSetupProvider(
                sdkRoot: { sdk },
                defaultSDKRoot: sdk,
                avdHome: fixture.avdHome,
                manifestCache: cache,
                downloader: AndroidPackageDownloader(transport: wire, chunkSize: 4_000),
                installer: AndroidPackageInstaller(executor: executor),
                skinFetcher: AndroidSkinFetcher(
                    fetch: { _ in throw URLError(.notConnectedToInternet) }, executor: executor),
                freeDiskBytes: { _ in freeDiskBytes })
        }
    }

    private let allLicenses = ["android-sdk-license", "android-sdk-arm-dbt-license"]

    @Test("The whole plan on an empty SDK installs three packages, accepts licenses and creates the AVD")
    func fullRun() async throws {
        let rig = Rig()
        defer { rig.fixture.cleanup() }
        let before = await rig.provider.detect()
        #expect(before.reason == .toolsMissing)
        let total = rig.packages.map { Int64($0.data.count) }.reduce(0, +)
        let log = ProgressLog()

        for step in before.plan {
            let input = PlatformSetupRunInput(component: step.component, acceptedLicenses: allLicenses)
            try await rig.provider.run(step.kind, input: input, progress: { log.record($0) })
        }

        let sdk = rig.fixture.sdk
        for relative in ["platform-tools", "emulator", SetupSDKFixture.imageFolder] {
            #expect(FileManager.default.fileExists(atPath: sdk.appendingPathComponent("\(relative)/source.properties").path))
        }
        let temp = (try? FileManager.default.contentsOfDirectory(atPath: sdk.appendingPathComponent(".temp").path)) ?? []
        #expect(temp.isEmpty)
        for id in allLicenses { #expect(AndroidLicenseStore().isAccepted(id, sdkRoot: sdk)) }

        let avdINI = rig.fixture.avdHome.appendingPathComponent("Trail_Pixel_9.ini")
        #expect(FileManager.default.fileExists(atPath: avdINI.path))
        let config = try String(
            contentsOf: rig.fixture.avdHome.appendingPathComponent("Trail_Pixel_9.avd/config.ini"), encoding: .utf8)
        #expect(config.contains("image.sysdir.1=system-images/android-36/google_apis/arm64-v8a/"))
        #expect(config.contains("hw.lcd.width=1080"))
        #expect(config.contains("hw.lcd.height=2424"))
        #expect(config.contains("hw.lcd.density=420"))
        #expect(config.contains("hw.device.name=pixel_9"))
        #expect(config.contains("showDeviceFrame=no"))  // the skin fetch failed, softly

        // One bar for the job: the total never changes, the bytes only grow, the end is the total.
        let downloading = log.all.filter { $0.phase == .downloading }
        #expect(!downloading.isEmpty)
        #expect(downloading.allSatisfy { $0.bytesTotal == total })
        let done = downloading.compactMap(\.bytesDone)
        #expect(done == done.sorted())
        #expect(done.last == total)
        #expect(downloading.allSatisfy { $0.resumedFromBytes == nil })
        #expect(log.all.contains { $0.phase == .installing })
        #expect(log.all.contains { $0.phase == .creating })

        let after = await rig.provider.detect()
        #expect(after.status == .ready)
        #expect(after.device?.exists == true)
    }

    @Test("A partial download resumes with a Range request and reports where it resumed")
    func resumes() async throws {
        let rig = Rig()
        defer { rig.fixture.cleanup() }
        let image = rig.packages[2]
        let temp = rig.fixture.sdk.appendingPathComponent(".temp", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        try image.data.prefix(50_000).write(
            to: temp.appendingPathComponent("trail-system-images_android-36_google_apis_arm64-v8a-37.0.1.zip.part"))
        let log = ProgressLog()

        try await rig.provider.run(
            .download,
            input: PlatformSetupRunInput(component: image.path, acceptedLicenses: allLicenses),
            progress: { log.record($0) })

        #expect(rig.transport.ranges == ["bytes=50000-"])
        let first = log.all.first { $0.phase == .downloading }
        #expect(first?.resumedFromBytes == 50_000)
        #expect(first?.bytesDone == 50_000)
        #expect(log.all.last?.bytesDone == Int64(image.data.count))
        let zips = (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []
        #expect(zips.contains { $0.hasSuffix(".zip") })
    }

    @Test("The job's progress bar starts fresh after a run that never created a device")
    func aggregateResetsWithoutCreateDevice() async throws {
        let rig = Rig()
        defer { rig.fixture.cleanup() }
        let tools = rig.packages[0]
        let emulator = rig.packages[1]
        let firstLog = ProgressLog()
        try await rig.provider.run(
            .download, input: PlatformSetupRunInput(component: tools.path, acceptedLicenses: allLicenses),
            progress: { firstLog.record($0) })
        // The first job ended here (a plan without a device step).
        await rig.provider.runEnded()

        let secondLog = ProgressLog()
        try await rig.provider.run(
            .download, input: PlatformSetupRunInput(component: emulator.path, acceptedLicenses: allLicenses),
            progress: { secondLog.record($0) })
        let done = secondLog.all.filter { $0.phase == .downloading }.compactMap(\.bytesDone)
        // Fresh base: the second job's bytes are the emulator's own, not stacked on the tools'.
        #expect(done.last == Int64(emulator.data.count))
    }

    @Test("Install takes the zip of the manifest revision, not the lexicographically last one")
    func installsExactRevision() async throws {
        let rig = Rig()
        defer { rig.fixture.cleanup() }
        let tools = rig.packages[0]
        let input = PlatformSetupRunInput(component: tools.path, acceptedLicenses: allLicenses)
        try await rig.provider.run(.download, input: input, progress: { _ in })
        let temp = rig.fixture.sdk.appendingPathComponent(".temp", isDirectory: true)
        let decoy = temp.appendingPathComponent("trail-platform-tools-9.0.0.zip")
        try Data("decoy".utf8).write(to: decoy)

        try await rig.provider.run(.install, input: input, progress: { _ in })
        // The installer consumed the 37.0.1 zip; the decoy was never touched.
        #expect(FileManager.default.fileExists(atPath: decoy.path))
        #expect(!FileManager.default.fileExists(atPath: temp.appendingPathComponent("trail-platform-tools-37.0.1.zip").path))
        #expect(FileManager.default.fileExists(
            atPath: rig.fixture.sdk.appendingPathComponent("platform-tools/source.properties").path))
    }

    @Test("A cancel discards finished and partial Trail zips and extraction folders, nothing else")
    func leftoverNames() {
        #expect(AndroidPlatformSetupProvider.isTrailLeftover("trail-emulator-37.0.1.zip"))
        #expect(AndroidPlatformSetupProvider.isTrailLeftover("trail-emulator-37.0.1.zip.part"))
        #expect(AndroidPlatformSetupProvider.isTrailLeftover("x-abc"))
        #expect(!AndroidPlatformSetupProvider.isTrailLeftover("other-tool.zip"))
    }

    @Test("A license the caller did not accept stops the run before anything downloads")
    func licenseRequired() async throws {
        let rig = Rig()
        defer { rig.fixture.cleanup() }
        await #expect {
            try await rig.provider.run(
                .download, input: PlatformSetupRunInput(component: "platform-tools"), progress: { _ in })
        } throws: { error in
            (error as? PlatformSetupRunError)?.failureClass == .unknown
        }
        let temp = rig.fixture.sdk.appendingPathComponent(".temp")
        #expect(!FileManager.default.fileExists(atPath: temp.path))
    }

    @Test("A checksum mismatch is an integrity failure")
    func integrity() async throws {
        let rig = Rig(corruptingSHA1Of: "emulator")
        defer { rig.fixture.cleanup() }
        await #expect {
            try await rig.provider.run(
                .download, input: PlatformSetupRunInput(component: "emulator", acceptedLicenses: allLicenses),
                progress: { _ in })
        } throws: { error in
            (error as? PlatformSetupRunError)?.failureClass == .integrity
        }
    }

    @Test("A dropped connection is a network failure and keeps the partial")
    func networkDrop() async throws {
        let rig = Rig(dropAfterBytes: 20_000)
        defer { rig.fixture.cleanup() }
        await #expect {
            try await rig.provider.run(
                .download,
                input: PlatformSetupRunInput(component: "system-images;android-36;google_apis;arm64-v8a", acceptedLicenses: allLicenses),
                progress: { _ in })
        } throws: { error in
            (error as? PlatformSetupRunError)?.failureClass == .network
        }
        let temp = rig.fixture.sdk.appendingPathComponent(".temp")
        let parts = ((try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []).filter { $0.hasSuffix(".part") }
        #expect(parts.count == 1)
    }

    @Test("License text comes from the manifest; an unknown id is target_not_found")
    func licenseText() async throws {
        let rig = Rig()
        defer { rig.fixture.cleanup() }
        #expect(try await rig.provider.licenseText(id: "android-sdk-license") == "SDK terms")
        await #expect(throws: TrailError.self) { try await rig.provider.licenseText(id: "nope") }
    }

    @Test("The failure mapping covers the helper errors")
    func mapping() {
        func cls(_ error: any Error) -> PlatformSetupFailureClass? {
            (AndroidPlatformSetupProvider.map(error) as? PlatformSetupRunError)?.failureClass
        }
        #expect(cls(AndroidPackageDownloadError.timeout) == .timeout)
        #expect(cls(AndroidPackageDownloadError.server(statusCode: 503)) == .server)
        #expect(cls(AndroidPackageDownloadError.disk(detail: "")) == .disk)
        #expect(cls(AndroidPackageInstallError.tool(detail: "")) == .tool)
        #expect(cls(AndroidPackageInstallError.integrity(reason: "")) == .integrity)
        #expect(cls(AndroidRepositoryManifestError.noCachedManifest("x")) == .network)
        #expect(cls(URLError(.notConnectedToInternet)) == .network)
        #expect(AndroidPlatformSetupProvider.map(CancellationError()) is CancellationError)
    }
}
