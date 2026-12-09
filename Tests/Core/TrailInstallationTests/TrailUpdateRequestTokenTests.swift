import Foundation
import Synchronization
import Testing

@testable import TrailInstallation

struct TrailUpdateRequestTokenTests {
    private final class Clock: Sendable {
        let value = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private static func make() throws -> (TrailUpdateRequestToken, Clock, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-update-token-\(UUID().uuidString)", isDirectory: true)
        let clock = Clock()
        return (TrailUpdateRequestToken(directory: directory, now: { clock.value.withLock { $0 } }), clock, directory)
    }

    @Test func issuedTokenConsumesOnceAndDeletesTheFile() throws {
        let (store, _, directory) = try Self.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = try store.issue()
        #expect(TrailUpdateRequestToken.isWellFormed(token))
        let mode = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(store.consume(token))
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(!store.consume(token))
    }

    @Test func wrongTokenFailsAndStillDeletesTheFile() throws {
        let (store, _, directory) = try Self.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = try store.issue()
        let other = String(repeating: "b", count: TrailUpdateRequestToken.tokenLength)
        #expect(other != token)
        #expect(!store.consume(other))
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(!store.consume(token))
    }

    @Test func staleTokenFailsAndIsDeleted() throws {
        let (store, clock, directory) = try Self.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = try store.issue()
        clock.advance(TrailUpdateRequestToken.maxAge + 1)
        #expect(!store.consume(token))
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @Test func tokenJustInsideTheWindowWorks() throws {
        let (store, clock, directory) = try Self.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = try store.issue()
        clock.advance(TrailUpdateRequestToken.maxAge - 1)
        #expect(store.consume(token))
    }

    @Test func missingFileOrMalformedTokenFails() throws {
        let (store, _, directory) = try Self.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(!store.consume(String(repeating: "a", count: TrailUpdateRequestToken.tokenLength)))
        #expect(!store.consume("short"))
    }

    @Test func issuingAgainReplacesTheEarlierToken() throws {
        let (store, _, directory) = try Self.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try store.issue()
        let second = try store.issue()
        #expect(first != second)
        #expect(!store.consume(first))
    }
}
