import Foundation
import TrailRuntime

/// Reads an app bundle to guess which guest features it will reach for.
///
/// Without this, an app that wants push on a Simulator with push off gets no token and no error,
/// and whoever is testing it spends an afternoon on a bug that is not there. So at install Trail
/// reads what the app declares about itself — its entitlements, its Info.plist, its extensions —
/// and, for anything the profile has turned off, raises an offer.
///
/// It only ever guesses and offers. Nothing changes until the person says yes, and a wrong guess
/// costs a line in the Device tab.
public struct SimulatorAppFeatureInference: Sendable {
    /// Entitlement key → the feature it needs. Prefix keys match any entitlement under them.
    static let entitlementFeatures: [(key: String, feature: SimulatorFeatureID, isPrefix: Bool)] = [
        ("aps-environment", SimulatorFeatureID("push"), false),
        ("com.apple.developer.aps-environment", SimulatorFeatureID("push"), false),
        ("com.apple.developer.associated-domains", SimulatorFeatureID("universal-links"), false),
        ("com.apple.developer.in-app-payments", SimulatorFeatureID("wallet-apple-pay"), false),
        ("com.apple.developer.pass-type-identifiers", SimulatorFeatureID("wallet-apple-pay"), false),
        (
            "com.apple.developer.devicecheck.appattest-environment",
            SimulatorFeatureID("app-attest"),
            false
        ),
        ("com.apple.developer.healthkit", SimulatorFeatureID("health-home-fitness"), true),
        ("com.apple.developer.homekit", SimulatorFeatureID("health-home-fitness"), false),
        ("com.apple.developer.siri", SimulatorFeatureID("siri-intelligence"), false),
        ("com.apple.developer.icloud-container", SimulatorFeatureID("icloud-sync"), true),
        ("com.apple.developer.ubiquity", SimulatorFeatureID("icloud-sync"), true),
        ("com.apple.developer.applesignin", SimulatorFeatureID("apple-account"), false),
        ("com.apple.developer.contacts", SimulatorFeatureID("contacts"), true),
        ("com.apple.developer.game-center", SimulatorFeatureID("game-center"), false),
        ("com.apple.developer.family-controls", SimulatorFeatureID("family-screen-time"), false),
        ("com.apple.developer.icloud-services", SimulatorFeatureID("icloud-sync"), false),
    ]

    /// `UIBackgroundModes` entry → the feature it needs.
    static let backgroundModeFeatures: [String: SimulatorFeatureID] = [
        "voip": SimulatorFeatureID("calling-callkit"),
        "audio": SimulatorFeatureID("now-playing"),
        "remote-notification": SimulatorFeatureID("push"),
    ]

    /// Info.plist key → the feature it needs.
    static let infoPlistFeatures: [String: SimulatorFeatureID] = [
        "NSSupportsLiveActivities": SimulatorFeatureID("widgets-live-activities"),
        "NSPhotoLibraryUsageDescription": SimulatorFeatureID("photos-library"),
        "NSPhotoLibraryAddUsageDescription": SimulatorFeatureID("photos-library"),
        "NSContactsUsageDescription": SimulatorFeatureID("contacts"),
        "NSCalendarsUsageDescription": SimulatorFeatureID("calendar-reminders"),
        "NSCalendarsFullAccessUsageDescription": SimulatorFeatureID("calendar-reminders"),
        "NSRemindersUsageDescription": SimulatorFeatureID("calendar-reminders"),
        "NSRemindersFullAccessUsageDescription": SimulatorFeatureID("calendar-reminders"),
        "NSHealthShareUsageDescription": SimulatorFeatureID("health-home-fitness"),
        "NSHealthUpdateUsageDescription": SimulatorFeatureID("health-home-fitness"),
        "NSHomeKitUsageDescription": SimulatorFeatureID("health-home-fitness"),
        "NSUserTrackingUsageDescription": SimulatorFeatureID("tracking-transparency"),
        "NSSiriUsageDescription": SimulatorFeatureID("siri-intelligence"),
        "NSSpeechRecognitionUsageDescription": SimulatorFeatureID("siri-intelligence"),
    ]

