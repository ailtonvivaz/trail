import Foundation
import TrailLogging

/// The art an Android fold's 3D model is built from (`AndroidFoldModel`), packed in one file so the
/// daemon serves it as it serves the iPhone Duo's model (`resolveDeviceModel`, format
/// `androidFoldArt`): content-addressed, in chunks, to any client. Only the Mac has the skin (the
/// Android SDK or the art Trail downloaded); a client without it (Trail Remote) builds the same
/// model from this package.
///
/// Layout, all integers big-endian: the magic `TRAILFA1`, an entry count (UInt16), then per entry
/// the path's byte count (UInt16), the path (UTF-8, relative to the skin folder, as the spec names
/// it), the data's byte count (UInt32) and the data. The same art always packs to the same bytes,
/// so its sha256 names it.
public enum AndroidFoldArtPackage {
    public enum PackageError: Error, Equatable, Sendable {
        case malformed(String)
        case artMissing(String)
    }

    static let magic = Data("TRAILFA1".utf8)
    /// Bounds a malformed or hostile file cannot get past.
    static let maximumEntries = 8
    static let maximumPathBytes = 512
    static let maximumEntryBytes = 32 * 1_024 * 1_024

    /// The paths of `spec`'s art inside its skin folder: what the model reads.
    public static func artPaths(of spec: AndroidFoldModelSpec) -> [String] {
        [spec.cover.art, spec.inner.art]
    }

    /// Packs `spec`'s art from `skinDirectory`.
    public static func pack(spec: AndroidFoldModelSpec, skinDirectory: URL) throws -> Data {
        var entries: [(path: String, data: Data)] = []
        for path in artPaths(of: spec) {
            let url = skinDirectory.appendingPathComponent(path)
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                MediaLog.render.debug(
                    "Android fold art unreadable for packing art=\(path, privacy: .private) \(error: error)"
                )
                throw PackageError.artMissing(path)
            }
            entries.append((path, data))
        }
        return try encode(entries)
    }

    static func encode(_ entries: [(path: String, data: Data)]) throws -> Data {
        guard entries.count <= maximumEntries else { throw PackageError.malformed("too many entries") }
        var out = magic
        out.append(bigEndian: UInt16(entries.count))
        for entry in entries {
            let path = Data(entry.path.utf8)
            guard isSafe(entry.path), path.count <= maximumPathBytes else {
                throw PackageError.malformed("unsafe path")
            }
            guard entry.data.count <= maximumEntryBytes else { throw PackageError.malformed("entry too large") }
            out.append(bigEndian: UInt16(path.count))
            out.append(path)
            out.append(bigEndian: UInt32(entry.data.count))
            out.append(entry.data)
        }
        return out
    }

    /// The entries of a package, checked against every bound.
    static func decode(_ data: Data) throws -> [(path: String, data: Data)] {
        var reader = Reader(data: data)
        guard try reader.bytes(magic.count) == magic else { throw PackageError.malformed("magic") }
        let count = Int(try reader.uint16())
        guard count <= maximumEntries else { throw PackageError.malformed("too many entries") }
        var entries: [(path: String, data: Data)] = []
        for _ in 0 ..< count {
            let pathCount = Int(try reader.uint16())
            guard pathCount <= maximumPathBytes,
                  let path = String(data: try reader.bytes(pathCount), encoding: .utf8),
                  isSafe(path)
            else { throw PackageError.malformed("path") }
            let dataCount = Int(try reader.uint32())
            guard dataCount <= maximumEntryBytes else { throw PackageError.malformed("entry too large") }
            entries.append((path, try reader.bytes(dataCount)))
        }
        guard reader.isAtEnd else { throw PackageError.malformed("trailing bytes") }
        return entries
    }

    /// Unpacks the package at `url` into `directory` (created), as a skin folder `spec` reads:
    /// every art path the spec names must be there.
    public static func unpack(_ url: URL, spec: AndroidFoldModelSpec, into directory: URL) throws {
        let entries = try decode(Data(contentsOf: url))
        let fileManager = FileManager.default
        for entry in entries {
            let target = directory.appendingPathComponent(entry.path)
            try fileManager.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try entry.data.write(to: target, options: .atomic)
        }
        let present = Set(entries.map(\.path))
        if let missing = artPaths(of: spec).first(where: { !present.contains($0) }) {
            throw PackageError.artMissing(missing)
        }
    }

    /// A relative path that stays inside the folder it is unpacked in.
    static func isSafe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/")
            && !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0.isEmpty }
    }

    private struct Reader {
        let data: Data
        var offset: Int

        init(data: Data) {
            self.data = data
            offset = data.startIndex
        }

        var isAtEnd: Bool { offset == data.endIndex }

        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, data.endIndex - offset >= count else { throw PackageError.malformed("truncated") }
            defer { offset += count }
            return data.subdata(in: offset ..< offset + count)
        }

        mutating func uint16() throws -> UInt16 {
            try bytes(2).reduce(0) { $0 << 8 | UInt16($1) }
        }

        mutating func uint32() throws -> UInt32 {
            try bytes(4).reduce(0) { $0 << 8 | UInt32($1) }
        }
    }
}

private extension Data {
    mutating func append<Value: FixedWidthInteger>(bigEndian value: Value) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
