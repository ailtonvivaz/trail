import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator

/// A temp SDK and AVD folder plus a hand-built manifest, shared by the detector and provider tests.
struct SetupSDKFixture {
    static let gigabyte: Int64 = 1_000_000_000

    let root: URL
    var sdk: URL { root.appendingPathComponent("sdk", isDirectory: true) }
    var avdHome: URL { root.appendingPathComponent("avd", isDirectory: true) }

    init() {
        root = makeSetupTempDirectory()
        try? FileManager.default.createDirectory(at: avdHome, withIntermediateDirectories: true)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    /// A manifest with the three packages; sizes can be overridden.
    static func manifest(
        toolsBytes: Int64 = 15_000_000,
        emulatorBytes: Int64 = 400_000_000,
        imageBytes: Int64 = 1_900_000_000,
        minEmulator: AndroidRepositoryRevision? = AndroidRepositoryRevision(major: 35, minor: 4, micro: 9)
    ) -> AndroidRepositoryManifest {
        func package(
            _ path: String, _ bytes: Int64, license: String,
            dependencies: [AndroidRepositoryDependency] = []
        ) -> AndroidRepositoryPackage {
            AndroidRepositoryPackage(
                path: path,
                revision: AndroidRepositoryRevision(major: 37, minor: 0, micro: 1),
                channel: AndroidRepositoryManifest.stableChannel,
                licenseID: license,
                dependencies: dependencies,
                archives: [
                    AndroidRepositoryArchive(
                        url: URL(string: "https://dl.google.com/android/repository/\(path.replacingOccurrences(of: ";", with: "_")).zip")!,
                        sizeBytes: bytes, sha1: String(repeating: "a", count: 40), hostOS: nil, hostArch: nil)
                ])
        }
        return AndroidRepositoryManifest(
            packages: [
                package("platform-tools", toolsBytes, license: "android-sdk-license"),
                package("emulator", emulatorBytes, license: "android-sdk-license"),
                package(
                    "system-images;android-36;google_apis;arm64-v8a", imageBytes,
                    license: "android-sdk-arm-dbt-license",
                    dependencies: minEmulator.map { [AndroidRepositoryDependency(path: "emulator", minRevision: $0)] } ?? []),
            ],
            licenses: ["android-sdk-license": "SDK terms", "android-sdk-arm-dbt-license": "ARM terms"])
    }

    func installPackage(
        _ relative: String,
        revision: String,
        dependencies: String? = nil,
        apiLevel: Int? = nil
    ) throws {
        let folder = sdk.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var text = "Pkg.Revision=\(revision)\n"
        if let dependencies { text += "Pkg.Dependencies=\(dependencies)\n" }
        if let apiLevel { text += "AndroidVersion.ApiLevel=\(apiLevel)\n" }
        try text.write(to: folder.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
    }

    static let imageFolder = "system-images/android-36/google_apis/arm64-v8a"

    func acceptLicenses() throws {
        try AndroidLicenseStore().accept(["android-sdk-license", "android-sdk-arm-dbt-license"], sdkRoot: sdk)
    }

    /// A complete AVD (`.ini` + folder with `config.ini` naming `sysdir`).
    func writeAVD(_ name: String, sysdir: String = "system-images/android-36/google_apis/arm64-v8a/") throws {
        let folder = avdHome.appendingPathComponent("\(name).avd", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "image.sysdir.1=\(sysdir)\nhw.device.name=pixel_9\n"
            .write(to: folder.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        try "path=\(folder.path)\ntarget=android-36\n"
            .write(to: avdHome.appendingPathComponent("\(name).ini"), atomically: true, encoding: .utf8)
    }

    /// An `.ini` whose folder is gone (the orphan this machine has).
    func writeOrphanINI(_ name: String) throws {
        try "path=\(avdHome.path)/\(name).avd\ntarget=android-36\n"
            .write(to: avdHome.appendingPathComponent("\(name).ini"), atomically: true, encoding: .utf8)
    }

    func detector(
        hasSDK: Bool = true,
        manifest: AndroidRepositoryManifest? = SetupSDKFixture.manifest(),
        running: String? = nil,
        free: Int64? = 100 * SetupSDKFixture.gigabyte,
        adb: AndroidAdbPresence = .none
    ) -> AndroidSetupDetector {
        let sdk = sdk
        return AndroidSetupDetector(
            sdkRoot: { hasSDK ? sdk : nil },
            defaultSDKRoot: sdk,
            avdHome: avdHome,
            manifest: { manifest },
            runningEmulator: { running },
            freeDiskBytes: { _ in free },
            adb: { adb }
        )
    }
}

@Suite("Android platform setup detector")
struct AndroidPlatformSetupDetectorTests {
    private func steps(_ entry: PlatformSetupEntry) -> [String] {
        entry.plan.map { "\($0.kind.rawValue):\($0.component ?? "-")" }
    }

    @Test("An empty Mac needs all three packages, both licenses and the device")
    func emptyMac() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false).detect()

        #expect(entry.platform == .android)
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .toolsMissing)
        #expect(
            steps(entry) == [
                "download:platform-tools", "install:platform-tools",
                "download:emulator", "install:emulator",
                "download:system-images;android-36;google_apis;arm64-v8a",
                "install:system-images;android-36;google_apis;arm64-v8a",
                "create_device:-",
            ])
        let downloads = entry.plan.filter { $0.kind == .download }.compactMap(\.downloadBytes)
        #expect(downloads == [15_000_000, 400_000_000, 1_900_000_000])
        #expect(entry.licenses.map(\.id) == ["android-sdk-license", "android-sdk-arm-dbt-license"])
        #expect(entry.licenses.allSatisfy { !$0.accepted })
        #expect(entry.system?.version == "16")
        #expect(entry.system?.installed == false)
        #expect(entry.device == PlatformDeviceFact(name: "Pixel 9", modelID: "pixel_9", exists: false))
        #expect(entry.plan.allSatisfy { $0.blockedBy == nil })
    }

