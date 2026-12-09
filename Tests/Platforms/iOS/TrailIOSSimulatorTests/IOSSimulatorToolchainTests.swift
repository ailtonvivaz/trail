import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// One installed Xcode, as the fakes below see it.
private struct FakeXcode {
    enum Layout {
        /// Xcode 27: `Contents/SharedFrameworks`.
        case shared
        /// Xcode 26: `Contents/Developer/Library/PrivateFrameworks`.
        case developerPrivate
        /// SimulatorKit is in neither place.
        case none
    }

    let bundle: String
    let version: String?
    let build: String?
    var layout: Layout = .shared

    var developer: String { "\(bundle)/Contents/Developer" }
    var contents: String { "\(bundle)/Contents" }

    var xcodebuildPath: String { "\(developer)/usr/bin/xcodebuild" }

    var simulatorKitPath: String? {
        switch layout {
        case .shared: "\(contents)/SharedFrameworks/SimulatorKit.framework/SimulatorKit"
        case .developerPrivate:
            "\(contents)/Developer/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit"
        case .none: nil
        }
    }
}

private enum Fake {
    static let xcode27 = FakeXcode(bundle: "/Applications/Xcode-27.2.0.app", version: "27.2", build: "27B48")
    static let xcode26 = FakeXcode(
        bundle: "/Applications/Xcode-26.2.0.app",
        version: "26.2",
        build: "17C52",
        layout: .developerPrivate
    )
    static let xcode26_1 = FakeXcode(
        bundle: "/Applications/Xcode-26.1.0.app",
        version: "26.1",
        build: "17B60",
        layout: .developerPrivate
    )
    static let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)
    static let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 0)

    /// `selected` is what `xcode-select -p` reports; `installed` is what exists on disk. Only
    /// the active one is ever resolved, so the rest is there to prove it is not consulted.
    static func resolver(
        environment: [String: String] = [:],
        selected: String?,
        installed: [FakeXcode],
        os: OperatingSystemVersion = macOS27
    ) -> IOSSimulatorToolchainResolver {
        let files = Set(installed.compactMap(\.simulatorKitPath) + installed.map(\.xcodebuildPath))
        let versions = Dictionary(
            uniqueKeysWithValues: installed.map { ("\($0.contents)/version.plist", $0) }
        )
        return IOSSimulatorToolchainResolver(
            environment: environment,
            selectDeveloperDirectory: {
                guard let selected else { throw CocoaError(.fileNoSuchFile) }
                return selected + "\n"
            },
            fileExists: { files.contains($0) },
            readPropertyList: { path in
                guard let xcode = versions[path], let version = xcode.version else { return nil }
                var plist: [String: Any] = ["CFBundleShortVersionString": version]
                if let build = xcode.build { plist["ProductBuildVersion"] = build }
                return plist
            },
            operatingSystemVersion: os
        )
    }
}

@Suite("Xcode toolchain resolver")
struct IOSSimulatorToolchainTests {
    @Test("Xcode 27 resolves SimulatorKit from SharedFrameworks and carries Device Hub")
    func resolvesXcode27Layout() throws {
        let toolchain = try Fake.resolver(
            selected: Fake.xcode27.developer,
            installed: [Fake.xcode27]
        ).resolve()
        #expect(toolchain.developerDirectory == Fake.xcode27.developer)
        #expect(toolchain.xcodeVersion == "27.2")
        #expect(toolchain.xcodeBuildVersion == "27B48")
        #expect(toolchain.version == IOSSimulatorVersion(major: 27, minor: 2))
        #expect(toolchain.simulatorKitPath == Fake.xcode27.simulatorKitPath)
        #expect(!toolchain.simulatorKitPath.contains("PrivateFrameworks"))
        #expect(toolchain.selection == .xcodeSelect)
    }

    @Test("Xcode 26 resolves SimulatorKit from the old PrivateFrameworks layout")
    func resolvesXcode26Layout() throws {
        let toolchain = try Fake.resolver(
            selected: Fake.xcode26.developer,
            installed: [Fake.xcode26]
        ).resolve()
        #expect(toolchain.xcodeVersion == "26.2")
        #expect(toolchain.simulatorKitPath == Fake.xcode26.simulatorKitPath)
        #expect(toolchain.simulatorKitPath.contains("Developer/Library/PrivateFrameworks"))
    }

