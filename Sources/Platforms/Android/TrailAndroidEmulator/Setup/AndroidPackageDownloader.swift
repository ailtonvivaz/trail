import Crypto
import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import TrailRuntime

/// Why an SDK package download failed. `failureClassName` is the raw name of the shared
/// `PlatformSetupFailureClass` the caller maps to (network, server, timeout, disk, tool, unknown,
/// integrity); the raw error stays in `detail` for the debug log only.
package enum AndroidPackageDownloadError: Error, Sendable, Equatable {
    case rejectedURL(String)
    case network(detail: String)
    case timeout
    case server(statusCode: Int)
    case disk(detail: String)
    case integrity(reason: String)
    case unknown(detail: String)

    package var failureClassName: String {
        switch self {
        case .network: "network"
        case .timeout: "timeout"
        case .server: "server"
        case .disk: "disk"
        case .integrity: "integrity"
        case .rejectedURL, .unknown: "unknown"
        }
    }

    /// Maps a raw error from the transport or the disk to a download error.
    package static func classify(_ error: any Error) -> Self {
        if let error = error as? Self { return error }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed,
                .cannotFindHost, .internationalRoamingOff, .dataNotAllowed:
                return .network(detail: "\(urlError.code.rawValue)")
            case .timedOut:
                return .timeout
            default:
                return .unknown(detail: "URLError \(urlError.code.rawValue)")
            }
        }
        if isOutOfSpace(error) { return .disk(detail: "no space left on device") }
        return .unknown(detail: String(describing: type(of: error)))
    }

    private static func isOutOfSpace(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) { return true }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == CocoaError.fileWriteOutOfSpace.rawValue {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isOutOfSpace(underlying)
        }
        return false
    }
}

/// The status of a download response and its body, delivered in chunks.
package struct AndroidPackageHTTPResponse: Sendable {
    package let statusCode: Int
    package let body: AsyncThrowingStream<Data, any Error>

    package init(statusCode: Int, body: AsyncThrowingStream<Data, any Error>) {
        self.statusCode = statusCode
        self.body = body
    }
}

/// Opens one HTTP request. Terminating (or abandoning) the body stream cancels the transfer.
package protocol AndroidPackageHTTPTransport: Sendable {
    func open(_ request: URLRequest) async throws -> AndroidPackageHTTPResponse
}

