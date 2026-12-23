import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailIOSDevice

private let udid = "00008140-001A2B3C4D5E801C"
private let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)
private let bundlePath = "/private/var/containers/Bundle/Application/AAAA/ExampleApp.app"

private final class Notes: Sendable {
    private let state = Mutex<(terminated: [String], confirmed: [ConfirmationRequest])>(([], []))
    var terminated: [String] { state.withLock { $0.terminated } }
    var confirmed: [ConfirmableEffect] { state.withLock { $0.confirmed.map(\.effect) } }
    var confirmedApplications: [String?] { state.withLock { $0.confirmed.map(\.subject) } }
    func terminate(_ id: String) { state.withLock { $0.terminated.append(id) } }
    func confirm(_ request: ConfirmationRequest) { state.withLock { $0.confirmed.append(request) } }
}

private struct Harness {
    let fake: FakeIOSDeviceServices
    let provider: IOSDeviceApplicationProvider
    let notes = Notes()

    init(
        script: FakeIOSDeviceServices.Script = .init(),
        underTest: Set<String> = ["com.example.app"],
        confirms: Bool = true,
        artifact: IOSDeviceArtifactInfo? = nil,
        slowLink: IOSDeviceSlowLinkTracker? = nil
    ) {
        fake = FakeIOSDeviceServices(script)
        let notes = notes
        let policy = IOSDeviceApplicationPolicy(
            isUnderTest: { underTest.contains($0) },
            confirm: { request in
                guard confirms else { throw TrailError.confirmationRequired(request) }
                notes.confirm(request)
            },
            willTerminate: { notes.terminate($0) }
        )
        provider = IOSDeviceApplicationProvider(
            services: fake,
            deviceID: deviceID,
            udid: udid,
            policy: policy,
            pause: { _ in },
            readArtifact: { _ in
                artifact ?? IOSDeviceArtifactInfo(
                    artifact: ProvisioningArtifact(profileData: nil, supportedPlatforms: ["iPhoneOS"]),
                    bundleIdentifier: "com.example.app",
                    sha256: nil
                )
            },
            slowLink: slowLink
        )
    }

    static func script(apps: [String] = ["com.example.app"], processes: [IOSDeviceProcess] = []) -> FakeIOSDeviceServices.Script {
        var script = FakeIOSDeviceServices.Script()
        script.apps = apps.map { IOSDeviceInstalledApp(bundleIdentifier: $0, name: $0, path: bundlePath) }
        script.processes = processes
        return script
    }
}

private func code(of error: any Error) -> TrailErrorCode? { (error as? TrailError)?.code }
private func isIntact(_ error: any Error) -> Bool { (error as? TrailError)?.isGenerationIntact == true }
private func reason(of error: any Error) -> String? {
    (error as? TrailError)?.details.first { $0.key == "reason" }?.value
}

@Suite("The physical iPhone application provider")
struct IOSDeviceApplicationProviderTests {
    @Test("It lists the device's apps with their system flag, path and versions")
    func lists() async throws {
        var script = Harness.script()
        script.apps = [
            IOSDeviceInstalledApp(bundleIdentifier: "com.example.app", name: "Example App", path: bundlePath, version: "9.1", bundleVersion: "42"),
            IOSDeviceInstalledApp(bundleIdentifier: "com.apple.mobilesafari", name: "Safari", path: "/Applications/MobileSafari.app", isFirstParty: true),
        ]
        let harness = Harness(script: script)
        let apps = try await harness.provider.listInstalledApplications()
        #expect(apps.map(\.applicationID) == ["com.example.app", "com.apple.mobilesafari"])
        #expect(apps[0].version == "9.1" && apps[0].build == "42" && !apps[0].isSystem)
        #expect(apps[1].isSystem)
        #expect(harness.fake.calls == [.installedApps(includeHidden: false)])
    }

    @Test("Only a lost tunnel is told as not ready (retires the Session); every other failure is contained")
    func failures() async throws {
        var script = Harness.script()
        script.failure = .tunnelLost("gone")
        let gone = Harness(script: script)
        await #expect { try await gone.provider.listInstalledApplications() } throws: {
            code(of: $0) == .deviceNotReady && !isIntact($0)
        }

