import Crypto
import Foundation

struct DaemonBearerToken: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    static let byteCount = 32
    static let encodedCharacterCount = byteCount * 2

    let rawValue: String

    var description: String { "<redacted>" }
    var debugDescription: String { "<redacted>" }

    init(rawValue: String) throws {
        guard rawValue.utf8.count == Self.encodedCharacterCount,
              rawValue.utf8.allSatisfy(Self.isLowercaseHexDigit)
        else {
            throw DaemonInfrastructureError.invalidState("invalid_bearer_token_encoding")
        }
        self.rawValue = rawValue
    }

    static func generate() -> Self {
        let key = SymmetricKey(size: .bits256)
        let encoded = key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
        // SymmetricKey(size: .bits256) always yields 32 bytes and lowercase hex is canonical.
        return Self(validatedRawValue: encoded)
    }

    func matches(candidate: String) -> Bool {
        // The token length is public and fixed. Bound work before the constant-time value
        // comparison so an oversized Authorization header cannot amplify CPU use.
        guard candidate.utf8.count == Self.encodedCharacterCount else { return false }
        return Self.constantTimeEqual(Array(rawValue.utf8), Array(candidate.utf8))
    }

    static func constantTimeEqual(_ expected: [UInt8], _ candidate: [UInt8]) -> Bool {
        let comparedCount = max(expected.count, candidate.count)
        var difference = UInt(expected.count ^ candidate.count)

        for index in 0..<comparedCount {
            let expectedByte = index < expected.count ? expected[index] : 0
            let candidateByte = index < candidate.count ? candidate[index] : 0
            difference |= UInt(expectedByte ^ candidateByte)
        }
        return difference == 0
    }

    private static func isLowercaseHexDigit(_ character: UInt8) -> Bool {
        (character >= 48 && character <= 57) || (character >= 97 && character <= 102)
    }

    private init(validatedRawValue: String) {
        self.rawValue = validatedRawValue
    }
}

struct DaemonTokenStore: Sendable {
    let tokenURL: URL

    func createPerBootToken() throws -> DaemonBearerToken {
        let token = DaemonBearerToken.generate()
        try DaemonSecureFile.writeAtomically(Data(token.rawValue.utf8), to: tokenURL)
        return token
    }

    func read() throws -> DaemonBearerToken {
        let data = try DaemonSecureFile.readUserOnly(
            tokenURL,
            maximumByteCount: DaemonBearerToken.encodedCharacterCount
        )
        guard let encoded = String(data: data, encoding: .utf8) else {
            throw DaemonInfrastructureError.invalidState("bearer_token_is_not_utf8")
        }
        return try DaemonBearerToken(rawValue: encoded)
    }
}