/// Downloads one SDK package with HTTP Range resume, an incremental SHA-1 and a size check.
///
/// The partial file survives network failure, cancellation and a daemon restart; the next call
/// resumes from its length. A package that fails the size or SHA-1 check is deleted.
package struct AndroidPackageDownloader: Sendable {
    package static let defaultChunkSize = 1 << 20

    private let transport: any AndroidPackageHTTPTransport
    private let chunkSize: Int

    package init(
        transport: any AndroidPackageHTTPTransport = URLSessionAndroidPackageTransport(),
        chunkSize: Int = AndroidPackageDownloader.defaultChunkSize
    ) {
        self.transport = transport
        self.chunkSize = max(1, chunkSize)
    }

    /// Only Google's SDK repository over https is a valid source.
    package static func validate(_ url: URL) throws {
        guard url.scheme?.lowercased() == "https",
            url.host?.lowercased() == "dl.google.com",
            url.port == nil, url.user == nil, url.password == nil,
            url.path.hasPrefix("/android/repository/"),
            !url.pathComponents.contains("..")
        else {
            throw AndroidPackageDownloadError.rejectedURL(url.host ?? "")
        }
    }

    /// Downloads (or resumes) `url` into `partialURL`, verifies it and moves it to `destinationURL`.
    ///
    /// - Throws: `AndroidPackageDownloadError`, or `CancellationError` (the partial is kept).
    package func download(
        from url: URL,
        expectedSize: Int64,
        expectedSHA1: String,
        partialURL: URL,
        destinationURL: URL,
        progress: @escaping @Sendable (_ bytesDone: Int64, _ bytesTotal: Int64) -> Void
    ) async throws -> URL {
        try Self.validate(url)
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Download directory could not be created",
                ["path": .private(partialURL.path), "error": .error(error)])
            throw AndroidPackageDownloadError.classify(error)
        }

        var restartedFromZero = false
        while true {
            try Task.checkCancellation()
            let existing = Self.fileSize(at: partialURL)
            if existing > expectedSize {
                Self.discard(partialURL, reason: "partial larger than expected")
                continue
            }
            do {
                return try await attempt(
                    url: url, resumeFrom: existing, expectedSize: expectedSize,
                    expectedSHA1: expectedSHA1, partialURL: partialURL, destinationURL: destinationURL,
                    progress: progress)
            } catch let restart as RestartFromZero {
                // 416 or a 200 to a Range request: the partial is useless. Only once, so a server that
                // keeps answering 416 at offset 0 surfaces as an error instead of looping.
                AndroidPackageDownloadLog.log.debug(
                    "Download restarts from zero",
                    ["reason": .private(restart.reason), "path": .private(partialURL.path)])
                guard !restartedFromZero else {
                    throw AndroidPackageDownloadError.server(statusCode: restart.statusCode)
                }
                restartedFromZero = true
                Self.discard(partialURL, reason: restart.reason)
            }
        }
    }

    private struct RestartFromZero: Error {
        let reason: String
        let statusCode: Int
    }

    private func attempt(
        url: URL,
        resumeFrom: Int64,
        expectedSize: Int64,
        expectedSHA1: String,
        partialURL: URL,
        destinationURL: URL,
        progress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> URL {
        var hasher = Insecure.SHA1()
        var offset = resumeFrom

        if offset > 0 {
            do {
                try Self.hashExisting(partialURL, into: &hasher, chunkSize: chunkSize)
            } catch {
                AndroidPackageDownloadLog.log.debug(
                    "Partial download could not be read for hashing",
                    ["path": .private(partialURL.path), "error": .error(error)])
                throw AndroidPackageDownloadError.classify(error)
            }
        }

        // A complete partial (killed between the last byte and the rename) needs no request.
        if offset == expectedSize {
            progress(offset, expectedSize)
            return try finish(
                hasher: hasher, written: offset, expectedSize: expectedSize, expectedSHA1: expectedSHA1,
                partialURL: partialURL, destinationURL: destinationURL)
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

        let response: AndroidPackageHTTPResponse
        do {
            response = try await transport.open(request)
        } catch {
            try Task.checkCancellation()
            AndroidPackageDownloadLog.log.debug(
                "Download request failed",
                ["url": .private(url.absoluteString), "error": .error(error)])
            throw AndroidPackageDownloadError.classify(error)
        }

        switch response.statusCode {
        case 206:
            break
        case 200:
            if offset > 0 {
                // The server ignored Range and sends the whole file: start over.
                offset = 0
                hasher = Insecure.SHA1()
            }
        case 416 where offset > 0:
            throw RestartFromZero(reason: "416 to a Range request", statusCode: 416)
        case 400...599:
            throw AndroidPackageDownloadError.server(statusCode: response.statusCode)
        default:
            throw AndroidPackageDownloadError.unknown(detail: "HTTP \(response.statusCode)")
        }

        let handle: FileHandle
        do {
            handle = try Self.openForWriting(partialURL, truncatingTo: offset)
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Partial download could not be opened",
                ["path": .private(partialURL.path), "error": .error(error)])
            throw AndroidPackageDownloadError.classify(error)
        }
        var handleOpen = true
        defer { if handleOpen { Self.closeLogged(handle, path: partialURL) } }

        var buffer = Data()
        buffer.reserveCapacity(chunkSize)
        var written = offset
        progress(written, expectedSize)

        /// Writes the buffered bytes and hashes them. Called per chunk and on every exit path so the
        /// partial on disk holds every byte received (resume depends on it).
        func flush() throws {
            guard !buffer.isEmpty else { return }
            do {
                try handle.write(contentsOf: buffer)
            } catch {
                AndroidPackageDownloadLog.log.debug(
                    "Download write failed",
                    ["path": .private(partialURL.path), "error": .error(error)])
                throw AndroidPackageDownloadError.classify(error)
            }
            hasher.update(data: buffer)
            written += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: true)
        }

        var received = offset
        do {
            for try await piece in response.body {
                try Task.checkCancellation()
                buffer.append(piece)
                received += Int64(piece.count)
                if received > expectedSize {
                    try flush()
                    break
                }
                if buffer.count >= chunkSize { try flush() }
                progress(received, expectedSize)
            }
            try flush()
        } catch {
            // Keep what arrived: the next run resumes from it.
            do {
                try flush()
                try handle.synchronize()
            } catch {
                AndroidPackageDownloadLog.log.debug(
                    "Partial download could not be flushed after an interruption",
                    ["path": .private(partialURL.path), "error": .error(error)])
            }
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            AndroidPackageDownloadLog.log.debug(
                "Download interrupted",
                ["url": .private(url.absoluteString), "bytes": .private(written), "error": .error(error)])
            throw AndroidPackageDownloadError.classify(error)
        }
        do {
            try handle.synchronize()
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Download could not be synchronized to disk",
                ["path": .private(partialURL.path), "error": .error(error)])
        }
        Self.closeLogged(handle, path: partialURL)
        handleOpen = false

        if Task.isCancelled { throw CancellationError() }
        if received > expectedSize {
            Self.discard(partialURL, reason: "more bytes than expected")
            throw AndroidPackageDownloadError.integrity(reason: "size")
        }
        if written < expectedSize {
            // The stream ended early without an error: treat as a dropped connection, keep the partial.
            AndroidPackageDownloadLog.log.debug(
                "Download ended early",
                ["bytes": .private(written), "expected": .private(expectedSize)])
            throw AndroidPackageDownloadError.network(detail: "stream ended early")
        }
        progress(written, expectedSize)
        return try finish(
            hasher: hasher, written: written, expectedSize: expectedSize, expectedSHA1: expectedSHA1,
            partialURL: partialURL, destinationURL: destinationURL)
    }

    private func finish(
        hasher: Insecure.SHA1,
        written: Int64,
        expectedSize: Int64,
        expectedSHA1: String,
        partialURL: URL,
        destinationURL: URL
    ) throws -> URL {
        guard written == expectedSize else {
            Self.discard(partialURL, reason: "size mismatch")
            throw AndroidPackageDownloadError.integrity(reason: "size")
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA1.lowercased() else {
            Self.discard(partialURL, reason: "SHA-1 mismatch")
            throw AndroidPackageDownloadError.integrity(reason: "sha1")
        }
        do {
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: partialURL, to: destinationURL)
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Verified download could not be moved",
                ["from": .private(partialURL.path), "to": .private(destinationURL.path),
                    "error": .error(error)])
            throw AndroidPackageDownloadError.classify(error)
        }
        return destinationURL
    }

    // MARK: Disk

    private static func fileSize(at url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Download file size unreadable", ["path": .private(url.path), "error": .error(error)])
            return 0
        }
    }

    private static func discard(_ url: URL, reason: String) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Partial download could not be deleted",
                ["path": .private(url.path), "reason": .private(reason), "error": .error(error)])
        }
    }

    private static func hashExisting(_ url: URL, into hasher: inout Insecure.SHA1, chunkSize: Int) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { Self.closeLogged(handle, path: url) }
        while let data = try handle.read(upToCount: chunkSize), !data.isEmpty {
            hasher.update(data: data)
        }
    }

    /// Opens the partial for appending at `length` (creating or truncating it as needed).
    private static func openForWriting(_ url: URL, truncatingTo length: Int64) throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.truncate(atOffset: UInt64(length))
            try handle.seek(toOffset: UInt64(length))
        } catch {
            Self.closeLogged(handle, path: url)
            throw error
        }
        return handle
    }

    private static func closeLogged(_ handle: FileHandle, path: URL) {
        do {
            try handle.close()
        } catch {
            AndroidPackageDownloadLog.log.debug(
                "Download file could not be closed",
                ["path": .private(path.path), "error": .error(error)])
        }
    }
}