        script.failure = .unavailable("link")
        let link = Harness(script: script)
        await #expect { try await link.provider.listInstalledApplications() } throws: {
            code(of: $0) == .capabilityUnavailable && reason(of: $0) == "service_link_lost"
                && isIntact($0) && (($0 as? TrailError)?.retryable == true)
        }

        script.failure = .timeout("slow")
        let slow = Harness(script: script)
        await #expect { try await slow.provider.activateApplication("com.example.app") } throws: {
            code(of: $0) == .actionOutcomeUnknown && isIntact($0) && (($0 as? TrailError)?.retryable == false)
        }
        await #expect { try await slow.provider.listInstalledApplications() } throws: {
            code(of: $0) == .timeout && isIntact($0) && (($0 as? TrailError)?.retryable == true)
        }
    }

    @Test("A backoff fail-fast is retryable, keeps the Session, never says the outcome is unknown and feeds no slow link")
    func backoffFailFast() {
        let tracker = IOSDeviceSlowLinkTracker(threshold: 1)
        for kind in [IOSDeviceCallKind.read, .change] {
            let error = IOSDeviceFailureContainment.trailError(
                .backingOff("waits 15s"), kind: kind, deviceID: deviceID, slowLink: tracker
            )
            #expect(error.code == .capabilityUnavailable && error.retryable && error.isGenerationIntact)
            #expect(error.message == "waits 15s")
            #expect(error.details.contains { $0.key == "reason" && $0.value == IOSDeviceFailureContainment.serviceBackoffReason })
        }
        #expect(!tracker.isSlow)
    }

    @Test("A generation known dead wins over a contained failure")
    func deadGenerationWins() {
        let error = IOSDeviceFailureContainment.trailError(
            .timeout("slow"), kind: .read, deviceID: deviceID, generationAlive: false
        )
        #expect(error.code == .deviceNotReady && !error.isGenerationIntact)
    }

    @Test("Timeouts in a row with the tunnel alive flip slow_link; an answer clears it")
    func slowLink() async throws {
        let flips = Mutex(0)
        let tracker = IOSDeviceSlowLinkTracker(threshold: 3) { flips.withLock { $0 += 1 } }
        for _ in 0..<2 { _ = IOSDeviceFailureContainment.trailError(.timeout("s"), kind: .read, deviceID: deviceID, slowLink: tracker) }
        #expect(!tracker.isSlow)
        _ = IOSDeviceFailureContainment.trailError(.timeout("s"), kind: .read, deviceID: deviceID, slowLink: tracker)
        #expect(tracker.isSlow && flips.withLock { $0 } == 1)
        // A lost tunnel is not a slow link.
        let other = IOSDeviceSlowLinkTracker(threshold: 1)
        _ = IOSDeviceFailureContainment.trailError(.tunnelLost("x"), kind: .read, deviceID: deviceID, slowLink: other)
        #expect(!other.isSlow)
        tracker.recordSuccess()
        #expect(!tracker.isSlow && flips.withLock { $0 } == 2)

        // Through the provider: failures count, a success resets.
        var script = Harness.script()
        script.failure = .timeout("slow")
        let harness = Harness(script: script, slowLink: tracker)
        for _ in 0..<3 { _ = try? await harness.provider.listInstalledApplications() }
        #expect(tracker.isSlow)
        harness.fake.update { $0.failure = nil }
        _ = try await harness.provider.listInstalledApplications()
        #expect(!tracker.isSlow)
    }

    @Test("The device's own refusal keeps its diagnostic and is marked contained")
    func refusalIsContained() {
        let error = IOSDeviceFailureContainment.trailError(
            .refused("ApplicationVerificationFailed"), kind: .install, deviceID: deviceID
        )
        #expect(error.code == .invalidArgument && isIntact(error))
        #expect(error.details.contains { $0.key == "reason" && $0.value == "signature_invalid_for_udid" })
    }

    @Test("Launch relaunches by ending the running app first; activate never does")
    func launches() async throws {
        let harness = Harness(script: Harness.script())
        try await harness.provider.launchApplication("com.example.app", options: ApplicationLaunchOptions(relaunch: true, arguments: ["-x"]))
        try await harness.provider.activateApplication("com.example.app")
        #expect(harness.fake.calls == [
            .launch(bundleIdentifier: "com.example.app", arguments: ["-x"], environment: [:], terminateExisting: true),
            .launch(bundleIdentifier: "com.example.app", arguments: [], environment: [:], terminateExisting: false),
        ])
        #expect(harness.notes.terminated == ["com.example.app"])
    }

    @Test("A launch the device refuses stays a device refusal when the app list cannot explain it")
    func launchRefused() async throws {
        var script = Harness.script(apps: [])
        script.failure = .refused("no such app")
        let harness = Harness(script: script)
        await #expect { try await harness.provider.activateApplication("x.y") } throws: {
            code(of: $0) == .capabilityUnavailable && reason(of: $0) == "device_refused"
        }
    }

    @Test("Terminate signals only the app's own process, SIGTERM then SIGKILL when it stays")
    func terminates() async throws {
        let running = IOSDeviceProcess(pid: 321, executable: "file://\(bundlePath)/ExampleApp")
        let other = IOSDeviceProcess(pid: 9, executable: "/usr/libexec/other")
        let harness = Harness(script: Harness.script(processes: [running, other]))
        // The scripted process list is static, so the process "survives" SIGTERM and the provider escalates.
        try await harness.provider.terminateApplication("com.example.app")
        let signals = harness.fake.calls.compactMap { call -> IOSDeviceSignal? in
            if case let .signal(pid, signal) = call, pid == 321 { return signal }
            return nil
        }
        #expect(signals == [.terminate, .kill])
        #expect(!harness.fake.calls.contains(.signal(pid: 9, signal: .terminate)))
        #expect(harness.notes.terminated == ["com.example.app"])
    }

    @Test("Terminate refuses an app that is not under test, and an app that is not running is already done")
    func terminateGate() async throws {
        let harness = Harness(script: Harness.script(apps: ["com.example.app", "com.other"]), underTest: ["com.example.app"])
        await #expect { try await harness.provider.terminateApplication("com.other") } throws: {
            code(of: $0) == .forbidden && reason(of: $0) == "outside_app_under_test"
        }
        try await harness.provider.terminateApplication("com.example.app")
        #expect(!harness.fake.calls.contains { if case .signal = $0 { true } else { false } })
    }

    @Test("Uninstall needs a device under test and a confirmation, and confirms by listing the apps")
    func uninstalls() async throws {
        var script = Harness.script()
        let harness = Harness(script: script)
        // The fake lists the same apps after the uninstall: the device did not remove it.
        await #expect { try await harness.provider.uninstallApplication("com.example.app") } throws: {
            code(of: $0) == .actionOutcomeUnknown
        }
        #expect(harness.notes.confirmed == [.applicationUninstall])
        #expect(harness.notes.confirmedApplications == ["com.example.app"])

        script.apps = []
        let removed = Harness(script: script)
        try await removed.provider.uninstallApplication("com.example.app")

        let outside = Harness(script: Harness.script(), underTest: [])
        await #expect { try await outside.provider.uninstallApplication("com.example.app") } throws: { code(of: $0) == .forbidden }
        #expect(!outside.fake.calls.contains(.uninstall(bundleIdentifier: "com.example.app")))

        let unconfirmed = Harness(script: Harness.script(), confirms: false)
        await #expect { try await unconfirmed.provider.uninstallApplication("com.example.app") } throws: {
            code(of: $0) == .confirmationRequired
        }
        #expect(!unconfirmed.fake.calls.contains(.uninstall(bundleIdentifier: "com.example.app")))
    }

    @Test("Install runs the precheck first: a simulator build never reaches the device")
    func installPrecheck() async throws {
        let simulator = IOSDeviceArtifactInfo(
            artifact: ProvisioningArtifact(profileData: nil, supportedPlatforms: ["iPhoneSimulator"]),
            bundleIdentifier: "com.example.app",
            sha256: nil
        )
        let harness = Harness(script: Harness.script(), artifact: simulator)
        let url = URL(fileURLWithPath: "/tmp/ExampleApp.ipa")
        await #expect { _ = try await harness.provider.installApplication(at: url) } throws: {
            reason(of: $0) == PhysicalDeviceDiagnostic.simulatorBuild.rawValue
        }
        #expect(harness.fake.calls.isEmpty)

        let good = Harness(script: Harness.script())
        let installed = try await good.provider.installApplication(at: url)
        #expect(installed == "com.example.app")
        #expect(good.fake.calls == [.install(url)])
    }

    @Test("The device's install refusal is told as a signature problem")
    func installRefusal() async throws {
        var script = Harness.script()
        script.failure = .refused("ApplicationVerificationFailed: 0xe8008015")
        let harness = Harness(script: script)
        await #expect { _ = try await harness.provider.installApplication(at: URL(fileURLWithPath: "/tmp/ExampleApp.ipa")) } throws: {
            reason(of: $0) == PhysicalDeviceDiagnostic.signatureInvalidForUDID.rawValue
        }
    }

    @Test("Reset needs the artifact Trail installed, then uninstalls and installs it again")
    func resets() async throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "ExampleApp-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }

        let harness = Harness(script: Harness.script(apps: []))
        await #expect { try await harness.provider.resetApplication("com.example.app") } throws: {
            reason(of: $0) == PhysicalDeviceDiagnostic.requiresLocalArtifact.rawValue
        }
        #expect(harness.fake.calls.isEmpty)

        _ = try await harness.provider.installApplication(at: url)
        try await harness.provider.resetApplication("com.example.app")
        #expect(harness.fake.calls == [
            .install(url),
            .uninstall(bundleIdentifier: "com.example.app"),
            .installedApps(includeHidden: true),
            .install(url),
        ])
        #expect(harness.notes.confirmed == [.applicationReset])
        #expect(harness.notes.confirmedApplications == ["com.example.app"])
    }

    @Test("Clear data and export are physical_unsupported")
    func unsupported() async throws {
        let harness = Harness(script: Harness.script())
        await #expect { try await harness.provider.clearApplicationData("com.example.app") } throws: {
            reason(of: $0) == PhysicalDeviceDiagnostic.physicalUnsupported.rawValue
        }
        await #expect { _ = try await harness.provider.exportApplication("com.example.app", to: URL(fileURLWithPath: "/tmp")) } throws: {
            reason(of: $0) == PhysicalDeviceDiagnostic.physicalUnsupported.rawValue
        }
        #expect(harness.fake.calls.isEmpty)
    }

    @Test("Details map the entitlements to build type, data access and distribution")
    func details() async throws {
        var script = Harness.script()
        script.details = IOSDeviceAppDetails(
            bundleIdentifier: "com.example.app", minimumOSVersion: "16.0", platformVersion: "26.2", xcodeVersion: "2620",
            getTaskAllow: true, urlSchemes: ["exampleapp"], linkDomains: ["www.app.example.com"],
            staticDiskUsage: 1000, dynamicDiskUsage: 50
        )
        let harness = Harness(script: script)
        let withSize = try await harness.provider.applicationDetails("com.example.app", includeDataSize: true)
        #expect(withSize.buildType == .debug && withSize.dataAccess == .full && withSize.distribution == .development)
        #expect(withSize.urlSchemes == ["exampleapp"] && withSize.linkDomains == ["www.app.example.com"])
        #expect(withSize.bundleSizeBytes == 1000 && withSize.dataSizeBytes == 50)
        #expect(withSize.application.applicationID == "com.example.app")
        let without = try await harness.provider.applicationDetails("com.example.app", includeDataSize: false)
        #expect(without.dataSizeBytes == nil)

        let store = IOSDeviceAppDetails(
            bundleIdentifier: "x", signerIdentity: "Apple iPhone OS Application Signing", fileSharingEnabled: true
        )
        #expect(IOSDeviceApplicationMapper.distribution(store) == .store)
        #expect(IOSDeviceApplicationMapper.dataAccess(store) == .documents)
        #expect(IOSDeviceApplicationMapper.dataAccess(IOSDeviceAppDetails(bundleIdentifier: "y")) == .none)
    }

    @Test("An app that is not installed is application_not_installed on details")
    func detailsNotInstalled() async throws {
        let harness = Harness(script: Harness.script(apps: []))
        await #expect { _ = try await harness.provider.applicationDetails("nope", includeDataSize: false) } throws: {
            code(of: $0) == .applicationNotInstalled
        }
    }

    @Test("The icon is the device's PNG; a placeholder is not the app's art")
    func icons() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        var script = Harness.script()
        script.icon = IOSDeviceAppIcon(png: png, pixelWidth: 180, pixelHeight: 180, isPlaceholder: false)
        let harness = Harness(script: script)
        let icon = try await harness.provider.applicationIcon("com.example.app")
        #expect(icon.data == png)
        #expect(harness.fake.calls == [.icon(bundleIdentifier: "com.example.app", side: IOSDeviceApplicationProvider.iconSide)])

        script.icon = IOSDeviceAppIcon(png: png, pixelWidth: 180, pixelHeight: 180, isPlaceholder: true)
        let placeholder = try await Harness(script: script).provider.applicationIcon("com.example.app")
        #expect(placeholder.data == nil)
    }

    @Test("Process paths match the app bundle across /private and file:// spellings")
    func processMatching() {
        #expect(IOSDeviceApplicationMapper.isProcess(executable: "file:///var/containers/Bundle/Application/AAAA/ExampleApp.app/ExampleApp", inBundleAt: bundlePath))
        #expect(IOSDeviceApplicationMapper.isProcess(executable: "/private/var/containers/Bundle/Application/AAAA/ExampleApp.app/ExampleApp", inBundleAt: bundlePath))
        #expect(!IOSDeviceApplicationMapper.isProcess(executable: "/private/var/containers/Bundle/Application/AAAA/ExampleApp.app.old/ExampleApp", inBundleAt: bundlePath))
        #expect(!IOSDeviceApplicationMapper.isProcess(executable: nil, inBundleAt: bundlePath))
    }
}

