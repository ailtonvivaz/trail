import Foundation
import PackagePlugin

/// Xcode compiles the generated catalog into the target's resource bundle.
@main
struct TrailIconsPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let root = context.package.directoryURL
        let source = root.appendingPathComponent("Design/Icons")
        let output = context.pluginWorkDirectoryURL
        let generator = root.appendingPathComponent("rust/target/icons-build/debug/trail-icons")
        let drawings = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "svg" }.sorted { $0.path < $1.path }
        return [.buildCommand(
            displayName: "Generate Trail symbols",
            executable: generator,
            arguments: ["apple", source.path, output.path],
            inputFiles: [generator, source] + drawings,
            outputFiles: [output.appendingPathComponent("Symbols.xcassets"), output.appendingPathComponent("TrailIcons.swift")]
        )]
    }
}
