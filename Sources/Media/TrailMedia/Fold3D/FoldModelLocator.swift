import Foundation
import TrailLogging

/// Finds the iPhone Duo model inside the active Xcode. The model is Apple's and is read in place
/// only; when it is missing the mirror stays 2D.
public enum FoldModelLocator {
    public static let relativeModelPath = "SharedFrameworks/DeviceKit.framework/Versions/A/PlugIns/"
        + "CoreDevicePopDeviceKitExtension.devicekitplugin/Contents/Resources/V68.usdz"

    /// The developer directory to read the model from instead of the process's `DEVELOPER_DIR` and
    /// `xcode-select`, for the current task and its children. Tests set it instead of changing the
    /// process environment, which tests running in parallel share.
    @TaskLocal static var developerDirectoryOverride: String?

    /// The model lives in the Mac's Xcode: on iOS there is none to read (a client gets it from
    /// the Mac, or stays 2D).
    public static func modelURL() async -> URL? {
        #if os(macOS)
        guard let developerDirectory = await developerDirectory() else { return nil }
        // `<Xcode>/Contents/Developer` → `<Xcode>/Contents/SharedFrameworks/…`
        let url = URL(fileURLWithPath: developerDirectory)
            .deletingLastPathComponent()
            .appendingPathComponent(relativeModelPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            MediaLog.render.debug(
                "Fold model not found in active Xcode path=\(url.path, privacy: .private)"
            )
            return nil
        }
        return url
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private static func developerDirectory() async -> String? {
        if let override = developerDirectoryOverride { return override }
        if let override = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !override.isEmpty {
            return override
        }
        return await Task.detached(priority: .utility) { () -> String? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
            process.arguments = ["-p"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    MediaLog.render.debug(
                        "xcode-select failed status=\(process.terminationStatus, privacy: .public)"
                    )
                    return nil
                }
                let path = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return path.isEmpty ? nil : path
            } catch {
                MediaLog.render.debug(
                    "xcode-select unavailable error=\(error: error)"
                )
                return nil
            }
        }.value
    }
    #endif
}