    @Test("The active Xcode wins even when a higher one is installed next to it")
    func activeXcodeWins() throws {
        let toolchain = try Fake.resolver(
            selected: Fake.xcode26.developer,
            installed: [Fake.xcode26, Fake.xcode27]
        ).resolve()
        #expect(toolchain.xcodeVersion == "26.2")
        #expect(toolchain.selection == .xcodeSelect)
    }

    @Test("With only Xcode 26 installed, Xcode 26 is used")
    func onlyXcode26() throws {
        let toolchain = try Fake.resolver(
            selected: Fake.xcode26.developer,
            installed: [Fake.xcode26]
        ).resolve()
        #expect(toolchain.xcodeVersion == "26.2")
        #expect(toolchain.selection == .xcodeSelect)
    }

    @Test("DEVELOPER_DIR wins over xcode-select and accepts the bundle path")
    func developerDirOverride() throws {
        let toolchain = try Fake.resolver(
            environment: ["DEVELOPER_DIR": Fake.xcode26.bundle],
            selected: Fake.xcode27.developer,
            installed: [Fake.xcode26, Fake.xcode27]
        ).resolve()
        #expect(toolchain.developerDirectory == Fake.xcode26.developer)
        #expect(toolchain.xcodeVersion == "26.2")
        #expect(toolchain.selection == .developerDir)
    }

