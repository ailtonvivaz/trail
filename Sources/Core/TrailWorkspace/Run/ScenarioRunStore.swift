import TrailRuntime
import Foundation

/// Where Runs live: `<root>/<runId>/run.json` and `<root>/<runId>/steps/`.
public struct ScenarioRunStore: Sendable {
    public static let runFile = "run.json"
    public static let stepsFolder = "steps"

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Run ids are canonical lowercase UUIDs (what `ScenarioRunner` callers create); anything else
    /// (`../x`) never becomes a path.
    public static func isValidRunID(_ runID: String) -> Bool {
        UUID(uuidString: runID)?.uuidString.lowercased() == runID
    }

    public func directory(for runID: String) -> URL {
        root.appendingPathComponent(runID, isDirectory: true)
    }

    public func prepare(runID: String) throws -> URL {
        let directory = directory(for: runID)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(Self.stepsFolder, isDirectory: true),
            withIntermediateDirectories: true
        )
        return directory
    }

    /// Atomic: a reader never sees half a run.json.
    public func write(_ run: ScenarioRun) throws {
        try Self.encoder().encode(run).write(
            to: directory(for: run.id).appendingPathComponent(Self.runFile),
            options: .atomic
        )
    }

    public func read(runID: String) throws -> ScenarioRun {
        guard Self.isValidRunID(runID) else {
            throw TrailError(code: .invalidArgument, message: "A Run id is a lowercase UUID.")
        }
        let data = try Data(contentsOf: directory(for: runID).appendingPathComponent(Self.runFile))
        return try Self.decoder().decode(ScenarioRun.self, from: data)
    }

    /// Writes one evidence file and returns its path relative to the Run directory.
    func writeEvidence(_ data: Data, runID: String, name: String) throws -> String {
        let relative = "\(Self.stepsFolder)/\(name)"
        try data.write(to: directory(for: runID).appendingPathComponent(relative), options: .atomic)
        return relative
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
