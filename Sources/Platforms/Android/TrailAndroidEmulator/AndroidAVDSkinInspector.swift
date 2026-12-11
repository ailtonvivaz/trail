import Foundation
import TrailAndroidShared
import TrailRuntime

/// Explains why an AVD's `config.ini` has, or lacks, its skin and, when the skin for its hardware
/// profile is on this Mac, writes the three `skin.*` lines Android Studio writes and `avdmanager`
/// does not. Trail's mirror needs no repair (the resolver falls back to that same skin); the
/// lines give the Emulator's own window its frame.
///
/// Diagnosis reads only `config.ini` and checks that a `layout` file exists: it never decodes
/// artwork, so the Doctor can run it for every AVD. The only file it ever writes is the AVD's own
/// `config.ini`, after copying it beside itself, and only for a confirmed repair.
struct AndroidAVDSkinInspector: Sendable {
    private static let maximumConfigBytes = 1 * 1_024 * 1_024
    private static let skinKeys = ["skin.dynamic", "skin.name", "skin.path"]

    let avdDirectory: URL
    let sdkRoots: [URL]
    /// Android Studio's art from AOSP for a profile whose skin is not on this Mac; nil = local only.
    let artStore: AndroidDeviceArtStore?
    private let now: @Sendable () -> Date

    init(
        avdDirectory: URL? = nil,
        sdkRoots: [URL]? = nil,
        artStore: AndroidDeviceArtStore? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.artStore = artStore
        self.avdDirectory = (avdDirectory ?? AndroidAVDDeviceFrameResolver.defaultAVDDirectory())
            .standardizedFileURL
        self.sdkRoots = (sdkRoots ?? AndroidAVDDeviceFrameResolver.defaultSDKRoots())
            .map(\.standardizedFileURL)
        self.now = now
    }

    func diagnose(_ deviceID: DeviceID) throws -> DeviceShellFrameDiagnosis {
        let avdRoot = try avdRoot(for: deviceID)
        let configURL = avdRoot.appendingPathComponent("config.ini", isDirectory: false)
        let config: AndroidAVDConfig
        do {
            config = try AndroidAVDConfig.parse(try Self.readConfig(at: configURL))
        } catch {
            AndroidLog.deviceFrame.debug(
                "AVD config unreadable for shell diagnosis avd=\(deviceID.nativeIdentifier, privacy: .private) \(error: error)"
            )
            return try DeviceShellFrameDiagnosis(
                deviceID: deviceID,
                state: .configUnreadable,
                unrepairableReason: .configUnreadable
            )
        }

        let hardwareModel = config.value(for: "hw.device.name").flatMap { $0.isEmpty ? nil : $0 }
        let declared = config.value(for: "skin.path").flatMap { $0.isEmpty ? nil : $0 }
        let state: DeviceShellFrameState
        if let declared, Self.isDeliberatelyFrameless(declared) {
            // Android Studio's "Enable device frame" unchecked: `_no_skin`, or a bare resolution
            // skin. The person chose it; Trail neither advises nor offers a repair.
            return try DeviceShellFrameDiagnosis(
                deviceID: deviceID,
                state: .frameDisabled,
                hardwareModel: hardwareModel,
                declaredSkinPath: declared
            )
        }
        if let declared {
            let candidates = try AndroidAVDDeviceFrameResolver.skinDirectoryCandidates(
                declared,
                avdRoot: avdRoot,
                sdkRoots: sdkRoots
            )
            if candidates.contains(where: Self.hasUsableLayout) {
                return try DeviceShellFrameDiagnosis(
                    deviceID: deviceID,
                    state: .available,
                    hardwareModel: hardwareModel,
                    declaredSkinPath: declared
                )
            }
            state = .skinPathMissing
        } else {
            state = .skinNotDeclared
        }

        guard let hardwareModel, let skinFolder = AndroidAVDDeviceFrameResolver.skinFolderName(
            forHardwareProfile: hardwareModel
        ) else {
            // A declared skin that is gone stays the state the person reads; only the repair is
            // impossible without a profile to name the art.
            return try DeviceShellFrameDiagnosis(
                deviceID: deviceID,
                state: declared == nil ? .noHardwareProfile : state,
                hardwareModel: hardwareModel,
                declaredSkinPath: declared,
                unrepairableReason: .noHardwareProfile
            )
        }
        let skin: URL
        var artSource: URL?
        if let local = localSkin(named: skinFolder) {
            skin = local
        } else if let source = downloadableSkin(named: skinFolder) {
            (skin, artSource) = source
        } else {
            return try DeviceShellFrameDiagnosis(
                deviceID: deviceID,
                state: state,
                hardwareModel: hardwareModel,
                declaredSkinPath: declared,
                unrepairableReason: .skinNotOnThisMac
            )
        }
        return try DeviceShellFrameDiagnosis(
            deviceID: deviceID,
            state: state,
            hardwareModel: hardwareModel,
            declaredSkinPath: declared,
            repair: DeviceShellFrameRepairPlan(
                configPath: configURL.path,
                lines: [
                    "skin.dynamic=yes",
                    "skin.name=\(skinFolder)",
                    "skin.path=\(skin.path)",
                ],
                skinPath: skin.path,
                artSource: artSource?.absoluteString
            )
        )
    }