    @Test("An adb in a real platform-tools folder (Homebrew cask) is present: no platform-tools download")
    func caskAdbIsPresent() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false, adb: .revisioned(path: "/opt/homebrew/bin/adb", revision: "37.0.1")).detect()

        #expect(!steps(entry).contains { $0.hasSuffix(":platform-tools") })
        #expect(steps(entry).first == "download:emulator")
        // Components: the Homebrew adb is reported with its path and revision, the emulator is missing.
        #expect(entry.components == [
            PlatformComponentFact(id: "platform-tools", installed: true, version: "37.0.1", path: "/opt/homebrew/bin/adb"),
            PlatformComponentFact(id: "emulator", installed: false),
        ])
        #expect(entry.reason == .toolsMissing)  // the emulator is still missing
        #expect(entry.licenses.map(\.id) == ["android-sdk-license", "android-sdk-arm-dbt-license"])
    }

    @Test("A loose adb that runs is used as is: no platform-tools download")
    func looseAdbIsPresent() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false, adb: .loose(path: "/usr/local/bin/adb")).detect()

        #expect(!steps(entry).contains { $0.hasSuffix(":platform-tools") })
        #expect(entry.components.first == PlatformComponentFact(
            id: "platform-tools", installed: true, path: "/usr/local/bin/adb"))
    }

    @Test("adbOnly plans platform-tools alone: no emulator, image or device, and only its license")
    func adbOnlyPlan() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false, adb: .none).detect(adbOnly: true)

        #expect(steps(entry) == ["download:platform-tools", "install:platform-tools"])
        #expect(entry.licenses.map(\.id) == ["android-sdk-license"])
        // The platform's own verdict is not narrowed.
        #expect(entry.reason == .toolsMissing)
    }

    @Test("adbOnly with adb already there has nothing to do")
    func adbOnlyWithAdbPresent() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false, adb: .loose(path: "/usr/local/bin/adb")).detect(adbOnly: true)

        #expect(entry.plan.isEmpty)
        #expect(entry.licenses.isEmpty)
    }

    @Test("A host adb that is missing or broken (.none) still downloads platform-tools")
    func noAdbDownloads() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false, adb: .none).detect()

        #expect(steps(entry).first == "download:platform-tools")
        #expect(entry.components == [
            PlatformComponentFact(id: "platform-tools", installed: false),
            PlatformComponentFact(id: "emulator", installed: false),
        ])
    }

    @Test("The SDK's own adb comes first: a host adb never changes the plan")
    func sdkAdbWins() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "36.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        let entry = await fixture.detector(adb: .revisioned(path: "/opt/homebrew/bin/adb", revision: "37.0.1")).detect()

        #expect(entry.toolchain?.version == "36.1.9")
        #expect(entry.components == [
            PlatformComponentFact(
                id: "platform-tools", installed: true, version: "36.0.0",
                path: fixture.sdk.appendingPathComponent("platform-tools/adb").path),
            PlatformComponentFact(
                id: "emulator", installed: true, version: "36.1.9",
                path: fixture.sdk.appendingPathComponent("emulator/emulator").path),
        ])
        #expect(!steps(entry).contains { $0.hasSuffix(":platform-tools") })
    }

    @Test("Other SDK without the emulator: the size is emulator plus image, or the emulator alone when the image exists")
    func foreignSDKSize() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.1")
        func total(_ entry: PlatformSetupEntry) -> Int64 {
            entry.plan.compactMap(\.downloadBytes).reduce(0, +)
        }

        let withoutImage = await fixture.detector().detect()
        #expect(total(withoutImage) == 400_000_000 + 1_900_000_000)

        try fixture.installPackage(SetupSDKFixture.imageFolder, revision: "1")
        let withImage = await fixture.detector().detect()
        #expect(total(withImage) == 400_000_000)
    }

    @Test("The disk peak counts what is installed so far plus the biggest zip and its extraction, and the margin")
    func peakDisk() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false).detect()
        let peaks = entry.plan.filter { $0.kind == .download }.compactMap(\.peakDiskBytes)
        let margin = AndroidSetupDetector.diskMarginBytes
        let toolsExtracted: Int64 = 15_000_000 * 23 / 10
        let emulatorExtracted: Int64 = 400_000_000 * 29 / 10
        #expect(
            peaks == [
                15_000_000 + toolsExtracted + margin,
                toolsExtracted + 400_000_000 + emulatorExtracted + margin,
                toolsExtracted + emulatorExtracted + 1_900_000_000 + 1_900_000_000 * 23 / 10 + margin,
            ])
    }

    @Test("This Mac's shape: tools and licenses present, no image, an orphan .ini -> only image and device")
    func thisMac() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        try fixture.acceptLicenses()
        try FileManager.default.createDirectory(
            at: fixture.sdk.appendingPathComponent("system-images"), withIntermediateDirectories: true)
        try fixture.writeOrphanINI("Pixel_Old")

        let entry = await fixture.detector().detect()

        #expect(entry.status == .needsAction)
        #expect(entry.reason == .runtimeMissing)
        #expect(
            steps(entry) == [
                "download:system-images;android-36;google_apis;arm64-v8a",
                "install:system-images;android-36;google_apis;arm64-v8a",
                "create_device:-",
            ])
        #expect(entry.licenses.isEmpty)
        #expect(entry.toolchain?.version == "36.1.9")
        #expect(entry.toolchain?.path == fixture.sdk.path)
        #expect(entry.device?.exists == false)
    }

    @Test("An emulator older than the image needs, with an emulator running, blocks its steps")
    func outdatedEmulatorRunning() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "34.2.1")
        try fixture.installPackage(
            SetupSDKFixture.imageFolder, revision: "5", dependencies: "emulator#35.4.9")
        try fixture.acceptLicenses()
        try fixture.writeAVD("Trail_Pixel_9")

        let entry = await fixture.detector(running: "emulator-5554").detect()

        #expect(entry.reason == .toolsOutdated)
        #expect(steps(entry) == ["download:emulator", "install:emulator"])
        #expect(entry.plan.allSatisfy { $0.blockedBy == .deviceInUse(deviceID: "emulator-5554") })
        #expect(entry.licenses.map(\.id) == [])
    }

    @Test("An outdated emulator with nothing running plans the update unblocked; the minimum can come from the manifest")
    func outdatedEmulatorIdle() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "34.2.1")
        try fixture.acceptLicenses()
        // No image installed: the requirement comes from the manifest dependency.
        let entry = await fixture.detector().detect()
        #expect(steps(entry).prefix(2) == ["download:emulator", "install:emulator"])
        #expect(entry.plan.allSatisfy { $0.blockedBy == nil })
        #expect(entry.reason != .runtimeMissing)
    }

    @Test("Everything installed and an AVD on the image is ready")
    func ready() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        try fixture.installPackage(SetupSDKFixture.imageFolder, revision: "5", dependencies: "emulator#35.4.9")
        try fixture.writeAVD("Trail_Pixel_9")

        let entry = await fixture.detector().detect()

        #expect(entry.status == .ready)
        #expect(entry.reason == nil)
        #expect(entry.plan.isEmpty)
        #expect(entry.system?.installed == true)
        #expect(entry.device == PlatformDeviceFact(name: "Trail_Pixel_9", modelID: "pixel_9", exists: true))
    }

    @Test("An AVD on another supported API is ready even without the default image")
    func avdOnOtherSupportedAPI() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        try fixture.installPackage("system-images/android-37/google_apis/arm64-v8a", revision: "1", apiLevel: 37)
        try fixture.writeAVD("Wallet_Android", sysdir: "system-images/android-37/google_apis/arm64-v8a/")

        let entry = await fixture.detector().detect()
        #expect(entry.status == .ready)
        #expect(entry.reason == nil)
        #expect(entry.plan.isEmpty)
        #expect(entry.licenses.isEmpty)
        #expect(entry.system == PlatformSystemFact(name: "Android", version: "API 37", build: "37", installed: true))
        #expect(entry.device == PlatformDeviceFact(name: "Wallet_Android", modelID: "pixel_9", exists: true))
    }

    @Test("An AVD on another supported API is ready when the default image is also installed")
    func avdOnOtherSupportedAPIWithDefaultImage() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        try fixture.installPackage(SetupSDKFixture.imageFolder, revision: "5")
        try fixture.installPackage("system-images/android-35/google_apis/arm64-v8a", revision: "5")
        try fixture.writeAVD("Old_35", sysdir: "system-images/android-35/google_apis/arm64-v8a/")

        let entry = await fixture.detector().detect()
        #expect(entry.status == .ready)
        #expect(entry.reason == nil)
        #expect(entry.plan.isEmpty)
        #expect(entry.system == PlatformSystemFact(name: "Android", version: "15", build: "35", installed: true))
        #expect(entry.device == PlatformDeviceFact(name: "Old_35", modelID: "pixel_9", exists: true))
    }

    @Test("An AVD on a preview folder with AndroidVersion.ApiLevel >= 26 is ready")
    func avdOnPreviewFolderWithAPILevel() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        try fixture.installPackage(
            "system-images/android-Baklava/google_apis/arm64-v8a", revision: "1", apiLevel: 36)
        try fixture.writeAVD("Preview_AVD", sysdir: "system-images/android-Baklava/google_apis/arm64-v8a/")

        let entry = await fixture.detector().detect()
        #expect(entry.status == .ready)
        #expect(entry.system == PlatformSystemFact(name: "Android", version: "16", build: "36", installed: true))
        #expect(entry.device == PlatformDeviceFact(name: "Preview_AVD", modelID: "pixel_9", exists: true))
    }

    @Test("An AVD below the minimum supported API (26) does not count")
    func avdBelowMinimumAPI() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        try fixture.installPackage(SetupSDKFixture.imageFolder, revision: "5")
        try fixture.installPackage("system-images/android-25/google_apis/arm64-v8a", revision: "1", apiLevel: 25)
        try fixture.writeAVD("Too_Old_25", sysdir: "system-images/android-25/google_apis/arm64-v8a/")

        let entry = await fixture.detector().detect()
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .deviceMissing)
        #expect(steps(entry) == ["create_device:-"])
    }

    @Test("An AVD on another API checks emulator compatibility against its own image")
    func avdOnOtherAPIUsesOwnEmulatorRequirement() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "34.2.1")
        try fixture.installPackage(
            "system-images/android-35/google_apis/arm64-v8a", revision: "5", dependencies: "emulator#34.0.0")
        try fixture.writeAVD("Stable_35", sysdir: "system-images/android-35/google_apis/arm64-v8a/")

        let compatible = await fixture.detector().detect()
        #expect(compatible.status == .ready)
        #expect(compatible.plan.isEmpty)

        try fixture.installPackage(
            "system-images/android-35/google_apis/arm64-v8a", revision: "6", dependencies: "emulator#35.4.9")
        let outdated = await fixture.detector().detect()
        #expect(outdated.status == .needsAction)
        #expect(outdated.reason == .toolsOutdated)
        #expect(steps(outdated) == ["download:emulator", "install:emulator"])
    }

    @Test("Too little free disk blocks the steps that do not fit")
    func diskShort() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let free = 4 * SetupSDKFixture.gigabyte
        let entry = await fixture.detector(hasSDK: false, free: free).detect()

        let blocked = entry.plan.filter { $0.blockedBy != nil }
        #expect(!blocked.isEmpty)
        for step in blocked {
            guard case let .insufficientDisk(need, freeBytes)? = step.blockedBy else {
                Issue.record("expected insufficientDisk, got \(String(describing: step.blockedBy))")
                continue
            }
            #expect(freeBytes == free)
            #expect(need == step.peakDiskBytes)
            #expect(need > free)
        }
        // Platform-tools alone fits.
        #expect(entry.plan.first?.blockedBy == nil)
    }

    @Test("Without the manifest the reason and plan stay, sizes are unknown and licenses fall back to the known ids")
    func manifestUnavailable() async {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        let entry = await fixture.detector(hasSDK: false, manifest: nil).detect()

        #expect(entry.reason == .toolsMissing)
        #expect(entry.plan.count == 7)
        #expect(entry.plan.allSatisfy { $0.downloadBytes == nil && $0.peakDiskBytes == nil && $0.blockedBy == nil })
        #expect(entry.licenses.map(\.id) == ["android-sdk-license", "android-sdk-arm-dbt-license"])
    }

    @Test("The requested API picks the image")
    func requestedAPI() async throws {
        let fixture = SetupSDKFixture()
        defer { fixture.cleanup() }
        try fixture.installPackage("platform-tools", revision: "37.0.0")
        try fixture.installPackage("emulator", revision: "36.1.9")
        let entry = await fixture.detector().detect(apiLevel: 35)
        #expect(entry.system?.version == "15")
        #expect(entry.plan.first?.component == "system-images;android-35;google_apis;arm64-v8a")
    }
}
