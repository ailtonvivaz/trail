#if !os(Windows)
import Hummingbird

/// Cancels the handler of a request that only its caller waits on when that caller hangs up.
///
/// Hummingbird keeps running a handler after the client closed the connection. For a wait that
/// is wasted work on the device for up to its timeout; when an agent cancels the call (MCP
/// `notifications/cancelled`, Ctrl-C in the CLI) the wait must stop in the Runtime too.
/// Shared operations (a boot, an install) are left to finish: another caller may be waiting on
/// the same transition, and stopping one halfway leaves the device in between.
struct DaemonCallerCancellationMiddleware<Context: RequestContext>: RouterMiddleware {
    static var callerScopedPaths: Set<String> { ["/v0/synchronization-waits"] }

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        guard request.method == .post, Self.callerScopedPaths.contains(request.uri.path) else {
            return try await next(request, context)
        }
        return try await request.body.consumeWithCancellationOnInboundClose { body in
            var request = request
            request.body = body
            return try await next(request, context)
        }
    }
}
#endif
