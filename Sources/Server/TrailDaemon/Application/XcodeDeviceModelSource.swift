import Foundation
#if canImport(TrailMedia)
import Crypto
import TrailLogging
import TrailMedia
import TrailRuntime

/// The foldable iPhone simulator's model ships inside the Mac's active Xcode (Apple's `V68.usdz`,
/// read in place). The daemon is the only Trail process that reads it: clients, the desktop
/// included, get it through `resolveDeviceModel` (apps only draw).
struct XcodeDeviceModelSource: DaemonDeviceModelSource {
    private static let logger = TrailLogger(.daemon, "device-model")
    /// The finishes V68 carries; the client picks one by its own appearance.
    private static let variants = ["Dark", "Light"]

    func modelFile(
        for deviceID: DeviceID,
        hardwareModel: String?,
        fold: DeviceFoldState
    ) async -> DaemonDeviceModelFile? {
        _ = hardwareModel
        // Only the iOS Simulator's multi-panel device (iPhone Duo) is modelled by V68.
        guard deviceID.namespace == .iOSSimulator, fold.panelCount == 2 else {
            Self.logger.debug(
                "No Xcode model for this foldable",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "panelCount": .public(fold.panelCount),
                ]
            )
            return nil
        }
        guard let url = await FoldModelLocator.modelURL() else { return nil }
        return DaemonDeviceModelFile(
            url: url,
            kind: .foldable3d,
            format: .usdz,
            sourceDescription: "xcode-\(Self.xcodeBuild(modelURL: url)):\(FoldModelLocator.relativeModelPath)",
            variants: Self.variants
        )
    }

    /// `ProductBuildVersion` of the Xcode the model came from, read from `Contents/version.plist`
    /// (`<Xcode>/Contents/<relative model path>`); `unknown` when it cannot be read.
    private static func xcodeBuild(modelURL: URL) -> String {
        var contents = modelURL
        for _ in FoldModelLocator.relativeModelPath.split(separator: "/") {
            contents.deleteLastPathComponent()
        }
        let plistURL = contents.appendingPathComponent("version.plist")
        do {
            let data = try Data(contentsOf: plistURL)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            if let build = (plist as? [String: Any])?["ProductBuildVersion"] as? String,
               !build.isEmpty,
               build.utf8.count <= 32,
               build.allSatisfy({ $0.isLetter || $0.isNumber })
            {
                return build
            }
            logger.debug("Xcode version.plist has no usable ProductBuildVersion")
        } catch {
            logger.debug(
                "Xcode version.plist unreadable",
                ["cause": .error(error)]
            )
        }
        return "unknown"
    }
}


/// An Android Emulator fold's model is built by the client from its AVD skin art (the Android
/// SDK's, or the art Trail downloaded): the daemon packs that art (`AndroidFoldArtPackage`) into
/// `cacheDirectory` and serves the package as it serves the iPhone Duo's model, so every client
/// (Trail Desktop and Trail Remote alike) draws it the same way.
struct AndroidFoldArtModelSource: DaemonDeviceModelSource {
    private static let logger = TrailLogger(.daemon, "device-model")
    let cacheDirectory: URL

    func modelFile(
        for deviceID: DeviceID,
        hardwareModel: String?,
        fold: DeviceFoldState
    ) async -> DaemonDeviceModelFile? {
        guard deviceID.namespace == .androidEmulator,
              let model = FoldDeviceModel(hardwareModel: hardwareModel),
              let spec = model.androidSpec
        else {
            Self.logger.debug(
                "No Android fold model for this device",
                [
                    "deviceId": .id(deviceID.rawValue),
                    "panelCount": .public(fold.panelCount),
                ]
            )
            return nil
        }
        guard let skin = spec.locateSkin() else {
            Self.logger.debug(
                "Android fold skin not on this Mac",
                ["deviceId": .id(deviceID.rawValue), "skin": .private(spec.skinName)]
            )
            return nil
        }
        let package: Data
        do {
            package = try AndroidFoldArtPackage.pack(spec: spec, skinDirectory: skin)
        } catch {
            Self.logger.debug(
                "Android fold art not packed",
                ["deviceId": .id(deviceID.rawValue), "cause": .error(error)]
            )
            return nil
        }
        // Named by its content: the same art keeps the same file (and its identity), so the store
        // hashes it once and a client keeps it across launches.
        let name = SHA256.hash(data: package).map { String(format: "%02x", $0) }.joined()
        let url = cacheDirectory.appendingPathComponent("\(name).androidFoldArt", isDirectory: false)
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                try package.write(to: url, options: .atomic)
            }
        } catch {
            Self.logger.debug(
                "Android fold art package not written",
                ["deviceId": .id(deviceID.rawValue), "cause": .error(error)]
            )
            return nil
        }
        return DaemonDeviceModelFile(
            url: url,
            kind: .foldable3d,
            format: .androidFoldArt,
            sourceDescription: "android-skin:\(spec.skinName)",
            variants: ["Dark", "Light"]
        )
    }
}

/// Every model this host can serve: the first source that has one for the device.
struct HostDeviceModelSource: DaemonDeviceModelSource {
    let sources: [any DaemonDeviceModelSource]

    func modelFile(
        for deviceID: DeviceID,
        hardwareModel: String?,
        fold: DeviceFoldState
    ) async -> DaemonDeviceModelFile? {
        for source in sources {
            if let file = await source.modelFile(for: deviceID, hardwareModel: hardwareModel, fold: fold) {
                return file
            }
        }
        return nil
    }
}
#endif

enum DaemonDeviceModelSources {
    /// The model sources of this host; `cacheDirectory` keeps the files it makes (an Android
    /// fold's packed art).
    static func host(cacheDirectory: URL) -> any DaemonDeviceModelSource {
        #if canImport(TrailMedia)
        HostDeviceModelSource(sources: [
            XcodeDeviceModelSource(),
            AndroidFoldArtModelSource(
                cacheDirectory: cacheDirectory.appendingPathComponent("device-models", isDirectory: true)
            ),
        ])
        #else
        _ = cacheDirectory
        return UnavailableDeviceModelSource()
        #endif
    }
}