    /// `NSExtensionPointIdentifier` of a bundled extension → the feature it needs.
    static let extensionPointFeatures: [String: SimulatorFeatureID] = [
        "com.apple.widgetkit-extension": SimulatorFeatureID("widgets-live-activities"),
        "com.apple.intents-service": SimulatorFeatureID("siri-intelligence"),
        "com.apple.intents-ui-service": SimulatorFeatureID("siri-intelligence"),
        "com.apple.appintents-extension": SimulatorFeatureID("siri-intelligence"),
        "com.apple.usernotifications.service": SimulatorFeatureID("push"),
        "com.apple.usernotifications.content-extension": SimulatorFeatureID("push"),
        "com.apple.spotlight.index": SimulatorFeatureID("spotlight"),
    ]

    /// System framework the app links → the feature behind it. Linking says the app reaches for it
    /// even when no entitlement or usage string is needed (a Wallet pass, an App Intent).
    static let frameworkFeatures: [String: SimulatorFeatureID] = [
        "PassKit": SimulatorFeatureID("wallet-apple-pay"),
        "AppIntents": SimulatorFeatureID("siri-intelligence"),
        "Intents": SimulatorFeatureID("siri-intelligence"),
        "IntentsUI": SimulatorFeatureID("siri-intelligence"),
        "StoreKit": SimulatorFeatureID("storekit"),
        "Contacts": SimulatorFeatureID("contacts"),
        "ContactsUI": SimulatorFeatureID("contacts"),
        "EventKit": SimulatorFeatureID("calendar-reminders"),
        "EventKitUI": SimulatorFeatureID("calendar-reminders"),
        "Photos": SimulatorFeatureID("photos-library"),
        "PhotosUI": SimulatorFeatureID("photos-library"),
        "HealthKit": SimulatorFeatureID("health-home-fitness"),
        "HomeKit": SimulatorFeatureID("health-home-fitness"),
        "GameKit": SimulatorFeatureID("game-center"),
        "CallKit": SimulatorFeatureID("calling-callkit"),
        "WidgetKit": SimulatorFeatureID("widgets-live-activities"),
        "ActivityKit": SimulatorFeatureID("widgets-live-activities"),
        "AppTrackingTransparency": SimulatorFeatureID("tracking-transparency"),
        "CloudKit": SimulatorFeatureID("icloud-sync"),
        "DeviceCheck": SimulatorFeatureID("app-attest"),
        "MapKit": SimulatorFeatureID("maps-apple"),
        "MediaPlayer": SimulatorFeatureID("now-playing"),
        "FamilyControls": SimulatorFeatureID("family-screen-time"),
        "CoreSpotlight": SimulatorFeatureID("spotlight"),
        // A web view checks pages against Safe Browsing, one of the Safari services.
        "WebKit": SimulatorFeatureID("safari-browsing"),
    ]

    /// Embedded frameworks read for what they link; past this many, the rest are skipped.
    static let embeddedFrameworkLimit = 200

    private let commandExecutor: any SimulatorCommandExecuting
    private let timeoutNanoseconds: UInt64

