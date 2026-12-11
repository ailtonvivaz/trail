import Crypto
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing

@testable import TrailAndroidEmulator

/// Serves `data` from memory with Range support; each knob simulates one server or network failure.
private final class FakePackageTransport: AndroidPackageHTTPTransport, @unchecked Sendable {
    struct Behavior {
        var honorsRange = true
        var dropAfterBytes: Int?
        var statusOverride: Int?
        var stallAfterBytes: Int?
    }

    private let lock = NSLock()
    private let data: Data
    private var behaviors: [Behavior]
    private var recordedRanges: [String?] = []

    /// `behaviors[n]` drives the n-th request; the last one repeats.
    init(data: Data, behaviors: [Behavior] = [Behavior()]) {
        self.data = data
        self.behaviors = behaviors
    }

    var ranges: [String?] { lock.withLock { recordedRanges } }

    func open(_ request: URLRequest) async throws -> AndroidPackageHTTPResponse {
        let (behavior, index) = lock.withLock { () -> (Behavior, Int) in
            let index = recordedRanges.count
            recordedRanges.append(request.value(forHTTPHeaderField: "Range"))
            return (behaviors[min(index, behaviors.count - 1)], index)
        }
        _ = index
        if let status = behavior.statusOverride {
            return AndroidPackageHTTPResponse(
                statusCode: status, body: AsyncThrowingStream { $0.finish() })
        }
        var start = 0
        var status = 200
        if behavior.honorsRange, let range = request.value(forHTTPHeaderField: "Range"),
            let value = Int(range.dropFirst("bytes=".count).dropLast())
        {
            start = value
            status = 206
        }
        let payload = data.subdata(in: start..<data.count)
        let body = AsyncThrowingStream<Data, any Error> { continuation in
            let producer = Task {
                var position = 0
                while position < payload.count {
                    if Task.isCancelled { return }
                    if let drop = behavior.dropAfterBytes, position >= drop {
                        continuation.finish(throwing: URLError(.networkConnectionLost))
                        return
                    }
                    if let stall = behavior.stallAfterBytes, position >= stall {
                        try? await Task.sleep(for: .seconds(60))
                        continuation.finish()
                        return
                    }
                    let end = min(position + 1_000, payload.count)
                    continuation.yield(payload.subdata(in: position..<end))
                    position = end
                    await Task.yield()
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
        return AndroidPackageHTTPResponse(statusCode: status, body: body)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []
    func record(_ done: Int64) { lock.withLock { values.append(done) } }
    var all: [Int64] { lock.withLock { values } }
    var last: Int64 { lock.withLock { values.last ?? 0 } }
}

@Suite("Android package downloader")
struct AndroidPlatformSetupDownloaderTests {
    private static let url = URL(string: "https://dl.google.com/android/repository/platform-tools_r1-macosx.zip")!

    private struct Fixture {
        let directory: URL
        let partial: URL
        let destination: URL
        let data: Data
        let sha1: String

        init(size: Int = 100_000) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("android-downloader-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            partial = directory.appendingPathComponent(".temp/trail-pkg-1.zip.part")
            destination = directory.appendingPathComponent("pkg-1.zip")
            data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
            sha1 = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }

        func partialSize() -> Int? {
            (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.intValue
        }
    }

    private func run(
        _ fixture: Fixture, transport: FakePackageTransport, sha1: String? = nil,
        size: Int64? = nil, progress: ProgressRecorder = ProgressRecorder(), url: URL = Self.url
    ) async throws -> URL {
        let downloader = AndroidPackageDownloader(transport: transport, chunkSize: 4_000)
        return try await downloader.download(
            from: url, expectedSize: size ?? Int64(fixture.data.count),
            expectedSHA1: sha1 ?? fixture.sha1, partialURL: fixture.partial,
            destinationURL: fixture.destination, progress: { done, _ in progress.record(done) })
    }

    @Test("A full download verifies, renames the partial and reports progress")
    func fullDownload() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let progress = ProgressRecorder()
        let result = try await run(fixture, transport: FakePackageTransport(data: fixture.data), progress: progress)
        #expect(result == fixture.destination)
        #expect(try Data(contentsOf: result) == fixture.data)
        #expect(fixture.partialSize() == nil)
        #expect(progress.last == Int64(fixture.data.count))
    }

    @Test("A dropped connection keeps the partial; the next run resumes with Range and verifies")
    func resumeAfterDrop() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let progress = ProgressRecorder()
        let drop = FakePackageTransport(
            data: fixture.data, behaviors: [.init(dropAfterBytes: 40_000)])
        await #expect(throws: AndroidPackageDownloadError.self) {
            _ = try await run(fixture, transport: drop, progress: progress)
        }
        let partialBytes = try #require(fixture.partialSize())
        #expect(partialBytes >= 40_000 && partialBytes < fixture.data.count)

        let resume = FakePackageTransport(data: fixture.data)
        let result = try await run(fixture, transport: resume, progress: progress)
        #expect(resume.ranges == ["bytes=\(partialBytes)-"])
        #expect(try Data(contentsOf: result) == fixture.data)
        let values = progress.all
        #expect(values == values.sorted())
    }

    @Test("A drop is a network failure")
    func dropClass() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let drop = FakePackageTransport(data: fixture.data, behaviors: [.init(dropAfterBytes: 10_000)])
        do {
            _ = try await run(fixture, transport: drop)
            Issue.record("expected a failure")
        } catch let error as AndroidPackageDownloadError {
            #expect(error.failureClassName == "network")
        }
    }

    @Test("A server that ignores Range (200) restarts the file from zero")
    func serverIgnoresRange() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture.data.prefix(30_000).write(to: fixture.partial)
        let transport = FakePackageTransport(data: fixture.data, behaviors: [.init(honorsRange: false)])
        let result = try await run(fixture, transport: transport)
        #expect(transport.ranges == ["bytes=30000-"])
        #expect(try Data(contentsOf: result) == fixture.data)
    }

