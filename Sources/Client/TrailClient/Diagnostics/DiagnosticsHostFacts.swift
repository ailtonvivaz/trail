// Part of the Mac's diagnostics export (see DiagnosticsExporter.swift).
#if canImport(Subprocess)
import Foundation
import TrailLogging

/// The host facts that are files, not commands: which Xcode generation owns the shared
/// CoreSimulator, whether the shared frameworks moved together, the device type profiles, the
/// device chrome and the two guest services Trail picks its input and clipboard routes from. They
/// decide what Trail can do on a host and none of them shows in `xcodebuild -version`.
///
/// Read once: a development archive writes them as `host/summary.txt`, a release archive as typed
/// facts in `host/facts.json`.
struct DiagnosticsHostFacts: Sendable {
    /// The keys of a bundle's `Info.plist` the export reads.
    struct BundleInfo: Sendable, Hashable {
        var shortVersion: String?
        var bundleVersion: String?
        var xcode: String?
        var xcodeBuild: String?
        var platformVersion: String?

        init(_ plist: [String: Any]) {
            func value(_ key: String) -> String? { plist[key].map { "\($0)" } }
            shortVersion = value("CFBundleShortVersionString")
            bundleVersion = value("CFBundleVersion")
            xcode = value("DTXcode")
            xcodeBuild = value("DTXcodeBuild")
            platformVersion = value("DTPlatformVersion")
        }
    }

    struct XcodeApp: Sendable, Hashable {
        /// The app's file name: a development archive only (users rename their Xcodes).
        var fileName: String
        var info: BundleInfo?
    }

    struct DeviceTypeProfile: Sendable, Hashable {
        /// Development archive only.
        var fileName: String
        var info: BundleInfo?
        var hasDisplays: Bool
    }

    /// The shared frameworks besides CoreSimulator, in the order they are reported.
    static let sharedFrameworks: [StaticString] = ["CoreDevice", "CoreDeviceUtilities", "ROCKit", "DVTDownloads"]
    static let guestServiceNames: [StaticString] = ["dtuhidd", "dtpasteboardd"]

    var xcodes: [XcodeApp]
    var coreSimulator: BundleInfo?
    var frameworks: [(name: StaticString, info: BundleInfo?)]
    /// Development archive only, to say where no profile was found.
    var profilesFolder: String
    var deviceTypeProfile: DeviceTypeProfile?
    /// `nil` when there is no DeviceKit chrome folder.
    var deviceKitChromes: Int?
    var guestServices: [(name: StaticString, present: Bool)]

    static func read(systemRoot root: URL) -> Self {
        let developer = root.appendingPathComponent("Library/Developer", isDirectory: true)
        let frameworksFolder = developer.appendingPathComponent("PrivateFrameworks", isDirectory: true)

        let xcodes = (contents(of: root.appendingPathComponent("Applications", isDirectory: true)) ?? [])
            .filter { name in
                name.hasSuffix(".app") && (name == "Xcode.app" || name.hasPrefix("Xcode-") || name.hasPrefix("Xcode_"))
            }
            .sorted()
            .map { name in
                XcodeApp(
                    fileName: name,
                    info: plist(at: root.appendingPathComponent("Applications/\(name)/Contents/Info.plist"))
                        .map(BundleInfo.init)
                )
            }

        let profiles = developer.appendingPathComponent("CoreSimulator/Profiles/DeviceTypes", isDirectory: true)
        let profile = (contents(of: profiles) ?? [])
            .filter { $0.hasPrefix("iPhone") && $0.hasSuffix(".simdevicetype") }
            .sorted()
            .first
            .map { name in
                let bundle = profiles.appendingPathComponent(name, isDirectory: true)
                let capabilities = plist(at: bundle.appendingPathComponent("Contents/Resources/capabilities.plist"))
                return DeviceTypeProfile(
                    fileName: name,
                    info: bundleInfo(bundle),
                    hasDisplays: (capabilities?["capabilities"] as? [String: Any])?["displays"] != nil
                )
            }

        let guest = frameworksFolder.appendingPathComponent(
            "CoreSimulator.framework/Resources/Platforms/iphoneos/usr/libexec",
            isDirectory: true
        )
        return Self(
            xcodes: xcodes,
            coreSimulator: bundleInfo(frameworksFolder.appendingPathComponent("CoreSimulator.framework")),
            frameworks: sharedFrameworks.map { name in
                (name: name, info: bundleInfo(frameworksFolder.appendingPathComponent("\(name).framework")))
            },
            profilesFolder: profiles.path,
            deviceTypeProfile: profile,
            deviceKitChromes: contents(of: developer.appendingPathComponent("DeviceKit/Chrome", isDirectory: true))
                .map { names in names.count { $0.hasSuffix(".devicechrome") } },
            guestServices: guestServiceNames.map { name in
                (name: name, present: FileManager.default.fileExists(atPath: guest.appendingPathComponent("\(name)").path))
            }
        )
    }