    /// Android Studio's art for a profile the pinned manifest knows: where the repair puts it in
    /// the SDK (`<sdk>/skins/<model>` in the first SDK root that exists on this Mac, where Android
    /// Studio would) and its AOSP folder. Never a new SDK folder: with no SDK on this Mac the
    /// repair is not offered.
    private func downloadableSkin(named hardwareModel: String) -> (skin: URL, source: URL)? {
        guard AndroidAVDDeviceFrameResolver.isSafeAVDName(hardwareModel),
              let artStore,
              let source = artStore.manifest.folderURL(for: hardwareModel),
              let sdk = sdkRoots.first(where: Self.isDirectory)
        else { return nil }
        let skin = sdk.appendingPathComponent("skins", isDirectory: true)
            .appendingPathComponent(hardwareModel, isDirectory: true)
            .standardizedFileURL
        return (skin, source)
    }

    /// Unconfirmed, or for a shell that is already available, nothing is written.
    func repair(_ deviceID: DeviceID, confirmed: Bool) async throws -> DeviceShellFrameRepairResult {
        let before = try diagnose(deviceID)
        guard confirmed, let plan = before.repair else {
            return try DeviceShellFrameRepairResult(diagnosis: before, applied: false, backupPath: nil)
        }
        // Art copied into the SDK stays there whatever happens next: it is complete and checked,
        // another AVD of the same profile may already use it, and a config.ini that could not be
        // put back may point at it. The errors below say so.
        let copiedArt = plan.artSource == nil ? nil : URL(fileURLWithPath: plan.skinPath, isDirectory: true)
        if let copiedArt {
            try await placeDownloadedArt(model: copiedArt.lastPathComponent, at: copiedArt)
        }
        return try await writeLines(plan, deviceID: deviceID, copiedArt: copiedArt)
    }