    public init(
        commandExecutor: any SimulatorCommandExecuting,
        timeoutNanoseconds: UInt64 = 20_000_000_000
    ) {
        self.commandExecutor = commandExecutor
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    /// Everything the bundle at `bundleURL` says about itself, sorted and without repeats.
    public func inspect(bundleURL: URL) async -> [SimulatorAppFeatureEvidence] {
        var found: [SimulatorFeatureID: String] = [:]

        // The most specific evidence names the feature: an entitlement, then a usage string or an
        // extension, then a linked framework or a shipped App Intent.
        let binary = Self.binaryEvidence(bundleURL: bundleURL)
        let linkedFrameworks = binary.filter { $0.evidence.hasSuffix(".framework") }
        let binarySymbols = binary.filter { !$0.evidence.hasSuffix(".framework") }
        // One annotated list rather than a seven-term `+` chain: Swift 6.2's type checker gives
        // up on the chain ("unable to type-check this expression in reasonable time"), and that
        // single expression was the only thing keeping the package from building under Xcode 26.
        let ordered: [[SimulatorAppFeatureEvidence]] = [
            await entitlementEvidence(bundleURL: bundleURL),
            binarySymbols,
            Self.infoPlistEvidence(bundleURL: bundleURL),
            Self.extensionEvidence(bundleURL: bundleURL),
            linkedFrameworks,
            Self.appIntentsEvidence(bundleURL: bundleURL),
            Self.embeddedFrameworkEvidence(bundleURL: bundleURL),
        ]
        for evidence in ordered.joined() {
            found[evidence.feature] = found[evidence.feature] ?? evidence.evidence
        }

        return found
            .map { SimulatorAppFeatureEvidence(feature: $0.key, evidence: $0.value) }
            .sorted { $0.feature < $1.feature }
    }

    private func entitlementEvidence(bundleURL: URL) async -> [SimulatorAppFeatureEvidence] {
        let result: SimulatorCommandResult
        do {
            result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: "/usr/bin/codesign",
                    arguments: ["-d", "--entitlements", ":-", "--xml", bundleURL.path],
                    outputLimitBytes: 1 * 1_024 * 1_024
                ),
                timeoutNanoseconds: timeoutNanoseconds
            )
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Could not read the entitlements of \(bundleURL.lastPathComponent, privacy: .private); the app's own Info.plist still speaks. cause=\(error: error)"
            )
            return []
        }
        guard result.termination.succeeded else { return [] }
        return Self.entitlementEvidence(xml: result.standardOutput)
    }

    /// `codesign` prints the entitlements plist; an unsigned Simulator build prints nothing,
    /// which is not an error, only silence.
    static func entitlementEvidence(xml: String) -> [SimulatorAppFeatureEvidence] {
        guard let data = xml.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let entitlements = plist as? [String: Any]
        else {
            return []
        }
        var evidence: [SimulatorAppFeatureEvidence] = []
        for key in entitlements.keys {
            for rule in entitlementFeatures
                where rule.isPrefix ? key.hasPrefix(rule.key) : key == rule.key
            {
                evidence.append(SimulatorAppFeatureEvidence(feature: rule.feature, evidence: key))
            }
        }
        return evidence
    }

    /// The app's executable (and, in a Debug build, the `.debug.dylib` that holds its code): the
    /// entitlements a Simulator build embeds, and the system frameworks it links.
    static func binaryEvidence(bundleURL: URL) -> [SimulatorAppFeatureEvidence] {
        guard let info = readPlist(at: bundleURL.appendingPathComponent("Info.plist")),
              let executable = info["CFBundleExecutable"] as? String
        else {
            return []
        }
        let candidates = [executable, executable + ".debug.dylib"]
            .map { bundleURL.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        var evidence: [SimulatorAppFeatureEvidence] = []
        for url in candidates {
            guard let binary = SimulatorAppBinary.read(at: url) else {
                IOSSimulatorLog.runtime.debug(
                    "Not a readable Mach-O: \(url.lastPathComponent, privacy: .private); the bundle's plists still speak."
                )
                continue
            }
            if let xml = binary.entitlementsXML {
                evidence += entitlementEvidence(xml: xml)
            }
            evidence += frameworkEvidence(linkedLibraries: binary.linkedLibraries)
        }
        return evidence
    }

    /// The SDKs the app ships in `Frameworks/`: an SDK that links a system framework reaches for
    /// its service on the app's behalf ("Qualtrics → StoreKit.framework").
    static func embeddedFrameworkEvidence(bundleURL: URL) -> [SimulatorAppFeatureEvidence] {
        let folder = bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return []
        }
        var evidence: [SimulatorAppFeatureEvidence] = []
        for name in names.sorted().prefix(embeddedFrameworkLimit) {
            let binary: URL
            let sdk: String
            if name.hasSuffix(".framework") {
                sdk = String(name.dropLast(".framework".count))
                binary = folder.appendingPathComponent(name, isDirectory: true).appendingPathComponent(sdk)
            } else if name.hasSuffix(".dylib") {
                sdk = String(name.dropLast(".dylib".count))
                binary = folder.appendingPathComponent(name)
            } else {
                continue
            }
            guard let read = SimulatorAppBinary.read(at: binary) else { continue }
            evidence += frameworkEvidence(linkedLibraries: read.linkedLibraries).map {
                SimulatorAppFeatureEvidence(feature: $0.feature, evidence: "\(sdk) → \($0.evidence)")
            }
        }
        return evidence
    }

    /// `/System/Library/Frameworks/PassKit.framework/PassKit` → "PassKit.framework" for Wallet.
    static func frameworkEvidence(linkedLibraries: [String]) -> [SimulatorAppFeatureEvidence] {
        linkedLibraries.compactMap { path in
            guard path.hasPrefix("/System/Library/Frameworks/") else { return nil }
            let name = URL(fileURLWithPath: path).lastPathComponent
            return frameworkFeatures[name].map {
                SimulatorAppFeatureEvidence(feature: $0, evidence: "\(name).framework")
            }
        }
    }

    /// App Intents the app ships (`Metadata.appintents`), which Siri and Shortcuts run.
    static func appIntentsEvidence(bundleURL: URL) -> [SimulatorAppFeatureEvidence] {
        let actions = bundleURL
            .appendingPathComponent("Metadata.appintents", isDirectory: true)
            .appendingPathComponent("extract.actionsdata")
        guard let data = try? Data(contentsOf: actions),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let declared = json["actions"] as? [String: Any],
              let first = declared.keys.sorted().first
        else {
            return []
        }
        return [SimulatorAppFeatureEvidence(feature: SimulatorFeatureID("siri-intelligence"), evidence: "App Intent \(first)")]
    }

    static func infoPlistEvidence(bundleURL: URL) -> [SimulatorAppFeatureEvidence] {
        guard let info = readPlist(at: bundleURL.appendingPathComponent("Info.plist")) else {
            return []
        }
        let keys = infoPlistFeatures
            .filter { info[$0.key] != nil }
            .map { SimulatorAppFeatureEvidence(feature: $0.value, evidence: $0.key) }
        let modes = (info["UIBackgroundModes"] as? [String] ?? []).compactMap { mode in
            backgroundModeFeatures[mode].map {
                SimulatorAppFeatureEvidence(feature: $0, evidence: "UIBackgroundModes: \(mode)")
            }
        }
        return keys + modes
    }

    static func extensionEvidence(bundleURL: URL) -> [SimulatorAppFeatureEvidence] {
        let plugIns = bundleURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: plugIns.path) else {
            return []
        }
        var evidence: [SimulatorAppFeatureEvidence] = []
        for name in names.sorted() where name.hasSuffix(".appex") {
            let info = plugIns
                .appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("Info.plist")
            // Older extensions say it under `NSExtension`, ExtensionKit ones under
            // `EXAppExtensionAttributes`.
            guard let plist = readPlist(at: info),
                  let point = (plist["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
                      ?? (plist["EXAppExtensionAttributes"] as? [String: Any])?["EXExtensionPointIdentifier"] as? String,
                  let feature = extensionPointFeatures[point]
            else {
                continue
            }
            evidence.append(SimulatorAppFeatureEvidence(feature: feature, evidence: point))
        }
        return evidence
    }

    private static func readPlist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        else {
            return nil
        }
        return plist as? [String: Any]
    }
}
