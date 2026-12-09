import Foundation
import TrailRuntime
import TrailTools

/// Which crashes a listing or a clear means.
struct DaemonCrashFilter: Sendable, Hashable {
    var deviceID: DeviceID?
    var applicationID: String?
    /// Only crashes that occurred at or after this instant.
    var since: Date?
    /// System processes appear only when asked (scope "All").
    var includeSystem = false
    var limit: Int?

    func admits(_ report: CrashReport) -> Bool {
        if let deviceID, report.deviceID != deviceID { return false }
        if let applicationID, report.applicationID != applicationID { return false }
        if let since, report.occurredAt < since { return false }
        if !includeSystem, report.processRole == .system { return false }
        return true
    }
}

/// The crash collection the traild owns: one folder per crash, surviving restarts.
///
/// ```
/// <productData>/crashes/<ULID>/crash.json
/// <productData>/crashes/<ULID>/sources/<raw copies>
/// ```
/// Ids are the gallery's ULIDs, so they sort by time and never name a folder outside the
/// collection. Pre-launch: a folder this reader cannot decode is skipped, never migrated.
struct DaemonCrashStore: Sendable {
    private static let logger = TrailLogger(.daemon, "crashes")
    static let reportFilename = "crash.json"
    static let sourcesFolder = "sources"
    /// System reports of deleted crashes, per device: the system keeps its reports after Trail
    /// forgets a crash, so without this list the next history read would bring it back.
    static let forgottenFilename = "forgotten-system-reports.json"

    /// How long a crash stays in the collection, counted from when it happened (7 days; a candidate
    /// for a user setting).
    static let retention: TimeInterval = 7 * 24 * 3_600

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    static func makeID(at date: Date) -> String {
        DaemonCaptureID.make(at: date)
    }

    static func isValidID(_ text: String) -> Bool {
        DaemonCaptureID.isValid(text)
    }

    func folder(_ crashID: String) -> URL {
        directory.appendingPathComponent(crashID, isDirectory: true)
    }

    func write(_ report: CrashReport) throws {
        try Self.requireValid(report.id)
        let folder = folder(report.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try DaemonCaptureFormat.encoder().encode(report).write(
            to: folder.appendingPathComponent(Self.reportFilename),
            options: .atomic
        )
    }

    /// Copies a system report's raw bytes next to the crash and returns its path inside the
    /// crash's folder (what `CrashSource.file` names). A copy already there is kept.
    func keep(_ attachment: CrashAttachment, crashID: String) throws -> String {
        try Self.requireValid(crashID)
        let sources = folder(crashID).appendingPathComponent(Self.sourcesFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        let name: String
        switch attachment {
        case let .file(url):
            name = Self.safeName(url.lastPathComponent)
            let target = sources.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.copyItem(at: url, to: target)
            }
        case let .contents(suggested, data):
            name = Self.safeName(suggested)
            let target = sources.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: target.path) {
                try data.write(to: target, options: .atomic)
            }
        }
        return "\(Self.sourcesFolder)/\(name)"
    }

    func report(_ crashID: String) throws -> CrashReport? {
        guard Self.isValidID(crashID) else { return nil }
        let file = folder(crashID).appendingPathComponent(Self.reportFilename)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try DaemonCaptureFormat.decoder().decode(CrashReport.self, from: Data(contentsOf: file))
    }

    /// Every crash the filter admits, newest first; a folder that does not read is skipped.
    func reports(matching filter: DaemonCrashFilter = .init()) -> [CrashReport] {
        let admitted = all().filter(filter.admits)
        guard let limit = filter.limit else { return admitted }
        return Array(admitted.prefix(max(0, limit)))
    }

    /// Every system report already in the collection for `deviceID`, and those of crashes the
    /// user deleted (the assembler's dedup).
    func knownSystemReportIDs(deviceID: DeviceID) -> Set<String> {
        all().reduce(into: forgottenSystemReportIDs(deviceID: deviceID)) { known, report in
            guard report.deviceID == deviceID else { return }
            known.formUnion(report.knownSystemReportIDs)
        }
    }

    /// System reports that must never become a crash again on `deviceID`.
    func forgottenSystemReportIDs(deviceID: DeviceID) -> Set<String> {
        Set(readForgotten()[deviceID.rawValue] ?? [])
    }

    /// Remembers system reports whose crash the user deleted (or that belong to one).
    func forget(systemReportIDs: Set<String>, deviceID: DeviceID) throws {
        guard !systemReportIDs.isEmpty else { return }
        var forgotten = readForgotten()
        let merged = Set(forgotten[deviceID.rawValue] ?? []).union(systemReportIDs)
        forgotten[deviceID.rawValue] = merged.sorted()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try DaemonCaptureFormat.encoder().encode(forgotten).write(
            to: directory.appendingPathComponent(Self.forgottenFilename),
            options: .atomic
        )
    }

    private func readForgotten() -> [String: [String]] {
        let file = directory.appendingPathComponent(Self.forgottenFilename)
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        do {
            return try DaemonCaptureFormat.decoder().decode([String: [String]].self, from: Data(contentsOf: file))
        } catch {
            // Pre-launch: an unreadable list is dropped; deleted crashes may then come back once.
            Self.logger.debug(
                "Forgotten crash reports unreadable",
                ["error.type": .type(of: error)]
            )
            return [:]
        }
    }

