import Foundation
import TrailAndroidShared
import TrailRuntime

/// What to write for one AVD. `skinPath` is the absolute folder of the device-art skin, when present.
package struct AndroidAVDSpec: Sendable, Equatable {
    package var name: String
    package var displayName: String
    package var apiLevel: Int
    package var tag: String
    package var abi: String
    package var profileID: String
    package var screenWidth: Int
    package var screenHeight: Int
    package var density: Int
    package var ramMB: Int
    package var dataPartition: String
    package var skinPath: URL?

    package init(
        name: String, displayName: String, apiLevel: Int, tag: String = "google_apis",
        abi: String = "arm64-v8a", profileID: String, screenWidth: Int, screenHeight: Int,
        density: Int, ramMB: Int = 4096, dataPartition: String = "6G", skinPath: URL? = nil
    ) {
        self.name = name
        self.displayName = displayName
        self.apiLevel = apiLevel
        self.tag = tag
        self.abi = abi
        self.profileID = profileID
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.density = density
        self.ramMB = ramMB
        self.dataPartition = dataPartition
        self.skinPath = skinPath
    }
}

package enum AndroidAVDWriteError: Error, Sendable, Equatable {
    case disk(detail: String)
    case unknown(detail: String)

    package var failureClassName: String {
        switch self {
        case .disk: "disk"
        case .unknown: "unknown"
        }
    }
}

