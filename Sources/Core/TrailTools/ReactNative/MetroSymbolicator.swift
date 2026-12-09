import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Turns JavaScript stack frames (bundle URL, line, column) into the app's source files through
/// Metro's `/symbolicate`, which also marks frames outside the app's code as `collapse`.
///
/// One request carries every distinct frame of a batch, so a backfill costs one round trip.
/// When Metro cannot answer, frames keep the bundle path without its query: the entry is still
/// readable, only less precise.
public struct MetroSymbolicator: Sendable {
    /// POST without an `Origin` (see ``URLSessionMetroHTTP``).
    public typealias Post = @Sendable (_ url: URL, _ body: Data) async throws -> (Data, Int)

    private let endpoint: MetroEndpoint
    private let post: Post

    public init(endpoint: MetroEndpoint, post: @escaping Post = MetroSymbolicator.urlSessionPost) {
        self.endpoint = endpoint
        self.post = post
    }

    public func symbolicate(_ entries: [LogEntry]) async -> [LogEntry] {
        let frames = Array(Set(entries.flatMap { $0.javascript?.stack ?? [] }.compactMap(Key.init)))
        guard !frames.isEmpty else { return entries }
        let resolved: [Key: JavaScriptStackFrame]
        do {
            resolved = try await resolve(frames)
        } catch {
            ReactNativeLog.inspector.debug(
                "Metro symbolication unavailable: \(error: error)"
            )
            resolved = [:]
        }
        return entries.map { entry in
            guard let detail = entry.javascript else { return entry }
            let stack = detail.stack.map { frame in
                Key(frame).flatMap { resolved[$0] } ?? Self.unresolved(frame)
            }
            return entry.replacingJavaScript(
                JavaScriptLogDetail(consoleType: detail.consoleType, isException: detail.isException, stack: stack)
            )
        }
    }

    private func resolve(_ keys: [Key]) async throws -> [Key: JavaScriptStackFrame] {
        let request = SymbolicateRequest(stack: keys.map {
            .init(file: $0.url, lineNumber: $0.line, column: $0.column, methodName: $0.functionName ?? "")
        })
        let (data, status) = try await post(
            endpoint.baseURL.appending(path: "symbolicate"), try JSONEncoder().encode(request)
        )
        guard status == 200 else { throw URLError(.badServerResponse) }
        let response = try JSONDecoder().decode(SymbolicateResponse.self, from: data)
        // Metro answers frame for frame, in order.
        guard response.stack.count == keys.count else { throw URLError(.cannotParseResponse) }
        var resolved: [Key: JavaScriptStackFrame] = [:]
        for (key, frame) in zip(keys, response.stack) {
            resolved[key] = JavaScriptStackFrame(
                functionName: frame.methodName ?? key.functionName,
                url: frame.file ?? ReactNativeConsoleMapper.scriptPath(key.url),
                line: frame.lineNumber ?? key.line,
                column: frame.column ?? key.column,
                isInternal: frame.collapse ?? false
            )
        }
        return resolved
    }

    private static func unresolved(_ frame: JavaScriptStackFrame) -> JavaScriptStackFrame {
        JavaScriptStackFrame(
            functionName: frame.functionName,
            url: frame.url.map(ReactNativeConsoleMapper.scriptPath),
            line: frame.line,
            column: frame.column,
            isInternal: frame.isInternal
        )
    }

    public static let urlSessionPost: Post = { url, body in
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// No system proxy; the first symbolication loads the source map, so the timeout is generous.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }()

    /// A frame Metro can symbolicate: it needs the script URL and a position.
    struct Key: Hashable {
        let url: String
        let line: Int
        let column: Int
        let functionName: String?

        init?(_ frame: JavaScriptStackFrame) {
            guard let url = frame.url, url.hasPrefix("http"), let line = frame.line, let column = frame.column else {
                return nil
            }
            self.url = url
            self.line = line
            self.column = column
            functionName = frame.functionName
        }
    }

    private struct SymbolicateRequest: Encodable {
        struct Frame: Encodable {
            let file: String
            let lineNumber: Int
            let column: Int
            let methodName: String
        }

        let stack: [Frame]
    }

    private struct SymbolicateResponse: Decodable {
        struct Frame: Decodable {
            let file: String?
            let lineNumber: Int?
            let column: Int?
            let methodName: String?
            let collapse: Bool?
        }

        let stack: [Frame]
    }
}