// MARK: - URLSession transport

/// The production transport: one delegate-driven data task per request, body delivered as it arrives.
package struct URLSessionAndroidPackageTransport: AndroidPackageHTTPTransport {
    package init() {}

    package func open(_ request: URLRequest) async throws -> AndroidPackageHTTPResponse {
        let delegate = StreamingDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        #if canImport(Darwin)
            // swift-corelibs-foundation does not wait for connectivity (the property is read-only there).
            configuration.waitsForConnectivity = false
        #endif
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        let body = AsyncThrowingStream<Data, any Error>(bufferingPolicy: .unbounded) { continuation in
            delegate.attach(body: continuation)
            continuation.onTermination = { _ in
                task.cancel()
                session.finishTasksAndInvalidate()
            }
        }
        let status: Int = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.attach(response: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return AndroidPackageHTTPResponse(statusCode: status, body: body)
    }
}

private final class StreamingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var response: CheckedContinuation<Int, any Error>?
    private var body: AsyncThrowingStream<Data, any Error>.Continuation?

    func attach(response: CheckedContinuation<Int, any Error>) {
        lock.withLock { self.response = response }
    }

    func attach(body: AsyncThrowingStream<Data, any Error>.Continuation) {
        lock.withLock { self.body = body }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let pending = lock.withLock {
            let pending = self.response
            self.response = nil
            return pending
        }
        guard let http = response as? HTTPURLResponse else {
            pending?.resume(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        pending?.resume(returning: http.statusCode)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let body = lock.withLock { self.body }
        body?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (pending, body) = lock.withLock {
            let pending = self.response
            self.response = nil
            return (pending, self.body)
        }
        if let error {
            pending?.resume(throwing: error)
            body?.finish(throwing: error)
        } else {
            body?.finish()
        }
    }
}

/// Debug log of the download. Paths and URLs are private; the log never carries credentials.
private enum AndroidPackageDownloadLog {
    static let log = TrailLogger(.android, "setup.download")
}
