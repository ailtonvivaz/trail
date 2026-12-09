import ArgumentParser
import TrailMCP

/// Prints the Trail skill: `SKILL.md`, or one of its references. The MCP server serves the same
/// files as resources and `trail integrations install-skill` writes them to disk.
struct GuideCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guide",
        abstract: "Read how to drive Trail: the skill, or one topic (\(TrailSkill.topics.joined(separator: ", "))).",
        discussion: "`trail help <topic>` prints the same topic."
    )

    @Argument(help: "Topic to print; omit for the skill itself.")
    var topic: String?

    mutating func run() throws {
        guard let markdown = TrailSkill.markdown(topic: topic) else {
            throw ValidationError(
                "Unknown topic '\(topic ?? "")'. Topics: \(TrailSkill.topics.joined(separator: ", "))."
            )
        }
        print(markdown, terminator: markdown.hasSuffix("\n") ? "" : "\n")
    }
}
