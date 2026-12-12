extension TrailSkill {
    struct Package {
        let name: String
        let files: [File]
    }

    /// Serve the original topic names on the CLI and MCP while preserving package paths on disk.
    static let guides: [File] = TrailSkillSources.markdown.map { key, markdown in
        let parts = key.split(separator: "/", maxSplits: 1)
        let package = String(parts[0])
        let path = String(parts[1])
        return File(path: path, markdown: markdown, package: package)
    }.sorted { ($0.package, $0.path) < ($1.package, $1.path) }

    static func packages(files: [File]) -> [Package] {
        Dictionary(grouping: files, by: \.package).sorted { $0.key < $1.key }.map {
            Package(name: $0.key, files: $0.value)
        }
    }
}

extension TrailSkill.File {
    var topic: String? {
        if path == "SKILL.md" {
            return package == TrailSkill.name ? nil : String(package.dropFirst("trail-".count))
        }
        return String(path.dropFirst("references/".count).dropLast(".md".count))
    }

    /// A specialist is a topic under references/ in MCP and a standalone skill on disk.
    /// Accept the relative link a reader resolves from either entry point.
    func matches(uri requested: String) -> Bool {
        uri == requested || (package != TrailSkill.name && path != "SKILL.md"
            && requested == TrailSkill.uriPrefix + "references/" + path)
    }

    /// The product guides declare a single-line description in their front matter.
    var skillDescription: String? {
        guard markdown.hasPrefix("---\nname: "),
              let line = markdown.split(separator: "\n", maxSplits: 3).dropFirst(2).first,
              line.hasPrefix("description: ") else { return nil }
        return String(line.dropFirst("description: ".count))
    }
}
