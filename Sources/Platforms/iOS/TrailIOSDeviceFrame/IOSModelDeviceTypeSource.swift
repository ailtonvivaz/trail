import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// The device type of a physical iPhone or iPad, found by its hardware model: the `.simdevicetype`
/// bundle whose `profile.plist` `modelIdentifier` equals the device's lockdown `ProductType`
/// (case-sensitive, exact). CoreSimulator ships one bundle per model, each naming its DeviceKit
/// chrome, so no model table lives in Trail; a model Xcode has no bundle for gets no frame.
///
/// A found bundle is kept; "no bundle" is not (a newer Xcode can add it), but is logged once per
/// model so repeated frame requests do not repeat the line.
package final class IOSModelDeviceTypeSource: IOSDeviceTypeSource {
    /// Where CoreSimulator installs its device type bundles.
    package static let defaultDeviceTypeDirectories = [
        URL(fileURLWithPath: "/Library/Developer/CoreSimulator/Profiles/DeviceTypes", isDirectory: true),
    ]

    private struct State {
        var found: IOSDeviceTypeBundle?
        var loggedMissing = false
    }

    private let modelIdentifier: String
    private let directories: [URL]
    private let state = Mutex(State())

    package init(
        modelIdentifier: String,
        directories: [URL] = IOSModelDeviceTypeSource.defaultDeviceTypeDirectories
    ) {
        self.modelIdentifier = modelIdentifier
        self.directories = directories
    }

    package func deviceType() async throws -> IOSDeviceTypeBundle? {
        if let found = state.withLock({ $0.found }) { return found }
        let modelIdentifier = self.modelIdentifier
        let directories = self.directories
        let match = await Task.detached(priority: .utility) {
            Self.scan(directories: directories, modelIdentifier: modelIdentifier)
        }.value
        try Task.checkCancellation()
        let logMissing = state.withLock { state -> Bool in
            if let match {
                state.found = match
                return false
            }
            defer { state.loggedMissing = true }
            return !state.loggedMissing
        }
        if logMissing {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit frame unavailable for the physical model; no device type bundle has modelIdentifier=\(modelIdentifier, privacy: .private)"
            )
        }
        return match
    }

    private static func scan(directories: [URL], modelIdentifier: String) -> IOSDeviceTypeBundle? {
        let candidates = Self.candidateModelIdentifiers(for: modelIdentifier)
        var fallbackMatch: IOSDeviceTypeBundle?
        for directory in directories {
            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil
                )
                .filter { $0.pathExtension == "simdevicetype" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            } catch {
                IOSDeviceFrameLog.runtime.debug(
                    "iOS DeviceKit device type directory could not be listed; error=\(error: error)"
                )
                continue
            }
            for bundle in entries {
                let profileURL = bundle
                    .appendingPathComponent("Contents", isDirectory: true)
                    .appendingPathComponent("Resources", isDirectory: true)
                    .appendingPathComponent("profile.plist")
                do {
                    let data = try Data(contentsOf: profileURL, options: [.mappedIfSafe])
                    let profile = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                    guard let model = (profile as? [String: Any])?["modelIdentifier"] as? String else { continue }
                    if model == modelIdentifier {
                        return IOSDeviceTypeBundle(bundleURL: bundle.standardizedFileURL, productFamily: nil)
                    }
                    if fallbackMatch == nil, candidates.contains(model) {
                        fallbackMatch = IOSDeviceTypeBundle(bundleURL: bundle.standardizedFileURL, productFamily: nil)
                    }
                } catch {
                    IOSDeviceFrameLog.runtime.debug(
                        "iOS DeviceKit device type profile skipped; bundle=\(bundle.lastPathComponent, privacy: .private) error=\(error: error)"
                    )
                }
            }
        }
        return fallbackMatch
    }

    /// CoreSimulator ships one `.simdevicetype` per iPad/iPhone generation (typically the Wi-Fi variant), while
    /// physical devices report separate identifiers for Cellular or high-storage SKUs sharing the identical chassis.
    private static func candidateModelIdentifiers(for modelIdentifier: String) -> [String] {
        guard let sibling = Self.chassisSiblings[modelIdentifier] else { return [modelIdentifier] }
        return [modelIdentifier, sibling]
    }

    private static let chassisSiblings: [String: String] = [
        // iPad Pro 11-inch (1st–4th gen, M4, M5)
        "iPad8,2": "iPad8,1", "iPad8,3": "iPad8,1", "iPad8,4": "iPad8,1",
        "iPad8,10": "iPad8,9",
        "iPad13,4": "iPad13,5", "iPad13,6": "iPad13,5", "iPad13,7": "iPad13,5",
        "iPad14,4": "iPad14,3",
        "iPad16,3": "iPad16,4",
        "iPad17,1": "iPad17,2",
        // iPad Pro 12.9-inch / 13-inch
        "iPad8,6": "iPad8,5", "iPad8,7": "iPad8,5", "iPad8,8": "iPad8,5",
        "iPad8,11": "iPad8,12",
        "iPad13,8": "iPad13,10", "iPad13,9": "iPad13,10", "iPad13,11": "iPad13,10",
        "iPad14,6": "iPad14,5",
        "iPad16,5": "iPad16,6",
        "iPad17,3": "iPad17,4",
        // iPad Air
        "iPad11,4": "iPad11,3",
        "iPad13,1": "iPad13,2",
        "iPad13,16": "iPad13,17",
        "iPad14,8": "iPad14,9", "iPad14,10": "iPad14,11",
        "iPad15,4": "iPad15,3", "iPad15,6": "iPad15,5",
        "iPad16,8": "iPad16,9", "iPad16,10": "iPad16,11",
        // iPad & iPad mini
        "iPad11,2": "iPad11,1",
        "iPad11,6": "iPad11,7",
        "iPad12,1": "iPad12,2",
        "iPad13,19": "iPad13,18",
        "iPad14,2": "iPad14,1",
        "iPad15,8": "iPad15,7",
        "iPad16,1": "iPad16,2",
    ]

    /// The device's screen held upright, from the first integrated display of the bundle's
    /// `capabilities.plist` (native pixels and scale). Lets a shell be drawn before any Session reads
    /// the live geometry. Nil when there is no bundle or the plist names no integrated display.
    package func portraitScreenGeometry() async throws -> ScreenGeometry? {
        guard let bundle = try await deviceType() else { return nil }
        let capabilitiesURL = bundle.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("capabilities.plist")
        do {
            let data = try Data(contentsOf: capabilitiesURL, options: [.mappedIfSafe])
            let root = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            let capabilities = (root as? [String: Any])?["capabilities"] as? [String: Any]
            let displays = capabilities?["displays"] as? [[String: Any]] ?? []
            guard let display = displays.first(where: { $0["displayType"] as? String == "integrated" }),
                  let width = (display["width"] as? NSNumber)?.intValue,
                  let height = (display["height"] as? NSNumber)?.intValue,
                  let scale = (display["scale"] as? NSNumber)?.doubleValue,
                  width > 0, height > 0, scale > 0, scale.isFinite
            else {
                IOSDeviceFrameLog.runtime.debug(
                    "iOS DeviceKit capabilities name no integrated display; bundle=\(bundle.bundleURL.lastPathComponent, privacy: .private)"
                )
                return nil
            }
            return try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(
                    x: 0, y: 0, width: Double(width) / scale, height: Double(height) / scale
                ),
                pixelSize: ScreenPixelSize(width: width, height: height),
                scale: scale
            )
        } catch {
            IOSDeviceFrameLog.runtime.debug(
                "iOS DeviceKit capabilities could not be read for the shell geometry; error=\(error: error)"
            )
            return nil
        }
    }
}
