import Foundation
import TrailLogging

/// One installation per agent, with a directory for each independently discoverable skill.
public enum TrailSkillInstallation {
    public enum State: Equatable, Sendable {
        case notInstalled
        case installed
        /// Trail's own skills that differ from this version (older, edited, a link from an earlier app) or an
        /// incomplete set. Installing replaces them.
        case outdated
        /// Something at a skill's name that Trail didn't write: no marker, a file or a link elsewhere.
        case foreign(String)
    }

    public struct Error: Swift.Error, Equatable, CustomStringConvertible, Sendable {
        public let description: String
    }

    static let markerName = ".trail-skill"
    /// Only the marker's presence says the folder is Trail's; its text is for a person who finds it.
    private static let markerText = "Written by Trail; `trail integrations install-skill` replaces it.\n"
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

    /// Brings Trail's own outdated skills up to date for an agent registered to `trailExecutable`, with
    /// nothing to confirm. Leaves the agent alone when it has none of the skills (`notInstalled`), when
    /// its MCP server is registered to another Trail, and when something foreign is in the way.
    /// Returns whether it installed.
    @discardableResult
    public static func updateIfOutdated(
        for agent: TrailAgent, home: URL, environment: [String: String] = [:], trailExecutable: String
    ) throws -> Bool {
        guard TrailMCPRegistration.state(
            for: agent, home: home, environment: environment, trailExecutable: trailExecutable
        ) == .registered,
            state(for: agent, home: home, environment: environment) == .outdated else { return false }
        try install(for: agent, home: home, environment: environment)
        return true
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
    private static func contents(_ url: URL, limit: Int = 1_000_000) throws -> Data? {
        let attributes = try manager.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.intValue <= limit else { return nil }
        return try Data(contentsOf: url)
    }

    /// A folder with Trail's marker, or a link into a `Trail.app` bundle, is Trail's whatever it holds:
    /// it is `installed` when it matches this version and `outdated` otherwise. Anything else that
    /// already has the name is `foreign`.
    private static func inspect(_ url: URL, package: TrailSkill.Package) throws -> State {
        guard let kind = try type(at: url) else { return .notInstalled }
        if kind == .typeSymbolicLink {
            return pointsIntoTrailApp(url) ? .outdated : .foreign("a link to somewhere else")
        }
        guard kind == .typeDirectory else { return .foreign("a file") }
        let marker = url.appendingPathComponent(markerName)
        guard try type(at: marker) == .typeRegular else { return .foreign("a folder Trail didn't create") }

        // Only ordinary files in the skill and its references count; the files are compared directly.
        var actual = [String: Data]()
        for name in try manager.contentsOfDirectory(atPath: url.path) where name != markerName {
            let item = url.appendingPathComponent(name)
            if name == "references", try type(at: item) == .typeDirectory {
                for child in try manager.contentsOfDirectory(atPath: item.path) {
                    let file = item.appendingPathComponent(child)
                    guard file.pathExtension == "md", let data = try contents(file) else { return .outdated }
                    actual["references/\(child)"] = data
                }
            } else {
                guard item.pathExtension == "md", let data = try contents(item) else { return .outdated }
                actual[name] = data
            }
        }
        let expected = Dictionary(uniqueKeysWithValues: package.files.map { ($0.path, Data($0.markdown.utf8)) })
        return actual == expected ? .installed : .outdated
    }

    /// A link left by an earlier Trail app: its destination, even a missing one, is inside a `Trail.app`.
    private static func pointsIntoTrailApp(_ link: URL) -> Bool {
        guard let destination = try? manager.destinationOfSymbolicLink(atPath: link.path) else { return false }
        let target = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent())
        return target.standardized.pathComponents.contains("Trail.app")
    }

    /// Stage outside discovery, then move whole directories and links. The displaced content stays in the
    /// staging folder only until the new set is in place (a failure moves it back), then it is deleted.
    /// Never writes or deletes through a link and never merges into a directory supplied by the agent.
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
        let staging = parent.deletingLastPathComponent().appendingPathComponent(".trail-staging-\(UUID())")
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
        clean(staging)
        return goal
    }

    private static func write(_ package: TrailSkill.Package, to folder: URL) throws {
        for file in package.files {
            let url = folder.appendingPathComponent(file.path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.markdown.utf8).write(to: url, options: .withoutOverwriting)
        }
        try Data(markerText.utf8).write(to: folder.appendingPathComponent(markerName), options: .withoutOverwriting)
    }

    private static func clean(_ url: URL) {
        do {
            try manager.removeItem(at: url)
        } catch {
            logger.debug("Could not remove skill staging folder", ["error": .private(String(describing: error))])
        }
    }
}