    // MARK: - Development: text

    var summaryLines: [String] {
        func text(_ value: String?) -> String { value ?? "unknown" }
        var lines: [String] = []
        lines.append(
            "every Xcode here: \(xcodes.isEmpty ? "none under /Applications" : xcodes.map(\.fileName).joined(separator: ", "))"
        )
        if let coreSimulator {
            // Raw keys, not a guess at which Xcode installed it: DTXcode/DTXcodeBuild name the Xcode
            // that built the framework, DTPlatformVersion the SDK platform Trail matches against.
            lines.append(
                "CoreSimulator: \(text(coreSimulator.shortVersion)) (\(text(coreSimulator.bundleVersion))) "
                    + "DTXcode=\(text(coreSimulator.xcode)) DTXcodeBuild=\(text(coreSimulator.xcodeBuild)) "
                    + "DTPlatformVersion=\(text(coreSimulator.platformVersion))"
            )
        } else {
            lines.append("CoreSimulator: absent")
        }
        for framework in frameworks {
            lines.append("\(framework.name): \(framework.info.map { text($0.bundleVersion) } ?? "absent")")
        }
        if let deviceTypeProfile {
            lines.append("device type profile: \(deviceTypeProfile.fileName) v\(text(deviceTypeProfile.info?.bundleVersion))")
            lines.append("capabilities.displays: \(deviceTypeProfile.hasDisplays ? "present" : "absent")")
        } else {
            lines.append("device type profile: none under \(profilesFolder)")
        }
        lines.append(deviceKitChromes.map { "DeviceKit: present (\($0) chromes)" } ?? "DeviceKit: absent")
        for service in guestServices {
            lines.append("guest \(service.name): \(service.present ? "present" : "absent")")
        }
        return lines
    }

    // MARK: - Release: typed facts

    /// Versions and presence only: never a file name or a path.
    var fact: DiagnosticsFact {
        func versions(_ info: BundleInfo?) -> DiagnosticsFact {
            guard let info else { return .object([("present", .flag(false))]) }
            return .object([
                ("present", .flag(true)),
                ("shortVersion", .version(info.shortVersion)),
                ("bundleVersion", .version(info.bundleVersion)),
                ("xcode", .version(info.xcode)),
                ("xcodeBuild", .version(info.xcodeBuild)),
                ("platformVersion", .version(info.platformVersion)),
            ])
        }
        return .object([
            ("xcodesInApplications", .list(xcodes.map { xcode in
                .object([
                    ("version", .version(xcode.info?.shortVersion)),
                    ("xcode", .version(xcode.info?.xcode)),
                    ("build", .version(xcode.info?.xcodeBuild)),
                ])
            })),
            ("coreSimulator", versions(coreSimulator)),
            ("frameworks", .object(frameworks.map { (key: $0.name, value: versions($0.info)) })),
            ("deviceTypeProfile", deviceTypeProfile.map { profile in
                .object([
                    ("version", .version(profile.info?.bundleVersion)),
                    ("capabilitiesDisplays", .flag(profile.hasDisplays)),
                ])
            } ?? .absent),
            ("deviceKit", .object([
                ("present", .flag(deviceKitChromes != nil)),
                ("chromes", .integer(deviceKitChromes)),
            ])),
            ("guestServices", .object(guestServices.map { (key: $0.name, value: .flag($0.present)) })),
        ])
    }

    // MARK: - Reading

    private static func bundleInfo(_ bundle: URL) -> BundleInfo? {
        for relative in ["Versions/A/Resources/Info.plist", "Contents/Info.plist", "Resources/Info.plist"] {
            if let dictionary = plist(at: bundle.appendingPathComponent(relative)) {
                return BundleInfo(dictionary)
            }
        }
        return nil
    }

    /// A property list file as a dictionary; `nil` when there is none. A file that is there and
    /// cannot be read is logged: it is a fact about the host, not a reason to fail the export.
    static func plist(at url: URL) -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let plist = try PropertyListSerialization.propertyList(from: try Data(contentsOf: url), format: nil)
            return plist as? [String: Any]
        } catch {
            DiagnosticsExporter.logger.debug(
                "Host property list unreadable",
                ["file": .private(url.path), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    /// A folder's entries; `nil` when there is no such folder.
    static func contents(of folder: URL) -> [String]? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch {
            DiagnosticsExporter.logger.debug(
                "Host folder unreadable",
                ["folder": .private(folder.path), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }
}
#endif