@Suite("The app details JSON")
struct IOSDeviceAppDetailsJSONTests {
    @Test("It decodes the library's answer, with every unsaid field null")
    func decodes() throws {
        let json = Data("""
        {"ok":true,"error":null,"details":{"bundleIdentifier":"com.example.app","name":"Example App","path":"/p","version":"9.1",
        "bundleVersion":"42","minimumOSVersion":"16.0","platformVersion":null,"xcodeVersion":"2620","xcodeBuild":null,
        "applicationType":"User","signerIdentity":null,"getTaskAllow":true,"betaReportsActive":null,
        "fileSharingEnabled":null,"supportsOpeningDocumentsInPlace":false,"urlSchemes":["exampleapp"],
        "linkDomains":["www.app.example.com"],"staticDiskUsage":1234,"dynamicDiskUsage":null}}
        """.utf8)
        let details = try IOSDeviceServicesJSON.decodeDetails(json)
        #expect(details.bundleIdentifier == "com.example.app")
        #expect(details.getTaskAllow == true && details.betaReportsActive == nil)
        #expect(details.staticDiskUsage == 1234 && details.dynamicDiskUsage == nil)
        #expect(details.urlSchemes == ["exampleapp"])
    }

    @Test("A refusal keeps its kind")
    func refusal() {
        let json = Data(#"{"ok":false,"error":{"kind":"refused","message":"x is not installed"}}"#.utf8)
        #expect(throws: IOSDeviceServiceFailure.refused("x is not installed")) {
            try IOSDeviceServicesJSON.decodeDetails(json)
        }
    }
}

