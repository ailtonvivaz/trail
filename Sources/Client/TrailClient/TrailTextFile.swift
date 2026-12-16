import Foundation

/// Reads a small UTF-8 text file the CLI and the MCP server hand to the daemon (a Scenario, a
/// batch, an env file). The checks that decide what is a readable file live here, once: a clear
/// message instead of a crash or a read of something that is not a small text file.
public enum TrailTextFile {
    /// Same ceiling as a Scenario's text (`ScenarioLimits.sourceBytes`), checked here before the
    /// file is read into memory.
    public static let maximumBytes = 1_048_576 // equals `ScenarioLimits.sourceBytes`; a test keeps them in step

    public struct Failure: Error, Sendable, Equatable {
        public let message: String
    }

    /// `label` is how the caller names the file in a message (the path as typed).
    public static func read(_ url: URL, label: String, maximumBytes: Int = maximumBytes) throws -> String {
        guard !label.isEmpty, !url.path.isEmpty else {
            throw Failure(message: "The file path is empty.")
        }
        // Through symlinks: a linked file reads as the file it points to.
        let url = url.resolvingSymlinksInPath()
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            let reason = FileManager.default.fileExists(atPath: url.path) ? "the file is not readable" : "the file does not exist"
            throw Failure(message: "Cannot read \(label): \(reason).")
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw Failure(message: "\(label) is not a regular file.")
        }
        if let size = attributes[.size] as? Int, size > maximumBytes {
            throw Failure(message: "\(label) is \(size) bytes; the limit is \(maximumBytes) bytes.")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw Failure(message: "Cannot read \(label): the file is not readable.")
        }
        // The size can change between the check and the read.
        guard data.count <= maximumBytes else {
            throw Failure(message: "\(label) is \(data.count) bytes; the limit is \(maximumBytes) bytes.")
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let position = firstInvalidUTF8(in: data)
        throw Failure(message: "\(label):\(position.line):\(position.column): The file is not valid UTF-8 text.")
    }

    /// Line and column (1-based, in characters) of the first byte that is not valid UTF-8.
    static func firstInvalidUTF8(in data: Data) -> (line: Int, column: Int) {
        var line = 1
        var column = 1
        var decoder = UTF8()
        var iterator = data.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case let .scalarValue(scalar):
                if scalar == "\n" {
                    line += 1
                    column = 1
                } else {
                    column += 1
                }
            case .emptyInput:
                return (line, column)
            case .error:
                return (line, column)
            }
        }
    }
}
