import Darwin
import Foundation

/// What a saved copy of a capture is made from.
public enum CaptureFileContent: Sendable {
    case data(Data)
    /// A file the copy is taken from. `consume` removes it once the copy is in place.
    case file(URL, consume: Bool)
}

/// Puts a copy of a capture on disk without ever losing a file that was already there.
///
/// The copy is written to a hidden file beside its destination (same volume), then published with one
/// atomic step. A name is taken by the volume itself, so case and Unicode follow the volume's own rules and
/// two saves racing for one name cannot both win it.
public enum CaptureFilePublisher {
    public enum PublishError: Error, Equatable, Sendable {
        /// No free name was found for the base name after every try.
        case noFreeName(String)
        case system(code: Int32, operation: String)
    }

    private static let maximumSuffix = 10_000

    /// Saves under `url`, which the user chose and agreed to replace. The previous file stays whole until the
    /// new one is complete, and stays when saving fails.
    @discardableResult
    public static func save(_ content: CaptureFileContent, replacing chosen: URL) throws -> URL {
        // A link at the chosen path keeps pointing at the file it names.
        let url = chosen.resolvingSymlinksInPath()
        let staged = try stage(content, besides: url)
        do {
            try rename(staged, to: url, exclusive: false)
        } catch {
            discard(staged)
            throw error
        }
        finish(content)
        return chosen
    }

    /// Saves into `directory` under `preferredName`, or the first free "name 2.ext", "name 3.ext"…
    /// Nothing that exists is replaced, including a file another save of the same batch just made.
    @discardableResult
    public static func save(_ content: CaptureFileContent, into directory: URL, named preferredName: String) throws -> URL {
        let base = (preferredName as NSString).deletingPathExtension
        let ext = (preferredName as NSString).pathExtension
        let staged = try stage(content, besides: directory.appendingPathComponent(preferredName))
        var candidate = directory.appendingPathComponent(preferredName)
        var number = 1
        while true {
            do {
                try rename(staged, to: candidate, exclusive: true)
                finish(content)
                return candidate
            } catch PublishError.system(code: EEXIST, _) {
                number += 1
                guard number <= maximumSuffix else {
                    discard(staged)
                    throw PublishError.noFreeName(preferredName)
                }
                let name = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
                candidate = directory.appendingPathComponent(name)
            } catch {
                discard(staged)
                throw error
            }
        }
    }

    private static func stage(_ content: CaptureFileContent, besides destination: URL) throws -> URL {
        let staged = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).trail-partial")
        do {
            switch content {
            case let .data(data):
                try data.write(to: staged, options: .withoutOverwriting)
            case let .file(source, _):
                try FileManager.default.copyItem(at: source, to: staged)
            }
        } catch {
            discard(staged)
            throw error
        }
        return staged
    }

    private static func finish(_ content: CaptureFileContent) {
        guard case let .file(source, consume) = content, consume else { return }
        do {
            try FileManager.default.removeItem(at: source)
        } catch {
            AppUILog.files.debug("Exported file left in its folder error=\(error: error)")
        }
    }

    private static func discard(_ staged: URL) {
        do {
            try FileManager.default.removeItem(at: staged)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            AppUILog.files.debug("Partial copy left behind error=\(error: error)")
        }
    }

    private static func rename(_ from: URL, to: URL, exclusive: Bool) throws {
        let status = from.withUnsafeFileSystemRepresentation { source in
            to.withUnsafeFileSystemRepresentation { target -> Int32 in
                guard let source, let target else { return EINVAL }
                guard exclusive else { return Darwin.rename(source, target) == 0 ? 0 : errno }
                if renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 { return 0 }
                guard errno == ENOTSUP || errno == EINVAL else { return errno }
                // The volume has no exclusive rename (exFAT, some network shares): a hard link is exclusive too.
                if link(source, target) == 0 { return unlink(source) == 0 ? 0 : errno }
                guard errno == ENOTSUP || errno == EINVAL || errno == EPERM else { return errno }
                // Last resort without any exclusive primitive: look first, then rename.
                var info = stat()
                if lstat(target, &info) == 0 { return EEXIST }
                return Darwin.rename(source, target) == 0 ? 0 : errno
            }
        }
        guard status == 0 else {
            throw PublishError.system(code: status, operation: exclusive ? "renamex_np" : "rename")
        }
    }
}
