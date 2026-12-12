import Crypto
import Foundation
import TrailLogging

/// One installation per agent, with a directory for each independently discoverable skill.
public enum TrailSkillInstallation {
    public enum State: Equatable, Sendable {
        case notInstalled
        case installed
        /// An intact older version or an incomplete set of skill directories.
        case outdated
        /// Includes local edits, extra files, links and unknown ownership markers.
        case foreign(String)
    }

    public struct Error: Swift.Error, Equatable, CustomStringConvertible, Sendable {
        public let description: String
    }

    static let markerName = ".trail-skill"
    private static let logger = TrailLogger(.mcp, "skill-installation")
    private static var manager: FileManager { .default }

    public static func directory(
        for agent: TrailAgent, home: URL, environment: [String: String] = [:]
    ) -> URL {
        agent.skillsDirectory(home: home, environment: environment)
            .appendingPathComponent(TrailSkill.name, isDirectory: true)
    }

    public static func state(
        for agent: TrailAgent, home: URL, environment: [String: String] = [:],
        files: [TrailSkill.File] = TrailSkill.files()
    ) -> State {
        let parent = agent.skillsDirectory(home: home, environment: environment)
        do {
            return try inventory(parent, files: files).state
        } catch {
            logger.debug("Could not inspect installed skills", ["error": .private(String(describing: error))])
            return .foreign("an inaccessible or unsafe skills directory")
        }
    }

    @discardableResult
    public static func install(
        for agent: TrailAgent, home: URL, environment: [String: String] = [:],
        replacingForeign: Bool = false, files: [TrailSkill.File] = TrailSkill.files()
    ) throws -> State {
        try update(agent.skillsDirectory(home: home, environment: environment), files: files,
                   removing: false, replacingForeign: replacingForeign)
    }

    @discardableResult
    public static func remove(
        for agent: TrailAgent, home: URL, environment: [String: String] = [:]
    ) throws -> State {
        try update(agent.skillsDirectory(home: home, environment: environment), files: TrailSkill.files(),
                   removing: true, replacingForeign: false)
    }

    private struct Entry {
        let package: TrailSkill.Package
        let url: URL
        let state: State
    }

    private static func inventory(_ parent: URL, files: [TrailSkill.File]) throws -> (entries: [Entry], state: State) {
        for folder in [parent.deletingLastPathComponent(), parent] {
            if let kind = try type(at: folder), kind != .typeDirectory {
                throw Error(description: "Expected a directory at \(folder.path). Trail leaves links and files alone.")
            }
        }
        let entries = try TrailSkill.packages(files: files).map { package in
            let url = parent.appendingPathComponent(package.name)
            return Entry(package: package, url: url, state: try inspect(url, package: package))
        }
        for entry in entries {
            if case let .foreign(reason) = entry.state {
                return (entries, .foreign("\(entry.package.name) is \(reason)"))
            }
        }
        if entries.allSatisfy({ $0.state == .notInstalled }) { return (entries, .notInstalled) }
        return (entries, entries.allSatisfy { $0.state == .installed } ? .installed : .outdated)
    }

