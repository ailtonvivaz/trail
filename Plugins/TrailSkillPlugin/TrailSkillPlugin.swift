import Foundation
import PackagePlugin

/// Give the build system each Markdown input, including entries with the same basename.
@main
struct TrailSkillPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let root = context.package.directoryURL.appendingPathComponent("skills")
        let output = context.pluginWorkDirectoryURL.appendingPathComponent("TrailSkillSources.swift")
        let tool = try context.tool(named: "TrailSkillGenerator")
        // The command map is generated from the tool catalog (`trail guide commands`).
        var inputs = [(
            key: "trail/references/commands.md",
            file: context.package.directoryURL.appendingPathComponent("Contracts/skill-commands.md")
        )]
        let manager = FileManager.default
        for name in try manager.contentsOfDirectory(atPath: root.path).sorted()
            where name == "trail" || name.hasPrefix("trail-") {
            let directory = root.appendingPathComponent(name)
            inputs.append((key: "\(name)/SKILL.md", file: directory.appendingPathComponent("SKILL.md")))
            let references = directory.appendingPathComponent("references")
            for file in try manager.contentsOfDirectory(atPath: references.path).sorted() where file.hasSuffix(".md") {
                inputs.append((key: "\(name)/references/\(file)", file: references.appendingPathComponent(file)))
            }
        }
        return [.buildCommand(
            displayName: "Embed Trail skills",
            executable: tool.url,
            arguments: [output.path] + inputs.flatMap { [$0.key, $0.file.path] },
            inputFiles: inputs.map(\.file),
            outputFiles: [output]
        )]
    }
}