    @Test("A DEVELOPER_DIR below the minimum fails typed, naming that directory")
    func developerDirTooOld() {
        #expect(throws: IOSSimulatorToolchainError.xcodeTooOld(
            version: "26.1",
            developerDirectory: Fake.xcode26_1.developer
        )) {
            try Fake.resolver(
                environment: ["DEVELOPER_DIR": Fake.xcode26_1.developer],
                selected: Fake.xcode27.developer,
                installed: [Fake.xcode26_1, Fake.xcode27]
            ).resolve()
        }
        let error = IOSSimulatorToolchainError
            .xcodeTooOld(version: "26.1", developerDirectory: Fake.xcode26_1.developer)
            .trailError(code: .capabilityUnavailable)
        #expect(error.message.contains("Trail requires Xcode 26.2 or later"))
        #expect(error.message.contains("the active Xcode is 26.1"))
        #expect(error.details.contains(.init(key: "reason", value: "xcode_unsupported")))
        #expect(error.details.contains(.init(key: "requiredXcodeVersion", value: "26.2")))
    }

    @Test("A selected Xcode below the minimum fails typed, even with a newer one installed")
    func selectedXcodeTooOld() {
        #expect(throws: IOSSimulatorToolchainError.xcodeTooOld(
            version: "26.1",
            developerDirectory: Fake.xcode26_1.developer
        )) {
            try Fake.resolver(
                selected: Fake.xcode26_1.developer,
                installed: [Fake.xcode26_1, Fake.xcode27]
            ).resolve()
        }
    }

    @Test("Command line tools selected: not an Xcode installation at all")
    func commandLineToolsSelected() {
        #expect(throws: IOSSimulatorToolchainError.notAnXcodeInstallation(
            developerDirectory: "/Library/Developer/CommandLineTools"
        )) {
            try Fake.resolver(
                selected: "/Library/Developer/CommandLineTools",
                installed: [Fake.xcode27]
            ).resolve()
        }
    }

    @Test("A supported Xcode without SimulatorKit in either layout is turned down, saying so")
    func missingSimulatorKit() throws {
        var broken = Fake.xcode27
        broken.layout = .none
        let resolver = Fake.resolver(selected: broken.developer, installed: [broken])
        let thrown = #expect(throws: IOSSimulatorToolchainError.self) { try resolver.resolve() }
        guard let error = thrown, case let .simulatorKitMissing(path) = error else {
            Issue.record("expected simulatorKitMissing, got \(String(describing: thrown))")
            return
        }
        #expect(path.contains("SharedFrameworks/SimulatorKit.framework"))
    }

    @Test("An application that only looks like Xcode is not one")
    func nonXcodeApplication() throws {
        // The Xcodes installer sits in `/Applications/Xcodes.app` and has a version of its own,
        // but no `Contents/Developer/usr/bin/xcodebuild`. Selecting it is a typed failure, not a
        // silent fall back to something else.
        let installer = "/Applications/Xcodes.app"
        let resolver = IOSSimulatorToolchainResolver(
            environment: ["DEVELOPER_DIR": installer],
            selectDeveloperDirectory: { Fake.xcode27.developer + "\n" },
            fileExists: {
                [Fake.xcode27.simulatorKitPath!, Fake.xcode27.xcodebuildPath].contains($0)
            },
            readPropertyList: { path in
                path == "\(installer)/Contents/version.plist"
                    ? ["CFBundleShortVersionString": "2.5"]
                    : nil
            },
            operatingSystemVersion: Fake.macOS27
        )
        #expect(throws: IOSSimulatorToolchainError.notAnXcodeInstallation(
            developerDirectory: "\(installer)/Contents/Developer"
        )) {
            try resolver.resolve()
        }
    }

    @Test("Nothing selected at all is typed as no developer directory")
    func nothingInstalled() {
        #expect(throws: IOSSimulatorToolchainError.developerDirectoryUnavailable) {
            try Fake.resolver(selected: nil, installed: []).resolve()
        }
    }

    @Test("macOS below the minimum fails typed before any Xcode probing")
    func rejectsOldMacOS() {
        #expect(throws: IOSSimulatorToolchainError.macOSTooOld(version: "26.2.1")) {
            try Fake.resolver(
                selected: Fake.xcode27.developer,
                installed: [Fake.xcode27],
                os: OperatingSystemVersion(majorVersion: 26, minorVersion: 2, patchVersion: 1)
            ).resolve()
        }
        let error = IOSSimulatorToolchainError.macOSTooOld(version: "26.2.1")
            .trailError(code: .capabilityUnavailable)
        #expect(error.message == "Trail requires macOS 26.3 or later (found 26.2.1).")
    }

    @Test("macOS 26.3 and up is supported")
    func acceptsMacOS26_6() throws {
        let toolchain = try Fake.resolver(
            selected: Fake.xcode26.developer,
            installed: [Fake.xcode26],
            os: Fake.macOS26
        ).resolve()
        #expect(toolchain.xcodeVersion == "26.2")
    }

    @Test("xcodebuild -version output is validated against the minimum, point release included")
    func xcodebuildVersion() throws {
        #expect(try IOSSimulatorToolchainResolver.requireSupportedXcode(
            xcodebuildVersionOutput: "Xcode 26.2\nBuild version 17C52\n",
            developerDirectory: Fake.xcode26.developer
        ) == "26.2")
        #expect(throws: IOSSimulatorToolchainError.xcodeTooOld(
            version: "26.1",
            developerDirectory: Fake.xcode26_1.developer
        )) {
            try IOSSimulatorToolchainResolver.requireSupportedXcode(
                xcodebuildVersionOutput: "Xcode 26.1\nBuild version 17B60\n",
                developerDirectory: Fake.xcode26_1.developer
            )
        }
        #expect(throws: IOSSimulatorToolchainError.xcodeVersionUnreadable(
            developerDirectory: Fake.xcode27.developer
        )) {
            try IOSSimulatorToolchainResolver.requireSupportedXcode(
                xcodebuildVersionOutput: "xcode-select: error: tool 'xcodebuild' requires Xcode",
                developerDirectory: Fake.xcode27.developer
            )
        }
    }
}

@Suite("Machine-wide simulator payload")
struct IOSSimulatorSystemResourcesTests {
    private static let xcode27 = IOSSimulatorToolchain(
        developerDirectory: "/Applications/Xcode-27.2.0.app/Contents/Developer",
        xcodeVersion: "27.2",
        xcodeBuildVersion: "27B48",
        version: IOSSimulatorVersion(major: 27, minor: 2),
        simulatorKitPath: "/Applications/Xcode-27.2.0.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
        selection: .xcodeSelect
    )