    /// Resolves a full id or a unique prefix (any case), as the CLI accepts for Captures.
    func resolve(_ reference: String) throws -> String {
        let wanted = reference.uppercased()
        guard !wanted.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "A crash id is required.",
                details: [.init(key: "crashId", value: reference)]
            )
        }
        if Self.isValidID(wanted) { return wanted }
        let matches = crashIDs().filter { $0.hasPrefix(wanted) }
        guard matches.count == 1 else {
            throw TrailError(
                code: .invalidArgument,
                message: matches.isEmpty ? "No crash has this id." : "More than one crash starts with this id.",
                details: [.init(key: "crashId", value: reference), .init(key: "matches", value: String(matches.count))]
            )
        }
        return matches[0]
    }

    /// What an export wrote: a folder named after the crash, inside the folder asked for.
    struct Export: Sendable, Hashable {
        let crashID: String
        let folder: URL
        /// Relative to `folder`.
        let files: [String]
    }

    /// Copies `crash.json` and the raw sources kept with the crash into `<directory>/<crash id>/`.
    /// `directory` must be an absolute path to an existing folder; an existing export is never
    /// overwritten (the next free `<id>-2`, `<id>-3`… is used).
    func export(_ crashID: String, to directory: String) throws -> Export {
        try Self.requireValid(crashID)
        guard directory.hasPrefix("/") else {
            throw TrailError(
                code: .invalidArgument,
                message: "The export folder must be an absolute path.",
                details: [.init(key: "directory", value: directory)]
            )
        }
        let base = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: base.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw TrailError(
                code: .invalidArgument,
                message: "The export folder does not exist.",
                details: [.init(key: "directory", value: directory)]
            )
        }
        let source = folder(crashID)
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent(Self.reportFilename).path) else {
            throw TrailError(code: .invalidArgument, message: "No crash has this id.", details: [.init(key: "crashId", value: crashID)])
        }
        var target = base.appendingPathComponent(crashID, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = base.appendingPathComponent("\(crashID)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        try FileManager.default.copyItem(at: source, to: target)
        let files = (FileManager.default.enumerator(atPath: target.path)?.allObjects as? [String] ?? [])
            .filter { path in
                var isFolder: ObjCBool = false
                FileManager.default.fileExists(atPath: target.appendingPathComponent(path).path, isDirectory: &isFolder)
                return !isFolder.boolValue
            }
            .sorted()
        return Export(crashID: crashID, folder: target, files: files)
    }

    /// Deletes crashes; their system reports are remembered as forgotten first, so the system's
    /// copies never bring them back. Returns the crashes deleted (with what they were).
    @discardableResult
    func delete(_ crashIDs: [String]) throws -> [CrashReport] {
        for crashID in crashIDs { try Self.requireValid(crashID) }
        var deleted: [CrashReport] = []
        for crashID in crashIDs {
            let folder = folder(crashID)
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            let report: CrashReport?
            do {
                report = try self.report(crashID)
            } catch {
                Self.logger.debug(
                    "Deleting a crash this reader cannot open",
                    ["crash": .id(crashID), "error.type": .type(of: error)]
                )
                report = nil
            }
            if let report {
                try forget(systemReportIDs: report.knownSystemReportIDs, deviceID: report.deviceID)
                deleted.append(report)
            }
            try FileManager.default.removeItem(at: folder)
        }
        return deleted
    }

    /// Deletes the crashes that happened before `cutoff`. Unlike a delete, their system reports
    /// are not remembered: history already skips reports older than the retention, and the
    /// forgotten list would otherwise grow with every crash ever captured. Returns the crashes
    /// deleted.
    func expire(before cutoff: Date) throws -> [CrashReport] {
        let expired = all().filter { $0.occurredAt < cutoff }
        for report in expired {
            try FileManager.default.removeItem(at: folder(report.id))
        }
        return expired
    }

    /// Deletes what the filter admits and returns the crashes deleted.
    func delete(matching filter: DaemonCrashFilter) throws -> [CrashReport] {
        var unlimited = filter
        unlimited.limit = nil
        return try delete(reports(matching: unlimited).map(\.id))
    }

    private func crashIDs() -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter(Self.isValidID)
                .sorted(by: >)
        } catch {
            Self.logger.debug(
                "No crash collection folder yet",
                ["error.type": .type(of: error)]
            )
            return []
        }
    }

    private func all() -> [CrashReport] {
        crashIDs().compactMap { crashID in
            do {
                return try report(crashID)
            } catch {
                Self.logger.debug(
                    "Skipping a crash this reader cannot open",
                    [
                        "crash": .id(crashID),
                        "error.type": .type(of: error),
                    ]
                )
                return nil
            }
        }
    }

    private static func requireValid(_ crashID: String) throws {
        guard isValidID(crashID) else {
            throw TrailError(
                code: .invalidArgument,
                message: "Not a crash id.",
                details: [.init(key: "crashId", value: crashID)]
            )
        }
    }

    /// A file name that stays a single component inside `sources/`.
    static func safeName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return cleaned.isEmpty ? "source" : cleaned
    }
}