    private static func type(at url: URL) throws -> FileAttributeType? {
        do {
            return try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    // A user may have placed unrelated files here. Bound reads even if a marker is present.
    private static func contents(_ url: URL, limit: Int = 16_000) throws -> Data? {
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= limit else { return nil }
        return try Data(contentsOf: url)
    }

    /// Only inspect ordinary files in the skill and its references. Include paths in the
    /// signature so moving a file, adding a hidden file or editing a reference breaks ownership.
    private static func inspect(_ url: URL, package: TrailSkill.Package) throws -> State {
        guard let kind = try type(at: url) else { return .notInstalled }
        guard kind == .typeDirectory else { return .foreign("a file or link") }
        let marker = url.appendingPathComponent(markerName)
        guard try type(at: marker) == .typeRegular else { return .foreign("an unmanaged folder") }
        guard let saved = try contents(marker, limit: 256) else {
            return .foreign("a folder with an unknown marker")
        }
        let legacy = Data("Written by Trail; `trail integrations install-skill` replaces it.\n".utf8)
        guard saved == legacy || saved.starts(with: Data("Trail skills v1\n".utf8)) else {
            return .foreign("a folder with an unknown marker")
        }

        var hashes = [String: String]()
        for name in try manager.contentsOfDirectory(atPath: url.path) where name != markerName {
            let item = url.appendingPathComponent(name)
            if name == "references", try type(at: item) == .typeDirectory {
                let names = try manager.contentsOfDirectory(atPath: item.path)
                if names.isEmpty { return .foreign("a modified folder") }
                for child in names {
                    let file = item.appendingPathComponent(child)
                    guard file.pathExtension == "md", let data = try contents(file) else { return .foreign("a modified folder") }
                    hashes["references/\(child)"] = digest(data)
                }
            } else {
                guard item.pathExtension == "md", let data = try contents(item) else { return .foreign("a modified folder") }
                hashes[name] = digest(data)
            }
        }
        let actual = signature(hashes)
        // The single-skill installer did not record hashes. Only migrate its known, complete payload.
        if saved == legacy, package.name == TrailSkill.name,
           actual == "d023da359f628d2f9ed7ceefdac6f352517be4c7bad6c2b64e994932b535c9e2" {
            return .outdated
        }
        guard saved == stamp(package.name, signature: actual) else { return .foreign("a modified folder") }
        return actual == signature(package.files) ? .installed : .outdated
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func signature(_ files: [TrailSkill.File]) -> String {
        signature(Dictionary(uniqueKeysWithValues: files.map { ($0.path, digest(Data($0.markdown.utf8))) }))
    }

    private static func signature(_ hashes: [String: String]) -> String {
        digest(Data(hashes.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)\0" }.joined().utf8))
    }

    private static func stamp(_ name: String, signature: String) -> Data {
        Data("Trail skills v1\n\(name)\n\(signature)\n".utf8)
    }

    /// Stage outside discovery, then move whole directories. Keep displaced foreign content
    /// there on explicit replacement. Never merge into a directory supplied by the agent.
    private static func update(
        _ parent: URL, files: [TrailSkill.File], removing: Bool, replacingForeign: Bool
    ) throws -> State {
        let (entries, state) = try inventory(parent, files: files)
        if case .foreign(let reason) = state, !replacingForeign {
            throw Error(description: "\(reason) in \(parent.path). Trail left the skills unchanged.")
        }
        let goal: State = removing ? .notInstalled : .installed
        let changes = entries.filter { $0.state != goal }
        if changes.isEmpty { return goal }

        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.deletingLastPathComponent().appendingPathComponent(".trail-backup-\(UUID())")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        var moves = [(from: URL, to: URL)]()
        func move(_ from: URL, to: URL) throws {
            try manager.moveItem(at: from, to: to)
            moves.append((from, to))
        }
        do {
            if !removing {
                for entry in changes {
                    try write(entry.package, to: staging.appendingPathComponent("new-\(entry.package.name)"))
                }
            }
            for entry in changes {
                if entry.state != .notInstalled {
                    let old = staging.appendingPathComponent(entry.package.name)
                    try move(entry.url, to: old)
                    guard try inspect(old, package: entry.package) == entry.state else {
                        throw Error(description: "The skill at \(entry.url.path) changed during installation.")
                    }
                }
                if !removing {
                    try move(staging.appendingPathComponent("new-\(entry.package.name)"), to: entry.url)
                }
            }
        } catch {
            for move in moves.reversed() {
                do {
                    try manager.moveItem(at: move.to, to: move.from)
                } catch {
                    throw Error(description: "Could not restore the skills. Check \(staging.path) and \(parent.path).")
                }
            }
            clean(staging)
            throw error
        }
        if case .foreign = state {
            logger.debug("Preserved previous skills", ["path": .private(staging.path)])
        } else {
            clean(staging)
        }
        return goal
    }

    private static func write(_ package: TrailSkill.Package, to folder: URL) throws {
        for file in package.files {
            let url = folder.appendingPathComponent(file.path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.markdown.utf8).write(to: url, options: .withoutOverwriting)
        }
        try stamp(package.name, signature: signature(package.files))
            .write(to: folder.appendingPathComponent(markerName), options: .withoutOverwriting)
    }

    private static func clean(_ url: URL) {
        do {
            try manager.removeItem(at: url)
        } catch {
            logger.debug("Could not remove skill staging folder", ["error": .private(String(describing: error))])
        }
    }
}
