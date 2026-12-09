import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("iOS Simulator Application provider")
struct IOSSimulatorApplicationProviderTests {
    @Test("Lists user and system apps")
    func listsApplications() async throws {
        let executor = ApplicationCommandExecutor(outcomes: [
            .success(Self.listAppsPlist),
        ])
        let provider = try makeProvider(executor: executor)

        let applications = try await provider.listInstalledApplications()

        #expect(applications.map(\.applicationID).sorted() == ["com.apple.Preferences", "com.example.Sample"])
        #expect(applications.first(where: { $0.applicationID == "com.example.Sample" })?.isSystem == false)
        #expect(executor.commands.first?.arguments == ["simctl", "listapps", Self.udid])
    }

    @Test("Reads a running app from the guest launchd jobs, not a stopped or similar one")
    func runningFromLaunchd() {
        let jobs = """
        PID\tStatus\tLabel
        58563\t0\tUIKitApplication:com.apple.Preferences[5f57][rb-legacy]
        -\t0\tUIKitApplication:com.example.Stopped[1a2b][rb-legacy]
        58600\t0\tUIKitApplication:com.example.AppExtra[9c9c][rb-legacy]
        """
        #expect(IOSSimulatorApplicationProvider.isRunning("com.apple.Preferences", launchdJobs: jobs))
        #expect(!IOSSimulatorApplicationProvider.isRunning("com.example.Stopped", launchdJobs: jobs))
        #expect(!IOSSimulatorApplicationProvider.isRunning("com.example.App", launchdJobs: jobs))
        #expect(!IOSSimulatorApplicationProvider.isRunning("com.example.Missing", launchdJobs: jobs))
    }