    @Test("A payload from an older Xcode is reported, with the command that puts it back")
    func reportsSkew() throws {
        let resources = IOSSimulatorSystemResources(
            readInstalledVersion: { "26.2" }
        )
        let skew = try #require(resources.skew(against: Self.xcode27))
        #expect(skew.installedVersion == "26.2")
        #expect(skew.activeXcodeVersion == "27.2")
        #expect(skew.repairCommand == """
            sudo installer -pkg "/Applications/Xcode-27.2.0.app/Contents/Resources/Packages/XcodeSystemResources.pkg" -target /
            """)
    }

    @Test("A payload that matches the active Xcode is not skew")
    func matchingPayload() {
        let resources = IOSSimulatorSystemResources(
            readInstalledVersion: { "27.2" }
        )
        #expect(resources.skew(against: Self.xcode27) == nil)
    }

    @Test("A payload ahead of the active Xcode is not skew either")
    func newerPayload() {
        // It is not "skew" in this type's sense, whose whole output is a repair command:
        // PackageKit refuses to downgrade a component, so installing the older package fixes
        // nothing. The way out is to select the matching Xcode, and saying so is the job of a
        // separate warning rather than this one.
        let resources = IOSSimulatorSystemResources(readInstalledVersion: { "28.0" })
        #expect(resources.skew(against: Self.xcode27) == nil)
    }

    @Test("An unreadable package is not evidence of skew")
    func unreadablePackage() {
        #expect(IOSSimulatorSystemResources(readInstalledVersion: { nil })
            .skew(against: Self.xcode27) == nil)
        #expect(IOSSimulatorSystemResources(readInstalledVersion: { "unknown" })
            .skew(against: Self.xcode27) == nil)
    }
}

@Suite("Toolchain version reading")
struct IOSSimulatorVersionTests {
    @Test("Two and three field versions read, anything else does not")
    func parses() {
        #expect(IOSSimulatorVersion("26") == IOSSimulatorVersion(major: 26, minor: 0))
        #expect(IOSSimulatorVersion("26.2") == IOSSimulatorVersion(major: 26, minor: 2))
        #expect(IOSSimulatorVersion("26.4.1") == IOSSimulatorVersion(major: 26, minor: 4))
        #expect(IOSSimulatorVersion("beta") == nil)
        #expect(IOSSimulatorVersion("26.x") == nil)
    }

    @Test("Minor versions order, so 26.10 is newer than 26.2")
    func orders() {
        #expect(IOSSimulatorVersion("26.1")! < IOSSimulatorVersion("26.2")!)
        #expect(IOSSimulatorVersion("26.2")! < IOSSimulatorVersion("26.10")!)
        #expect(IOSSimulatorVersion("26.10")! < IOSSimulatorVersion("27.0")!)
        #expect(IOSSimulatorVersion("26.2")! >= IOSSimulatorToolchain.minimumXcodeVersion)
        #expect(IOSSimulatorVersion("26.1")! < IOSSimulatorToolchain.minimumXcodeVersion)
    }
}

@Suite("iOS platform configuration evidence")
struct IOSSimulatorPlatformConfigurationTests {
    private static func configuration(
        selected: String? = Fake.xcode27.developer,
        installed: [FakeXcode] = [Fake.xcode27],
        os: OperatingSystemVersion = Fake.macOS27
    ) -> HostPlatformConfiguration {
        IOSSimulatorAdapter.hostPlatformConfiguration(
            adapterID: "ios-simulator",
            resolver: Fake.resolver(selected: selected, installed: installed, os: os)
        )
    }

    private static func reason(_ configuration: HostPlatformConfiguration) -> HostPlatformSetupReason? {
        guard case let .notConfigured(setup) = configuration else { return nil }
        return setup.reason
    }

    @Test("A supported Xcode is configured")
    func supportedXcodeConfigured() {
        #expect(Self.configuration() == .configured)
        #expect(Self.configuration(selected: Fake.xcode26.developer, installed: [Fake.xcode26]) == .configured)
    }

    @Test("Absent toolchain evidence is not configured")
    func absentToolchainIsNotConfigured() {
        #expect(Self.reason(Self.configuration(selected: nil, installed: [])) == .xcodeNotInstalled)
        #expect(Self.reason(Self.configuration(
            selected: "/Library/Developer/CommandLineTools",
            installed: []
        )) == .xcodeNotInstalled)
        #expect(Self.reason(Self.configuration(
            selected: Fake.xcode26_1.developer,
            installed: [Fake.xcode26_1]
        )) == .xcodeUnsupported)
        #expect(Self.reason(Self.configuration(
            os: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        )) == .macOSUnsupported)
    }

    @Test("An Xcode that is present but broken stays configured so its failure surfaces")
    func brokenToolchainStaysConfigured() {
        let unreadable = FakeXcode(bundle: Fake.xcode27.bundle, version: nil, build: nil)
        #expect(Self.configuration(installed: [unreadable]) == .configured)
        var withoutSimulatorKit = Fake.xcode27
        withoutSimulatorKit.layout = .none
        #expect(Self.configuration(installed: [withoutSimulatorKit]) == .configured)
    }
}

@Suite("Matching the Xcode to this Mac's simulator")
struct IOSSimulatorMatchedToolchainTests {
    private static let xcode26 = "/Applications/Xcode-26.2.0.app"
    private static let xcode27 = "/Applications/Xcode-27.2.0.app"
    private static let notXcode = "/Applications/Xcodes.app"

    private static let versions = [
        xcode26: "26.2",
        xcode27: "27.2",
        notXcode: "4.0",
    ]
    private static let identifiers = [
        xcode26: "com.apple.dt.Xcode",
        xcode27: "com.apple.dt.Xcode",
        notXcode: "com.robotsandpencils.XcodesApp",
    ]

    /// Which bundle a path belongs to, so one fake file system answers for all of them.
    private static func bundle(of path: String) -> String? {
        versions.keys.first { path.hasPrefix($0) }
    }

    /// Enough of a Mac for the resolver: two Xcodes in `/Applications`, a CoreSimulator that says
    /// which Xcode installed it, and a signature verifier that only trusts real Xcodes.
    private static func resolver(
        selected: String,
        simulatorFromXcode: String?,
        appleSigned: Set<String> = [xcode26, xcode27],
        installed: [String] = ["Xcode-26.2.0.app", "Xcode-27.2.0.app", "Xcodes.app"]
    ) -> IOSSimulatorToolchainResolver {
        return IOSSimulatorToolchainResolver(
            environment: ["DEVELOPER_DIR": "\(selected)/Contents/Developer"],
            selectDeveloperDirectory: { "\(selected)/Contents/Developer" },
            fileExists: { _ in true },
            readPropertyList: { path in
                if path == IOSSimulatorGuestServices.coreSimulatorInfoPath {
                    return simulatorFromXcode.map { ["DTPlatformVersion": $0] }
                }
                guard let bundle = Self.bundle(of: path) else { return nil }
                if path.hasSuffix("Contents/Info.plist") {
                    return ["CFBundleIdentifier": Self.identifiers[bundle]!]
                }
                if path.hasSuffix("version.plist") {
                    return [
                        "CFBundleShortVersionString": Self.versions[bundle]!,
                        "ProductBuildVersion": "TEST",
                    ]
                }
                return nil
            },
            operatingSystemVersion: OperatingSystemVersion(
                majorVersion: 27, minorVersion: 2, patchVersion: 0
            ),
            discovery: IOSSimulatorXcodeDiscovery(
                applicationsDirectory: "/Applications",
                contentsOfDirectory: { _ in installed },
                readPropertyList: { path in
                    guard let bundle = Self.bundle(of: path) else { return nil }
                    if path.hasSuffix("Contents/Info.plist") {
                        return ["CFBundleIdentifier": Self.identifiers[bundle]!]
                    }
                    if path.hasSuffix("version.plist") {
                        return ["CFBundleShortVersionString": Self.versions[bundle]!]
                    }
                    return nil
                },
                signatureChainsToApple: { appleSigned.contains($0) }
            )
        )
    }

    @Test("A selected Xcode behind the simulator is swapped for the one that matches")
    func swapsForwardSilently() throws {
        let toolchain = try #require(
            Self.resolver(selected: Self.xcode26, simulatorFromXcode: "27.2")
                .matchedToSimulator(from: IOSSimulatorToolchain(
                    developerDirectory: "\(Self.xcode26)/Contents/Developer",
                    xcodeVersion: "26.2",
                    xcodeBuildVersion: "17C52",
                    version: IOSSimulatorVersion(major: 26, minor: 2),
                    simulatorKitPath: "\(Self.xcode26)/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
                    selection: .developerDir
                ))
        )
        #expect(toolchain.developerDirectory == "\(Self.xcode27)/Contents/Developer")
        #expect(toolchain.selection == .matchedSimulator)
    }

    @Test("An Xcode that already matches is left alone")
    func leavesAMatchAlone() {
        let active = IOSSimulatorToolchain(
            developerDirectory: "\(Self.xcode27)/Contents/Developer",
            xcodeVersion: "27.2",
            xcodeBuildVersion: "27B48",
            version: IOSSimulatorVersion(major: 27, minor: 2),
            simulatorKitPath: "\(Self.xcode27)/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
            selection: .xcodeSelect
        )
        #expect(
            Self.resolver(selected: Self.xcode27, simulatorFromXcode: "27.2")
                .matchedToSimulator(from: active) == nil
        )
    }

    /// Why Xcode is not found by scanning: Trail `dlopen`s SimulatorKit out of
    /// whatever the resolver returns, so a bundle in `/Applications` that claims to be Xcode must
    /// not be enough. Here the only bundle new enough is not signed by Apple.
    @Test("A bundle that claims to be Xcode but is not Apple-signed is never used")
    func refusesAnUnsignedImpostor() {
        let active = IOSSimulatorToolchain(
            developerDirectory: "\(Self.xcode26)/Contents/Developer",
            xcodeVersion: "26.2",
            xcodeBuildVersion: "17C52",
            version: IOSSimulatorVersion(major: 26, minor: 2),
            simulatorKitPath: "\(Self.xcode26)/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
            selection: .developerDir
        )
        #expect(
            Self.resolver(
                selected: Self.xcode26,
                simulatorFromXcode: "27.2",
                appleSigned: [Self.xcode26]
            ).matchedToSimulator(from: active) == nil
        )
    }

    /// The residual case the silent match cannot cover: the person installed Xcode 27, which
    /// moved this Mac's CoreSimulator to 27, and then removed it. Nothing on the Mac can drive
    /// that simulator, so Trail has to say so instead of substituting.
    @Test("With the simulator ahead and no Xcode left that matches, nothing is swapped")
    func noMatchLeavesTheToolchainAlone() {
        let active = IOSSimulatorToolchain(
            developerDirectory: "\(Self.xcode26)/Contents/Developer",
            xcodeVersion: "26.2",
            xcodeBuildVersion: "17C52",
            version: IOSSimulatorVersion(major: 26, minor: 2),
            simulatorKitPath: "\(Self.xcode26)/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
            selection: .developerDir
        )
        #expect(
            Self.resolver(
                selected: Self.xcode26,
                simulatorFromXcode: "27.2",
                installed: ["Xcode-26.2.0.app", "Xcodes.app"]
            ).matchedToSimulator(from: active) == nil
        )
    }

    @Test("An unreadable CoreSimulator is not a reason to swap anything")
    func unreadableSimulatorChangesNothing() {
        let active = IOSSimulatorToolchain(
            developerDirectory: "\(Self.xcode26)/Contents/Developer",
            xcodeVersion: "26.2",
            xcodeBuildVersion: "17C52",
            version: IOSSimulatorVersion(major: 26, minor: 2),
            simulatorKitPath: "\(Self.xcode26)/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
            selection: .developerDir
        )
        #expect(
            Self.resolver(selected: Self.xcode26, simulatorFromXcode: nil)
                .matchedToSimulator(from: active) == nil
        )
    }
}
