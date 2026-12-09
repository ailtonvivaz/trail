import Crypto
import Foundation
import TrailAndroidShared
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AndroidScrcpyServerDescriptor: Sendable, Hashable {
    public static let pinned = Self(
        version: AndroidScrcpyProtocol.serverVersion,
        sourceURL: URL(
            string: "https://github.com/Genymobile/scrcpy/releases/download/v5.0.1/scrcpy-server-v5.0.1"
        )!,
        sha256: "764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536"
    )

    public let version: String
    public let sourceURL: URL
    public let sha256: String

    package init(version: String, sourceURL: URL, sha256: String) {
        self.version = version
        self.sourceURL = sourceURL
        self.sha256 = sha256
    }

    public var fileName: String { "scrcpy-server-v\(version).jar" }
}

public struct AndroidScrcpyServerArtifact: Sendable, Hashable {
    public let fileURL: URL
    public let descriptor: AndroidScrcpyServerDescriptor

    public init(fileURL: URL, descriptor: AndroidScrcpyServerDescriptor = .pinned) {
        self.fileURL = fileURL.standardizedFileURL
        self.descriptor = descriptor
    }
}

public protocol AndroidScrcpyServerFetching: Sendable {
    func fetch(from url: URL, maximumBytes: Int) async throws -> Data
}

public struct AndroidScrcpyURLSessionFetcher: AndroidScrcpyServerFetching {
    public init() {}

    public func fetch(from url: URL, maximumBytes: Int) async throws -> Data {
        guard maximumBytes > 0 else {
            throw AndroidScrcpyServerArtifactError.downloadExceededLimit(maximumBytes)
        }
        let delegate = AndroidScrcpyStreamingDownloadDelegate(maximumBytes: maximumBytes)
        let session = URLSession(
            configuration: .ephemeral,
            delegate: delegate,
            delegateQueue: nil
        )
        let task = session.dataTask(with: url)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.install(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

package struct AndroidScrcpyDownloadAccumulator: Sendable {
    private let maximumBytes: Int
    private(set) var data = Data()

    package init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
        data.reserveCapacity(min(maximumBytes, 64 * 1_024))
    }

    package mutating func append(_ chunk: Data) throws {
        guard chunk.count <= maximumBytes - data.count else {
            throw AndroidScrcpyServerArtifactError.downloadExceededLimit(maximumBytes)
        }
        data.append(chunk)
    }

    package func completedData() throws -> Data {
        guard !data.isEmpty else {
            throw AndroidScrcpyServerArtifactError.downloadFailed
        }
        return data
    }
}

private final class AndroidScrcpyStreamingDownloadDelegate:
    NSObject,
    URLSessionDataDelegate,
    @unchecked Sendable
{
    private struct State {
        var accumulator: AndroidScrcpyDownloadAccumulator
        var continuation: CheckedContinuation<Data, any Error>?
        var finished = false
    }

    private let maximumBytes: Int
    private let lock = NSLock()
    private var state: State

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
        state = State(accumulator: .init(maximumBytes: maximumBytes))
    }

    func install(_ continuation: CheckedContinuation<Data, any Error>) {
        lock.withLock { state.continuation = continuation }
    }

    func urlSession(
        _: URLSession,
        dataTask _: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse,
              (200 ..< 300).contains(response.statusCode)
        else {
            completionHandler(.cancel)
            finish(.failure(AndroidScrcpyServerArtifactError.downloadFailed))
            return
        }
        if response.expectedContentLength > Int64(maximumBytes) {
            completionHandler(.cancel)
            finish(
                .failure(
                    AndroidScrcpyServerArtifactError.downloadExceededLimit(maximumBytes)
                )
            )
            return
        }
        completionHandler(.allow)
    }

    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        do {
            try lock.withLock { try state.accumulator.append(data) }
        } catch {
            dataTask.cancel()
            finish(.failure(error))
        }
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(AndroidScrcpyServerArtifactError.downloadFailed))
            }
            return
        }
        do {
            finish(.success(try lock.withLock { try state.accumulator.completedData() }))
        } catch {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<Data, any Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Data, any Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }
}

