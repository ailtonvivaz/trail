import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// Trimmed samples captured from a Mac with Xcode 27.2.
private enum Samples {
    static let matchList = #"""
    {
      "appletvos27.2" : {
        "chosenRuntimeBuild" : "24K117", "defaultBuild" : "24K117",
        "platform" : "com.apple.platform.appletvos", "sdkVersion" : "27.2"
      },
      "iphoneos27.2" : {
        "chosenRuntimeBuild" : "24B114", "defaultBuild" : "24B113",
        "platform" : "com.apple.platform.iphoneos", "sdkBuild" : "24B113", "sdkVersion" : "27.2"
      }
    }
    """#

    static let runtimeListReady = #"""
    {
      "0DF395DE-B181-4821-9511-F3481B41C871" : {
        "build" : "24B114", "identifier" : "0DF395DE-B181-4821-9511-F3481B41C871",
        "kind" : "Patchable Cryptex Disk Image",
        "platformIdentifier" : "com.apple.platform.iphonesimulator",
        "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2",
        "sizeBytes" : 8311163745, "state" : "Ready", "version" : "27.2"
      },
      "E1229531-CE81-4D6A-A9F8-DA619132C923" : {
        "build" : "24B91016s", "platformIdentifier" : "com.apple.platform.iphonesimulator",
        "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4",
        "state" : "Ready", "version" : "27.2"
      }
    }
    """#

    static let runtimeListEmpty = "{}"

    static let simctlRuntimesInstalled = #"""
    {
      "runtimes" : [
        {
          "isAvailable" : true, "version" : "27.2", "buildversion" : "24B114",
          "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name" : "iOS 27.2",
          "supportedDeviceTypes" : [
            { "name" : "iPhone 18 Pro", "productFamily" : "iPhone",
              "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" },
            { "name" : "iPhone 18 Pro Max", "productFamily" : "iPhone",
              "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max" },
            { "name" : "iPhone 17 Pro", "productFamily" : "iPhone",
              "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" }
          ]
        }
      ]
    }
    """#

    static let simctlRuntimesEmpty = #"{ "runtimes" : [] }"#

    static let devicesWithOne = #"""
    {
      "devices" : {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4" : [],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : [
          {
            "udid" : "FBA8F2F1-FDF6-4A47-8384-62624DF12EE6", "isAvailable" : true,
            "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            "state" : "Booted", "name" : "iPhone 18 Pro Example"
          }
        ]
      }
    }
    """#

    static let devicesNone = #"{ "devices" : { "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : [] } }"#

    static let runtimeListOtherIOS = #"""
    {
      "11111111-1111-1111-1111-111111111111" : {
        "build" : "23E246", "identifier" : "11111111-1111-1111-1111-111111111111",
        "kind" : "Patchable Cryptex Disk Image",
        "platformIdentifier" : "com.apple.platform.iphonesimulator",
        "runtimeIdentifier" : "com.apple.CoreSimulator.SimRuntime.iOS-26-4",
        "sizeBytes" : 7800000000, "state" : "Ready", "version" : "26.4"
      }
    }
    """#

    static let simctlRuntimesOtherIOS = #"""
    {
      "runtimes" : [
        {
          "isAvailable" : true, "version" : "26.4", "buildversion" : "23E246",
          "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-26-4", "name" : "iOS 26.4",
          "supportedDeviceTypes" : [
            { "name" : "iPhone 17 Pro", "productFamily" : "iPhone",
              "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" }
          ]
        }
      ]
    }
    """#

    static let devicesOtherIOS = #"""
    {
      "devices" : {
        "com.apple.CoreSimulator.SimRuntime.iOS-26-4" : [
          {
            "udid" : "11111111-2222-3333-4444-555555555555", "isAvailable" : true,
            "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
            "state" : "Shutdown", "name" : "iPhone 17 Pro"
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : []
      }
    }
    """#

    static let devicesUnavailableAndNonIOS = #"""
    {
      "devices" : {
        "com.apple.CoreSimulator.SimRuntime.iOS-26-4" : [
          {
            "udid" : "11111111-2222-3333-4444-555555555555", "isAvailable" : false,
            "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
            "state" : "Shutdown", "name" : "Unavailable iPhone"
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.tvOS-27-2" : [
          {
            "udid" : "22222222-2222-3333-4444-555555555555", "isAvailable" : true,
            "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K",
            "state" : "Shutdown", "name" : "Apple TV 4K"
          }
        ]
      }
    }
    """#

    static let deviceTypes = #"""
    {
      "devicetypes" : [
        { "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
          "minRuntimeVersion" : 1769472, "maxRuntimeVersion" : 4294967295, "name" : "iPhone 18 Pro" },
        { "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro-Max",
          "minRuntimeVersion" : 1769472, "maxRuntimeVersion" : 4294967295, "name" : "iPhone 18 Pro Max" },
        { "productFamily" : "iPhone", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
          "minRuntimeVersion" : 1703936, "maxRuntimeVersion" : 4294967295, "name" : "iPhone 17 Pro" },
        { "productFamily" : "iPad", "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPad-Pro",
          "minRuntimeVersion" : 1769472, "maxRuntimeVersion" : 4294967295, "name" : "iPad Pro" }
      ]
    }
    """#

    static let indexPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>refreshInterval</key><integer>86400</integer>
      <key>downloadables</key><array>
        <dict>
          <key>platform</key><string>com.apple.platform.iphoneos</string>
          <key>simulatorVersion</key><dict>
            <key>buildUpdate</key><string>24B114</string><key>version</key><string>27.2</string></dict>
          <key>fileSize</key><integer>8321588736</integer>
          <key>architectures</key><array><string>arm64</string></array>
        </dict>
        <dict>
          <key>platform</key><string>com.apple.platform.appletvos</string>
          <key>simulatorVersion</key><dict>
            <key>buildUpdate</key><string>24K117</string><key>version</key><string>27.2</string></dict>
          <key>fileSize</key><integer>5000000000</integer>
        </dict>
      </array>
    </dict></plist>
    """
}

private struct FakeRunner: XcodeToolRunning {
    var outputs: [String: String]

    func run(_ invocation: XcodeToolInvocation, timeoutSeconds: Double) async throws -> XcodeToolOutput {
        let key = invocation.arguments.joined(separator: " ")
        guard let stdout = outputs[key] else {
            return XcodeToolOutput(exitCode: 1, standardOutput: "", standardError: "no fake for \(key)")
        }
        return XcodeToolOutput(exitCode: 0, standardOutput: stdout, standardError: "")
    }
}

private struct FakeFetcher: SimulatorIndexFetching {
    var data: Data
    func fetch() async throws -> Data { data }
}

private struct FakeDisk: HostDiskSpaceReading {
    var freeBytes: Int64
    func read() -> HostDiskSpace? { HostDiskSpace(freeBytes: freeBytes, volume: "/") }
}

@Suite("iOS platform setup detection")
struct IOSPlatformSetupDetectionTests {
    private static let toolchain = IOSSimulatorToolchain(
        developerDirectory: "/Applications/Xcode.app/Contents/Developer",
        xcodeVersion: "27.2",
        xcodeBuildVersion: "27B48",
        version: IOSSimulatorVersion(major: 27, minor: 2),
        simulatorKitPath: "/Applications/Xcode.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
        selection: .xcodeSelect
    )

    private func provider(
        outputs: [String: String],
        free: Int64 = 100_000_000_000,
        toolchain: IOSPlatformSetupProvider.ToolchainResolution = .success(IOSPlatformSetupDetectionTests.toolchain)
    ) -> IOSPlatformSetupProvider {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-setup-\(UUID().uuidString)")
            .appendingPathComponent("simulator-index.plist")
        return IOSPlatformSetupProvider(
            toolchain: { toolchain },
            index: SimulatorDownloadIndex(
                cacheFile: cache,
                fetcher: FakeFetcher(data: Data(Samples.indexPlist.utf8))
            ),
            runner: FakeRunner(outputs: outputs),
            disk: FakeDisk(freeBytes: free),
            deviceSetChanges: { AsyncStream { $0.finish() } }
        )
    }

    private static func outputs(
        images: String,
        runtimes: String,
        devices: String = Samples.devicesNone
    ) -> [String: String] {
        [
            "simctl runtime match list -j": Samples.matchList,
            "simctl runtime list -j": images,
            "simctl list -j runtimes": runtimes,
            "simctl list -j devices": devices,
            "simctl list -j devicetypes": Samples.deviceTypes,
        ]
    }

    @Test("Runtime and simulator present: ready")
    func ready() async {
        let entry = await provider(outputs: Self.outputs(
            images: Samples.runtimeListReady,
            runtimes: Samples.simctlRuntimesInstalled,
            devices: Samples.devicesWithOne
        )).detect()
        #expect(entry.status == .ready)
        #expect(entry.reason == nil)
        #expect(entry.plan.isEmpty)
        #expect(entry.toolchain?.version == "27.2")
        #expect(entry.system == PlatformSystemFact(name: "iOS", version: "27.2", build: "24B114", installed: true))
        #expect(entry.device?.name == "iPhone 18 Pro Example")
        #expect(entry.device?.exists == true)
        #expect(entry.components == [
            PlatformComponentFact(
                id: "xcode", installed: true, version: "27.2",
                path: "/Applications/Xcode.app/Contents/Developer"),
            PlatformComponentFact(id: "runtime", installed: true, version: "27.2"),
        ])
    }

    @Test("No runtime: runtime_missing with the matched build's size")
    func runtimeMissing() async {
        let entry = await provider(outputs: Self.outputs(
            images: Samples.runtimeListEmpty,
            runtimes: Samples.simctlRuntimesEmpty
        )).detect()
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .runtimeMissing)
        #expect(entry.system?.build == "24B114")
        #expect(entry.system?.installed == false)
        #expect(entry.components.map(\.id) == ["xcode", "runtime"])
        #expect(entry.components.last?.installed == false)
        #expect(entry.plan.map(\.kind) == [.download, .install, .createDevice])
        #expect(entry.plan.first?.downloadBytes == 8_321_588_736)
        #expect(entry.plan.first?.blockedBy == nil)
        #expect(entry.device?.name == "iPhone 18 Pro")
        #expect(entry.device?.modelID == "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro")
    }

    @Test("Runtime without a simulator: device_missing")
    func deviceMissing() async {
        let entry = await provider(outputs: Self.outputs(
            images: Samples.runtimeListReady,
            runtimes: Samples.simctlRuntimesInstalled
        )).detect()
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .deviceMissing)
        #expect(entry.plan.map(\.kind) == [.createDevice])
        #expect(entry.device == PlatformDeviceFact(
            name: "iPhone 18 Pro",
            modelID: "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            exists: false
        ))
    }

    @Test("A simulator on another iOS runtime is ready even without the matched runtime")
    func readyWithSimulatorOnOtherRuntimeWithoutMatchedRuntime() async {
        let entry = await provider(outputs: Self.outputs(
            images: Samples.runtimeListOtherIOS,
            runtimes: Samples.simctlRuntimesOtherIOS,
            devices: Samples.devicesOtherIOS
        )).detect()
        #expect(entry.status == .ready)
        #expect(entry.reason == nil)
        #expect(entry.plan.isEmpty)
        #expect(entry.system == PlatformSystemFact(name: "iOS", version: "26.4", build: "23E246", installed: true))
        #expect(entry.device == PlatformDeviceFact(
            name: "iPhone 17 Pro",
            modelID: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
            exists: true
        ))
        #expect(entry.components == [
            PlatformComponentFact(
                id: "xcode", installed: true, version: "27.2",
                path: "/Applications/Xcode.app/Contents/Developer"),
            PlatformComponentFact(id: "runtime", installed: true, version: "26.4"),
        ])
        #expect(entry.catalog?.systems.contains(where: { $0.version == "26.4" && $0.installed }) == true)
    }

    @Test("A simulator on another iOS runtime is ready when the matched runtime has no devices")
    func readyWithSimulatorOnOtherRuntimeWhenMatchedHasNone() async {
        let combinedRuntimes = #"""
        {
          "runtimes" : [
            {
              "isAvailable" : true, "version" : "27.2", "buildversion" : "24B114",
              "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name" : "iOS 27.2",
              "supportedDeviceTypes" : [
                { "name" : "iPhone 18 Pro", "productFamily" : "iPhone",
                  "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro" }
              ]
            },
            {
              "isAvailable" : true, "version" : "26.4", "buildversion" : "23E246",
              "identifier" : "com.apple.CoreSimulator.SimRuntime.iOS-26-4", "name" : "iOS 26.4",
              "supportedDeviceTypes" : [
                { "name" : "iPhone 17 Pro", "productFamily" : "iPhone",
                  "identifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro" }
              ]
            }
          ]
        }
        """#
        let entry = await provider(outputs: Self.outputs(
            images: Samples.runtimeListReady,
            runtimes: combinedRuntimes,
            devices: Samples.devicesOtherIOS
        )).detect()
        #expect(entry.status == .ready)
        #expect(entry.reason == nil)
        #expect(entry.plan.isEmpty)
        #expect(entry.system == PlatformSystemFact(name: "iOS", version: "26.4", build: "23E246", installed: true))
        #expect(entry.device?.name == "iPhone 17 Pro")
    }

    @Test("Unavailable and non-iOS simulators do not count as ready")
    func unavailableAndNonIOSDoNotCount() async {
        let entry = await provider(outputs: Self.outputs(
            images: Samples.runtimeListEmpty,
            runtimes: Samples.simctlRuntimesEmpty,
            devices: Samples.devicesUnavailableAndNonIOS
        )).detect()
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .runtimeMissing)
    }

    @Test("An explicit build or system request still plans for that runtime when another iOS simulator exists")
    func explicitRequestStillPlansWhenOtherSimulatorExists() async {
        let subject = provider(outputs: Self.outputs(
            images: Samples.runtimeListOtherIOS,
            runtimes: Samples.simctlRuntimesOtherIOS,
            devices: Samples.devicesOtherIOS
        ))
        let byBuild = await subject.detect(requested: PlatformSetupRunInput(build: "24B114"))
        #expect(byBuild.status == .needsAction)
        #expect(byBuild.reason == .runtimeMissing)
        #expect(byBuild.system?.build == "24B114")

        let byVersion = await subject.detect(requested: PlatformSetupRunInput(systemVersion: "27.2"))
        #expect(byVersion.status == .needsAction)
        #expect(byVersion.reason == .runtimeMissing)
        #expect(byVersion.system?.build == "24B114")
    }

    @Test("Short disk blocks the download: peak is 1.1× the size plus 2 GB")
    func diskShort() async {
        let entry = await provider(
            outputs: Self.outputs(images: Samples.runtimeListEmpty, runtimes: Samples.simctlRuntimesEmpty),
            free: 9_000_000_000
        ).detect()
        let peak: Int64 = 8_321_588_736 * 11 / 10 + 2_000_000_000
        #expect(entry.plan.first?.peakDiskBytes == peak)
        #expect(entry.plan.first?.blockedBy == .insufficientDisk(needBytes: peak, freeBytes: 9_000_000_000))
    }

    @Test("No Xcode: xcode_not_installed without running any tool")
    func xcodeNotInstalled() async {
        let entry = await provider(outputs: [:], toolchain: .failure(.developerDirectoryUnavailable)).detect()
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .xcodeNotInstalled)
        #expect(entry.plan.isEmpty)
        #expect(entry.components == [PlatformComponentFact(id: "xcode", installed: false)])
    }

    @Test("An old Xcode is xcode_unsupported and an old macOS is macos_unsupported")
    func unsupported() async {
        let old = await provider(
            outputs: [:],
            toolchain: .failure(.xcodeTooOld(version: "26.1", developerDirectory: "/x/Contents/Developer"))
        ).detect()
        #expect(old.reason == .xcodeUnsupported)
        #expect(old.toolchain?.version == "26.1")
        let host = await provider(outputs: [:], toolchain: .failure(.macOSTooOld(version: "15.0.0"))).detect()
        #expect(host.reason == .macOSUnsupported)
        #expect(host.status == .unsupported)
    }

    @Test("The default model is the newest Pro, never Max, whatever the list order")
    func defaultModel() {
        func type(_ name: String, _ family: String = "iPhone") -> IOSSetupProbe.DeviceTypeRef {
            .init(name: name, identifier: "id.\(name)", productFamily: family)
        }
        let shuffled = [
            type("iPhone 17 Pro"), type("iPhone 18 Pro Max"), type("iPhone 18 Pro"),
            type("iPhone Air"), type("iPad Pro", "iPad"),
        ]
        #expect(IOSSetupProbe.defaultDeviceType(shuffled)?.name == "iPhone 18 Pro")
        #expect(IOSSetupProbe.defaultDeviceType([type("iPhone Duo")])?.name == "iPhone Duo")
        #expect(IOSSetupProbe.defaultDeviceType([type("iPad Pro", "iPad")]) == nil)
    }

    @Test("The index is cached and reused within its refresh interval")
    func indexCache() async {
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-setup-\(UUID().uuidString)")
            .appendingPathComponent("simulator-index.plist")
        let first = SimulatorDownloadIndex(cacheFile: cache, fetcher: FakeFetcher(data: Data(Samples.indexPlist.utf8)))
        #expect(await first.downloadable(forBuild: "24B114")?.fileSize == 8_321_588_736)
        // A fetcher that returns garbage proves the second read came from the fresh cache.
        let second = SimulatorDownloadIndex(cacheFile: cache, fetcher: FakeFetcher(data: Data("garbage".utf8)))
        #expect(await second.downloadable(forBuild: "24B114")?.fileSize == 8_321_588_736)
        #expect(await second.downloadable(forBuild: "nope") == nil)
    }

    @Test("A system lists only the models its version runs; the catalog lists every model")
    func modelsPerSystem() throws {
        let types = try JSONDecoder().decode(
            IOSSetupProbe.DeviceTypeList.self, from: Data(Samples.deviceTypes.utf8)
        )
        let prefix = "com.apple.CoreSimulator.SimDeviceType."
        #expect(IOSSetupCatalog.allModels(types: types).count == 4)
        #expect(IOSSetupCatalog.modelIDs(version: "27.2", runtime: nil, types: types)?.sorted() == [
            "iPad-Pro", "iPhone-17-Pro", "iPhone-18-Pro", "iPhone-18-Pro-Max",
        ].map { prefix + $0 })
        #expect(IOSSetupCatalog.modelIDs(version: "26.4", runtime: nil, types: types) == [prefix + "iPhone-17-Pro"])
        #expect(IOSSetupCatalog.modelIDs(version: "26.4", runtime: nil, types: nil) == nil)
    }
}