/// Writes an AVD without `avdmanager` (runbook §3): `<name>.avd/config.ini` first (in a temp folder,
/// then renamed), the `<name>.ini` pointer last, so a crash never leaves an ini without its folder.
package struct AndroidAVDWriter: Sendable {
    private let avdHome: URL

    /// `avdHome` nil resolves like the frame resolver (`ANDROID_AVD_HOME`, `ANDROID_SDK_HOME`, `~/.android/avd`).
    package init(avdHome: URL? = nil) {
        self.avdHome = avdHome ?? AndroidAVDDeviceFrameResolver.defaultAVDDirectory()
    }

    /// - Returns: the final AVD name (suffixed `_2`, `_3`... on collision).
    @discardableResult
    package func write(_ spec: AndroidAVDSpec) throws -> String {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: avdHome, withIntermediateDirectories: true)
            let (name, displayName) = availableName(name: spec.name, displayName: spec.displayName)
            let folder = avdHome.appendingPathComponent("\(name).avd", isDirectory: true)
            let pointer = avdHome.appendingPathComponent("\(name).ini")

            let temp = avdHome.appendingPathComponent(".\(name).avd.tmp-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: temp, withIntermediateDirectories: true)
            do {
                try Self.configINI(spec, name: name, displayName: displayName)
                    .write(to: temp.appendingPathComponent("config.ini"), atomically: false, encoding: .utf8)
                try fileManager.moveItem(at: temp, to: folder)
            } catch {
                AndroidSetupCleanup.remove(
                    temp, fileManager: fileManager, log: AndroidAVDWriterLog.log, reason: "AVD temp folder after a failed write")
                throw error
            }
            do {
                try Self.pointerINI(folder: folder, name: name, apiLevel: spec.apiLevel)
                    .write(to: pointer, atomically: true, encoding: .utf8)
            } catch {
                AndroidSetupCleanup.remove(
                    folder, fileManager: fileManager, log: AndroidAVDWriterLog.log, reason: "AVD folder after a failed pointer")
                throw error
            }
            return name
        } catch {
            AndroidAVDWriterLog.log.debug(
                "AVD could not be written",
                ["name": .private(spec.name), "error": .error(error)])
            if AndroidPackageInstallError.isOutOfSpace(error) {
                throw AndroidAVDWriteError.disk(detail: "no space left on device")
            }
            throw AndroidAVDWriteError.unknown(detail: String(describing: type(of: error)))
        }
    }

    /// The name an AVD of `name` would get now (`_2`, `_3`... when taken); what `write` will use.
    package func availableName(name: String, displayName: String) -> (name: String, displayName: String) {
        let fileManager = FileManager.default
        func taken(_ name: String) -> Bool {
            fileManager.fileExists(atPath: avdHome.appendingPathComponent("\(name).ini").path)
                || fileManager.fileExists(atPath: avdHome.appendingPathComponent("\(name).avd").path)
        }
        guard taken(name) else { return (name, displayName) }
        var index = 2
        while taken("\(name)_\(index)") { index += 1 }
        return ("\(name)_\(index)", "\(displayName) \(index)")
    }

    static func pointerINI(folder: URL, name: String, apiLevel: Int) -> String {
        """
        avd.ini.encoding=UTF-8
        path=\(folder.path)
        path.rel=avd/\(name).avd
        target=android-\(apiLevel)

        """
    }

    /// Values land in `key=value` lines: control characters (CR, LF, NUL…) would start a new key.
    static func iniValue(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
    }

    static func configINI(_ spec: AndroidAVDSpec, name: String, displayName: String) -> String {
        let displayName = iniValue(displayName)
        let name = iniValue(name)
        let cpuArch =
            switch spec.abi {
            case "arm64-v8a": "arm64"
            case "x86_64": "x86_64"
            case "x86": "x86"
            default: spec.abi
            }
        let tagDisplay =
            switch spec.tag {
            case "google_apis": "Google APIs"
            case "google_apis_playstore": "Google Play"
            case "default": "Default Android System Image"
            default: spec.tag
            }
        var lines = [
            "AvdId=\(name)",
            "avd.ini.displayname=\(displayName)",
            "avd.ini.encoding=UTF-8",
            "PlayStore.enabled=\(spec.tag == "google_apis_playstore" ? "true" : "false")",
            "abi.type=\(spec.abi)",
            "hw.cpu.arch=\(cpuArch)",
            "hw.cpu.ncore=4",
            "hw.ramSize=\(spec.ramMB)",
            "disk.dataPartition.size=\(spec.dataPartition)",
            "image.sysdir.1=system-images/android-\(spec.apiLevel)/\(spec.tag)/\(spec.abi)/",
            "tag.id=\(spec.tag)",
            "tag.display=\(tagDisplay)",
            "target=android-\(spec.apiLevel)",
            "hw.lcd.width=\(spec.screenWidth)",
            "hw.lcd.height=\(spec.screenHeight)",
            "hw.lcd.density=\(spec.density)",
            "hw.keyboard=yes",
            "hw.gpu.enabled=yes",
            "hw.gpu.mode=auto",
            // Output on: the guest's sound (TalkBack's speech included) reaches the Mac and the Emulator's
            // `streamAudio`, which records it. Without it the Emulator has no audio device to stream from.
            // Input stays off: Trail never opens the Mac's microphone for a device.
            "hw.audioInput=no",
            "hw.audioOutput=yes",
            "fastboot.forceColdBoot=no",
            "hw.device.name=\(spec.profileID)",
            "hw.device.manufacturer=Google",
        ]
        if let skin = spec.skinPath {
            lines.append("skin.name=\(skin.lastPathComponent)")
            lines.append("skin.path=\(skin.standardizedFileURL.path)")
            lines.append("showDeviceFrame=yes")
        } else {
            lines.append("showDeviceFrame=no")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Downloads the official AOSP device-art skin (`back`, `mask`, `layout`) for a device profile into
/// `<sdk>/skins/<profile>`. Fail-soft: any error is logged and yields `nil` (the AVD then has no frame).
package struct AndroidSkinFetcher: Sendable {
    package typealias Fetch = @Sendable (URL) async throws -> Data

    private let fetch: Fetch
    private let executor: any AndroidCommandExecuting

    package init(
        fetch: @escaping Fetch = AndroidSkinFetcher.urlSessionFetch,
        executor: any AndroidCommandExecuting = AndroidSubprocessCommandExecutor()
    ) {
        self.fetch = fetch
        self.executor = executor
    }

    package static func archiveURL(profile: String) -> URL? {
        URL(
            string:
                "https://android.googlesource.com/platform/tools/adt/idea/+archive/refs/heads/mirror-goog-studio-main/artwork/resources/device-art-resources/\(profile).tar.gz"
        )
    }

    package static let urlSessionFetch: Fetch = { url in
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return data
    }

    /// - Returns: the skin folder, or `nil` when it could not be obtained.
    package func fetchSkin(profile: String, sdkRoot: URL) async -> URL? {
        let fileManager = FileManager.default
        guard !profile.isEmpty,
            profile.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
            let url = Self.archiveURL(profile: profile)
        else {
            AndroidAVDWriterLog.log.debug("Skin profile rejected", ["profile": .private(profile)])
            return nil
        }
        let skin = sdkRoot.appendingPathComponent("skins/\(profile)", isDirectory: true)
        if fileManager.fileExists(atPath: skin.appendingPathComponent("layout").path) { return skin }

        let temp = sdkRoot.appendingPathComponent(".temp", isDirectory: true)
        let token = UUID().uuidString
        let archive = temp.appendingPathComponent("skin-\(profile)-\(token).tar.gz")
        let extraction = temp.appendingPathComponent("skin-x-\(profile)-\(token)", isDirectory: true)
        defer {
            AndroidSetupCleanup.remove(
                archive, fileManager: fileManager, log: AndroidAVDWriterLog.log, reason: "skin archive")
            AndroidSetupCleanup.remove(
                extraction, fileManager: fileManager, log: AndroidAVDWriterLog.log, reason: "skin extraction")
        }
        do {
            try fileManager.createDirectory(at: extraction, withIntermediateDirectories: true)
            try await fetch(url).write(to: archive)
            let result = try await executor.run(
                AndroidCommand(
                    executable: AndroidPackageInstaller.bsdtarPath,
                    arguments: ["-xf", archive.path, "-C", extraction.path]),
                timeoutNanoseconds: 120 * 1_000_000_000)
            guard result.termination.succeeded else {
                AndroidAVDWriterLog.log.debug(
                    "Skin extraction failed",
                    ["profile": .private(profile), "stderr": .private(result.standardError)])
                return nil
            }
            guard fileManager.fileExists(atPath: extraction.appendingPathComponent("layout").path) else {
                AndroidAVDWriterLog.log.debug("Skin archive has no layout", ["profile": .private(profile)])
                return nil
            }
            try fileManager.createDirectory(
                at: skin.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: skin.path) { try fileManager.removeItem(at: skin) }
            try fileManager.moveItem(at: extraction, to: skin)
            return skin
        } catch {
            AndroidAVDWriterLog.log.debug(
                "Skin could not be fetched",
                ["profile": .private(profile), "error": .error(error)])
            return nil
        }
    }
}

enum AndroidAVDWriterLog {
    static let log = TrailLogger(.android, "setup.avd")
}

/// Best-effort cleanup of Trail's own scratch files: a failure never changes the outcome, but is
/// always logged with its context.
enum AndroidSetupCleanup {
    static func remove(_ url: URL, fileManager: FileManager = .default, log: TrailLogger, reason: String) {
        do {
            try fileManager.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Nothing to remove.
        } catch {
            log.debug(
                "Scratch file could not be removed",
                ["path": .private(url.path), "reason": .private(reason), "error": .error(error)])
        }
    }
}
