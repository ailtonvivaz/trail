import Foundation

// Each input comes as its path in the installed skill followed by the file to embed there, so every agent
// receives the same tree as the source package.
let arguments = CommandLine.arguments
let output = URL(fileURLWithPath: arguments[1])
let inputs = Array(arguments.dropFirst(2))
precondition(inputs.count.isMultiple(of: 2))
var source = "enum TrailSkillSources {\n    static let markdown: [String: String] = [\n"
for index in stride(from: 0, to: inputs.count, by: 2) {
    let markdown = try String(contentsOfFile: inputs[index + 1], encoding: .utf8)
    source += "        \(String(reflecting: inputs[index])): \(String(reflecting: markdown)),\n"
}
source += "    ]\n}\n"
try source.write(to: output, atomically: true, encoding: .utf8)
