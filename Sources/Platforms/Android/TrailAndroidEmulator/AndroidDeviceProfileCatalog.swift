import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import Synchronization
import TrailAndroidShared
import TrailRuntime

/// The commercial names of the Android SDK's hardware profiles: the `<d:name>` ("Pixel 8") of each
/// `<d:device>` by its `<d:id>` (`pixel_8`, the AVD's `hw.device.name`). The SDK ships them as XML
/// inside `cmdline-tools/<version>/lib/sdklib/tools.sdklib.jar`
/// (`com/android/sdklib/devices/*.xml`); profiles the user made in Android Studio live in
/// `~/.android/devices.xml`, same format. A jar is a zip, read with `/usr/bin/unzip` (no Java).
package final class AndroidDeviceProfileCatalog: Sendable {
    package static let shared = AndroidDeviceProfileCatalog()

    static let archiveEntryPrefix = "com/android/sdklib/devices/"
    private static let commandTimeoutNanoseconds: UInt64 = 10_000_000_000
    private static let unzipPath = "/usr/bin/unzip"

    /// The SDK catalog already read, by archive path: it only changes when cmdline-tools update,
    /// which moves the archive's modification date.
    private let sdkNames = Mutex<[String: (modified: Date?, names: [String: String])]>([:])
    /// The user's own profiles, by file path, read again only when the file changes.
    private let userNames = Mutex<[String: (modified: Date?, names: [String: String])]>([:])

    package init() {}

    /// The names of the SDK's profiles and the user's own (the user's win on the same id). Never
    /// fails: what cannot be read is logged and left out, and the AVD then shows its identifier.
    package func names(
        sdkRoot: URL,
        userProfiles: URL,
        executor: any AndroidCommandExecuting
    ) async -> [String: String] {
        var names = await sdkProfileNames(sdkRoot: sdkRoot, executor: executor)
        names.merge(userProfileNames(userProfiles)) { _, user in user }
        return names
    }

    private func userProfileNames(_ file: URL) -> [String: String] {
        let modified = Self.modificationDate(of: file)
        if let cached = userNames.withLock({ $0[file.path] }), cached.modified == modified {
            return cached.names
        }
        let names = FileManager.default.contents(atPath: file.path).map(Self.parse) ?? [:]
        userNames.withLock { $0[file.path] = (modified, names) }
        return names
    }

    private static func modificationDate(of file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    private func sdkProfileNames(
        sdkRoot: URL,
        executor: any AndroidCommandExecuting
    ) async -> [String: String] {
        guard let archive = Self.catalogArchive(sdkRoot: sdkRoot) else {
            AndroidLog.device.debug(
                "no SDK device profile catalog; AVD models stay unnamed",
                ["sdkRoot": .private(sdkRoot.path)]
            )
            return [:]
        }
        let modified = Self.modificationDate(of: archive)
        if let cached = sdkNames.withLock({ $0[archive.path] }), cached.modified == modified {
            return cached.names
        }
        var names: [String: String] = [:]
        do {
            let listing = try await unzip(["-Z1", archive.path], executor: executor)
            for entry in Self.catalogEntries(inListing: listing) {
                let xml = try await unzip(["-p", archive.path, entry], executor: executor)
                names.merge(Self.parse(Data(xml.utf8))) { first, _ in first }
            }
        } catch {
            AndroidLog.device.debug(
                "SDK device profile catalog not read; AVD models stay unnamed",
                ["archive": .private(archive.path), "error": .private(String(describing: error))]
            )
        }
        // Cached even when empty: an unreadable archive is not read again until it changes.
        sdkNames.withLock { $0[archive.path] = (modified, names) }
        return names
    }

    private func unzip(_ arguments: [String], executor: any AndroidCommandExecuting) async throws -> String {
        let result = try await executor.run(
            AndroidCommand(executable: Self.unzipPath, arguments: arguments),
            timeoutNanoseconds: Self.commandTimeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "unzip could not read the SDK device profile catalog.",
                details: [.init(key: "stderr", value: result.standardError)]
            )
        }
        return result.standardOutput
    }

    /// `cmdline-tools/latest`, else the newest versioned `cmdline-tools/<version>` that has it.
    static func catalogArchive(sdkRoot: URL, fileManager: FileManager = .default) -> URL? {
        let tools = sdkRoot.appendingPathComponent("cmdline-tools", isDirectory: true)
        let relative = "lib/sdklib/tools.sdklib.jar"
        let latest = tools.appendingPathComponent("latest/\(relative)", isDirectory: false)
        if fileManager.fileExists(atPath: latest.path) { return latest }
        let versions = (try? fileManager.contentsOfDirectory(atPath: tools.path)) ?? []
        return versions
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { tools.appendingPathComponent("\($0)/\(relative)", isDirectory: false) }
            .first { fileManager.fileExists(atPath: $0.path) }
    }

    /// The catalog's XML entries in an `unzip -Z1` listing.
    static func catalogEntries(inListing listing: String) -> [String] {
        listing.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter {
                $0.hasPrefix(archiveEntryPrefix) && $0.hasSuffix(".xml")
                    && !$0.dropFirst(archiveEntryPrefix.count).contains("/")
            }
            .sorted()
    }

    /// `<d:id>` → `<d:name>` of each `<d:device>` in one devices XML; a device without both is
    /// skipped. Malformed XML yields what was read before the error.
    static func parse(_ data: Data) -> [String: String] {
        let reader = DevicesXMLReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        parser.parse()
        return reader.names
    }
}

/// Reads only the `name` and `id` that are direct children of a `device` (local names; the SDK
/// uses the `d:` prefix of `http://schemas.android.com/sdk/devices/<n>`).
private final class DevicesXMLReader: NSObject, XMLParserDelegate {
    private(set) var names: [String: String] = [:]
    private var path: [String] = []
    private var text = ""
    private var name: String?
    private var id: String?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        path.append(elementName)
        text = ""
        if elementName == "device" {
            name = nil
            id = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        let parent = path.count >= 2 ? path[path.count - 2] : nil
        if parent == "device" {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if elementName == "name", !value.isEmpty { name = value }
            if elementName == "id", !value.isEmpty { id = value }
        }
        if elementName == "device", let id, let name, names[id] == nil {
            names[id] = name
        }
        path.removeLast()
        text = ""
    }
}

extension AndroidHostToolResolution {
    /// The SDK the resolved tools belong to: the folder above `emulator/emulator`, else above
    /// `platform-tools/adb`, else the emulator's own folder.
    package var sdkRootPath: String {
        let emulatorDir = URL(fileURLWithPath: emulator.executablePath).deletingLastPathComponent()
        if emulatorDir.lastPathComponent == "emulator" {
            return emulatorDir.deletingLastPathComponent().path
        }
        let adbDir = URL(fileURLWithPath: adb.executablePath).deletingLastPathComponent()
        if adbDir.lastPathComponent == "platform-tools" {
            return adbDir.deletingLastPathComponent().path
        }
        return emulatorDir.path
    }
}