@Suite("Physical iPhone openURL")
struct IOSDeviceOpenURLTests {
    private func decoded(_ data: Data) throws -> NSDictionary {
        try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary)
    }

    @Test("The encoded input is the launch input with payloadURL as a relative dictionary")
    func encodedInput() throws {
        let data = try IOSDeviceOpenURL.input(bundleIdentifier: "com.apple.mobilesafari", url: URL(string: "https://example.com/a?b=1")!)
        let expected: NSDictionary = [
            "applicationSpecifier": ["bundleIdentifier": ["_0": "com.apple.mobilesafari"]],
            "options": [
                "arguments": [String](),
                "environmentVariables": [String: String](),
                "standardIOUsesPseudoterminals": true,
                "startStopped": false,
                "terminateExisting": false,
                "user": ["active": true],
                "payloadURL": ["relative": "https://example.com/a?b=1"],
                "platformSpecificOptions": try PropertyListSerialization.data(
                    fromPropertyList: [String: Any](), format: .xml, options: 0
                ),
            ] as [String: Any],
            "standardIOIdentifiers": [String: Any](),
        ]
        #expect(try decoded(data) == expected)
        // XML, and the booleans stay booleans (the device refuses numbers there).
        #expect(String(data: data, encoding: .utf8)?.contains("<true/>") == true)
    }

    @Test("https without an application opens in Safari")
    func httpsGoesToSafari() async throws {
        let harness = Harness(script: Harness.script())
        try await harness.provider.openURL(URL(string: "https://example.com")!)
        #expect(harness.fake.calls == [.invoke(
            service: "com.apple.coredevice.appservice",
            feature: "com.apple.coredevice.feature.launchapplication",
            action: nil
        )])
        let input = try decoded(try #require(harness.fake.invokeInputs.first))
        let specifier = try #require(input["applicationSpecifier"] as? NSDictionary)
        #expect(specifier == ["bundleIdentifier": ["_0": "com.apple.mobilesafari"]])
    }

    private func harness(declaring apps: [(String, [String], Bool)]) -> Harness {
        var script = Harness.script()
        script.apps = apps.map { id, schemes, firstParty in
            IOSDeviceInstalledApp(
                bundleIdentifier: id, name: id, path: "/\(id).app", isFirstParty: firstParty, urlSchemes: schemes
            )
        }
        return Harness(script: script)
    }

    @Test("A custom scheme without an application opens in the app that declares it")
    func customSchemeResolvesToDeclaringApp() async throws {
        let harness = harness(declaring: [("com.example.app", ["exampleapp"], false), ("com.other", ["other"], false)])
        try await harness.provider.openURL(URL(string: "exampleapp://home")!)
        let input = try decoded(try #require(harness.fake.invokeInputs.first))
        let specifier = try #require(input["applicationSpecifier"] as? NSDictionary)
        #expect(specifier == ["bundleIdentifier": ["_0": "com.example.app"]])
    }

    @Test("A scheme a user app and an Apple app both declare goes to the user app")
    func userAppWinsOverAppleApp() async throws {
        let harness = harness(declaring: [("com.apple.x", ["exampleapp"], true), ("com.example.app", ["exampleapp"], false)])
        try await harness.provider.openURL(URL(string: "exampleapp://home")!)
        let input = try decoded(try #require(harness.fake.invokeInputs.first))
        let specifier = try #require(input["applicationSpecifier"] as? NSDictionary)
        #expect(specifier == ["bundleIdentifier": ["_0": "com.example.app"]])
    }

    @Test("A scheme no app declares is invalid_argument and nothing is launched")
    func unhandledScheme() async throws {
        let harness = harness(declaring: [("com.other", ["other"], false)])
        await #expect { try await harness.provider.openURL(URL(string: "exampleapp://home")!) } throws: {
            let error = $0 as? TrailError
            return error?.code == .invalidArgument
                && error?.details.first { $0.key == "reason" }?.value == "url_scheme_unhandled"
        }
        #expect(harness.fake.invokeInputs.isEmpty)
    }

    @Test("A scheme several user apps declare goes through Safari, so iOS picks the app")
    func ambiguousScheme() async throws {
        let harness = harness(declaring: [("a.one", ["exampleapp"], false), ("b.two", ["exampleapp"], false)])
        try await harness.provider.openURL(URL(string: "exampleapp://home")!)
        let input = try decoded(try #require(harness.fake.invokeInputs.first))
        let specifier = try #require(input["applicationSpecifier"] as? NSDictionary)
        #expect(specifier == ["bundleIdentifier": ["_0": "com.apple.mobilesafari"]])
    }

    @Test("With an application, that bundle receives the URL")
    func namedApplication() async throws {
        let harness = Harness(script: Harness.script())
        try await harness.provider.openURL(URL(string: "exampleapp://home")!, applicationID: "com.example.app")
        let input = try decoded(try #require(harness.fake.invokeInputs.first))
        let specifier = try #require(input["applicationSpecifier"] as? NSDictionary)
        #expect(specifier == ["bundleIdentifier": ["_0": "com.example.app"]])
    }
}
