import Foundation
import Testing

@testable import TrailAndroidEmulator

// Trimmed copies of Google's `repository2-3.xml` and `sys-img/google_apis/sys-img2-3.xml` (license
// texts shortened). Embedded because the test target has no resources.
private enum ManifestFixtures {
    static let repository = #"""
    <?xml version='1.0' encoding='utf-8'?>
    <sdk:sdk-repository xmlns:sdk="http://schemas.android.com/sdk/android/repo/repository2/03" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:generic="http://schemas.android.com/repository/android/generic/02">
      <license id="android-sdk-license" type="text">Terms and Conditions

    This is the Android Software Development Kit License Agreement (short).</license>
      <license id="android-sdk-preview-license" type="text">Preview terms (short).</license>
      <channel id="channel-0">stable</channel>
      <channel id="channel-2">dev</channel>
      <remotePackage path="platform-tools">
        <type-details xsi:type="generic:genericDetailsType"/>
        <revision><major>37</major><minor>0</minor><micro>3</micro></revision>
        <display-name>Android SDK Platform-Tools</display-name>
        <uses-license ref="android-sdk-license"/>
        <channelRef ref="channel-0"/>
        <archives>
          <archive>
            <complete><size>9571024</size><checksum type="sha1">e1579b288a7ae4e9bc28dedec6a154d78b3c04ed</checksum><url>platform-tools_r37.0.3-linux.zip</url></complete>
            <host-os>linux</host-os>
          </archive>
          <archive>
            <complete><size>16597626</size><checksum type="sha1">d48920e2650321710b4d15d3acd9e277d59cd55b</checksum><url>platform-tools_r37.0.3-darwin.zip</url></complete>
            <host-os>macosx</host-os>
          </archive>
        </archives>
      </remotePackage>
      <remotePackage path="emulator">
        <type-details xsi:type="generic:genericDetailsType"/>
        <revision><major>37</major><minor>4</minor><micro>2</micro></revision>
        <display-name>Android Emulator</display-name>
        <uses-license ref="android-sdk-preview-license"/>
        <channelRef ref="channel-2"/>
        <archives>
          <archive>
            <complete><size>417157541</size><checksum type="sha1">c147386c2d621e956ea508a9eb289e06ad7aafc4</checksum><url>emulator-darwin_aarch64-16982698.zip</url></complete>
            <host-os>macosx</host-os><host-arch>aarch64</host-arch>
          </archive>
        </archives>
      </remotePackage>
      <remotePackage path="emulator">
        <type-details xsi:type="generic:genericDetailsType"/>
        <revision><major>37</major><minor>3</minor><micro>10</micro></revision>
        <display-name>Android Emulator</display-name>
        <uses-license ref="android-sdk-license"/>
        <channelRef ref="channel-0"/>
        <archives>
          <archive>
            <complete><size>487638528</size><checksum type="sha1">8845fc2dd60325425e3013dd0ed2c50e0beb68c0</checksum><url>emulator-darwin_x64-16970787.zip</url></complete>
            <host-os>macosx</host-os><host-arch>x64</host-arch>
          </archive>
          <archive>
            <complete><size>420629851</size><checksum type="sha1">3ec739595d44092e835f006d806dd380bc8d6dd7</checksum><url>emulator-darwin_aarch64-16970787.zip</url></complete>
            <host-os>macosx</host-os><host-arch>aarch64</host-arch>
          </archive>
        </archives>
      </remotePackage>
    </sdk:sdk-repository>
    """#

    static let systemImages = #"""
    <?xml version='1.0' encoding='utf-8'?>
    <sys-img:sdk-sys-img xmlns:sys-img="http://schemas.android.com/sdk/android/repo/sys-img2/03" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <license id="android-sdk-license" type="text">Terms and Conditions (short, from the image manifest).</license>
      <license id="android-sdk-arm-dbt-license" type="text">Arm binary translation terms (short).</license>
      <channel id="channel-0">stable</channel>
      <remotePackage path="system-images;android-36;google_apis;arm64-v8a">
        <type-details xsi:type="sys-img:sysImgDetailsType">
          <api-level>36</api-level>
          <tag><id>google_apis</id><display>Google APIs</display></tag>
          <vendor><id>google</id><display>Google Inc.</display></vendor>
          <abi>arm64-v8a</abi>
        </type-details>
        <revision><major>7</major></revision>
        <display-name>Google APIs ARM 64 v8a System Image</display-name>
        <uses-license ref="android-sdk-arm-dbt-license"/>
        <dependencies>
          <dependency path="emulator">
            <min-revision><major>35</major><minor>4</minor><micro>9</micro></min-revision>
          </dependency>
        </dependencies>
        <channelRef ref="channel-0"/>
        <archives>
          <archive>
            <complete><size>1872691175</size><checksum type="sha1">5a99183b6d924da606260e45fd41a3eb8eca6eb7</checksum><url>arm64-v8a-36_r07.zip</url></complete>
          </archive>
        </archives>
      </remotePackage>
      <remotePackage path="system-images;android-33;google_apis;arm64-v8a">
        <type-details xsi:type="sys-img:sysImgDetailsType">
          <api-level>33</api-level>
          <abi>arm64-v8a</abi>
        </type-details>
        <revision><major>17</major></revision>
        <display-name>Google APIs ARM 64 v8a System Image</display-name>
        <uses-license ref="android-sdk-arm-dbt-license"/>
        <dependencies>
          <dependency path="emulator">
            <min-revision><major>30</major><minor>7</minor><micro>3</micro></min-revision>
          </dependency>
        </dependencies>
        <channelRef ref="channel-0"/>
        <archives>
          <archive>
            <complete><size>1761582980</size><checksum type="sha1">47516ccb88230c42965940a929f51053562ee351</checksum><url>arm64-v8a-33_r17.zip</url></complete>
          </archive>
        </archives>
      </remotePackage>
      <remotePackage path="system-images;android-36;google_apis;x86_64">
        <type-details xsi:type="sys-img:sysImgDetailsType">
          <api-level>36</api-level>
          <abi>x86_64</abi>
        </type-details>
        <revision><major>7</major></revision>
        <display-name>Google APIs Intel x86_64 Atom System Image</display-name>
        <uses-license ref="android-sdk-license"/>
        <channelRef ref="channel-0"/>
        <archives>
          <archive>
            <complete><size>1895447397</size><checksum type="sha1">c6bf44bdcd885bb902b4ba752d111a073ad7a817</checksum><url>x86_64-36_r07.zip</url></complete>
            <host-arch>x64</host-arch>
          </archive>
        </archives>
      </remotePackage>
    </sys-img:sdk-sys-img>
    """#
}

@Suite("Android platform setup manifest")
struct AndroidPlatformSetupManifestTests {
    private func parseAll() throws -> AndroidRepositoryManifest {
        try AndroidRepositoryManifest.parse(
            data: Data(ManifestFixtures.repository.utf8),
            baseURL: AndroidRepositoryManifest.repositoryBaseURL
        ).merging(
            try AndroidRepositoryManifest.parse(
                data: Data(ManifestFixtures.systemImages.utf8),
                baseURL: AndroidRepositoryManifest.googleAPIsSystemImagesBaseURL
            )
        )
    }

    @Test("platform-tools resolves to the macOS archive")
    func platformTools() throws {
        let manifest = try parseAll()
        let tools = try #require(manifest.latest(path: "platform-tools"))
        #expect(tools.revision == AndroidRepositoryRevision(major: 37, minor: 0, micro: 3))
        let archive = try #require(tools.archive(os: "macosx", arch: "aarch64"))
        #expect(archive.sizeBytes == 16_597_626)
        #expect(archive.sha1 == "d48920e2650321710b4d15d3acd9e277d59cd55b")
        #expect(
            archive.url.absoluteString
                == "https://dl.google.com/android/repository/platform-tools_r37.0.3-darwin.zip"
        )
    }

    @Test("emulator takes the stable channel, not the newer dev one")
    func emulatorStable() throws {
        let manifest = try parseAll()
        let emulator = try #require(manifest.latest(path: "emulator", host: .appleSilicon))
        #expect(emulator.revision == AndroidRepositoryRevision(major: 37, minor: 3, micro: 10))
        #expect(emulator.channel == "channel-0")
        #expect(emulator.licenseID == "android-sdk-license")
        let archive = try #require(emulator.archive(os: "macosx", arch: "aarch64"))
        #expect(archive.url.lastPathComponent == "emulator-darwin_aarch64-16970787.zip")
        #expect(manifest.packages.filter { $0.path == "emulator" }.count == 2)
    }

    @Test("system image keeps its license, dependency and absolute URL")
    func systemImage() throws {
        let manifest = try parseAll()
        let image = try #require(
            manifest.latest(path: "system-images;android-36;google_apis;arm64-v8a")
        )
        #expect(image.revision == AndroidRepositoryRevision(major: 7))
        #expect(image.licenseID == "android-sdk-arm-dbt-license")
        #expect(
            image.dependencies
                == [
                    AndroidRepositoryDependency(
                        path: "emulator",
                        minRevision: AndroidRepositoryRevision(major: 35, minor: 4, micro: 9)
                    )
                ]
        )
        let archive = try #require(image.archive(os: "macosx", arch: "aarch64"))
        #expect(archive.sizeBytes == 1_872_691_175)
        #expect(
            archive.url.absoluteString
                == "https://dl.google.com/android/repository/sys-img/google_apis/arm64-v8a-36_r07.zip"
        )
        #expect(manifest.latest(path: "system-images;android-33;google_apis;arm64-v8a") != nil)
    }

    @Test("an archive for another architecture is not chosen for Apple Silicon")
    func hostArchitectureFilter() throws {
        let manifest = try parseAll()
        #expect(manifest.latest(path: "system-images;android-36;google_apis;x86_64", host: .appleSilicon) == nil)
        let intel = AndroidRepositoryHost(os: "macosx", arch: "x64")
        #expect(manifest.latest(path: "system-images;android-36;google_apis;x86_64", host: intel) != nil)
        #expect(manifest.latest(path: "does-not-exist") == nil)
    }

    @Test("license texts are collected by id")
    func licenses() throws {
        let manifest = try parseAll()
        #expect(manifest.licenses["android-sdk-license"]?.hasPrefix("Terms and Conditions") == true)
        #expect(manifest.licenses["android-sdk-preview-license"] == "Preview terms (short).")
        let image = try #require(
            manifest.latest(path: "system-images;android-36;google_apis;arm64-v8a")
        )
        #expect(manifest.licenseText(for: image) == "Arm binary translation terms (short).")
    }

    @Test("a stable release outranks its preview")
    func revisionOrdering() {
        #expect(
            AndroidRepositoryRevision(major: 1, minor: 2, micro: 3, preview: 4)
                < AndroidRepositoryRevision(major: 1, minor: 2, micro: 3)
        )
        #expect(AndroidRepositoryRevision(major: 1, minor: 9) < AndroidRepositoryRevision(major: 2))
    }

    @Test("an external entity is not resolved")
    func externalEntityNotResolved() throws {
        let xml = """
            <?xml version="1.0"?>
            <!DOCTYPE sdk [<!ENTITY xxe SYSTEM "file:///etc/hosts">]>
            <sdk:sdk-repository xmlns:sdk="x"><license id="l" type="text">&xxe;</license></sdk:sdk-repository>
            """
        do {
            let manifest = try AndroidRepositoryManifest.parse(
                data: Data(xml.utf8),
                baseURL: AndroidRepositoryManifest.repositoryBaseURL
            )
            #expect(manifest.licenses["l"]?.contains("localhost") != true)
        } catch {
            // Refusing the document is also a safe outcome.
        }
    }

    @Test("malformed XML throws")
    func malformedXML() {
        #expect(throws: AndroidRepositoryManifestError.self) {
            try AndroidRepositoryManifest.parse(
                data: Data("<sdk:sdk-repository><remotePackage path=\"x\">".utf8),
                baseURL: AndroidRepositoryManifest.repositoryBaseURL
            )
        }
    }
}

@Suite("Android repository manifest cache")
struct AndroidRepositoryManifestCacheTests {
    private actor Network {
        var calls: [(url: URL, since: Date?)] = []
        var notModified = false
        var failing = false
        let lastModified = Date(timeIntervalSince1970: 1_000)

        func setNotModified(_ value: Bool) { notModified = value }
        func setFailing(_ value: Bool) { failing = value }

        func fetch(_ url: URL, _ since: Date?) throws -> (data: Data?, lastModified: Date?) {
            calls.append((url, since))
            if failing { throw URLError(.notConnectedToInternet) }
            if notModified { return (nil, nil) }
            return (Data("<xml url=\"\(url.lastPathComponent)\"/>".utf8), lastModified)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        func now() -> Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
    }

    private func makeCache(
        network: Network,
        clock: Clock
    ) -> (AndroidRepositoryManifestCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("android-repository-cache-\(UUID().uuidString)", isDirectory: true)
        let cache = AndroidRepositoryManifestCache(
            directory: directory,
            fetch: { url, since in try await network.fetch(url, since) },
            now: { clock.now() }
        )
        return (cache, directory)
    }

    @Test("refreshes at most once a day unless forced")
    func onceADay() async throws {
        let network = Network()
        let clock = Clock()
        let (cache, directory) = makeCache(network: network, clock: clock)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try await cache.load(.repository)
        _ = try await cache.load(.repository)
        #expect(await network.calls.count == 1)

        clock.advance(60 * 60)
        _ = try await cache.load(.repository)
        #expect(await network.calls.count == 1)

        _ = try await cache.load(.repository, force: true)
        #expect(await network.calls.count == 2)
        #expect(await network.calls.last?.since == network.lastModified)

        clock.advance(25 * 60 * 60)
        let again = try await cache.load(.repository)
        #expect(await network.calls.count == 3)
        #expect(again == first)
    }

    @Test("not modified keeps the cached bytes and restarts the day")
    func notModified() async throws {
        let network = Network()
        let clock = Clock()
        let (cache, directory) = makeCache(network: network, clock: clock)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try await cache.load(.googleAPIsSystemImages)
        await network.setNotModified(true)
        clock.advance(25 * 60 * 60)
        let second = try await cache.load(.googleAPIsSystemImages)
        #expect(second == first)
        #expect(await network.calls.count == 2)

        clock.advance(60)
        _ = try await cache.load(.googleAPIsSystemImages)
        #expect(await network.calls.count == 2)
    }

    @Test("not modified without a cached copy, or offline without one, throws")
    func noCacheFailures() async {
        let network = Network()
        await network.setNotModified(true)
        let (cache, directory) = makeCache(network: network, clock: Clock())
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: AndroidRepositoryManifestError.self) {
            try await cache.load(.repository)
        }

        await network.setNotModified(false)
        await network.setFailing(true)
        await #expect(throws: URLError.self) {
            try await cache.load(.repository)
        }
    }

    @Test("a failed refresh falls back to the cached copy")
    func offlineFallback() async throws {
        let network = Network()
        let clock = Clock()
        let (cache, directory) = makeCache(network: network, clock: clock)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try await cache.load(.repository)
        await network.setFailing(true)
        clock.advance(48 * 60 * 60)
        #expect(try await cache.load(.repository) == first)
    }

    @Test("a failed refresh with a stale copy backs off, then tries again; force always tries")
    func failedRefreshBacksOff() async throws {
        let network = Network()
        let clock = Clock()
        let (cache, directory) = makeCache(network: network, clock: clock)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try await cache.load(.repository)
        let baseline = await network.calls.count
        await network.setFailing(true)
        clock.advance(48 * 60 * 60)
        #expect(try await cache.load(.repository) == first)
        #expect(await network.calls.count == baseline + 1)

        // Within the retry interval the stale copy answers without touching the network.
        clock.advance(AndroidRepositoryManifestCache.failedRefreshRetryInterval - 1)
        #expect(try await cache.load(.repository) == first)
        #expect(await network.calls.count == baseline + 1)

        // Forcing ignores the back-off.
        _ = try await cache.load(.repository, force: true)
        #expect(await network.calls.count == baseline + 2)

        // Past the interval the fetch is tried again.
        clock.advance(AndroidRepositoryManifestCache.failedRefreshRetryInterval + 1)
        #expect(try await cache.load(.repository) == first)
        #expect(await network.calls.count == baseline + 3)
    }
}
