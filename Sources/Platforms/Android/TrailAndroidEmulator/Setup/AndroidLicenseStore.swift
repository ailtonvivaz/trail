import Foundation
import TrailRuntime

package enum AndroidLicenseError: Error, Sendable, Equatable {
    /// The license has no hash Trail knows (for example `android-sdk-preview-license`).
    case unsupported(id: String)
    case disk(detail: String)
    case unknown(detail: String)

    package var failureClassName: String {
        switch self {
        case .disk: "disk"
        case .unsupported, .unknown: "unknown"
        }
    }
}

/// Reads and appends the SDK license acceptance files (`<sdk>/licenses/<id>`), the same files
/// `sdkmanager --licenses` writes. Accepting only ever appends a line; existing lines (including
/// hashes of other licenses accepted elsewhere) are never rewritten or removed.
package struct AndroidLicenseStore: Sendable {
    /// License id -> the hash `sdkmanager` records. `android-sdk-preview-license` is deliberately
    /// absent: its hash is unknown, so Trail cannot accept it.
    package static let knownHashes: [String: String] = [
        "android-sdk-license": "24333f8a63b6825ea9c5514f83c2829b004d1fee",
        "android-sdk-arm-dbt-license": "859f317696f67ef3d7f30a50a5560e7834b43903",
    ]

    package init() {}

    package static func hash(for id: String) -> String? { knownHashes[id] }

    package static func fileURL(for id: String, sdkRoot: URL) -> URL {
        sdkRoot.appendingPathComponent("licenses", isDirectory: true).appendingPathComponent(id)
    }

    /// True when `<sdk>/licenses/<id>` contains the license hash on some line. Unknown ids are never
    /// accepted.
    package func isAccepted(_ id: String, sdkRoot: URL) -> Bool {
        guard let hash = Self.hash(for: id) else { return false }
        let url = Self.fileURL(for: id, sdkRoot: sdkRoot)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            return Self.lines(try String(contentsOf: url, encoding: .utf8)).contains(hash)
        } catch {
            AndroidLicenseLog.log.debug(
                "License file could not be read",
                ["id": .private(id), "error": .error(error)])
            return false
        }
    }

    /// Appends each license hash that is not yet present. Validates every id before writing anything.
    package func accept(_ ids: [String], sdkRoot: URL) throws {
        for id in ids where Self.hash(for: id) == nil { throw AndroidLicenseError.unsupported(id: id) }
        for id in ids { try appendHash(for: id, sdkRoot: sdkRoot) }
    }

    private func appendHash(for id: String, sdkRoot: URL) throws {
        guard let hash = Self.hash(for: id) else { throw AndroidLicenseError.unsupported(id: id) }
        let fileManager = FileManager.default
        let url = Self.fileURL(for: id, sdkRoot: sdkRoot)
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var content = ""
            if fileManager.fileExists(atPath: url.path) {
                content = try String(contentsOf: url, encoding: .utf8)
                if Self.lines(content).contains(hash) { return }
                if !content.isEmpty, !content.hasSuffix("\n") { content += "\n" }
            }
            content += hash + "\n"
            let temp = url.deletingLastPathComponent()
                .appendingPathComponent(".\(id).tmp-\(UUID().uuidString)")
            try content.write(to: temp, atomically: false, encoding: .utf8)
            do {
                if fileManager.fileExists(atPath: url.path) {
                    _ = try fileManager.replaceItemAt(url, withItemAt: temp)
                } else {
                    try fileManager.moveItem(at: temp, to: url)
                }
            } catch {
                AndroidSetupCleanup.remove(
                    temp, fileManager: fileManager, log: AndroidLicenseLog.log, reason: "license temp file after a failed write")
                throw error
            }
        } catch let error as AndroidLicenseError {
            throw error
        } catch {
            AndroidLicenseLog.log.debug(
                "License could not be recorded",
                ["id": .private(id), "error": .error(error)])
            if AndroidPackageInstallError.isOutOfSpace(error) {
                throw AndroidLicenseError.disk(detail: "no space left on device")
            }
            throw AndroidLicenseError.unknown(detail: String(describing: type(of: error)))
        }
    }

    private static func lines(_ content: String) -> [String] {
        content.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

enum AndroidLicenseLog {
    static let log = TrailLogger(.android, "setup.license")
}