    @Test("A partial larger than the package is deleted and the download restarts")
    func oversizedPartial() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: fixture.data.count + 10).write(to: fixture.partial)
        let transport = FakePackageTransport(data: fixture.data)
        let result = try await run(fixture, transport: transport)
        #expect(transport.ranges == [nil])
        #expect(try Data(contentsOf: result) == fixture.data)
    }

    @Test("416 to a Range request deletes the partial and restarts from zero")
    func rangeNotSatisfiable() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try FileManager.default.createDirectory(
            at: fixture.partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fixture.data.prefix(30_000).write(to: fixture.partial)
        let transport = FakePackageTransport(
            data: fixture.data, behaviors: [.init(statusOverride: 416), .init()])
        let result = try await run(fixture, transport: transport)
        #expect(transport.ranges == ["bytes=30000-", nil])
        #expect(try Data(contentsOf: result) == fixture.data)
    }

    @Test("A SHA-1 mismatch is an integrity failure and deletes the partial")
    func shaMismatch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        do {
            _ = try await run(
                fixture, transport: FakePackageTransport(data: fixture.data),
                sha1: String(repeating: "0", count: 40))
            Issue.record("expected a failure")
        } catch let error as AndroidPackageDownloadError {
            #expect(error.failureClassName == "integrity")
        }
        #expect(fixture.partialSize() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
    }

    @Test("More bytes than the expected size is an integrity failure and deletes the partial")
    func sizeMismatch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        do {
            _ = try await run(
                fixture, transport: FakePackageTransport(data: fixture.data),
                size: Int64(fixture.data.count - 5_000))
            Issue.record("expected a failure")
        } catch let error as AndroidPackageDownloadError {
            #expect(error.failureClassName == "integrity")
        }
        #expect(fixture.partialSize() == nil)
    }

    @Test("HTTP 500 is a server failure")
    func serverError() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let transport = FakePackageTransport(data: fixture.data, behaviors: [.init(statusOverride: 500)])
        do {
            _ = try await run(fixture, transport: transport)
            Issue.record("expected a failure")
        } catch let error as AndroidPackageDownloadError {
            #expect(error == .server(statusCode: 500))
            #expect(error.failureClassName == "server")
        }
    }

    @Test("Only https dl.google.com/android/repository URLs are accepted")
    func rejectsOtherURLs() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let transport = FakePackageTransport(data: fixture.data)
        for text in [
            "http://dl.google.com/android/repository/a.zip",
            "https://example.com/android/repository/a.zip",
            "https://dl.google.com/other/a.zip",
            "https://dl.google.com.evil.example/android/repository/a.zip",
            "https://dl.google.com/android/repository/../secret.zip",
        ] {
            await #expect(throws: AndroidPackageDownloadError.self) {
                _ = try await run(fixture, transport: transport, url: URL(string: text)!)
            }
        }
        #expect(transport.ranges.isEmpty)
    }

    @Test("Cancellation keeps the partial and throws CancellationError")
    func cancellationKeepsPartial() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let progress = ProgressRecorder()
        let transport = FakePackageTransport(
            data: fixture.data, behaviors: [.init(stallAfterBytes: 20_000)])
        let task = Task { try await run(fixture, transport: transport, progress: progress) }
        while progress.last < 20_000 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        let partialBytes = try #require(fixture.partialSize())
        #expect(partialBytes >= 20_000 && partialBytes < fixture.data.count)
    }
}