    private func writeLines(
        _ plan: DeviceShellFrameRepairPlan,
        deviceID: DeviceID,
        copiedArt: URL?
    ) async throws -> DeviceShellFrameRepairResult {
        // Said in every failure after the copy, so nobody reads "nothing was written" literally.
        let artNote = copiedArt.map { " Android Studio's art was copied to \($0.path) and stays there." } ?? ""
        // A symlinked config.ini is rewritten at its target, so the link and what it shares stay.
        let configURL = URL(fileURLWithPath: plan.configPath, isDirectory: false).resolvingSymlinksInPath()
        let original = try Self.readConfig(at: configURL)
        guard let text = String(data: original, encoding: .utf8) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The AVD configuration is not UTF-8 text; Trail does not rewrite it." + artNote,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        let backupURL = try backup(original, beside: configURL, note: artNote)
        let permissions: Any?
        do {
            permissions = try FileManager.default.attributesOfItem(atPath: configURL.path)[.posixPermissions]
        } catch {
            // The rewrite still happens; the file then gets the default permissions.
            AndroidLog.deviceFrame.debug("AVD config permissions unreadable \(error: error)")
            permissions = nil
        }
        do {
            try Self.write(Data(Self.rewrite(text, with: plan.lines).utf8), to: configURL, permissions: permissions)
        } catch {
            throw TrailError(
                code: .internal,
                message: "The AVD configuration could not be written; the backup is untouched." + artNote,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "backupPath", value: backupURL.path),
                    .init(key: "causeType", value: String(reflecting: type(of: error))),
                ]
            )
        }
        AndroidLog.deviceFrame.notice(
            "Wrote AVD skin lines avd=\(deviceID.nativeIdentifier, privacy: .private) skin=\(plan.skinPath, privacy: .private) backup=\(backupURL.path, privacy: .private)"
        )

        // Never leave the AVD pointing at a skin that does not work, nor rewritten after a check
        // that could not run: put the original back, with its permissions.
        let after: DeviceShellFrameDiagnosis
        let failure: (state: String, cause: String?)
        do {
            after = try diagnose(deviceID)
            if after.state == .available {
                return try DeviceShellFrameRepairResult(diagnosis: after, applied: true, backupPath: backupURL.path)
            }
            failure = (after.state.rawValue, nil)
        } catch {
            AndroidLog.deviceFrame.notice("AVD repair post-check failed \(error: error)")
            failure = ("unchecked", String(reflecting: type(of: error)))
        }
        let restored: Bool
        do {
            try Self.write(original, to: configURL, permissions: permissions)
            restored = true
        } catch {
            AndroidLog.deviceFrame.notice("AVD config not restored after a failed repair \(error: error)")
            restored = false
        }
        var details: [TrailErrorDetail] = [
            .init(key: "deviceId", value: deviceID.rawValue),
            .init(key: "state", value: failure.state),
            .init(key: "backupPath", value: backupURL.path),
        ]
        if let cause = failure.cause { details.append(.init(key: "causeType", value: cause)) }
        throw TrailError(
            code: .internal,
            message: Self.failedRepairMessage(checked: failure.cause == nil, restored: restored) + artNote,
            details: details
        )
    }

    private static func failedRepairMessage(checked: Bool, restored: Bool) -> String {
        switch (checked, restored) {
        case (true, true):
            "The AVD still had no usable skin after the repair, so its previous configuration was put back."
        case (true, false):
            "The AVD still has no usable skin after the repair; the backup holds the previous configuration."
        case (false, true):
            "The repair could not be checked, so the AVD's previous configuration was put back."
        case (false, false):
            "The repair could not be checked and the previous configuration could not be put back; the backup holds it."
        }
    }

    private static func write(_ data: Data, to url: URL, permissions: Any?) throws {
        try data.write(to: url, options: .atomic)
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
    }

    /// Copies the profile's downloaded art (downloading it first if needed) to `skin`, the SDK
    /// folder the lines point at, before any line is written.
    private func placeDownloadedArt(model: String, at skin: URL) async throws {
        guard !Self.hasUsableLayout(skin) else { return }
        guard let artStore, let art = await artStore.ensure(model, ignoringRecentFailure: true) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The device's art could not be downloaded from AOSP; nothing was written. Try again with network access.",
                details: [.init(key: "hardwareModel", value: model)]
            )
        }
        // Copied beside the target and swapped in, so the SDK never holds half a skin; a folder
        // already there without a layout (an earlier partial copy) cannot be drawn and is replaced.
        let skins = skin.deletingLastPathComponent()
        let staging = skins.appendingPathComponent(".trail-\(model)-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: skins, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: art, to: staging)
            if FileManager.default.fileExists(atPath: skin.path) {
                AndroidLog.deviceFrame.notice(
                    "Replacing an SDK skin folder without a layout skin=\(skin.path, privacy: .private)"
                )
                _ = try FileManager.default.replaceItemAt(skin, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: skin)
            }
        } catch {
            if FileManager.default.fileExists(atPath: staging.path) {
                do {
                    try FileManager.default.removeItem(at: staging)
                } catch let cleanup {
                    AndroidLog.deviceFrame.debug("Device art staging copy not removed \(error: cleanup)")
                }
            }
            throw TrailError(
                code: .internal,
                message: "The device's art could not be copied into the SDK; nothing was written.",
                details: [
                    .init(key: "skinPath", value: skin.path),
                    .init(key: "causeType", value: String(reflecting: type(of: error))),
                ]
            )
        }
        AndroidLog.deviceFrame.notice(
            "Copied device art into the SDK model=\(model, privacy: .private) skin=\(skin.path, privacy: .private)"
        )
    }

    // MARK: - Reading

    /// `_no_skin` and `<width>x<height>`: the AVD runs without a device frame by choice.
    static func isDeliberatelyFrameless(_ skinPath: String) -> Bool {
        let value = skinPath.trimmingCharacters(in: .whitespaces)
        if value == "_no_skin" { return true }
        return value.wholeMatch(of: #/\d+x\d+/#) != nil
    }

    private func avdRoot(for deviceID: DeviceID) throws -> URL {
        let name = deviceID.nativeIdentifier
        guard deviceID.namespace == .androidEmulator,
              AndroidAVDDeviceFrameResolver.isSafeAVDName(name)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The device is not an Android Virtual Device Trail can read.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        return AndroidAVDDeviceFrameResolver.avdFolder(named: name, in: avdDirectory)
    }

    private static func readConfig(at link: URL) throws -> Data {
        let url = link.resolvingSymlinksInPath()
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) <= maximumConfigBytes else {
            throw CocoaError(.fileReadUnknown)
        }
        return try Data(contentsOf: url)
    }

    /// `<sdk>/skins/<hardwareModel>` in the SDK roots the resolver reads, in the same order.
    private func localSkin(named hardwareModel: String) -> URL? {
        guard AndroidAVDDeviceFrameResolver.isSafeAVDName(hardwareModel) else { return nil }
        return sdkRoots
            .map {
                $0.appendingPathComponent("skins", isDirectory: true)
                    .appendingPathComponent(hardwareModel, isDirectory: true)
                    .standardizedFileURL
            }
            .first(where: Self.hasUsableLayout)
    }

    /// The resolver's rule: a flat skin has `layout` at its root; a foldable one has a layout in
    /// a posture folder (`closed/`, `default/`) the resolver picks by posture.
    static func hasUsableLayout(_ directory: URL) -> Bool {
        func isFile(_ url: URL) -> Bool {
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            do {
                return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            } catch {
                AndroidLog.deviceFrame.debug(
                    "Skin layout unreadable path=\(url.path, privacy: .private) \(error: error)"
                )
                return false
            }
        }
        if isFile(directory.appendingPathComponent("layout", isDirectory: false)) { return true }
        return ["closed", "default"].contains {
            isFile(
                directory.appendingPathComponent($0, isDirectory: true)
                    .appendingPathComponent("layout", isDirectory: false)
            )
        }
    }

    // MARK: - Writing

    /// `config.ini.trail-backup-<UTC>`, never overwriting an earlier backup.
    private func backup(_ data: Data, beside configURL: URL, note: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stem = "config.ini.trail-backup-\(formatter.string(from: now()))"
        let directory = configURL.deletingLastPathComponent()
        var candidate = directory.appendingPathComponent(stem, isDirectory: false)
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem)-\(suffix)", isDirectory: false)
            suffix += 1
        }
        do {
            try data.write(to: candidate, options: .withoutOverwriting)
        } catch {
            throw TrailError(
                code: .internal,
                message: "The AVD configuration could not be backed up, so it was not changed." + note,
                details: [
                    .init(key: "backupPath", value: candidate.path),
                    .init(key: "causeType", value: String(reflecting: type(of: error))),
                ]
            )
        }
        return candidate
    }

    /// Replaces each `skin.*` key in place (dropping repeats), appends the absent ones, and keeps
    /// every other line and its order. Ends with a newline when the file did or lines were added.
    static func rewrite(_ text: String, with lines: [String]) -> String {
        let replacements = Dictionary(uniqueKeysWithValues: lines.map { line in
            (String(line.prefix(while: { $0 != "=" })), line)
        })
        var written = Set<String>()
        var output = ""
        // Every line keeps its own ending (a config.ini copied from Windows uses CRLF, a hand-edited
        // one may mix both); appended lines take the file's CRLF if it has any. Split on LF by Unicode
        // scalar, which leaves a CRLF line's CR on the line on every host (Linux's Foundation compares
        // `components(separatedBy:)` by grapheme, where "\r\n" is one character and never splits).
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var source = text.isEmpty ? [] : text.unicodeScalars
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
        // By byte: a String ending in CRLF ends in one "\r\n" grapheme, never in "\n".
        let hadTrailingNewline = text.utf8.last == UInt8(ascii: "\n")
        if hadTrailingNewline { source.removeLast() }
        for (index, rawLine) in source.enumerated() {
            let isLast = index == source.count - 1
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            let ending = rawLine.hasSuffix("\r") ? "\r\n" : (isLast && !hadTrailingNewline ? "" : "\n")
            let key = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard line.contains("="), let replacement = replacements[key] else {
                output += line + ending
                continue
            }
            if written.insert(key).inserted { output += replacement + ending }
        }
        for key in skinKeys where !written.contains(key) {
            if let line = replacements[key] {
                if !output.isEmpty, output.utf8.last != UInt8(ascii: "\n") { output += newline }
                output += line + newline
            }
        }
        return output
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
