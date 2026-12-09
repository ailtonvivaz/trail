import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorAppFeatureInferenceTests {
    @Test("A linked system framework says what the app reaches for, even with no entitlement")
    func readsLinkedFrameworks() {
        let evidence = SimulatorAppFeatureInference.frameworkEvidence(linkedLibraries: [
            "/System/Library/Frameworks/PassKit.framework/PassKit",
            "/System/Library/Frameworks/AppIntents.framework/AppIntents",
            "/System/Library/Frameworks/UIKit.framework/UIKit",
            "@rpath/PassKit.framework/PassKit",
        ])
        #expect(evidence.map(\.feature) == [SimulatorFeatureID("wallet-apple-pay"), SimulatorFeatureID("siri-intelligence")])
        #expect(evidence.first?.evidence == "PassKit.framework")
    }

    @Test("The Mach-O reader lists a real binary's linked libraries")
    func readsMachOLibraries() throws {
        let binary = try #require(SimulatorAppBinary.read(at: URL(fileURLWithPath: "/usr/bin/true")))
        #expect(binary.linkedLibraries.contains { $0.hasPrefix("/usr/lib/libSystem") })
        #expect(SimulatorAppBinary.read(at: URL(fileURLWithPath: "/etc/hosts")) == nil)
    }

    @Test("An SDK the app ships counts, named in the evidence")
    func readsEmbeddedFrameworks() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("sdk-\(UUID().uuidString).app", isDirectory: true)
        let sdk = bundle.appendingPathComponent("Frameworks/True.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: sdk, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        // A real Mach-O that links nothing Trail maps: read, and quiet.
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: sdk.appendingPathComponent("True").path)
        #expect(SimulatorAppFeatureInference.embeddedFrameworkEvidence(bundleURL: bundle).isEmpty)
        #expect(SimulatorAppFeatureInference.frameworkEvidence(
            linkedLibraries: ["/System/Library/Frameworks/WebKit.framework/WebKit"]
        ).map(\.feature) == [SimulatorFeatureID("safari-browsing")])
    }

    @Test("App Intents the app ships count for Siri")
    func readsAppIntents() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("intents-\(UUID().uuidString).app", isDirectory: true)
        let metadata = bundle.appendingPathComponent("Metadata.appintents", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        try Data(#"{"actions":{"OpenFlowIntent":{}}}"#.utf8)
            .write(to: metadata.appendingPathComponent("extract.actionsdata"))
        #expect(SimulatorAppFeatureInference.appIntentsEvidence(bundleURL: bundle) == [
            SimulatorAppFeatureEvidence(feature: SimulatorFeatureID("siri-intelligence"), evidence: "App Intent OpenFlowIntent"),
        ])
    }

    @Test("An app that asks for push is read as needing push")
    func readsEntitlements() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>aps-environment</key><string>development</string>
          <key>com.apple.developer.associated-domains</key>
          <array><string>applinks:example.com</string></array>
          <key>com.apple.security.application-groups</key><array/>
        </dict></plist>
        """

        let evidence = SimulatorAppFeatureInference.entitlementEvidence(xml: xml)

        #expect(Set(evidence.map(\.feature))
            == [SimulatorFeatureID("push"), SimulatorFeatureID("universal-links")])
        #expect(evidence.contains { $0.evidence == "aps-environment" })
    }

    @Test("An entitlement family is read by its prefix")
    func readsEntitlementFamilies() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
          <key>com.apple.developer.healthkit.access</key><array/>
          <key>com.apple.developer.icloud-container-identifiers</key><array/>
        </dict></plist>
        """

        let features = Set(SimulatorAppFeatureInference.entitlementEvidence(xml: xml).map(\.feature))

        #expect(features
            == [SimulatorFeatureID("health-home-fitness"), SimulatorFeatureID("icloud-sync")])
    }

    @Test("An unsigned Simulator build says nothing, and that is not an error")
    func emptyEntitlementsAreSilent() {
        #expect(SimulatorAppFeatureInference.entitlementEvidence(xml: "") == [])
        #expect(SimulatorAppFeatureInference.entitlementEvidence(xml: "not a plist") == [])
    }

    @Test("Usage descriptions in Info.plist say what the app will ask the person for")
    func readsInfoPlist() throws {
        let bundle = try TemporaryBundle(info: [
            "CFBundleIdentifier": "br.com.example.app",
            "NSPhotoLibraryUsageDescription": "To pick a photo",
            "NSUserTrackingUsageDescription": "To measure ads",
            "NSSupportsLiveActivities": true,
        ])
        defer { bundle.remove() }

        let features = Set(
            SimulatorAppFeatureInference.infoPlistEvidence(bundleURL: bundle.url).map(\.feature)
        )

        #expect(features == [
            SimulatorFeatureID("photos-library"),
            SimulatorFeatureID("tracking-transparency"),
            SimulatorFeatureID("widgets-live-activities"),
        ])
    }

    @Test("Background modes say what the app keeps running for: calls, audio, silent pushes")
    func readsBackgroundModes() throws {
        let bundle = try TemporaryBundle(info: [
            "CFBundleIdentifier": "br.com.example.app",
            "UIBackgroundModes": ["voip", "audio", "remote-notification", "fetch"],
        ])
        defer { bundle.remove() }

        let evidence = SimulatorAppFeatureInference.infoPlistEvidence(bundleURL: bundle.url)

        #expect(Set(evidence.map(\.feature)) == [
            SimulatorFeatureID("calling-callkit"),
            SimulatorFeatureID("now-playing"),
            SimulatorFeatureID("push"),
        ])
        #expect(evidence.contains { $0.evidence == "UIBackgroundModes: voip" })
    }

    @Test("A widget extension is read from the app's own PlugIns")
    func readsExtensions() throws {
        let bundle = try TemporaryBundle(info: ["CFBundleIdentifier": "br.com.example.app"])
        defer { bundle.remove() }
        try bundle.addExtension(named: "Widget.appex", point: "com.apple.widgetkit-extension")
        try bundle.addExtension(named: "Notify.appex", point: "com.apple.usernotifications.service")
        try bundle.addExtension(named: "Share.appex", point: "com.apple.share-services")

        let features = Set(
            SimulatorAppFeatureInference.extensionEvidence(bundleURL: bundle.url).map(\.feature)
        )

        #expect(features
            == [SimulatorFeatureID("widgets-live-activities"), SimulatorFeatureID("push")])
    }

    @Test("A bundle with nothing to say is read as needing nothing")
    func aQuietBundleSaysNothing() async throws {
        let bundle = try TemporaryBundle(info: ["CFBundleIdentifier": "br.com.example.app"])
        defer { bundle.remove() }
        let inference = SimulatorAppFeatureInference(commandExecutor: SilentCodesign())

        #expect(await inference.inspect(bundleURL: bundle.url) == [])
    }

    @Test("One feature is reported once, whichever place named it first")
    func evidenceIsDeduplicated() async throws {
        let bundle = try TemporaryBundle(info: [
            "CFBundleIdentifier": "br.com.example.app",
            "NSSupportsLiveActivities": true,
        ])
        defer { bundle.remove() }
        try bundle.addExtension(named: "Widget.appex", point: "com.apple.widgetkit-extension")

        let evidence = await SimulatorAppFeatureInference(commandExecutor: SilentCodesign())
            .inspect(bundleURL: bundle.url)

        #expect(evidence.map(\.feature) == [SimulatorFeatureID("widgets-live-activities")])
    }

    @Test("Every feature the inference can name is one the catalog has")
    func everyInferredFeatureExists() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()

        let named = Set(SimulatorAppFeatureInference.entitlementFeatures.map(\.feature))
            .union(SimulatorAppFeatureInference.infoPlistFeatures.values)
            .union(SimulatorAppFeatureInference.extensionPointFeatures.values)

        #expect(named.filter { catalog.feature($0) == nil }.sorted() == [])
    }
}

private struct TemporaryBundle {
    let url: URL

    init(info: [String: Any]) throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("Example-\(UUID().uuidString).app", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: url.appendingPathComponent("Info.plist"))
    }

    func addExtension(named name: String, point: String) throws {
        let directory = url
            .appendingPathComponent("PlugIns", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "br.com.example.app.\(name)",
            "NSExtension": ["NSExtensionPointIdentifier": point],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: directory.appendingPathComponent("Info.plist"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// `codesign` on an unsigned Simulator build: exits clean with nothing to say.
private struct SilentCodesign: SimulatorCommandExecuting {
    func run(
        _: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        SimulatorCommandResult(termination: .exited(0), standardOutput: "", standardError: "")
    }

    func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("App inference uses only finite commands.")
    }
}
