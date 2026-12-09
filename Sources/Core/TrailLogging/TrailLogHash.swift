import Crypto
import Foundation
import Synchronization

/// A short, stable stand-in for a value of the user's: the same app gives the same hash on every
/// line of this installation, so a log can follow it without saying which app it is.
///
/// The key is random per installation and never leaves it (it lives in the data folder, outside
/// `logs/`), so a hash cannot be reversed by hashing a guess.
public enum TrailLogHash {
    private static let key = Mutex<SymmetricKey>(SymmetricKey(size: .bits256))

    /// Uses this installation's key, kept at `file`, creating it the first time. Processes that
    /// start together agree on one key: the file is created whole, readable only by the user,
    /// and a process that loses the race reads the winner's.
    public static func useInstallationKey(at file: URL) {
        do {
            let stored = try readOrCreateKey(at: file)
            key.withLock { $0 = SymmetricKey(data: stored) }
        } catch {
            // The process keeps its random key: hashes still hide the value, they only stop
            // matching other processes' lines.
            FileHandle.standardError.write(Data(
                "[trail] the log hash key could not be stored (\(type(of: error))); hashes are per process\n".utf8
            ))
        }
    }

    private static func readOrCreateKey(at file: URL) throws -> Data {
        if let existing = try? Data(contentsOf: file), existing.count == 32 { return existing }
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let draft = folder.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        guard FileManager.default.createFile(
            atPath: draft.path,
            contents: fresh,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer {
            do {
                try FileManager.default.removeItem(at: draft)
            } catch {
                FileHandle.standardError.write(Data(
                    "[trail] a draft of the log hash key was left behind (\(type(of: error)))\n".utf8
                ))
            }
        }
        do {
            // A hard link never replaces: exactly one process creates the key.
            try FileManager.default.linkItem(at: draft, to: file)
            return fresh
        } catch {
            let winner = try Data(contentsOf: file)
            guard winner.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
            return winner
        }
    }

    /// Eight hex digits.
    public static func digest(_ value: String) -> String {
        let current = key.withLock { $0 }
        let code = HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: current)
        return code.prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
