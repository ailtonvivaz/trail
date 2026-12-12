import Foundation

// Keep the relative paths so each agent receives the same tree as the source package.
let arguments = CommandLine.arguments
let output = URL(fileURLWithPath: arguments[1])
let prefix = arguments[2] + "/"
var source = "enum TrailSkillSources {\n    static let markdown: [String: String] = [\n"
for path in arguments.dropFirst(3) {
    precondition(path.hasPrefix(prefix))
    let key = String(path.dropFirst(prefix.count))
    let markdown = try String(contentsOfFile: path, encoding: .utf8)
    source += "        \(String(reflecting: key)): \(String(reflecting: markdown)),\n"
}
source += "    ]\n}\n"
try source.write(to: output, atomically: true, encoding: .utf8)
