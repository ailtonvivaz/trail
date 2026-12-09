import Foundation
import TrailLogging

/// The one-time token that lets `trail update --confirm` ask Trail Desktop to install silently.
///
/// A `trail://` link can be opened by any web page, so the link alone must not install
/// anything. The CLI writes a random token to a file in the runtime folder of the data home and puts
/// it in the link; the Desktop installs only when the link carries that token, the file is younger
/// than `maxAge`, and then deletes the file in every case. Only a process that can write the user's
/// data folder can produce it. The CLI and the Desktop resolve the folder with the same
/// `TrailDataHome` rules.
public struct TrailUpdateRequestToken: Sendable {
    public static let fileName = "update-request-token"
    /// How long an issued token stays valid.
    public static let maxAge: TimeInterval = 120
    /// 32 random bytes in base64url without padding.
    public static let tokenLength = 43

    private let directory: URL
    private let now: @Sendable () -> Date
    private static let logger = TrailLogger(.install, "update-token")

    /// `directory` is the folder that holds the token file (`TrailPaths.runtime`).
    public init(directory: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.now = now
    }

    /// The token file of the Trail the process belongs to: `<data home>/runtime`.
    public static func live(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> Self {
        let dataHome = TrailDataHome.resolve(
            environment: environment,
            daemonExecutable: TrailDaemonExecutable.resolve(configured: nil)
        )
        return Self(directory: TrailPaths(dataHome: dataHome).runtime, now: now)
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// Whether `value` has the shape of an issued token (checked before any file is touched).
    public static func isWellFormed(_ value: String) -> Bool {
        value.utf8.count == tokenLength && value.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2D || $0 == 0x5F
        }
    }

    /// Writes a fresh token (mode 0600, atomically, replacing any earlier one) and returns it.
    public func issue() throws -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0 ..< 32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return try issue(token: Self.encode(bytes))
    }

    func issue(token: String) throws -> String {
        let manager = FileManager.default
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let contents = Data("\(token)\n\(Int64(now().timeIntervalSince1970))\n".utf8)
        let temporary = directory.appendingPathComponent(".\(Self.fileName).\(UUID().uuidString)", isDirectory: false)
        guard manager.createFile(atPath: temporary.path, contents: contents, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(temporary.path, fileURL.path) != 0 {
            let code = errno
            try? manager.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return token
    }

    /// True when `presented` matches the stored token and the token is fresh. The file is deleted
    /// in every case it was found, so a token works once.
    public func consume(_ presented: String) -> Bool {
        guard Self.isWellFormed(presented) else {
            Self.logger.debug("Update token rejected: malformed")
            return false
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            Self.logger.debug("Update token rejected: no readable token file", ["error": .private(String(describing: error))])
            return false
        }
        defer {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                Self.logger.debug("Update token file could not be deleted", ["error": .private(String(describing: error))])
            }
        }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count == 2, let issuedAt = Int64(lines[1]) else {
            Self.logger.debug("Update token rejected: unreadable token file")
            return false
        }
        let age = now().timeIntervalSince1970 - TimeInterval(issuedAt)
        guard age >= 0, age <= Self.maxAge else {
            Self.logger.debug("Update token rejected: stale", ["ageSeconds": .public(Int(age))])
            return false
        }
        guard Self.constantTimeEqual(Array(lines[0].utf8), Array(presented.utf8)) else {
            Self.logger.debug("Update token rejected: mismatch")
            return false
        }
        return true
    }

    private static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { difference |= a ^ b }
        return difference == 0
    }

    private static func encode(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