    @Test("Maps lifecycle operations to bounded simctl commands")
    func lifecycleCommands() async throws {
        let executor = ApplicationCommandExecutor(outcomes: Array(repeating: .success(""), count: 7))
        let provider = try makeProvider(executor: executor)

        try await provider.uninstallApplication("com.example.Sample")
        try await provider.launchApplication(
            "com.example.Sample",
            options: .init(relaunch: true, arguments: ["--uitest"])
        )
        try await provider.terminateApplication("com.example.Sample")
        try await provider.openURL(try #require(URL(string: "sample://profile")))

        #expect(executor.commands.map(\.arguments) == [
            ["simctl", "uninstall", Self.udid, "com.example.Sample"],
            ["simctl", "terminate", Self.udid, "com.example.Sample"],
            ["simctl", "launch", Self.udid, "com.example.Sample", "--uitest"],
            ["simctl", "terminate", Self.udid, "com.example.Sample"],
            ["simctl", "openurl", Self.udid, "sample://profile"],
        ])
    }

    @Test("Reads a declared bundle icon as bounded binary data")
    func readsApplicationIcon() async throws {
        let bundle = try TemporaryIOSApplicationBundle(
            iconName: "AppIcon60x60",
            iconData: Self.png(suffix: [1])
        )
        defer { bundle.remove() }
        let executor = ApplicationCommandExecutor(outcomes: [
            .success(try Self.listAppsPlist(bundlePath: bundle.url.path)),
        ])
        let provider = try makeProvider(executor: executor)

        let icon = try await provider.applicationIcon("com.example.Sample")

        #expect(icon.descriptor.availability == .available)
        #expect(icon.descriptor.mediaType == "image/png")
        #expect(icon.descriptor.byteCount == icon.data?.count)
        #expect(icon.descriptor.sha256 == icon.descriptor.revision)
        #expect(executor.commands.map(\.arguments) == [
            ["simctl", "listapps", Self.udid],
        ])
    }

    @Test("Changed bundle icon metadata invalidates the session cache")
    func iconRevisionInvalidation() async throws {
        let bundle = try TemporaryIOSApplicationBundle(
            iconName: "AppIcon60x60",
            iconData: Self.png(suffix: [1])
        )
        defer { bundle.remove() }
        let inventory = try Self.listAppsPlist(bundlePath: bundle.url.path)
        let executor = ApplicationCommandExecutor(outcomes: [
            .success(inventory),
            .success(inventory),
        ])
        let provider = try makeProvider(executor: executor)
        let first = try await provider.applicationIcon("com.example.Sample")
        try Self.png(suffix: [2, 3]).write(to: bundle.iconURL, options: .atomic)

        let second = try await provider.applicationIcon("com.example.Sample")

        #expect(first.descriptor.revision != second.descriptor.revision)
        #expect(first.data != second.data)
    }

    @Test("Oversized and absent icon assets return typed unavailability")
    func boundedAndUnavailableIcons() async throws {
        let oversized = try TemporaryIOSApplicationBundle(
            iconName: "AppIcon60x60",
            iconData: Data(
                repeating: 0x89,
                count: ApplicationIconLimits.maximumPayloadBytes + 1
            )
        )
        defer { oversized.remove() }
        let missing = try TemporaryIOSApplicationBundle(iconName: nil, iconData: nil)
        defer { missing.remove() }
        let executor = ApplicationCommandExecutor(outcomes: [
            .success(try Self.listAppsPlist(bundlePath: oversized.url.path)),
            .success(try Self.listAppsPlist(bundlePath: missing.url.path)),
        ])
        let provider = try makeProvider(executor: executor)

        let oversizedIcon = try await provider.applicationIcon("com.example.Sample")
        let missingIcon = try await provider.applicationIcon("com.example.Sample")

        #expect(oversizedIcon.descriptor.availability == .unavailable(.payloadTooLarge))
        #expect(missingIcon.descriptor.availability == .unavailable(.iconNotDeclared))
        #expect(oversizedIcon.data == nil)
        #expect(missingIcon.data == nil)
    }

    @Test("A stale application identifier returns typed unavailability")
    func iconForUninstalledApplication() async throws {
        let executor = ApplicationCommandExecutor(outcomes: [
            .success(Self.listAppsPlist),
        ])
        let provider = try makeProvider(executor: executor)

        let icon = try await provider.applicationIcon("com.example.Missing")

        #expect(icon.descriptor.availability == .unavailable(.applicationNotInstalled))
    }

    @Test("Terminate is idempotent only for the native already-stopped result")
    func terminateIdempotence() async throws {
        let executor = ApplicationCommandExecutor(outcomes: [
            .failure("The request was denied because the application is not currently running"),
        ])
        let provider = try makeProvider(executor: executor)
        try await provider.terminateApplication("com.example.Sample")
    }

    @Test("Installs a simulator .app through simctl")
    func installsSimulatorBundle() async throws {
        let fixture = try InstallFixture(platform: "iPhoneSimulator")
        defer { fixture.remove() }
        let executor = ApplicationCommandExecutor(outcomes: [.success("")])
        let provider = try makeProvider(executor: executor)

        let applicationID = try await provider.installApplication(at: fixture.application)

        #expect(applicationID == "com.example.Sample")
        #expect(executor.commands.map(\.arguments) == [
            ["simctl", "install", Self.udid, fixture.application.path],
        ])
    }

    @Test("Installs the .app an .ipa carries under Payload")
    func installsArchive() async throws {
        let fixture = try InstallFixture(platform: "iPhoneSimulator")
        defer { fixture.remove() }
        let executor = ApplicationCommandExecutor(outcomes: [
            .extract(fixture.extracted),
            .success(""),
        ])
        let provider = try makeProvider(executor: executor)

        let applicationID = try await provider.installApplication(at: fixture.archive)

        // Read from the extracted Payload app, before the extraction is removed.
        #expect(applicationID == "com.example.Sample")
        let commands = executor.commands
        #expect(commands.count == 2)
        #expect(commands.first?.executable == "/usr/bin/ditto")
        #expect(commands.first?.arguments.prefix(3) == ["-x", "-k", fixture.archive.path])
        let extraction = try #require(commands.first?.arguments.last)
        let installed = try #require(commands.last?.arguments)
        #expect(installed.prefix(3) == ["simctl", "install", Self.udid])
        // The temporary folder may come back through /private; the extraction is what counts.
        #expect(installed.last?.hasSuffix(
            URL(fileURLWithPath: extraction).lastPathComponent + "/Payload/Sample.app"
        ) == true)
        // The extraction is temporary: it is gone once the install returns.
        #expect(!FileManager.default.fileExists(atPath: extraction))
    }

    @Test("Refuses a device build before simctl, as .app or inside an .ipa")
    func refusesDeviceBuild() async throws {
        let fixture = try InstallFixture(platform: "iPhoneOS")
        defer { fixture.remove() }
        let executor = ApplicationCommandExecutor(outcomes: [.extract(fixture.extracted)])
        let provider = try makeProvider(executor: executor)

        let bundleError = await #expect(throws: TrailError.self) {
            try await provider.installApplication(at: fixture.application)
        }
        let archiveError = await #expect(throws: TrailError.self) {
            try await provider.installApplication(at: fixture.archive)
        }

        #expect(bundleError?.code == .invalidArgument)
        #expect(bundleError?.reason == "device_build")
        #expect(archiveError?.reason == "device_build")
        #expect(executor.commands.map(\.executable) == ["/usr/bin/ditto"])
    }

    @Test("Names what is wrong with an artifact it cannot install")
    func refusesUnusableArtifacts() async throws {
        let fixture = try InstallFixture(platform: "iPhoneSimulator")
        defer { fixture.remove() }
        let empty = fixture.root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let executor = ApplicationCommandExecutor(outcomes: [.extract(empty)])
        let provider = try makeProvider(executor: executor)

        let unsupported = await #expect(throws: TrailError.self) {
            try await provider.installApplication(at: fixture.root.appendingPathComponent("Sample.apk"))
        }
        let missing = await #expect(throws: TrailError.self) {
            try await provider.installApplication(at: fixture.root.appendingPathComponent("Missing.app"))
        }
        let withoutApplication = await #expect(throws: TrailError.self) {
            try await provider.installApplication(at: fixture.archive)
        }

        #expect(unsupported?.reason == "unsupported_artifact")
        #expect(missing?.reason == "artifact_missing")
        #expect(withoutApplication?.reason == "archive_without_application")
        #expect(!executor.commands.contains { $0.arguments.contains("install") })
    }

    private func makeProvider(
        executor: ApplicationCommandExecutor
    ) throws -> IOSSimulatorApplicationProvider {
        IOSSimulatorApplicationProvider(
            deviceID: try DeviceID(validating: "ios-simulator:\(Self.udid)"),
            xcrunPath: "/usr/bin/xcrun",
            commandExecutor: executor
        )
    }

    private static let udid = "11111111-2222-3333-4444-555555555555"
    private static let listAppsPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>com.example.Sample</key><dict>
        <key>CFBundleDisplayName</key><string>Sample</string>
        <key>ApplicationType</key><string>User</string>
        <key>Path</key><string>/Applications/Sample.app</string>
      </dict>
      <key>com.apple.Preferences</key><dict>
        <key>CFBundleName</key><string>Settings</string>
        <key>ApplicationType</key><string>System</string>
      </dict>
    </dict></plist>
    """

    private static func listAppsPlist(bundlePath: String) throws -> String {
        let root: [String: Any] = [
            "com.example.Sample": [
                "CFBundleDisplayName": "Sample",
                "ApplicationType": "User",
                "Path": bundlePath,
            ],
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: root,
            format: .xml,
            options: 0
        )
        return try #require(String(data: data, encoding: .utf8))
    }

    private static func png(suffix: [UInt8]) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + suffix)
    }
}

private final class ApplicationCommandExecutor: SimulatorCommandExecuting, Sendable {
    enum Outcome: Sendable {
        case success(String)
        case failure(String)
        /// Stands in for `ditto -x`: copies a prepared tree into the destination argument.
        case extract(URL)
    }

    private struct State: Sendable {
        var outcomes: [Outcome]
        var commands: [SimulatorCommand] = []
    }

    private let state: Mutex<State>

    init(outcomes: [Outcome]) {
        state = Mutex(State(outcomes: outcomes))
    }

    var commands: [SimulatorCommand] { state.withLock { $0.commands } }

    func run(
        _ command: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        state.withLock { state in
            state.commands.append(command)
            let outcome = state.outcomes.removeFirst()
            switch outcome {
            case let .success(output):
                return SimulatorCommandResult(
                    termination: .exited(0),
                    standardOutput: output,
                    standardError: ""
                )
            case let .failure(error):
                return SimulatorCommandResult(
                    termination: .exited(1),
                    standardOutput: "",
                    standardError: error
                )
            case let .extract(source):
                let destination = URL(fileURLWithPath: command.arguments.last ?? "")
                let copied = Result {
                    for entry in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                        try FileManager.default.copyItem(
                            at: source.appendingPathComponent(entry),
                            to: destination.appendingPathComponent(entry)
                        )
                    }
                }
                return SimulatorCommandResult(
                    termination: .exited((try? copied.get()) == nil ? 1 : 0),
                    standardOutput: "",
                    standardError: ""
                )
            }
        }
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("Application provider tests do not start commands")
    }
}

private struct TemporaryIOSApplicationBundle {
    let url: URL
    let iconURL: URL

    init(iconName: String?, iconData: Data?) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ios-icon-tests-\(UUID().uuidString)", isDirectory: true)
        url = root.appendingPathComponent("Sample.app", isDirectory: true)
        iconURL = url.appendingPathComponent("AppIcon60x60@3x.png", isDirectory: false)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.Sample",
            "CFBundleDisplayName": "Sample",
        ]
        if let iconName {
            plist["CFBundleIcons"] = [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": [iconName],
                ],
            ]
        }
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .binary,
            options: 0
        )
        try plistData.write(to: url.appendingPathComponent("Info.plist"), options: .atomic)
        if let iconData {
            try iconData.write(to: iconURL, options: .atomic)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// A simulator-or-device `Sample.app`, the same app extracted as `Payload/Sample.app`, and a
/// stand-in `.ipa` file (the fake executor "extracts" the prepared tree).
private struct InstallFixture {
    let root: URL
    let application: URL
    let extracted: URL
    let archive: URL

    init(platform: String) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-ios-install-tests-\(UUID().uuidString)", isDirectory: true)
        application = root.appendingPathComponent("Sample.app", isDirectory: true)
        extracted = root.appendingPathComponent("extracted", isDirectory: true)
        archive = root.appendingPathComponent("Sample.ipa", isDirectory: false)
        let payloadApplication = extracted.appendingPathComponent("Payload/Sample.app", isDirectory: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": "com.example.Sample",
                "CFBundleSupportedPlatforms": [platform],
                "DTPlatformName": platform.lowercased(),
            ],
            format: .binary,
            options: 0
        )
        for bundle in [application, payloadApplication] {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            try plist.write(to: bundle.appendingPathComponent("Info.plist"))
        }
        try Data("PK".utf8).write(to: archive)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private extension TrailError {
    var reason: String? { details.first { $0.key == "reason" }?.value }
}

@Suite("iOS Simulator application details")
struct IOSSimulatorApplicationDetailsTests {
    @Test("URL schemes come from every URL type, without web schemes or repeats")
    func readsURLSchemes() {
        let plist: [String: Any] = ["CFBundleURLTypes": [
            ["CFBundleURLSchemes": ["trail-sample", "com.trail.sample"]],
            ["CFBundleURLSchemes": ["https", "trail-sample"]],
        ]]
        #expect(IOSSimulatorApplicationProvider.urlSchemes(infoPlist: plist) == ["trail-sample", "com.trail.sample"])
    }

    @Test("The home screen's apps come from every page, the dock and folders")
    func readsHomeScreen() {
        let iconState: [String: Any] = [
            "buttonBar": ["com.apple.mobilesafari", "com.apple.MobileSMS"],
            "iconLists": [[
                "com.apple.mobilecal",
                ["displayName": "Utilities", "iconLists": [["com.apple.Preferences"]], "listType": "folder"],
                ["iconType": "custom", "elements": [["containerBundleIdentifier": "com.apple.Maps"]]],
            ]],
        ]
        let ids = IOSSimulatorApplicationProvider.homeScreenApplicationIDs(iconState: iconState)
        for id in ["com.apple.mobilesafari", "com.apple.MobileSMS", "com.apple.mobilecal", "com.apple.Preferences", "com.apple.Maps"] {
            #expect(ids.contains(id))
        }
        #expect(!ids.contains("com.apple.CarPlayApp"))
    }

    @Test("DTXcode's four digits read as an Xcode version")
    func readsXcodeVersion() {
        #expect(IOSSimulatorApplicationProvider.xcodeVersion(dtXcode: "2620") == "26.2")
        #expect(IOSSimulatorApplicationProvider.xcodeVersion(dtXcode: "1501") == "15.0.1")
        #expect(IOSSimulatorApplicationProvider.xcodeVersion(dtXcode: "0941") == "9.4.1")
        #expect(IOSSimulatorApplicationProvider.xcodeVersion(dtXcode: "26") == nil)
        #expect(IOSSimulatorApplicationProvider.xcodeVersion(dtXcode: "abcd") == nil)
    }

    @Test("Entitlements: get-task-allow is a Debug build; applinks hosts are the link domains")
    func readsEntitlements() {
        let entitlements = SimulatorAppEntitlements(propertyList: [
            "get-task-allow": true,
            "com.apple.developer.associated-domains": [
                "applinks:app.example.com", "webcredentials:app.example.com", "applinks:go.example.com?mode=developer",
                "applinks:app.example.com?mode=developer",
            ],
        ])
        #expect(entitlements.debuggable == true)
        #expect(entitlements.linkDomains == ["app.example.com", "go.example.com"])
        #expect(SimulatorAppEntitlements(propertyList: [:]).debuggable == false)
    }

    @Test("A file that is not a Mach-O executable claims no build type")
    func unreadableExecutable() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-debug-\(UUID().uuidString)/App.app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try (["CFBundleExecutable": "App"] as NSDictionary).write(to: bundle.appendingPathComponent("Info.plist"))
        try Data().write(to: bundle.appendingPathComponent("App"))
        // A stale debug dylib on disk (a Release installed over a Debug) is never evidence.
        try Data().write(to: bundle.appendingPathComponent("App.debug.dylib"))
        #expect(SimulatorAppEntitlements.read(bundle: bundle).debuggable == nil)
    }

    @Test("Linked libraries come from the load commands of a real binary")
    func readsLinkedLibraries() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "/bin/ls"), options: .alwaysMapped)
        #expect(MachOReader.linkedLibraries(in: data).contains { $0.hasPrefix("/usr/lib/libSystem") })
    }

    @Test("The Mach-O reader finds a section in a universal system binary")
    func readsMachOSection() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "/bin/ls"), options: .alwaysMapped)
        let text = MachOReader.section(segment: "__TEXT", section: "__text", in: data)
        #expect((text?.count ?? 0) > 0)
        #expect(MachOReader.section(segment: "__TEXT", section: "__entitlements", in: data) == nil)
    }

    @Test("A malformed or hostile Mach-O answers nil instead of trapping")
    func rejectsMalformedMachO() {
        func littleEndian(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian, Array.init) }
        func bigEndian(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        func bigEndian(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        // A thin header claiming many commands with an absurd size.
        var thin = littleEndian(MH_MAGIC_64) + [UInt8](repeating: 0, count: 12) + littleEndian(1_000_000)
        thin += [UInt8](repeating: 0, count: 12) + littleEndian(UInt32(LC_SEGMENT_64)) + littleEndian(.max)
        // A universal header whose 64-bit slice offset and size overflow Int.
        let fat = bigEndian(FAT_MAGIC_64) + bigEndian(UInt32(1)) + bigEndian(UInt32(bitPattern: CPU_TYPE_ARM64))
            + [UInt8](repeating: 0, count: 4) + bigEndian(UInt64.max) + bigEndian(UInt64.max)
            + [UInt8](repeating: 0, count: 8)
        for sample in [Data(), Data([0xCF]), Data(thin), Data(fat)] {
            #expect(MachOReader.section(segment: "__TEXT", section: "__entitlements", in: sample) == nil)
        }
    }

    @Test("A bundle's size is the sum of its files")
    func measuresDirectory() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-size-\(UUID().uuidString)/App.app", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        #expect(IOSSimulatorApplicationProvider.directorySize(of: bundle) == 0)
    }
}