public enum AndroidScrcpyServerArtifactError: Error, Sendable, Hashable {
    case invalidCacheDirectory
    case explicitArtifactMissing
    case downloadFailed
    case downloadExceededLimit(Int)
    case checksumMismatch(expected: String, observed: String)
    case materializationFailed
}

/// Serializes cache admission within the process. Bytes are admitted only after SHA-256
/// verification and are published with an atomic filesystem replacement.
public actor AndroidScrcpyServerArtifactStore {
    public static let maximumDownloadBytes = 4 * 1_024 * 1_024

    private let descriptor: AndroidScrcpyServerDescriptor
    private let fetcher: any AndroidScrcpyServerFetching
    private let fileManager: FileManager

    public init(
        descriptor: AndroidScrcpyServerDescriptor = .pinned,
        fetcher: any AndroidScrcpyServerFetching = AndroidScrcpyURLSessionFetcher(),
        fileManager: FileManager = .default
    ) {
        self.descriptor = descriptor
        self.fetcher = fetcher
        self.fileManager = fileManager
    }

    public func materialize(
        cacheDirectory: URL,
        explicitArtifactURL: URL? = nil
    ) async throws -> AndroidScrcpyServerArtifact {
        if let explicitArtifactURL {
            guard fileManager.isReadableFile(atPath: explicitArtifactURL.path) else {
                throw AndroidScrcpyServerArtifactError.explicitArtifactMissing
            }
            let bytes = try boundedContents(of: explicitArtifactURL)
            try verify(bytes)
            return AndroidScrcpyServerArtifact(
                fileURL: explicitArtifactURL,
                descriptor: descriptor
            )
        }

        let directory = cacheDirectory.standardizedFileURL
        guard directory.isFileURL else {
            throw AndroidScrcpyServerArtifactError.invalidCacheDirectory
        }
        let destination = directory.appendingPathComponent(descriptor.fileName)
        if fileManager.isReadableFile(atPath: destination.path) {
            do {
                let bytes = try boundedContents(of: destination)
                try verify(bytes)
                return AndroidScrcpyServerArtifact(fileURL: destination, descriptor: descriptor)
            } catch {
                AndroidLog.stream.debug(
                    "scrcpy cache rejected; fetching the pinned artifact causeType=\(String(reflecting: type(of: error)), privacy: .private)"
                )
            }
        }

        let bytes = try await fetcher.fetch(
            from: descriptor.sourceURL,
            maximumBytes: Self.maximumDownloadBytes
        )
        guard !bytes.isEmpty, bytes.count <= Self.maximumDownloadBytes else {
            throw AndroidScrcpyServerArtifactError.downloadExceededLimit(
                Self.maximumDownloadBytes
            )
        }
        try verify(bytes)
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            try bytes.write(to: destination, options: [.atomic])
            try verify(boundedContents(of: destination))
        } catch let error as AndroidScrcpyServerArtifactError {
            throw error
        } catch {
            throw AndroidScrcpyServerArtifactError.materializationFailed
        }
        return AndroidScrcpyServerArtifact(fileURL: destination, descriptor: descriptor)
    }

    private func boundedContents(of url: URL) throws -> Data {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        guard let count = attributes[.size] as? NSNumber,
              count.intValue > 0,
              count.intValue <= Self.maximumDownloadBytes
        else {
            throw AndroidScrcpyServerArtifactError.downloadExceededLimit(
                Self.maximumDownloadBytes
            )
        }
        return try Data(contentsOf: url, options: [.mappedIfSafe])
    }

    private func verify(_ bytes: Data) throws {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == descriptor.sha256 else {
            throw AndroidScrcpyServerArtifactError.checksumMismatch(
                expected: descriptor.sha256,
                observed: digest
            )
        }
    }
}
