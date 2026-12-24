import Foundation

/// The skills Trail gives to coding agents, as the installer writes them to disk. The same files are what
/// the MCP server lists and `trail guide` prints; both embed them from `skills/` too.
public enum TrailSkill {
    public struct File: Equatable, Sendable {
        /// Path inside the skill directory, such as `SKILL.md` or `references/recovery.md`.
        public let path: String
        public let markdown: String

        let package: String

        init(path: String, markdown: String, package: String = TrailSkill.name) {
            self.path = path
            self.markdown = markdown
            self.package = package
        }
    }

    struct Package {
        let name: String
        let files: [File]
    }

    public static let name = "trail"

    /// Every guide and the command map (`Contracts/skill-commands.md`, generated from the tool catalog).
    public static func files() -> [File] { embedded }

    private static let embedded: [File] = TrailSkillSources.markdown.map { key, markdown in
        let parts = key.split(separator: "/", maxSplits: 1)
        return File(path: String(parts[1]), markdown: markdown, package: String(parts[0]))
    }.sorted { ($0.package, $0.path) < ($1.package, $1.path) }

    static func packages(files: [File]) -> [Package] {
        Dictionary(grouping: files, by: \.package).sorted { $0.key < $1.key }.map {
            Package(name: $0.key, files: $0.value)
        }
    }
}
